import Foundation
import Observation

public enum OpenCodeProtocol {
  public static let unsupportedFormMessage =
    "Interactive form dialogs are not supported in this chat UI. Ask the user directly in plain text in your reply."

  public static func formCreatedID(_ object: [String: Any], expectedSessionID: String) -> String? {
    guard object["type"] as? String == "form.created",
      let data = object["data"] as? [String: Any],
      let form = data["form"] as? [String: Any],
      form["sessionID"] as? String == expectedSessionID,
      let id = form["id"] as? String, !id.isEmpty
    else { return nil }
    return id
  }

  public static func pendingFormIDs(from data: Data) -> [String] {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let rows = object["data"] as? [[String: Any]]
    else { return [] }
    return rows.compactMap { row in
      guard let id = row["id"] as? String, !id.isEmpty else { return nil }
      return id
    }
  }

  public enum ExecutionEnd: Equatable, Sendable {
    case succeeded, interrupted, failed(String)
  }

  public static func splitModelSlug(_ slug: String) -> (providerID: String, modelID: String)? {
    let parts = slug.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
    return (String(parts[0]), String(parts[1]))
  }

  public static func modelPayload(slug: String, effort: String) -> [String: Any]? {
    guard let (provider, model) = splitModelSlug(slug) else { return nil }
    var payload = ["providerID": provider, "id": model]
    if !["", "default", "t3:default"].contains(effort) { payload["variant"] = effort }
    return payload
  }

  public static func permissionRules(permissionMode: String, readOnly: Bool) -> [[String: String]] {
    func rule(_ action: String, _ effect: String) -> [String: String] {
      ["action": action, "resource": "*", "effect": effect]
    }
    switch readOnly ? .plan : BotPermissionMode.resolve(permissionMode) {
    case .plan:
      return [rule("edit", "deny"), rule("shell", "ask"), rule("external_directory", "ask")]
    case .bypassPermissions: return [rule("*", "allow")]
    case .dontAsk: return [rule("*", "deny")]
    case .acceptEdits: return [rule("shell", "ask"), rule("edit", "allow"), rule("external_directory", "ask")]
    case .default: return [rule("shell", "ask"), rule("edit", "ask"), rule("external_directory", "ask")]
    }
  }

  public static func promptFiles(images: [AttachmentStore.Image]) -> [[String: Any]] {
    images.map { image in
      if let file = image.localFileURL {
        return ["uri": file.absoluteString, "name": file.lastPathComponent]
      }
      let ext = switch image.mediaType {
      case "image/jpeg": "jpeg"
      case "image/gif": "gif"
      case "image/webp": "webp"
      default: "png"
      }
      return ["uri": "data:\(image.mediaType);base64,\(image.data.base64EncodedString())", "name": "image.\(ext)"]
    }
  }

  public struct SSEEventParser: Sendable {
    private var line = Data()
    private var payload = Data()
    private var afterCR = false

    public init() {}

    public mutating func feed(_ chunk: String) -> [[String: Any]] {
      chunk.utf8.compactMap { feedByte($0) }
    }

    // Decode only whole frames, even if a network read ends inside a UTF-8 scalar.
    mutating func feedByte(_ byte: UInt8) -> [String: Any]? {
      let skipLF = afterCR && byte == 10
      afterCR = byte == 13
      if skipLF { return nil }
      guard byte == 10 || byte == 13 else {
        line.append(byte)
        return nil
      }
      guard !line.isEmpty else { return dispatch() }
      defer { line.removeAll(keepingCapacity: true) }
      guard line.starts(with: "data:".utf8) else { return nil }
      let value = line.dropFirst(5)
      if !payload.isEmpty { payload.append(10) }
      payload.append(contentsOf: value.dropFirst(value.first == 32 ? 1 : 0))
      return nil
    }

    private mutating func dispatch() -> [String: Any]? {
      guard !payload.isEmpty else { return nil }
      defer { payload.removeAll(keepingCapacity: true) }
      return try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
    }

    public mutating func finish() -> [[String: Any]] {
      if !line.isEmpty { _ = feedByte(10) }
      afterCR = false
      return dispatch().map { [$0] } ?? []
    }
  }

  public static func parseEvent(_ object: [String: Any], expectedSessionID: String, contextWindow: Int?,
    toolStartTimes: inout [String: ContinuousClock.Instant], toolNames: inout [String: String],
    receivedText: inout Bool
  ) -> (events: [RuntimeEvent], executionEnd: ExecutionEnd?, permissionRequest: PermissionRequest?) {
    typealias Row = [String: Any]
    guard let type = object["type"] as? String, let data = object["data"] as? Row,
      data["sessionID"] as? String == expectedSessionID else { return ([], nil, nil) }
    let id = data["id"] as? String ?? data["callID"] as? String ?? ""
    let error = data["error"] as? Row
    let message = error?["message"] as? String ?? data["message"] as? String ?? data["error"] as? String
    var events: [RuntimeEvent] = []
    switch type {
    case "session.reasoning.started":
      events.append(.thinkingStarted)
    case "session.reasoning.delta":
      if let delta = data["delta"] as? String, !delta.isEmpty { events.append(.thinking(delta)) }
    case "session.text.delta", "session.text.ended":
      let ended = type == "session.text.ended"
      if (!ended || !receivedText), let text = data[ended ? "text" : "delta"] as? String, !text.isEmpty {
        receivedText = true
        events.append(.text(text))
      }
    case "session.tool.input.started" where !id.isEmpty:
      let name = data["name"] as? String ?? "Tool"
      toolStartTimes[id] = .now
      toolNames[id] = name
      events.append(.toolUse(callID: id, name: name, summary: ""))
    case "session.tool.called" where !id.isEmpty:
      if toolStartTimes[id] == nil { toolStartTimes[id] = .now }
      events.append(.toolUse(callID: id, name: toolNames[id] ?? "Tool", summary: StreamProtocol.describe(data["input"])))
    case "session.tool.success", "session.tool.failed":
      guard !id.isEmpty else { break }
      toolNames[id] = nil
      let duration = toolStartTimes.removeValue(forKey: id).map { start in
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
      }
      if type == "session.tool.success" {
        let output = (data["content"] as? [Row] ?? []).compactMap {
          $0["type"] as? String == "text" ? $0["text"] as? String : nil
        }.joined(separator: "\n")
        events.append(.toolResult(callID: id, summary: output, outcome: .success, duration: duration))
      } else {
        let aborted = error?["type"] as? String == "aborted"
        events.append(.toolResult(callID: id, summary: message ?? "OpenCode 工具调用失败。",
          outcome: aborted ? .cancelled : .failure, duration: duration))
      }
    case "session.step.ended", "session.step.failed":
      guard let tokens = data["tokens"] as? Row else { break }
      let cache = tokens["cache"] as? Row
      let read = openCodeCount(cache?["read"]) ?? 0
      let write = openCodeCount(cache?["write"]) ?? 0
      let input = openCodeCount(tokens["input"]) ?? 0
      let output = openCodeCount(tokens["output"]) ?? 0
      let reasoning = openCodeCount(tokens["reasoning"]) ?? 0
      guard read <= Int.max - write, input <= Int.max - read - write,
        output <= Int.max - reasoning else { break }
      let inputTotal = input + read + write
      let outputTotal = output + reasoning
      guard inputTotal <= Int.max - outputTotal else { break }
      events.append(.usage(ContextWindowUsage(usedTokens: inputTotal + outputTotal, maxTokens: contextWindow,
        inputTokens: inputTotal, cachedInputTokens: read, outputTokens: outputTotal)))
    case "session.execution.succeeded": return ([], .succeeded, nil)
    case "session.execution.interrupted": return ([], .interrupted, nil)
    case "session.execution.failed": return ([], .failed(message ?? "OpenCode 执行失败。"), nil)
    case "permission.asked" where !id.isEmpty:
      let resources = (data["resources"] as? [String])?.joined(separator: "\n") ?? StreamProtocol.describe(data["resources"])
      let detail = [data["action"] as? String, resources, data["message"] as? String]
        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
      return ([], nil, PermissionRequest(wireID: id, method: "opencode/permission", detail: detail))
    default: break
    }
    return (events, nil, nil)
  }
}

@MainActor @Observable public final class OpenCodeAdapter: RuntimeConnection {
  public private(set) var permissions: [PermissionRequest] = []
  public var model = ""
  public var effort = ""
  public var permissionMode = BotPermissionMode.storedDefault
  public var readOnly = false
  @ObservationIgnored public var onProcessExit: (() -> Void)?
  public private(set) var awaitingConfirmedExit = false
  public var acceptsSteering: Bool { !terminal && running && activeSessionID != nil }

  @ObservationIgnored var colleague: ColleagueConnection?
  private let instructions: String
  @ObservationIgnored private var ownedServer: OpenCodeServerManager?
  private let serverManager: OpenCodeServerManager
  private let urlSession: URLSession
  private var terminal = false
  private var running = false
  private var activeSessionID: String?
  @ObservationIgnored private var endpoint: OpenCodeEndpoint?
  @ObservationIgnored private var emit: (RuntimeEvent) -> Void = { _ in }
  @ObservationIgnored private var lifecycle: Task<Void, Never>?
  @ObservationIgnored private var reader: Task<Void, Never>?
  @ObservationIgnored private var stream: URLSessionTask?
  @ObservationIgnored private var requests: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var toolStartTimes: [String: ContinuousClock.Instant] = [:]
  @ObservationIgnored private var toolNames: [String: String] = [:]
  @ObservationIgnored private var cancelledFormIDs: Set<String> = []
  @ObservationIgnored private var receivedText = false
  @ObservationIgnored private var contextWindow: Int?

  public init(instructions: String = "", serverManager: OpenCodeServerManager = .shared,
    urlSession: URLSession = .shared) {
    self.instructions = instructions
    self.serverManager = serverManager
    self.urlSession = urlSession
  }

  public func start(binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image], session: @escaping (String) -> Void,
    emit: @escaping (RuntimeEvent) -> Void) throws {
    guard lifecycle == nil, !terminal else { throw RuntimeFailure("OpenCode 连接已使用。") }
    self.emit = emit
    lifecycle = Task {
      do {
        // Server processes inherit credentials. Never share one across jobs or attach to an external service.
        if let colleague {
          ownedServer = OpenCodeServerManager(urlSession: urlSession,
            environment: ProcessInfo.processInfo.environment.merging(colleague.environment) { _, new in new })
        }
        let endpoint = try await (ownedServer ?? serverManager).resolveEndpoint(binary: binary,
          directory: directory, isCustomBinaryOverride: ownedServer != nil)
        try Task.checkCancellation()
        self.endpoint = endpoint
        try await subscribe(endpoint)
        let id = try await prepareSession(endpoint, directory: directory, sessionID: sessionID)
        try Task.checkCancellation()
        activeSessionID = id
        session(id)
        try Task.checkCancellation()
        let instructions = self.instructions + (colleague.map { "\n" + $0.hint } ?? "")
        if !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          let request = try endpoint.request("PUT", "experimental/session/\(id)/instructions/entries/loki",
            body: ["value": instructions])
          _ = try await endpoint.data(request, using: urlSession, ignoring: [404, 405])
        }
        try Task.checkCancellation()
        let files = OpenCodeProtocol.promptFiles(images: images)
        var body: [String: Any] = ["text": prompt]
        if !files.isEmpty { body["files"] = files }
        let request = try endpoint.request("POST", "session/\(id)/prompt", body: body, timeout: 3600)
        contextWindow = OpenCodeCatalogProbe.cachedContextWindow(for: model)
        running = true
        // The SSE reader owns completion. Servers may keep this POST open until the turn ends.
        _ = try await endpoint.data(request, using: urlSession)
      } catch {
        fail(error)
      }
    }
  }

  private func subscribe(_ endpoint: OpenCodeEndpoint) async throws {
    var request = try endpoint.request("GET", "event", timeout: 3600)
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    let (bytes, response) = try await urlSession.bytes(for: request)
    guard let http = response as? HTTPURLResponse, http.statusCode == 200, !Task.isCancelled else {
      bytes.task.cancel()
      throw RuntimeFailure("无法连接 OpenCode 事件流。")
    }
    stream = bytes.task
    reader = Task { [weak self] in
      var parser = OpenCodeProtocol.SSEEventParser()
      do {
        for try await byte in bytes {
          if Task.isCancelled { return }
          if let object = parser.feedByte(byte) { self?.receive(object) }
        }
        for object in parser.finish() { self?.receive(object) }
      } catch {
        self?.fail(error)
        return
      }
      self?.fail(RuntimeFailure("OpenCode 事件流在回合完成前断开。"))
    }
  }

  private func prepareSession(_ endpoint: OpenCodeEndpoint, directory: String, sessionID: String?) async throws -> String {
    let rules = OpenCodeProtocol.permissionRules(permissionMode: permissionMode, readOnly: readOnly)
    let selection = OpenCodeProtocol.modelPayload(slug: model, effort: effort)
    if let id = sessionID {
      guard Self.validID(id) else { throw RuntimeFailure("OpenCode 会话 ID 无效。") }
      let path = "session/\(id)"
      _ = try await endpoint.data(endpoint.request("GET", path), using: urlSession)
      let formData = try await endpoint.data(
        endpoint.request("GET", path + "/form"), using: urlSession, ignoring: [404, 405])
      for formID in OpenCodeProtocol.pendingFormIDs(from: formData) where Self.validID(formID) {
        cancelledFormIDs.insert(formID)
        let cancelReq = try endpoint.request(
          "DELETE", path + "/form/\(formID)",
          queryItems: [URLQueryItem(name: "message", value: OpenCodeProtocol.unsupportedFormMessage)])
        _ = try await endpoint.data(cancelReq, using: urlSession, ignoring: [404, 405, 409])
      }
      _ = try await endpoint.data(endpoint.request("PATCH", path, body: ["permissions": rules]), using: urlSession)
      if let selection {
        _ = try await endpoint.data(endpoint.request("POST", path + "/model", body: ["model": selection]), using: urlSession)
      }
      return id
    }
    var body: [String: Any] = ["location": ["directory": directory], "permissions": rules]
    body["model"] = selection
    let data = try await endpoint.data(endpoint.request("POST", "session", body: body), using: urlSession)
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let id = (object["data"] as? [String: Any])?["id"] as? String ?? object["id"] as? String,
      Self.validID(id) else { throw RuntimeFailure("OpenCode 未返回有效的会话 ID。") }
    return id
  }

  private static func validID(_ id: String) -> Bool {
    !id.isEmpty && ![".", ".."].contains(id) && !id.contains("/")
  }

  private func receive(_ object: [String: Any]) {
    guard !terminal, running, let id = activeSessionID else { return }
    if let formID = OpenCodeProtocol.formCreatedID(object, expectedSessionID: id), Self.validID(formID) {
      cancelForm(formID, sessionID: id)
      return
    }
    let result = OpenCodeProtocol.parseEvent(object, expectedSessionID: id, contextWindow: contextWindow,
      toolStartTimes: &toolStartTimes, toolNames: &toolNames, receivedText: &receivedText)
    for event in result.events {
      if case .toolResult(let id, let summary, let outcome, let duration) = event, outcome != .success {
        emit(.toolResult(callID: id, summary: sanitized(summary), outcome: outcome, duration: duration))
      } else { emit(event) }
    }
    if let request = result.permissionRequest {
      let mode = BotPermissionMode.resolve(permissionMode)
      if readOnly || mode == .dontAsk { reply(request, approve: false) }
      else if mode == .bypassPermissions { reply(request, approve: true) }
      else { permissions.append(request) }
    }
    switch result.executionEnd {
    case .succeeded: finish(.done)
    case .interrupted: finish(.error("OpenCode 回合被中断。"))
    case .failed(let message): finish(.error(sanitized(message)))
    case nil: break
    }
  }

  private func sanitized(_ text: String) -> String {
    guard let endpoint, let header = endpoint.authorizationHeader, let password = endpoint.password else { return text }
    return text.replacingOccurrences(of: String(header.dropFirst(6)), with: "[redacted]")
      .replacingOccurrences(of: password, with: "[redacted]")
  }

  public func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    guard acceptsSteering, let id = activeSessionID else { throw RuntimeFailure("当前没有运行中的 OpenCode 回合。") }
    self.emit = emit
    post("session/\(id)/prompt", body: ["text": prompt, "delivery": "steer"])
  }

  public func answer(_ request: PermissionRequest, approve: Bool) {
    guard !terminal, let index = permissions.firstIndex(where: { $0.matches(request) }) else { return }
    permissions.remove(at: index)
    reply(request, approve: approve)
  }

  private func reply(_ request: PermissionRequest, approve: Bool) {
    guard let id = activeSessionID, let key = request.wireID as? String, Self.validID(key) else {
      fail(RuntimeFailure("OpenCode 权限请求 ID 无效。"))
      return
    }
    post("session/\(id)/permission/\(key)/reply", body: ["decision": approve ? "once" : "reject"])
  }

  private func cancelForm(_ formID: String, sessionID: String) {
    guard let endpoint, !terminal, cancelledFormIDs.insert(formID).inserted else { return }
    let token = UUID()
    requests[token] = Task {
      defer { requests[token] = nil }
      do {
        try Task.checkCancellation()
        let request = try endpoint.request(
          "DELETE", "session/\(sessionID)/form/\(formID)",
          queryItems: [URLQueryItem(name: "message", value: OpenCodeProtocol.unsupportedFormMessage)])
        _ = try await endpoint.data(request, using: urlSession, ignoring: [404, 405, 409])
      } catch {
        // Ignore cancellation/teardown errors for best-effort form dismissal.
        if !(error is CancellationError) && !terminal { fail(error) }
      }
    }
  }

  private func post(_ path: String, body: [String: Any]) {
    guard let endpoint, !terminal else { return }
    let token = UUID()
    requests[token] = Task {
      defer { requests[token] = nil }
      do {
        try Task.checkCancellation()
        _ = try await endpoint.data(endpoint.request("POST", path, body: body), using: urlSession)
      } catch { fail(error) }
    }
  }

  public func cancel() {
    guard !terminal else { return }
    interrupt()
    finish(nil)
  }

  private func interrupt() {
    guard let endpoint, let id = activeSessionID,
      let request = try? endpoint.request("POST", "session/\(id)/interrupt", timeout: 5) else { return }
    Task { [urlSession] in _ = try? await endpoint.data(request, using: urlSession) }
  }

  private func fail(_ error: Error) {
    guard !terminal else { return }
    if running { interrupt() }
    finish(.error((error as? RuntimeFailure)?.message ?? "OpenCode 连接失败。"))
  }

  private func finish(_ event: RuntimeEvent?) {
    guard !terminal else { return }
    terminal = true
    running = false
    lifecycle?.cancel()
    reader?.cancel()
    stream?.cancel()
    for request in requests.values { request.cancel() }
    requests.removeAll()
    lifecycle = nil
    reader = nil
    stream = nil
    permissions = []
    activeSessionID = nil
    endpoint = nil
    colleague?.revoke()
    ownedServer?.shutdown()
    ownedServer = nil
    if let event { emit(event) }
    emit = { _ in }
    onProcessExit?()
  }
}
