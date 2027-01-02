import AppKit
import ApplicationServices

/// One local approval is bound to one authenticated phone, lease and running app.
/// The socket reader never waits for UI, AX traversal or dispatch.
@MainActor public final class HomeLabDesktop {
  public typealias Send = @MainActor (String, Data) async -> Void
  public typealias Authorize = @MainActor (String) async -> NSRunningApplication?
  private let host: String
  private let session: String
  private let send: Send
  private let authorize: Authorize
  private let reader = MacAXObserverSnapshotter()
  private var lease: Lease?

  private final class Lease {
    let id: String
    let peer: String
    let expiry: Int64
    let session = UUID()
    let arbiter = MacExecutionArbiter()
    var timer: Task<Void, Never>?
    var work: Task<Void, Never>?
    var target: NSRunningApplication?
    var observation = ""
    var serial: UInt64 = 0
    var nodes = [ScreenAXNode]()
    init(id: String, peer: String, expiry: Int64) {
      self.id = id
      self.peer = peer
      self.expiry = expiry
    }
  }

  public init(host: String, session: String, authorize: @escaping Authorize, send: @escaping Send) {
    self.host = host
    self.session = session
    self.authorize = authorize
    self.send = send
  }

  private var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

  public func stop(peer: String? = nil) {
    guard let current = lease, peer == nil || peer == current.peer else { return }
    lease = nil
    current.work?.cancel()
    current.timer?.cancel()
    Task { await current.arbiter.endSession(id: current.session) }
  }

  private func valid(_ current: Lease) -> Bool {
    lease === current && current.expiry > now && !Task.isCancelled
  }

  public func receive(_ event: String, data: Data) {
    guard let p = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      p["session_id"] as? String == session, p["type"] as? String == event,
      let source = p["source_device_id"] as? String,
      let target = p["device_id"] as? String else { return }
    if event == "device.preempt" {
      if target == host || target == lease?.peer { stop() }
      return
    }
    guard target == host, source != host, let id = p["lease_id"] as? String, !id.isEmpty else { return }
    if event == "lease.granted" {
      guard p["holder_device_id"] as? String == source,
        let expiry = p["expires_at_ms"] as? Int64, expiry > now else { return }
      stop()
      let current = Lease(id: id, peer: source, expiry: expiry)
      lease = current
      current.timer = Task { [weak self, weak current] in
        try? await Task.sleep(for: .milliseconds(expiry - (self?.now ?? expiry)))
        if let current, self?.lease === current { self?.stop() }
      }
      return
    }
    guard let current = lease, current.id == id, current.peer == source, valid(current) else { return }
    if event == "lease.release" { stop(); return }
    if event == "observation.request", current.work == nil {
      let limit = min(120, max(0, p["max_nodes"] as? Int ?? 120))
      current.work = Task {
        defer { current.work = nil }
        await observe(current, limit: limit)
      }
    } else if event == "device.command", let command = try? JSONDecoder().decode(Command.self, from: data) {
      guard current.work == nil else {
        Task { await receipt(current, command, "rejected") }
        return
      }
      current.work = Task {
        defer { current.work = nil }
        await execute(current, command)
      }
    }
  }

  private func emit(_ current: Lease, _ type: String, _ fields: [String: Any], target: String? = nil) async {
    guard valid(current) else { return }
    var p = fields
    p["v"] = 1
    p["type"] = type
    p["message_id"] = UUID().uuidString
    p["session_id"] = session
    p["source_device_id"] = host
    p["device_id"] = target ?? current.peer
    guard let data = try? JSONSerialization.data(withJSONObject: p) else { return }
    await send(type, data)
  }

  private func takeover(_ id: UUID) async {
    guard let current = lease, current.session == id else { return }
    await emit(current, "device.preempt", [
      "generation": await current.arbiter.generation, "reason": "human_takeover", "released_inputs": [],
    ], target: host)
    if lease === current { stop() }
  }

  static func actionable(_ node: ScreenAXNode) -> Bool {
    !node.secureRedacted && (node.clickable || node.editable) &&
      node.bounds.count == 4 && node.bounds.allSatisfy { $0.isFinite && abs($0) < 1e7 } &&
      node.bounds[2] > node.bounds[0] && node.bounds[3] > node.bounds[1]
  }

  private func observe(_ current: Lease, limit: Int) async {
    guard valid(current) else { return }
    current.nodes = []
    current.observation = UUID().uuidString
    if current.target == nil {
      guard AXIsProcessTrusted() else { return await fail(current, "accessibility_unavailable") }
      guard let app = await authorize(current.peer), valid(current) else {
        return await fail(current, "permission_denied")
      }
      current.target = app
      let id = current.session
      do {
        await current.arbiter.setControlMode(.backgroundOnly)
        try await current.arbiter.beginSession(id: id, mouse: true, escape: true, hold: { [weak self] _ in
          Task { await self?.takeover(id) }
        }, receipt: { _, _ in })
      } catch { return await fail(current, "accessibility_unavailable") }
      guard valid(current) else { await current.arbiter.endSession(id: id); return }
    }
    guard let app = current.target, !app.isTerminated else { return await fail(current, "app_closed") }
    let snapshot = await reader.snapshot(targetBundleID: app.bundleIdentifier, targetPID: app.processIdentifier)
    guard valid(current), !app.isTerminated, snapshot.available else {
      return await fail(current, "accessibility_unavailable")
    }
    current.serial += 1
    await current.arbiter.recordObservation(current.serial)
    guard await current.arbiter.state == .running else { return }
    current.nodes = Array(snapshot.nodes.filter(Self.actionable).prefix(limit))
    let nodes: [[String: Any]] = current.nodes.map { node in
      ["id": node.id, "role": node.role, "label": node.title,
       "bounds": node.bounds.map { Int($0) }, "enabled": true,
       "editable": node.editable, "clickable": node.clickable]
    }
    await snapshotReply(current, app: snapshot.app, nodes: nodes)
  }

  private func fail(_ current: Lease, _ reason: String) async {
    await snapshotReply(current, app: "", nodes: [], error: reason)
    await emit(current, "device.preempt", [
      "generation": await current.arbiter.generation, "reason": "permission_revoked", "released_inputs": [],
    ], target: host)
    if lease === current { stop() }
  }

  private func snapshotReply(_ current: Lease, app: String, nodes: [[String: Any]], error: String? = nil) async {
    var fields: [String: Any] = [
      "generation": await current.arbiter.generation, "observation_id": current.observation,
      "nodes": nodes, "app": app, "display": ["width": CGDisplayPixelsWide(CGMainDisplayID()),
      "height": CGDisplayPixelsHigh(CGMainDisplayID()), "scale": 1, "display_epoch": 1],
    ]
    fields["error"] = error
    await emit(current, "observation.snapshot", fields)
  }

  private struct Command: Decodable {
    struct Action: Decodable { let kind: String; let node_id, text: String? }
    let generation: UInt64
    let action_id, observation_id: String
    let action: Action
  }

  private func receipt(_ current: Lease, _ command: Command, _ status: String, effect: String = "not_dispatched") async {
    await emit(current, "action.receipt", [
      "action_id": command.action_id, "generation": await current.arbiter.generation,
      "status": status, "effect": effect,
    ])
  }

  private func execute(_ current: Lease, _ command: Command) async {
    guard valid(current) else { return }
    guard command.generation == (await current.arbiter.generation) else {
      return await receipt(current, command, "stale_generation")
    }
    guard let app = current.target, !app.isTerminated,
      command.observation_id == current.observation,
      let node = current.nodes.first(where: { $0.id == command.action.node_id }) else {
      return await receipt(current, command, "stale_observation")
    }
    let edit = command.action.kind == "ax.set_text"
    guard let action = UUID(uuidString: command.action_id),
      (edit && node.editable && command.action.text != nil) ||
        (command.action.kind == "ax.click" && node.clickable) else {
      return await receipt(current, command, "rejected")
    }
    current.nodes = []
    let result = await current.arbiter.submit(.init(
      actionID: action, generation: command.generation, observationID: current.serial,
      kind: edit ? .axSetText : .axClick, expectedLabel: node.title.isEmpty ? nil : node.title,
      targetBounds: node.bounds, text: edit ? command.action.text : nil,
      targetBundleID: app.bundleIdentifier, targetPID: app.processIdentifier))
    let status: String = switch result.status {
    case .staleGeneration: "stale_generation"
    case .staleObservation: "stale_observation"
    case .riskBlocked: "risk_blocked"
    case .confirmationRequired: "confirmation_required"
    case .outcomeUnknown: "outcome_unknown"
    default: result.status.rawValue
    }
    await receipt(current, command, status,
      effect: result.effect == .notDispatched ? "not_dispatched" : result.effect.rawValue)
  }
}
