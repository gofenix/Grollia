import CoreFoundation
import Foundation
import Observation

public enum PermissionWireID: Hashable, Sendable {
  case integer(Int)
  case string(String)
}

public struct PermissionRequest: Identifiable {
  /// Unique to this occurrence, even when the server reuses a JSON-RPC id.
  public let id = UUID()
  public let requestID: PermissionWireID
  public let method: String
  public let detail: String
  public var wireID: Any {
    switch requestID {
    case .integer(let value): return value
    case .string(let value): return value
    }
  }
  public init(id: Int, method: String, detail: String) {
    requestID = .integer(id)
    self.method = method
    self.detail = detail
  }
  public init(wireID: String, method: String, detail: String) {
    requestID = .string(wireID)
    self.method = method
    self.detail = detail
  }
  public func matches(_ other: PermissionRequest) -> Bool {
    id == other.id && requestID == other.requestID && method == other.method
  }
  public var canApprove: Bool {
    method == "item/commandExecution/requestApproval" || method == "item/fileChange/requestApproval"
      || method == "can_use_tool"
  }
}

public enum CodexProtocol {
  public static func threadRequest(
    sessionID: String?, directory: String, sandbox: String = "danger-full-access",
    approvalPolicy: String = "never"
  ) -> (String, [String: Any])
  {
    var params: [String: Any] = [
      "cwd": directory,
      // YOLO by default: the bot runs tools the way the CLI's owner already runs
      // them, with no approval round-trip. "untrusted" + read-only sandbox sent
      // every command to the permission panel and blocked writes. A look-around
      // passes "read-only" so that turn cannot write.
      "approvalPolicy": approvalPolicy, "sandbox": sandbox,
    ]
    if let sessionID { params["threadId"] = sessionID }
    return (sessionID == nil ? "thread/start" : "thread/resume", params)
  }
  public static func turnRequest(
    sessionID: String, prompt: String, images: [AttachmentStore.Image] = [],
    model: String = "", effort: String = ""
  ) -> [String: Any] {
    var input: [[String: Any]] = []
    if !prompt.isEmpty || images.isEmpty {
      input.append(["type": "text", "text": prompt, "text_elements": []])
    }
    for image in images {
      if let file = image.localFileURL {
        input.append(["type": "localImage", "path": file.path])
      } else {
        let url = "data:\(image.mediaType);base64,\(image.data.base64EncodedString())"
        input.append(["type": "image", "url": url])
      }
    }
    var params: [String: Any] = [
      "threadId": sessionID, "input": input,
      // Without this the server emits reasoning items with an empty summary, so the
      // app can never show what the model is thinking about.
      "summary": "auto",
    ]
    if !model.isEmpty { params["model"] = model }
    if !effort.isEmpty { params["effort"] = effort }
    return params
  }
  public static func events(method: String, params: [String: Any]) -> [RuntimeEvent] {
    let delta = params["delta"] as? String ?? ""
    switch method {
    case "item/agentMessage/delta": return [.text(delta)]
    case "item/started", "item/completed":
      // Reasoning is stateful (it must not repeat a summary the CLI resends), so
      // the adapter owns it in `reasoningEvents`.
      guard let item = params["item"] as? [String: Any], let id = item["id"] as? String,
        let type = item["type"] as? String,
        !["agentMessage", "userMessage", "reasoning"].contains(type)
      else { return [] }
      let summary = item["command"] as? String
        ?? (item["changes"] as? [[String: Any]])?.compactMap { $0["path"] as? String }.joined(separator: "\n")
        ?? item["tool"] as? String ?? type
      if method == "item/started" { return [.toolUse(callID: id, name: type, summary: summary)] }
      let status = item["status"] as? String
      var outcome: ToolOutcome = .unknown
      if ["commandExecution", "fileChange", "mcpToolCall"].contains(type) {
        if status == "failed" { outcome = .failure }
        if status == "declined" { outcome = .cancelled }
        if status == "completed" { outcome = .success }
      }
      if type == "commandExecution", let code = item["exitCode"] as? Int, code != 0 {
        outcome = .failure
      }
      if type == "mcpToolCall", item["error"] as? [String: Any] != nil { outcome = .failure }
      let detail = item["aggregatedOutput"] as? String
        ?? StreamProtocol.describe(item["error"] ?? item["result"] ?? item["status"])
      let milliseconds = ["commandExecution", "mcpToolCall"].contains(type)
        ? (item["durationMs"] as? NSNumber)?.doubleValue : nil
      return [.toolResult(callID: id, summary: detail, outcome: outcome,
        duration: milliseconds.map { $0 / 1000 })]
    case "error":
      if params["willRetry"] as? Bool == true { return [] }
      let error = params["error"] as? [String: Any]
      return [.error(error?["message"] as? String ?? "Codex reported an error")]
    default: return []
    }
  }
}

@MainActor @Observable public final class CodexAdapter {
  public private(set) var permissions: [PermissionRequest] = []
  private let process = OwnedProcess()
  private var buffer = Data()
  private var prompt = ""
  private var images: [AttachmentStore.Image] = []
  private var directory = ""
  private var sessionID: String?
  private var terminal = false
  private var itemText: [String: String] = [:]
  private var reasoningSeen: [String: String] = [:]
  private var timeout: Task<Void, Never>?
  private var emit: (RuntimeEvent) -> Void = { _ in }
  private var session: (String) -> Void = { _ in }
  /// The turn that is running right now. `turn/steer` requires it as a
  /// precondition so input can never land on a turn that already finished.
  private var activeTurnID: String?
  private var nextRequestID = 5

  public var model = ""
  public var effort = ""
  public var permissionMode = BotPermissionMode.storedDefault
  /// A look-around turn. The coding turn stays on danger-full-access.
  public var readOnly = false
  private let instructions: String
  public init(instructions: String = "") { self.instructions = instructions }

  public func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
  ) throws {
    self.prompt = prompt
    self.directory = directory
    self.sessionID = sessionID
    self.session = session
    self.emit = emit
    reasoningSeen = [:]
    try process.start(
      binary: binary, arguments: ["app-server", "--listen", "stdio://"], directory: directory,
      receive: { [weak self] in self?.receive($0) },
      exited: { [weak self] status in
        guard let self else { return }
        self.process.didExit()
        if !self.terminal {
          self.fail(
            "Codex 在完成本轮前退出（状态 \(status)）。请在终端检查登录与 CLI 是否可用。"
          )
        }
      })
    self.images = images
    try request(
      1, "initialize",
      [
        "clientInfo": ["name": "grollia", "version": "0.2.0"],
        "capabilities": ["experimentalApi": false],
      ])
    timeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(90))
      guard !Task.isCancelled else { return }
      self?.fail("Codex initialization timed out. Check local CLI connectivity.")
    }
  }

  private func request(_ id: Int, _ method: String, _ params: [String: Any]) throws {
    try send(["id": id, "method": method, "params": params])
  }
  private func send(_ object: [String: Any]) throws {
    var data = try JSONSerialization.data(withJSONObject: object)
    data.append(10)
    try process.write(data)
  }
  private func receive(_ data: Data) {
    buffer.append(data)
    guard buffer.count < 16 * 1024 * 1024 else {
      fail("Codex protocol frame exceeded 16 MiB")
      return
    }
    while let newline = buffer.firstIndex(of: 10) {
      let line = buffer.prefix(upTo: newline)
      buffer.removeSubrange(...newline)
      do {
        guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
          continue
        }
        try handle(object)
      } catch { fail("Codex protocol error: \(error.localizedDescription)") }
    }
  }
  private func handle(_ object: [String: Any]) throws {
    guard !terminal else { return }
    if let method = object["method"] as? String {
      let params = object["params"] as? [String: Any] ?? [:]
      if let rawID = object["id"] {
        timeout?.cancel()
        let detail =
          String(
            data: try JSONSerialization.data(
              withJSONObject: params, options: [.prettyPrinted, .sortedKeys]), encoding: .utf8)
          ?? method
        let pending: PermissionRequest
        if let id = rawID as? String {
          pending = PermissionRequest(wireID: id, method: method, detail: detail)
        } else if let number = rawID as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID(), let id = Int(number.stringValue)
        {
          pending = PermissionRequest(id: id, method: method, detail: detail)
        } else {
          fail("Invalid JSON-RPC permission request id. Run stopped without approval.")
          return
        }
        guard !permissions.contains(where: { $0.requestID == pending.requestID }) else {
          fail("Duplicate pending JSON-RPC request id. Run stopped without approval.")
          return
        }
        permissions.append(pending)
        return
      }
      if method == "item/agentMessage/delta", let id = params["itemId"] as? String,
        let delta = params["delta"] as? String
      {
        itemText[id, default: ""] += delta
      }
      if method == "item/completed", let item = params["item"] as? [String: Any],
        item["type"] as? String == "agentMessage",
        let id = item["id"] as? String, let text = item["text"] as? String
      {
        let partial = itemText[id] ?? ""
        if text.hasPrefix(partial) { emit(.text(String(text.dropFirst(partial.count)))) }
      }
      if let reasoning = reasoningEvents(method, params) {
        for event in reasoning { emit(event) }
      } else {
        for event in CodexProtocol.events(method: method, params: params) { emit(event) }
      }
      if method == "turn/completed" {
        let turn = params["turn"] as? [String: Any] ?? [:]
        if turn["status"] as? String == "completed" {
          finish()
        } else {
          fail(
            (turn["error"] as? [String: Any])?["message"] as? String
              ?? "Codex turn \(turn["status"] ?? "failed")")
        }
      }
      return
    }
    if let error = object["error"] as? [String: Any] {
      fail(error["message"] as? String ?? "Codex rejected a request")
      return
    }
    let result = object["result"] as? [String: Any] ?? [:]
    switch object["id"] as? Int {
    case 1:
      try send(["method": "initialized"])
      try request(2, "account/read", ["refreshToken": false])
    case 2:
      if result["requiresOpenaiAuth"] as? Bool == true && result["account"] is NSNull {
        fail("Codex needs login. Run codex login in Terminal, then retry.")
        return
      }
      let policy = readOnly
        ? "never"
        : BotPermissionMode.resolve(permissionMode).codexApprovalPolicy
      let (method, baseParams) = CodexProtocol.threadRequest(
        sessionID: sessionID, directory: directory,
        sandbox: readOnly ? "read-only" : "danger-full-access",
        approvalPolicy: policy)
      var params = baseParams
      if !instructions.isEmpty { params["developerInstructions"] = instructions }
      try request(3, method, params)
    case 3:
      guard let thread = result["thread"] as? [String: Any], let id = thread["id"] as? String else {
        fail("Codex did not return a thread id")
        return
      }
      sessionID = id
      session(id)
      guard !terminal else { return }
      defer { images = [] }
      try request(
        4, "turn/start",
        CodexProtocol.turnRequest(
          sessionID: id, prompt: prompt, images: images, model: model, effort: effort))
    case 4:
      timeout?.cancel()
      if let turn = result["turn"] as? [String: Any], let id = turn["id"] as? String {
        activeTurnID = id
      }
    default: break
    }
  }

  public var acceptsSteering: Bool { !terminal && activeTurnID != nil }

  /// Adds input to the turn that is already running, through Codex's own
  /// `turn/steer`. `expectedTurnId` is the precondition that keeps the words
  /// attached to the turn the reader was answering.
  public func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    guard let turnID = activeTurnID else {
      throw RuntimeFailure("No running turn to steer.")
    }
    self.emit = emit
    let id = nextRequestID
    nextRequestID += 1
    try request(
      id, "turn/steer",
      [
        "threadId": sessionID ?? "", "expectedTurnId": turnID,
        "input": [["type": "text", "text": prompt, "text_elements": []]],
      ])
  }
  /// Reasoning items, kept out of the stateless protocol mapper because the CLI
  /// repeats a summary block verbatim when a turn resumes after an approval.
  /// Only the not-yet-emitted suffix is returned, so one item is one row.
  func reasoningEvents(_ method: String, _ params: [String: Any]) -> [RuntimeEvent]? {
    if method == "item/reasoning/summaryTextDelta" || method == "item/reasoning/textDelta" {
      let id = params["itemId"] as? String ?? ""
      let delta = params["delta"] as? String ?? ""
      guard !delta.isEmpty else { return [] }
      reasoningSeen[id, default: ""] += delta
      return [.thinking(delta)]
    }
    guard method == "item/started" || method == "item/completed",
      let item = params["item"] as? [String: Any], item["type"] as? String == "reasoning"
    else { return nil }
    // The summary only lands on completion; announce the row as soon as it opens.
    guard method == "item/completed" else { return [.thinkingStarted] }
    let id = item["id"] as? String ?? ""
    let summary = (item["summary"] as? [Any] ?? []).compactMap { element in
      (element as? String) ?? (element as? [String: Any])?["text"] as? String
    }
    .joined(separator: "\n")
    let seen = reasoningSeen[id] ?? ""
    guard !summary.isEmpty else { return [] }
    reasoningSeen[id] = summary
    guard summary.hasPrefix(seen) else { return [.thinking(summary)] }
    let rest = String(summary.dropFirst(seen.count))
    return rest.isEmpty ? [] : [.thinking(rest)]
  }

  public func answer(_ request: PermissionRequest, approve: Bool) {
    guard !terminal,
      permissions.contains(where: { $0.matches(request) })
    else { return }
    guard
      ["item/commandExecution/requestApproval", "item/fileChange/requestApproval"].contains(
        request.method)
    else {
      fail("Unsupported interactive request. Run stopped without approval.")
      return
    }
    do {
      if request.canApprove {
        try send(["id": request.wireID, "result": ["decision": approve ? "accept" : "decline"]])
      } else {
        try send([
          "id": request.wireID,
          "error": ["code": -32601, "message": "Iori 无法回答此类请求"],
        ])
      }
      permissions.removeAll { $0.id == request.id }
    } catch { fail("无法发送权限响应") }
  }
  public func cancel() {
    terminal = true
    timeout?.cancel()
    permissions = []
    images = []
    process.stop()
  }
  private func finish() {
    terminal = true
    timeout?.cancel()
    permissions = []
    emit(.done)
    process.stop()
  }
  private func fail(_ message: String) {
    guard !terminal else { return }
    emit(.error(message))
    cancel()
  }
}
