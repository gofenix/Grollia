import CoreFoundation
import Darwin
import Foundation
import Observation

private typealias JSONObject = [String: Any]

private func integer(_ value: Any?) -> Int? {
  guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
  return Int(number.stringValue)
}

private func enabled(_ value: Any?) -> Bool {
  guard let number = value as? NSNumber else { return false }
  return CFGetTypeID(number) == CFBooleanGetTypeID() && number.boolValue
}

public enum AntigravityACPProtocol {
  public static func arguments(permissionMode: String, readOnly: Bool) -> [String] {
    var args = ["acp", "--stdio"]
    if !readOnly && BotPermissionMode.resolve(permissionMode) == .bypassPermissions {
      args.append("--dangerously-skip-permissions")
    }
    return args
  }

  public static func sessionMode(permissionMode: String, readOnly: Bool, availableModes: [String]) -> String? {
    let mode = BotPermissionMode.resolve(permissionMode)
    let candidates: [String]
    if readOnly || mode == .plan { candidates = ["plan"] }
    else if mode == .acceptEdits { candidates = ["accept-edits", "auto_edit"] }
    else { candidates = ["default"] }
    return candidates.first(where: availableModes.contains)
  }

  public static func sessionMeta(instructions: String, supportsSystemPromptAppend: Bool) -> [String: Any]? {
    let text = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
    guard supportsSystemPromptAppend, !text.isEmpty else { return nil }
    return ["antigravity": ["systemPrompt": ["append": text]]]
  }

  fileprivate static func options(_ select: JSONObject) -> [(id: String, name: String)] {
    var items: [(String, String)] = []
    for option in select["options"] as? [JSONObject] ?? [] {
      if let id = option["value"] as? String, !id.isEmpty {
        items.append((id, option["name"] as? String ?? id))
      } else {
        items.append(contentsOf: options(option))
      }
    }
    return items
  }

  fileprivate static func modelSelect(_ config: [JSONObject]) -> JSONObject? {
    config.first { $0["id"] as? String == "model" && $0["type"] as? String == "select" }
  }

  fileprivate static func thoughtSelect(_ config: [JSONObject]) -> JSONObject? {
    config.first {
      ($0["id"] as? String == "thought_level" || $0["category"] as? String == "thought_level")
        && ($0["type"] == nil || $0["type"] as? String == "select")
    }
  }

  public static func parseCatalog(sessionResult: [String: Any]) -> [RuntimeModel] {
    let order = ["minimal", "low", "medium", "high", "xhigh", "max"]
    let config = sessionResult["configOptions"] as? [JSONObject] ?? []
    let models = sessionResult["models"] as? JSONObject
    let available = models?["availableModels"] as? [JSONObject] ?? []
    let ids = Set(available.compactMap { $0["modelId"] as? String })
    var seen = Set<String>()
    if let select = modelSelect(config) {
      let current = select["currentValue"] as? String
      let fallback = thoughtSelect(config).map { options($0).map(\.id) } ?? []
      return options(select).compactMap { id, name in
        guard seen.insert(id).inserted else { return nil }
        var efforts = order.filter { ids.contains("\(id)-\($0)") }
        if efforts.isEmpty, !ids.contains(id), id == current { efforts = fallback }
        return RuntimeModel(id: id, name: name, efforts: efforts, isDefault: id == current)
      }
    }

    func base(_ id: String) -> String {
      guard let suffix = order.first(where: { id.hasSuffix("-" + $0) }) else { return id }
      return String(id.dropLast(suffix.count + 1))
    }
    let current = (models?["currentModelId"] as? String).map(base)
    return available.compactMap { item in
      guard let fullID = item["modelId"] as? String else { return nil }
      let id = base(fullID)
      guard !id.isEmpty, seen.insert(id).inserted else { return nil }
      return RuntimeModel(id: id, name: item["name"] as? String ?? id,
        efforts: order.filter { ids.contains("\(id)-\($0)") }, isDefault: id == current)
    }
  }

  public static func promptBlocks(prompt: String, images: [AttachmentStore.Image], supportsImage: Bool) throws
    -> [[String: Any]] {
    guard images.isEmpty || supportsImage else { throw RuntimeFailure("当前 Antigravity 会话不支持图片输入。") }
    var blocks: [JSONObject] = []
    if !prompt.isEmpty || images.isEmpty { blocks.append(["type": "text", "text": prompt]) }
    for image in images {
      blocks.append(["type": "image", "data": image.data.base64EncodedString(), "mimeType": image.mediaType])
    }
    return blocks
  }

  public static func cleanEnvironment(_ base: [String: String]) -> [String: String] {
    func inherited(_ key: String) -> Bool {
      key.hasPrefix("T3") || key.hasPrefix("ANTIGRAVITY_") || key.hasPrefix("AGY_")
    }
    let stripHome = base.keys.contains(where: inherited) || base["GEMINI_HOME"]?.contains("/.t3/") == true
    return base.filter { !inherited($0.key) && !(stripHome && $0.key == "GEMINI_HOME") }
  }

  public static func isAuthError(code: Int?, message: String) -> Bool {
    let text = message.lowercased()
    return code == -32000 || ["sign in", "not logged in", "login", "oauth"].contains(where: text.contains)
      || text.contains(#/(?:^|[^a-z])(?:un)?auth(?:$|[^a-z]|enticat|ori[sz]|required|error|failed)/#)
  }

  private static func texts(_ content: Any?) -> [String] {
    if let text = content as? String { return text.isEmpty ? [] : [text] }
    if let blocks = content as? [Any] { return blocks.flatMap(texts) }
    guard let block = content as? JSONObject else { return [] }
    switch block["type"] as? String {
    case "text": return texts(block["text"] as? String)
    case "content": return texts(block["content"])
    default: return []
    }
  }

  private static func field(_ object: Any?, keys: [String]) -> String? {
    guard let object = object as? JSONObject else { return nil }
    return keys.lazy.compactMap { object[$0] as? String }.first
  }

  public static func parseSessionUpdate(_ params: [String: Any], expectedSessionID: String?,
    toolStartTimes: inout [String: ContinuousClock.Instant], toolNames: inout [String: String]) -> [RuntimeEvent] {
    let sessionID = params["sessionId"] as? String
    guard expectedSessionID == nil || sessionID == expectedSessionID,
      let update = params["update"] as? JSONObject, let kind = update["sessionUpdate"] as? String else { return [] }
    let id = update["toolCallId"] as? String ?? ""
    if let colon = id.firstIndex(of: ":"), let child = UUID(uuidString: String(id[..<colon])),
      child.uuidString != sessionID?.uppercased() { return [] }
    switch kind {
    case "agent_thought_chunk", "agent_thought": return texts(update["content"]).map(RuntimeEvent.thinking)
    case "agent_message_chunk", "agent_message": return texts(update["content"]).map(RuntimeEvent.text)
    case "tool_call", "tool_call_update":
      guard !id.isEmpty else { return [] }
      let status = update["status"] as? String
      if kind == "tool_call_update", status == "completed" || status == "failed" {
        let duration = toolStartTimes.removeValue(forKey: id).map { start in
          let elapsed = start.duration(to: .now).components
          return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        }
        toolNames.removeValue(forKey: id)
        let output = update["rawOutput"] as? JSONObject
        let code = integer(output?["exitCode"] ?? output?["exit_code"])
        let body = texts(update["content"])
        let detail = field(output, keys: ["combinedOutput", "combined_output", "output"])
          ?? (body.isEmpty ? StreamProtocol.describe(update["rawOutput"]) : body.joined(separator: "\n"))
        let success = status == "completed" && (code ?? 0) == 0
        return [.toolResult(callID: id, summary: detail, outcome: success ? .success : .failure, duration: duration)]
      }
      guard kind == "tool_call" || ((status == "pending" || status == "in_progress") && toolStartTimes[id] == nil)
      else { return [] }
      let name = update["title"] as? String ?? update["kind"] as? String ?? "Tool"
      let input = update["rawInput"]
      let summary = field(input, keys: ["CommandLine", "command_line", "command", "Path", "TargetFile", "AbsolutePath"])
        ?? StreamProtocol.describe(input)
      toolStartTimes[id] = .now
      toolNames[id] = name
      return [.toolUse(callID: id, name: name, summary: summary)]
    case "usage_update":
      func count(_ value: Any?) -> Int? {
        guard let number = integer(value), number >= 0 else { return nil }
        return number
      }
      guard let used = count(update["used"]) else { return [] }
      let meta = update["_meta"] as? JSONObject ?? [:]
      return [.usage(ContextWindowUsage(usedTokens: used, maxTokens: count(update["size"]),
        inputTokens: count(meta["inputTokens"] ?? meta["input_tokens"]),
        cachedInputTokens: count(meta["cachedInputTokens"] ?? meta["cached_input_tokens"]),
        outputTokens: count(meta["outputTokens"] ?? meta["output_tokens"])))]
    default: return []
    }
  }

  public static func readWorkspaceTextFile(request: [String: Any], workspaceRoot: String)
    -> (content: String?, errorCode: Int?, errorMessage: String?) {
    let invalid: (String?, Int?, String?) = (nil, -32602, "仅可读取工作区内不超过 8 MiB 的 UTF-8 文本文件。")
    guard !workspaceRoot.isEmpty, !workspaceRoot.utf8.contains(0),
      let path = request["path"] as? String, !path.isEmpty, !path.utf8.contains(0),
      let line = integer(request["line"] ?? 1), line > 0,
      let limit = integer(request["limit"] ?? Int.max), limit > 0 else { return invalid }
    // Foundation can shorten /private/var back to /var. Use physical paths with O_NOFOLLOW_ANY.
    func physicalPath(_ url: URL) -> String? {
      guard let resolved = realpath(url.resolvingSymlinksInPath().path, nil) else { return nil }
      defer { free(resolved) }
      return String(validatingCString: resolved)
    }
    let base = URL(filePath: workspaceRoot, directoryHint: .isDirectory)
    guard let root = physicalPath(base), let file = physicalPath(URL(filePath: path, relativeTo: base)),
      file.utf8.starts(with: (root == "/" ? "/" : root + "/").utf8) else { return invalid }
    // Reject symlinks swapped in after resolution. Validate and bound the read on the same descriptor.
    let fd = open(file, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
    guard fd >= 0 else { return invalid }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    let maximum = 8 * 1024 * 1024
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maximum,
      let data = try? handle.read(upToCount: maximum + 1) ?? Data(), data.count <= maximum,
      !data.contains(0), let text = String(data: data, encoding: .utf8) else { return invalid }
    if line == 1 && limit == Int.max { return (text, nil, nil) }
    // Scan only to the requested boundaries, without allocating an array per line.
    var start = text.startIndex
    var number = 1
    for index in text.indices where text[index].isNewline {
      if number < line { start = text.index(after: index) }
      else if number - line == limit - 1 { return (String(text[start..<index]), nil, nil) }
      number += 1
    }
    return (number < line ? "" : String(text[start...]), nil, nil)
  }
}

private typealias ACP = AntigravityACPProtocol

private func initialization(readFiles: Bool) -> JSONObject {
  [
    "protocolVersion": 1,
    "clientCapabilities": ["fs": ["readTextFile": readFiles, "writeTextFile": false], "terminal": false] as JSONObject,
    "clientInfo": ["name": "loki", "version": "0.2.0"],
  ]
}

private let loginRequired = "Antigravity 尚未登录。请在终端运行 agy login 登录后刷新。"

private func serverError(_ error: JSONObject) -> String {
  let message = error["message"] as? String ?? ""
  // Never surface error data, headers, credential-bearing URLs or CLI diagnostics.
  let sensitive = ["csrf", "token", "auth", "bearer", "cookie", "password", "secret", "api_key", "api-key",
    "://", "ya29.", "eyj"]
  if message.isEmpty || sensitive.contains(where: message.lowercased().contains)
    || message.contains(#/[A-Za-z0-9_+\/=-]{40,}/#) {
    return "Antigravity 拒绝了请求。请在终端检查 agy 登录状态及配置。"
  }
  return message
}

@MainActor private extension OwnedProcess {
  func sendACP(_ message: JSONObject) throws {
    var frame = message
    frame["jsonrpc"] = "2.0"
    try writeJSON(frame)
  }

  // OwnedProcess queues writes asynchronously. Give close/cancel a bounded window to reach stdin.
  func stopAfterACPNotification() {
    Task {
      try? await Task.sleep(for: .milliseconds(250))
      stop()
    }
  }
}

@MainActor public final class AntigravityCatalogProbe {
  public var environment = ProcessInfo.processInfo.environment
  private var process = OwnedProcess()
  private var buffer = NDJSONBuffer(limit: 4 * 1024 * 1024)
  private var completion: ((Result<([RuntimeModel], String), Error>) -> Void)?
  private var deadline: Task<Void, Never>?
  private var binary = ""
  private var generation = 0
  private var respawned = false
  private var expectedID = 1
  private var retriedEmptyCatalog = false
  private var version = ""
  private var directory = ""

  public init() {}

  public func start(binary: String, directory: String,
    completion: @escaping (Result<([RuntimeModel], String), Error>) -> Void) throws {
    guard deadline == nil else { throw RuntimeFailure("模型目录探测已启动。") }
    self.directory = directory
    self.binary = binary
    try startProcess()
    self.completion = completion
    deadline = Task {
      do { try await Task.sleep(for: .seconds(35)) } catch { return }
      fail("读取 Antigravity 模型目录超时。")
    }
  }

  private func startProcess() throws {
    let currentGeneration = generation
    try process.start(binary: binary, arguments: ["acp", "--stdio"], directory: directory,
      environment: ACP.cleanEnvironment(environment), receive: { [weak self] data in
        guard let self, self.generation == currentGeneration else { return }
        self.receive(data)
      },
      exited: { [weak self] _ in
        guard let self, self.generation == currentGeneration else { return }
        self.process.didExit()
        self.fail("Antigravity 在返回模型目录前退出。")
      })
    do {
      try process.sendACP(["id": 1, "method": "initialize", "params": initialization(readFiles: false)])
    } catch {
      process.stop()
      throw error
    }
  }

  public func cancel() { fail("已取消读取模型目录。") }

  private func receive(_ data: Data) {
    let currentGeneration = generation
    buffer.receive(data, while: { completion != nil && generation == currentGeneration },
      overflow: { fail("Antigravity 模型目录响应过大。") },
      invalid: { _ in fail("Antigravity 模型目录响应无效。") }, handle: handle)
  }

  private func handle(_ frame: JSONObject) throws {
    if frame["method"] != nil {
      if frame["id"] != nil { fail("模型目录请求了交互式权限。未发送任何批准。") }
      return
    }
    guard integer(frame["id"]) == expectedID else { return }
    if let error = frame["error"] as? JSONObject {
      let auth = ACP.isAuthError(code: integer(error["code"]), message: error["message"] as? String ?? "")
      fail(auth ? loginRequired : serverError(error))
      return
    }
    guard let result = frame["result"] as? JSONObject else { fail("Antigravity 模型目录响应无效。"); return }
    if expectedID == 1 {
      if let info = result["agentInfo"] as? JSONObject, let raw = info["version"] as? String,
        let parsed = CLIVersion.parse(raw) {
        version = "\(parsed.major).\(parsed.minor).\(parsed.patch)"
      }
      expectedID = 2
      try process.sendACP(["id": 2, "method": "session/new", "params": ["cwd": directory, "mcpServers": []] as JSONObject])
      return
    }
    let models = ACP.parseCatalog(sessionResult: result)
    if let id = result["sessionId"] as? String {
      try? process.sendACP(["id": retriedEmptyCatalog ? 5 : 3,
        "method": "session/close", "params": ["sessionId": id]])
    }
    if models.isEmpty, !retriedEmptyCatalog {
      retriedEmptyCatalog = true
      expectedID = 4
      Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(500))
        guard let self, self.completion != nil, self.process.isRunning else { return }
        try? self.process.sendACP(["id": 4, "method": "session/new",
          "params": ["cwd": self.directory, "mcpServers": []] as JSONObject])
      }
      return
    }
    if models.isEmpty {
      guard !respawned else {
        fail("Antigravity 暂未返回可用模型列表，请稍后点击刷新重试。")
        return
      }
      respawned = true
      retriedEmptyCatalog = false
      expectedID = 1
      version = ""
      generation += 1
      let old = process
      old.stop()
      process = OwnedProcess()
      buffer = NDJSONBuffer(limit: 4 * 1024 * 1024)
      Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(300))
        guard let self, self.completion != nil else { return }
        do { try self.startProcess() } catch { self.finish(.failure(error)) }
      }
      return
    }
    finish(.success((models, "Antigravity \(version) · \(models.count) 个模型可用（登录由 agy 管理）。")))
  }

  private func fail(_ message: String) { finish(.failure(RuntimeFailure(message))) }

  private func finish(_ result: Result<([RuntimeModel], String), Error>) {
    guard let completion else { return }
    self.completion = nil
    deadline?.cancel()
    if case .success = result { process.stopAfterACPNotification() } else { process.stop() }
    completion(result)
  }
}

@MainActor @Observable public final class AntigravityAdapter: RuntimeConnection {
  public var keepsProcessAlive = false
  public var idleTimeout: Duration = .seconds(300)
  public private(set) var isRunningTurn = false
  @ObservationIgnored private var idleTimer: Task<Void, Never>?
  @ObservationIgnored private var launchedBinary = ""
  @ObservationIgnored private var launchedDirectory = ""
  @ObservationIgnored private var launchedPermissionMode = ""
  @ObservationIgnored private var launchedReadOnly = false
  private var launchedInstructions: String { instructions }

  public var canReuseForNextTurn: Bool {
    keepsProcessAlive && !terminal && !isRunningTurn && process.isRunning && activeSessionID != nil
  }

  public func matchesResidentConfig(binary: String, directory: String, permissionMode: String,
    readOnly: Bool, instructions: String, sessionID: String?) -> Bool {
    canReuseForNextTurn && binary == launchedBinary && directory == launchedDirectory
      && permissionMode == launchedPermissionMode && readOnly == launchedReadOnly
      && instructions == launchedInstructions && sessionID != nil && sessionID == self.activeSessionID
  }

  private func awaitNextTurn() {
    let doneEmit = emit
    emit = { _ in }
    idleTimer = Task { [weak self, idleTimeout] in
      try? await Task.sleep(for: idleTimeout)
      guard !Task.isCancelled, let self, !isRunningTurn else { return }
      cancel()
    }
    doneEmit(.done)
  }

  public private(set) var permissions: [PermissionRequest] = []
  public var model = ""
  public var effort = ""
  public var permissionMode = BotPermissionMode.storedDefault
  public var readOnly = false
  @ObservationIgnored public var environment = ProcessInfo.processInfo.environment
  @ObservationIgnored public var onProcessExit: (() -> Void)?
  public private(set) var awaitingConfirmedExit = false
  public var acceptsSteering: Bool { !terminal && activePrompt && supportsPromptSteer }

  @ObservationIgnored private var process = OwnedProcess()
  @ObservationIgnored private var buffer = NDJSONBuffer()
  @ObservationIgnored private var initialSessionID: String?
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var didRetryColdSession = false
  @ObservationIgnored private var inFlightPromptIDs: Set<Int> = []
  @ObservationIgnored private var latestPromptID: Int?
  @ObservationIgnored private var latestOutcome: RuntimeEvent?
  @ObservationIgnored var colleague: ColleagueConnection?
  private let instructions: String
  private var terminal = false
  private var activePrompt = false
  private var supportsPromptSteer = false
  @ObservationIgnored private var timeout: Task<Void, Never>?
  @ObservationIgnored private var activeSessionID: String?
  @ObservationIgnored private var sessionParams: JSONObject = [:]
  @ObservationIgnored private var configOptions: [JSONObject] = []
  @ObservationIgnored private var prompt = ""
  @ObservationIgnored private var images: [AttachmentStore.Image] = []
  @ObservationIgnored private var supportsImage = false
  @ObservationIgnored private var emit: (RuntimeEvent) -> Void = { _ in }
  @ObservationIgnored private var session: (String) -> Void = { _ in }
  @ObservationIgnored private var nextRequestID = 1
  @ObservationIgnored private var pendingMethod: [Int: Request] = [:]
  @ObservationIgnored private var choices: [UUID: Choices] = [:]
  @ObservationIgnored private var toolStartTimes: [String: ContinuousClock.Instant] = [:]
  @ObservationIgnored private var toolNames: [String: String] = [:]

  private enum Request: String {
    case initialize
    case new = "session/new"
    case resume = "session/resume"
    case load = "session/load"
    case mode = "session/set_mode"
    case model, effort
    case prompt = "session/prompt"

    var method: String { self == .model || self == .effort ? "session/set_config_option" : rawValue }
  }

  public init(instructions: String = "") { self.instructions = instructions }

  isolated deinit {
    idleTimer?.cancel()
    timeout?.cancel()
    if !terminal { process.stop() }
  }

  public func start(binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image], session: @escaping (String) -> Void,
    emit: @escaping (RuntimeEvent) -> Void) throws {
    guard !terminal, !awaitingConfirmedExit else { throw RuntimeFailure("Antigravity 连接不可重复启动。") }
    isRunningTurn = true
    launchedBinary = binary
    launchedDirectory = directory
    launchedPermissionMode = permissionMode
    launchedReadOnly = readOnly
    self.activeSessionID = sessionID
    self.prompt = prompt
    self.images = images
    self.session = session
    self.emit = emit
    initialSessionID = sessionID
    do { try startProcess() } catch { cancel(); throw error }
  }

  public func beginTurn(prompt: String, images: [AttachmentStore.Image], model: String, effort: String,
    emit: @escaping (RuntimeEvent) -> Void) throws {
    guard canReuseForNextTurn else { throw RuntimeFailure("Antigravity 会话不可复用。") }
    idleTimer?.cancel()
    self.prompt = prompt
    self.images = images
    self.model = model
    self.effort = effort
    self.emit = emit
    resetPrompt()
    toolStartTimes = [:]
    toolNames = [:]
    isRunningTurn = true
    armTimeout()
    do { try selectModel() } catch { cancel(); throw error }
  }

  private func resetPrompt() {
    inFlightPromptIDs = []
    latestPromptID = nil
    latestOutcome = nil
    activePrompt = false
    permissions = []
    choices = [:]
  }

  private func startProcess() throws {
    let current = generation
    try process.start(binary: launchedBinary, arguments: ACP.arguments(permissionMode: permissionMode, readOnly: readOnly),
      directory: launchedDirectory,
      environment: ACP.cleanEnvironment(environment.merging(colleague?.environment ?? [:]) { _, new in new }),
      receive: { [weak self] data in
        guard let self, generation == current else { return }
        receive(data)
      },
      exited: { [weak self] status in
        guard let self, generation == current else { return }
        // A failed write reports -1 before waitpid confirms the real exit.
        if status != -1 {
          colleague?.revoke()
          process.didExit()
          awaitingConfirmedExit = false
        }
        if !isRunningTurn {
          terminal = true
          idleTimer?.cancel()
          if status == -1 { process.stop() }
        } else if !terminal { finish(.error("Antigravity 在本轮完成前退出（状态 \(status)）。")) }
        if status != -1 { onProcessExit?() }
      })
    awaitingConfirmedExit = true
    try request(.initialize, initialization(readFiles: true))
    armTimeout()
  }

  private func armTimeout() {
    let current = generation
    timeout = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(90)) } catch { return }
      guard !Task.isCancelled, let self, generation == current, !activePrompt else { return }
      finish(.error("Antigravity 初始化超时。"))
    }
  }

  @discardableResult private func request(_ request: Request, _ params: JSONObject) throws -> Int {
    let id = nextRequestID
    nextRequestID += 1
    try process.sendACP(["id": id, "method": request.method, "params": params])
    pendingMethod[id] = request
    return id
  }

  private func trackPrompt(_ id: Int) {
    inFlightPromptIDs.insert(id)
    latestPromptID = id
    latestOutcome = nil
  }

  // Responses can arrive in either order. Only the newest prompt decides the outcome.
  private func completePrompt(_ id: Int, _ outcome: RuntimeEvent?) {
    inFlightPromptIDs.remove(id)
    if id == latestPromptID { latestOutcome = outcome }
    if inFlightPromptIDs.isEmpty { finish(latestOutcome) }
  }

  private func receive(_ data: Data) {
    let current = generation
    buffer.receive(data, while: { !terminal && current == generation },
      overflow: { finish(.error("Antigravity 协议消息过大。")) },
      invalid: { error in
        finish(.error((error as? RuntimeFailure)?.message ?? "Antigravity 协议消息无效。"))
      }, handle: handle)
  }

  private func handle(_ frame: JSONObject) throws {
    guard isRunningTurn else { return }
    if let method = frame["method"] as? String {
      let params = frame["params"] as? JSONObject ?? [:]
      if let id = frame["id"] {
        try respond(id: id, method: method, params: params)
      } else if method == "session/update" {
        let events = ACP.parseSessionUpdate(params, expectedSessionID: activeSessionID,
          toolStartTimes: &toolStartTimes, toolNames: &toolNames)
        for event in events where !terminal { emit(event) }
      }
      return
    }
    guard let id = integer(frame["id"]), let method = pendingMethod.removeValue(forKey: id) else { return }
    if let error = frame["error"] as? JSONObject {
      let code = integer(error["code"])
      if method == .resume, code == -32601 { try request(.load, sessionParams) }
      else if method == .effort, code == -32602 { try sendPrompt() }
      else if method == .prompt { completePrompt(id, .error(serverError(error))) }
      else { finish(.error(serverError(error))) }
      return
    }
    guard frame["result"] != nil else { throw RuntimeFailure("Antigravity 未返回请求结果。") }
    let result = frame["result"] as? JSONObject ?? [:]
    switch method {
    case .initialize: try openSession(result)
    case .new, .resume, .load: try configureSession(result)
    case .mode: try selectModel()
    case .model, .effort:
      if let updated = result["configOptions"] as? [JSONObject] { configOptions = updated }
      if method == .model { try selectEffort() } else { try sendPrompt() }
    case .prompt:
      switch result["stopReason"] as? String {
      case "end_turn", "max_tokens": completePrompt(id, .done)
      case "cancelled": completePrompt(id, nil)
      case "refusal": completePrompt(id, .error("Antigravity 拒绝了本次请求。"))
      default: completePrompt(id, .error("Antigravity 返回了未知的停止原因。"))
      }
    }
  }

  private func openSession(_ result: JSONObject) throws {
    let version = (result["agentInfo"] as? JSONObject)?["version"] as? String ?? ""
    if let parsed = CLIVersion.parse(version) {
      supportsPromptSteer = !(parsed < CLIVersion(major: 1, minor: 5, patch: 0, raw: "1.5.0"))
    }
    let capabilities = result["agentCapabilities"] as? JSONObject
    supportsImage = enabled((capabilities?["promptCapabilities"] as? JSONObject)?["image"])
    let meta = capabilities?["_meta"] as? JSONObject
    let agy = meta?["antigravity"] as? JSONObject
    let system = agy?["systemPrompt"] as? JSONObject
    sessionParams = ["cwd": launchedDirectory, "mcpServers": []]
    let hint = colleague.map { "\n" + $0.hint } ?? ""
    if !enabled(system?["append"]), !hint.isEmpty { prompt = hint + "\n" + prompt }
    sessionParams["_meta"] = ACP.sessionMeta(instructions: instructions + hint,
      supportsSystemPromptAppend: enabled(system?["append"]))
    sessionParams["sessionId"] = activeSessionID
    try request(activeSessionID == nil ? .new : .resume, sessionParams)
  }

  private func configureSession(_ result: JSONObject) throws {
    guard let id = result["sessionId"] as? String ?? activeSessionID,
      !id.isEmpty, activeSessionID == nil || activeSessionID == id else {
      throw RuntimeFailure("Antigravity 未返回预期的会话 ID。")
    }
    configOptions = result["configOptions"] as? [JSONObject] ?? []
    if (!model.isEmpty || !effort.isEmpty), ACP.modelSelect(configOptions) == nil {
      if !didRetryColdSession {
        try retryColdSession()
        return
      }
      if !model.isEmpty {
        finish(.error("Antigravity 未返回可选模型列表，无法切换到指定模型（\(model)），请重试。"))
        return
      }
    }
    activeSessionID = id
    session(id)
    guard !terminal else { return }
    let modes = result["modes"] as? JSONObject
    let available = (modes?["availableModes"] as? [JSONObject] ?? []).compactMap { $0["id"] as? String }
    if let mode = ACP.sessionMode(permissionMode: permissionMode, readOnly: readOnly, availableModes: available),
      mode != modes?["currentModeId"] as? String {
      try request(.mode, ["sessionId": id, "modeId": mode])
    } else { try selectModel() }
  }

  private func retryColdSession() throws {
    idleTimer?.cancel()
    isRunningTurn = true
    didRetryColdSession = true
    generation += 1
    timeout?.cancel()
    process.stop()
    awaitingConfirmedExit = false
    process = OwnedProcess()
    buffer = NDJSONBuffer()
    nextRequestID = 1
    pendingMethod = [:]
    configOptions = []
    toolStartTimes = [:]
    toolNames = [:]
    resetPrompt()
    supportsPromptSteer = false
    activeSessionID = initialSessionID
    try startProcess()
  }

  private func selectModel() throws {
    if !model.isEmpty, let option = ACP.modelSelect(configOptions), option["currentValue"] as? String != model {
      try request(.model, ["sessionId": activeSessionID ?? "", "configId": "model", "value": model])
    } else { try selectEffort() }
  }

  private func selectEffort() throws {
    if !effort.isEmpty, let option = ACP.thoughtSelect(configOptions),
      option["currentValue"] as? String != effort, ACP.options(option).contains(where: { $0.id == effort }) {
      try request(.effort, ["sessionId": activeSessionID ?? "", "configId": "thought_level", "value": effort])
    } else { try sendPrompt() }
  }

  private func sendPrompt() throws {
    let blocks = try ACP.promptBlocks(prompt: prompt, images: images, supportsImage: supportsImage)
    trackPrompt(try request(.prompt, ["sessionId": activeSessionID ?? "", "prompt": blocks]))
    images = []
    prompt = ""
    activePrompt = true
    timeout?.cancel()
  }

  public func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    guard acceptsSteering, let id = activeSessionID else { throw RuntimeFailure("当前 Antigravity 会话不支持追加消息。") }
    trackPrompt(try request(.prompt, ["sessionId": id, "prompt": [["type": "text", "text": prompt]]]))
    self.emit = emit
  }

  private struct Choices {
    let allow: String?
    let reject: String?

    init(_ options: [JSONObject]) {
      func option(_ kind: String) -> String? {
        options.first { $0["kind"] as? String == kind }?["optionId"] as? String
      }
      allow = option("allow_once") ?? option("allow_always")
      reject = option("reject_once")
    }
  }

  private func respond(id: Any, method: String, params: JSONObject) throws {
    guard id is String || integer(id) != nil else { throw RuntimeFailure("Antigravity 请求 ID 无效。") }
    switch method {
    case "session/request_permission":
      let detail = StreamProtocol.describe(params["toolCall"] ?? params)
      let pending: PermissionRequest
      if let value = id as? String {
        pending = PermissionRequest(wireID: value, method: method, detail: detail)
      } else if let value = integer(id) {
        pending = PermissionRequest(id: value, method: method, detail: detail)
      } else { return }
      guard !permissions.contains(where: { $0.requestID == pending.requestID }) else {
        throw RuntimeFailure("Antigravity 权限请求 ID 重复。")
      }
      let options = Choices(params["options"] as? [JSONObject] ?? [])
      let mode = BotPermissionMode.resolve(permissionMode)
      if let requested = params["sessionId"] as? String, requested != activeSessionID {
        try reply(pending, option: nil)
      } else if readOnly || mode == .dontAsk {
        try reply(pending, option: options.reject)
      } else if mode == .bypassPermissions {
        try reply(pending, option: options.allow)
      } else {
        choices[pending.id] = options
        permissions.append(pending)
      }
    case "fs/read_text_file":
      let result = ACP.readWorkspaceTextFile(request: params, workspaceRoot: launchedDirectory)
      if let content = result.content {
        try process.sendACP(["id": id, "result": ["content": content]])
      } else {
        try process.sendACP(["id": id, "error": ["code": result.errorCode ?? -32602,
          "message": result.errorMessage ?? "无法读取文件。"] as JSONObject])
      }
    default:
      try process.sendACP(["id": id, "error": ["code": -32601, "message": "Method not found"] as JSONObject])
    }
  }

  private func reply(_ request: PermissionRequest, option: String?) throws {
    let outcome = option.map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]
    try process.sendACP(["id": request.wireID, "result": ["outcome": outcome]])
  }

  public func answer(_ request: PermissionRequest, approve: Bool) {
    guard !terminal, let index = permissions.firstIndex(where: { $0.matches(request) }),
      let options = choices.removeValue(forKey: request.id) else { return }
    do {
      try reply(request, option: approve ? options.allow : options.reject)
      permissions.remove(at: index)
    } catch { finish(.error("无法发送 Antigravity 权限响应。")) }
  }

  public func cancel() { finish(nil, cancelling: true) }

  private func finish(_ event: RuntimeEvent?, cancelling: Bool = false) {
    guard !terminal else { return }
    isRunningTurn = false
    timeout?.cancel()
    idleTimer?.cancel()
    if !cancelling, keepsProcessAlive, case .done = event {
      resetPrompt()
      images = []
      awaitNextTurn()
      return
    }
    terminal = true
    colleague?.revoke()
    if cancelling, let id = activeSessionID {
      try? process.sendACP(["method": "session/cancel", "params": ["sessionId": id]])
    }
    for request in permissions { try? reply(request, option: nil) }
    if (cancelling && activeSessionID != nil) || !permissions.isEmpty {
      process.stopAfterACPNotification()
    } else { process.stop() }
    permissions = []
    choices = [:]
    images = []
    if let event { emit(event) }
  }
}
