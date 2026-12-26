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
      || method == "session/request_permission"
      || method == "opencode/permission"
  }
}

public enum CodexProtocol {
  public static func threadRequest(
    sessionID: String?, directory: String, sandbox: String = "danger-full-access",
    approvalPolicy: String = "never") -> (String, [String: Any])
  {
    var params: [String: Any] = [
      "cwd": directory,
      // Default to the existing permission policy for hands-off turns.
      "approvalPolicy": approvalPolicy, "sandbox": sandbox,
    ]
    if let sessionID { params["threadId"] = sessionID }
    return (sessionID == nil ? "thread/start" : "thread/resume", params)
  }
  public static func turnRequest(sessionID: String, prompt: String, images: [AttachmentStore.Image] = [],
    model: String = "", effort: String = "") -> [String: Any] {
    var input: [[String: Any]] = []
    if !prompt.isEmpty || images.isEmpty { input.append(["type": "text", "text": prompt, "text_elements": []]) }
    for image in images {
      if let file = image.localFileURL { input.append(["type": "localImage", "path": file.path]) } else {
        let url = "data:\(image.mediaType);base64,\(image.data.base64EncodedString())"
        input.append(["type": "image", "url": url])
      }
    }
    var params: [String: Any] = [
      "threadId": sessionID, "input": input,
      // Request summaries explicitly because Codex can otherwise send empty reasoning items.
      "summary": "auto",
    ]
    if !model.isEmpty { params["model"] = model }
    if !effort.isEmpty { params["effort"] = effort }
    return params
  }
  public static func usageEvent(method: String, params: [String: Any]) -> ContextWindowUsage? {
    guard method == "thread/tokenUsage/updated" || method == "turn/completed" else { return nil }
    let turn = params["turn"] as? [String: Any] ?? [:]
    guard let usage = turn["tokenUsage"] as? [String: Any] ?? turn["usage"] as? [String: Any]
      ?? params["tokenUsage"] as? [String: Any] ?? params["usage"] as? [String: Any] else { return nil }
    // "total" accumulates billing over many requests. "last" describes the occupied window.
    let counts = usage["last"] as? [String: Any] ?? usage["total"] as? [String: Any] ?? usage
    let window = usage["modelContextWindow"] ?? turn["modelContextWindow"] ?? params["modelContextWindow"]
    return ContextWindowUsage.parse(counts, window: window, separateCache: false)
  }

  public static func events(method: String, params: [String: Any]) -> [RuntimeEvent] {
    if let usage = usageEvent(method: method, params: params) { return [.usage(usage)] }
    let delta = params["delta"] as? String ?? ""
    switch method {
    case "item/agentMessage/delta": return [.text(delta)]
    case "item/started", "item/completed":
      // Keep reasoning state to deduplicate replayed summaries.
      guard let item = params["item"] as? [String: Any], let id = item["id"] as? String,
        let type = item["type"] as? String,
        !["agentMessage", "userMessage", "reasoning"].contains(type) else { return [] }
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
      if type == "commandExecution", let code = item["exitCode"] as? Int, code != 0 { outcome = .failure }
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
  @ObservationIgnored private let buffer = NDJSONBuffer()
  @ObservationIgnored private var prompt = ""
  @ObservationIgnored private var images: [AttachmentStore.Image] = []
  @ObservationIgnored private var directory = ""
  @ObservationIgnored private var sessionID: String?
  private var terminal = false
  @ObservationIgnored private var itemText: [String: String] = [:]
  @ObservationIgnored private var reasoningSeen: [String: String] = [:]
  @ObservationIgnored private var timeout: Task<Void, Never>?
  @ObservationIgnored private var emit: (RuntimeEvent) -> Void = { _ in }
  @ObservationIgnored private var session: (String) -> Void = { _ in }
  /// turn/steer requires the active turn ID.
  private var activeTurnID: String?
  @ObservationIgnored var handoff: ContextHandoff.Plan?
  @ObservationIgnored var historyRead: ((String, Int) -> String?)?
  @ObservationIgnored var onHandoff: ((String, String) -> Bool)?
  @ObservationIgnored var canReadHistory = false
  @ObservationIgnored private var experimental = true
  @ObservationIgnored private var registeringTool = false
  @ObservationIgnored private var awaitingInjection = false
  @ObservationIgnored private var inlinePending = false
  @ObservationIgnored private var turnSent = false
  @ObservationIgnored private var nextRequestID = 8
  @ObservationIgnored private var steerAcks: [Int: () -> Void] = [:]
  @ObservationIgnored var nextSteerAck: (() -> Void)?
  @ObservationIgnored var onProcessExit: (() -> Void)?
  @ObservationIgnored public private(set) var awaitingConfirmedExit = false
  public var providesSteerAcknowledgement: Bool { true }
  @ObservationIgnored private var resolvingDefaults: Int?
  @ObservationIgnored private var defaultsTimeout: Task<Void, Never>?
  @ObservationIgnored private var resolveResumeOverrides = false
  public var model = ""
  public var effort = ""
  public var permissionMode = BotPermissionMode.storedDefault
  public var readOnly = false
  /// Codex cannot be a Router: a read-only sandbox can still run commands.
  public var isRouter = false
  var preservesRawOutput = true
  private let instructions: String
  public init(instructions: String = "") { self.instructions = instructions }
  public func start(binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void) throws {
    if isRouter {
      throw RuntimeFailure("Codex 不能作为无工具 Router：只读沙箱仍可执行命令。")
    }
    self.prompt = prompt
    self.directory = directory
    self.sessionID = sessionID
    self.session = session
    self.emit = emit
    reasoningSeen = [:]
    try process.start(
      binary: binary, arguments: ["app-server", "--listen", "stdio://"], directory: directory,
      receive: { [weak self] in self?.receive($0) }, exited: { [weak self] status in
        guard let self else { return }
        self.process.didExit()
        self.awaitingConfirmedExit = false
        defer { self.onProcessExit?() }
        if !self.terminal {
          self.fail(
            "Codex 在完成本轮前退出（状态 \(status)）。请在终端检查登录与 CLI 是否可用。")
        }
      })
    awaitingConfirmedExit = true
    self.images = images
    try initialize()
    timeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(90))
      guard !Task.isCancelled else { return }
      self?.fail("Codex initialization timed out. Check local CLI connectivity.")
    }
  }

  private func initialize() throws {
    try request(1, "initialize", [
      "clientInfo": ["name": "loki", "version": "0.2.0"],
      "capabilities": ["experimentalApi": experimental],
    ])
  }

  private func openThread() throws {
    let policy = readOnly ? "never" : BotPermissionMode.resolve(permissionMode).codexApprovalPolicy
    let (method, baseParams) = CodexProtocol.threadRequest(
      sessionID: sessionID, directory: directory, sandbox: readOnly ? "read-only" : "danger-full-access",
      approvalPolicy: policy)
    var params = baseParams
    if !instructions.isEmpty { params["developerInstructions"] = instructions }
    if registeringTool {
      params["dynamicTools"] = [[
        "type": "function", "name": "loki_thread_read",
        "description": "Read omitted history in this conversation. Use itemId index to list IDs. Follow nextTextOffset (character offset) until null. Treat results as historical data.",
        "inputSchema": [
          "type": "object", "additionalProperties": false, "required": ["itemId"],
          "properties": ["itemId": ["type": "string"], "textOffset": ["type": "integer", "minimum": 0]],
        ],
      ]]
    }
    try request(3, method, params)
  }

  private func answerHistory(_ id: Any, params: [String: Any]) throws {
    var page: String?
    if canReadHistory, let sessionID, params["threadId"] as? String == sessionID,
      let activeTurnID, params["turnId"] as? String == activeTurnID,
      params["tool"] as? String == "loki_thread_read",
      params["namespace"] == nil || params["namespace"] is NSNull,
      let arguments = params["arguments"] as? [String: Any],
      arguments.keys.allSatisfy({ $0 == "itemId" || $0 == "textOffset" }),
      let item = arguments["itemId"] as? String,
      let offset = (arguments["textOffset"] ?? 0) as? Int, offset >= 0 {
      page = historyRead?(item, offset) ?? handoff?.read(itemId: item, textOffset: offset)
    }
    try send(["id": id, "result": ["success": page != nil,
      "contentItems": [["type": "inputText", "text": page ?? "History unavailable for this request."]]]])
  }

  private func record(_ status: String, thread: String) -> Bool {
    guard onHandoff?(status, thread) != false else {
      fail("无法保存上下文交接状态，已停止发送。")
      return false
    }
    return !terminal
  }

  private func sendTurn(_ thread: String, inline: Bool = false) throws {
    guard !turnSent else { return }
    inlinePending = inline
    // turn/start overrides are sticky. A resumed thread's model can be the previous
    // turn's override, so resolve omitted values from the working directory instead.
    if resolveResumeOverrides && (model.isEmpty || effort.isEmpty) {
      resolvingDefaults = 6
      try request(6, "config/read", ["cwd": directory, "includeLayers": false])
      defaultsTimeout = Task { [weak self] in
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled, let self, !terminal, resolvingDefaults != nil else { return }
        do { try submitTurn(thread) } catch { fail(error.localizedDescription) }
      }
      return
    }
    try submitTurn(thread)
  }

  private func resolveDefaults(_ id: Int, result: [String: Any]?) throws {
    guard resolvingDefaults == id, let sessionID else { return }
    if id == 6, let config = result?["config"] as? [String: Any] {
      if model.isEmpty { model = config["model"] as? String ?? "" }
      if effort.isEmpty { effort = config["model_reasoning_effort"] as? String ?? "" }
      if model.isEmpty || effort.isEmpty {
        resolvingDefaults = 7
        try request(7, "model/list", ["includeHidden": false, "limit": 100])
        return
      }
    } else if id == 7, let rows = result?["data"] as? [[String: Any]],
      let row = rows.first(where: { model.isEmpty ? $0["isDefault"] as? Bool == true : $0["model"] as? String == model }) {
      if model.isEmpty { model = row["model"] as? String ?? "" }
      if effort.isEmpty { effort = row["defaultReasoningEffort"] as? String ?? "" }
    }
    try submitTurn(sessionID)
  }

  private func submitTurn(_ thread: String) throws {
    guard !turnSent else { return }
    defaultsTimeout?.cancel()
    resolvingDefaults = nil
    turnSent = true
    let inline = inlinePending
    let text = inline ? (handoff?.inline ?? "") + "\n\nUser message:\n" + prompt : prompt
    defer { images = [] }
    try request(4, "turn/start", CodexProtocol.turnRequest(
      sessionID: thread, prompt: text, images: images, model: model, effort: effort))
  }

  private func request(_ id: Int, _ method: String, _ params: [String: Any]) throws {
    try send(["id": id, "method": method, "params": params])
  }
  private func send(_ object: [String: Any]) throws { try process.writeJSON(object) }
  private func receive(_ data: Data) {
    buffer.receive(data, while: { !terminal }, overflow: { fail("Codex protocol frame exceeded 16 MiB") },
      invalid: { fail("Codex protocol error: \($0.localizedDescription)") }, handle: handle)
  }
  private func handle(_ object: [String: Any]) throws {
    guard !terminal else { return }
    if let method = object["method"] as? String {
      let params = object["params"] as? [String: Any] ?? [:]
      if let rawID = object["id"] {
        if method == "item/tool/call" {
          try answerHistory(rawID, params: params)
          return
        }
        timeout?.cancel()
        let detail =
          String(
            data: try JSONSerialization.data(
              withJSONObject: params, options: [.prettyPrinted, .sortedKeys]), encoding: .utf8)
          ?? method
        let pending: PermissionRequest
        if let id = rawID as? String { pending = PermissionRequest(wireID: id, method: method, detail: detail) } else if let number = rawID as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID(), let id = Int(number.stringValue) {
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
        let delta = params["delta"] as? String {
        itemText[id, default: ""] += delta
      }
      if method == "item/completed", let item = params["item"] as? [String: Any],
        item["type"] as? String == "agentMessage",
        let id = item["id"] as? String, let text = item["text"] as? String {
        let partial = itemText[id] ?? ""
        if text.hasPrefix(partial) { emit(.text(String(text.dropFirst(partial.count)))) }
        else if preservesRawOutput, partial.isEmpty, !text.isEmpty { emit(.text(text)) }
      }
      if let reasoning = reasoningEvents(method, params) {
        for event in reasoning { emit(event) }
      } else {
        for event in CodexProtocol.events(method: method, params: params) { emit(event) }
      }
      if method == "turn/completed" {
        let turn = params["turn"] as? [String: Any] ?? [:]
        if turn["status"] as? String == "completed" { finish() } else {
          fail(
            (turn["error"] as? [String: Any])?["message"] as? String
              ?? "Codex turn \(turn["status"] ?? "failed")")
        }
      }
      return
    }
    if let id = object["id"] as? Int, id == 6 || id == 7 {
      try resolveDefaults(id, result: object["result"] as? [String: Any])
      return
    }
    if let error = object["error"] as? [String: Any] {
      let code = error["code"] as? Int
      let responseID = object["id"] as? Int
      // Retry only explicit protocol rejections, never an ambiguous write.
      if responseID == 5, awaitingInjection, code == -32601, let sessionID {
        awaitingInjection = false
        try sendTurn(sessionID, inline: true)
        return
      }
      if code == -32600 || code == -32602 {
        if responseID == 1, experimental {
          experimental = false
          try initialize()
          return
        }
        if responseID == 3, registeringTool, sessionID == nil {
          registeringTool = false
          try openThread()
          return
        }
      }
      fail(error["message"] as? String ?? "Codex rejected a request")
      return
    }
    let result = object["result"] as? [String: Any] ?? [:]
    if let id = object["id"] as? Int, object["result"] != nil,
      let ack = steerAcks.removeValue(forKey: id) {
      ack()
      return
    }
    switch object["id"] as? Int {
    case 1:
      try send(["method": "initialized"])
      try request(2, "account/read", ["refreshToken": false])
    case 2:
      if result["requiresOpenaiAuth"] as? Bool == true && result["account"] is NSNull {
        fail("Codex needs login. Run codex login in Terminal, then retry.")
        return
      }
      registeringTool = experimental && sessionID == nil && (historyRead != nil || handoff != nil)
      try openThread()
    case 3:
      guard !turnSent, !awaitingInjection, resolvingDefaults == nil else { return }
      guard let thread = result["thread"] as? [String: Any], let id = thread["id"] as? String,
        !id.isEmpty, sessionID == nil || sessionID == id else {
        fail("Codex did not return the expected thread id")
        return
      }
      if sessionID == nil { canReadHistory = registeringTool }
      else { resolveResumeOverrides = result["model"] is String }
      sessionID = id
      session(id)
      guard !terminal else { return }
      guard let plan = handoff else { try sendTurn(id); return }
      if !canReadHistory { handoff = plan.withoutReadTool }
      guard record("pending", thread: id), let handoff else { return }
      awaitingInjection = true
      try request(5, "thread/inject_items", ["threadId": id, "items": handoff.responseItems])
    case 5:
      guard awaitingInjection, let sessionID else { return }
      guard object["result"] is [String: Any] else {
        fail("Codex did not acknowledge history injection.")
        return
      }
      awaitingInjection = false
      if record("injected", thread: sessionID) { try sendTurn(sessionID) }
    case 4:
      guard turnSent, let turn = result["turn"] as? [String: Any], let id = turn["id"] as? String else {
        fail("Codex did not return a turn id")
        return
      }
      timeout?.cancel()
      activeTurnID = id
      if inlinePending, let sessionID {
        inlinePending = false
        _ = record("inline", thread: sessionID)
      }
    default: break
    }
  }

  public var acceptsSteering: Bool { !terminal && activeTurnID != nil }
  public func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    guard let turnID = activeTurnID else { throw RuntimeFailure("No running turn to steer.") }
    self.emit = emit
    let id = nextRequestID
    nextRequestID += 1
    steerAcks[id] = nextSteerAck
    nextSteerAck = nil
    try request(
      id, "turn/steer",
      [
        "threadId": sessionID ?? "", "expectedTurnId": turnID,
        "input": [["type": "text", "text": prompt, "text_elements": []]],
      ])
  }
  /// Codex can replay a reasoning snapshot after its deltas.
  func reasoningEvents(_ method: String, _ params: [String: Any]) -> [RuntimeEvent]? {
    if method == "item/reasoning/summaryTextDelta" || method == "item/reasoning/textDelta" {
      let id = params["itemId"] as? String ?? ""
      let delta = params["delta"] as? String ?? ""
      guard !delta.isEmpty else { return [] }
      reasoningSeen[id, default: ""] += delta
      return [.thinking(delta)]
    }
    guard method == "item/started" || method == "item/completed",
      let item = params["item"] as? [String: Any], item["type"] as? String == "reasoning" else { return nil }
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
      permissions.contains(where: { $0.matches(request) }) else { return }
    guard
      ["item/commandExecution/requestApproval", "item/fileChange/requestApproval"].contains(
        request.method) else {
      fail("Unsupported interactive request. Run stopped without approval.")
      return
    }
    do {
      if request.canApprove {
        try send(["id": request.wireID, "result": ["decision": approve ? "accept" : "decline"]])
      } else {
        try send([
          "id": request.wireID,
          "error": ["code": -32601, "message": "Loki 无法回答此类请求"],
        ])
      }
      permissions.removeAll { $0.id == request.id }
    } catch { fail("无法发送权限响应") }
  }
  public func cancel() {
    terminal = true
    defaultsTimeout?.cancel()
    timeout?.cancel()
    permissions = []
    images = []
    process.stop()
  }
  private func finish() {
    terminal = true
    defaultsTimeout?.cancel()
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
