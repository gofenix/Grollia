import CoreFoundation
import Foundation
import Observation

@MainActor public protocol RuntimeConnection: AnyObject {
  var permissions: [PermissionRequest] { get }
  var acceptsSteering: Bool { get }
  /// True when steer success is not itself an ACK and the host must wait for one.
  var providesSteerAcknowledgement: Bool { get }
  /// True after cancel until the process is known to have exited.
  var awaitingConfirmedExit: Bool { get }
  /// Reject images explicitly when the runtime cannot accept them.
  func start(binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void) throws
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws
  func answer(_ request: PermissionRequest, approve: Bool)
  func cancel()
}
extension RuntimeConnection {
  public var providesSteerAcknowledgement: Bool { false }
  public var awaitingConfirmedExit: Bool { false }
}
extension CodexAdapter: ColleagueRuntime {}
extension StreamAdapter: ColleagueRuntime {}
extension OpenCodeAdapter: ColleagueRuntime {}
extension AntigravityAdapter: ColleagueRuntime {}

extension ContextWindowUsage {
  static func parse(_ counts: [String: Any], window: Any?, separateCache: Bool) -> Self? {
    func count(_ value: Any?) -> Int? {
      guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
        let result = Int(number.stringValue), result >= 0 else { return nil }
      return result
    }
    let input = count(counts["inputTokens"] ?? counts["input_tokens"] ?? counts["input"])
    let output = count(counts["outputTokens"] ?? counts["output_tokens"] ?? counts["output"])
    let cached = count(counts["cachedInputTokens"] ?? counts["cached_input_tokens"]
      ?? counts["cache_read_input_tokens"] ?? counts["cacheReadInputTokens"] ?? counts["cacheRead"])
    let written = count(counts["cache_creation_input_tokens"] ?? counts["cacheCreationInputTokens"] ?? counts["cacheWrite"])
    let explicit = count(counts["totalTokens"] ?? counts["total_tokens"] ?? counts["total"])
    // Codex includes cache hits in input. Claude and Pi report reads and writes separately.
    let parts = (separateCache ? [input, output, cached, written] : [input, output]).compactMap { $0 }
    guard explicit != nil || !parts.isEmpty else { return nil }
    var used = explicit ?? 0
    if explicit == nil {
      for part in parts {
        guard part <= Int.max - used else { return nil }
        used += part
      }
    }
    let maximum = count(window) ?? count(counts["contextWindow"] ?? counts["modelContextWindow"])
      ?? count(counts["context_window"] ?? counts["model_context_window"])
    return Self(usedTokens: used, maxTokens: maximum, inputTokens: input, cachedInputTokens: cached, outputTokens: output)
  }
}

public enum StreamProtocol {
  public static func arguments(runtime: RuntimeKind, sessionID: String?, prompt: String, model: String = "",
    effort: String = "", instructions: String = "",
    permissionMode: String = BotPermissionMode.storedDefault) -> [String]
  {
    if runtime == .agy {
      return ["-p", prompt, "--output-format", "stream-json"] + (sessionID.map { ["--conversation", $0] } ?? [])
    }
    guard runtime != .codex else { return [] }
    let claude = runtime == .claude
    let mode = BotPermissionMode.resolve(permissionMode)
    var args = claude
      ? ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
         "--include-partial-messages", "--permission-mode", mode.claudeFlag]
      : ["--mode", "rpc"]
    if claude, mode.needsHostPermissionPrompt { args += ["--permission-prompt-tool", "stdio"] }
    if let sessionID { args += [claude ? "--resume" : "--session-id", sessionID] }
    if !model.isEmpty { args += ["--model", model] }
    if !effort.isEmpty { args += [claude ? "--effort" : "--thinking", effort] }
    if !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      args += ["--append-system-prompt", instructions]
    }
    return args
  }

  public static func usageEvent(runtime: RuntimeKind, object: [String: Any]) -> ContextWindowUsage? {
    let type = object["type"] as? String
    let message = object["message"] as? [String: Any] ?? [:]
    let counts = (message["usage"] ?? object["usage"]) as? [String: Any]
    var window = object["contextWindow"] ?? message["contextWindow"]
    switch runtime {
    case .claude where type == "assistant" || type == "result":
      let models = object["modelUsage"] as? [String: [String: Any]] ?? [:]
      let model = (message["model"] ?? object["model"]) as? String
      let selected = model.flatMap { models[$0] } ?? models.values.max {
        ($0["inputTokens"] as? Int ?? 0) < ($1["inputTokens"] as? Int ?? 0)
      }
      window = selected?["contextWindow"] ?? window
      guard let usage = counts ?? selected else { return nil }
      return ContextWindowUsage.parse(usage, window: window, separateCache: true)
    case .pi where type == "message_end" || type == "turn_end":
      guard let counts else { return nil }
      return ContextWindowUsage.parse(counts, window: window, separateCache: true)
    default: return nil
    }
  }

  public static func events(_ object: [String: Any], runtime: RuntimeKind) -> [RuntimeEvent] {
    let events = contentEvents(object, runtime: runtime)
    guard let usage = usageEvent(runtime: runtime, object: object) else { return events }
    return [.usage(usage)] + events
  }

  private static func contentEvents(_ object: [String: Any], runtime: RuntimeKind) -> [RuntimeEvent] {
    let type = object["type"] as? String ?? ""
    if type == "error" { return [.error(describe(object["error"] ?? object["message"]))] }
    if runtime == .pi {
      // An error or abort reported by Pi is a failure; local cancellation closes the stream first.
      if type == "turn_end", let message = object["message"] as? [String: Any] {
        let reason = message["stopReason"] as? String ?? ""
        if ["error", "aborted", "length"].contains(reason) {
          return [.error(message["errorMessage"] as? String ?? "Pi turn ended with \(reason).")]
        }
        return []
      }
      let update = object["assistantMessageEvent"] as? [String: Any] ?? [:]
      if type == "message_update", let delta = update["delta"] as? String {
        switch update["type"] as? String {
        case "thinking_delta": return [.thinking(delta)]
        case "text_delta": return [.text(delta)]
        default: return []
        }
      }
      let id = object["toolCallId"] as? String ?? ""
      if type == "tool_execution_start" {
        return [
          .toolUse(
            callID: id, name: object["toolName"] as? String ?? "Tool", summary: describe(object["args"]))
        ]
      }
      if type == "tool_execution_end" {
        // `isError` is the tool's own verdict; an unset value is not a success.
        let outcome: ToolOutcome =
          (object["isError"] as? Bool).map { $0 ? .failure : .success } ?? .unknown
        let duration = (object["durationMs"] as? Double).map { $0 / 1000 }
        return [
          .toolResult(
            callID: id, summary: describe(object["result"]), outcome: outcome, duration: duration)
        ]
      }
      return []
    }
    if runtime == .agy, type == "step_update", let step = object["step_update"] as? [String: Any] {
      let kind = step["step_type"] as? String
      if kind == "agent_response", let delta = step["text_delta"] as? String { return [.text(delta)] }
      if kind == "thinking", let delta = step["text_delta"] as? String { return [.thinking(delta)] }
      if kind == "tool", let index = step["step_index"] as? Int {
        let id = "step-\(index)"
        let tool = step["tool_info"] as? [String: Any] ?? [:]
        if (step["state"] as? String)?.lowercased() == "done" {
          return [.toolResult(callID: id, summary: describe(tool["output"]))]
        }
        return [
          .toolUse(
            callID: id, name: tool["name"] as? String ?? step["tool_name"] as? String ?? "Tool",
            summary: describe(tool["parameters"]))
        ]
      }
    }
    if type == "stream_event", let event = object["event"] as? [String: Any] {
      if let delta = event["delta"] as? [String: Any] {
        if let text = delta["text"] as? String { return [.text(text)] }
        if let thinking = delta["thinking"] as? String { return [.thinking(thinking)] }
      }
    }
    if type == "assistant" || type == "user", let message = object["message"] as? [String: Any],
      let content = message["content"] as? [[String: Any]] {
      return content.compactMap { block in
        if block["type"] as? String == "tool_use", let id = block["id"] as? String {
          return .toolUse(
            callID: id, name: block["name"] as? String ?? "Tool", summary: describe(block["input"]))
        }
        if block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String {
          return .toolResult(callID: id, summary: describe(block["content"]),
            outcome: (block["is_error"] as? Bool).map { $0 ? .failure : .success } ?? .unknown)
        }
        return nil
      }
    }
    return []
  }
  static func describe(_ value: Any?) -> String {
    guard let value else { return "" }
    if let text = value as? String { return text }
    guard JSONSerialization.isValidJSONObject(value),
      let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "" }
    return String(data: data, encoding: .utf8) ?? ""
  }
}

@MainActor @Observable public final class StreamAdapter: RuntimeConnection {
  public private(set) var permissions: [PermissionRequest] = []
  public var instructions = ""
  public var model = ""
  public var effort = ""
  public var permissionMode = BotPermissionMode.storedDefault
  public var extraSkills: [String] = []
  public var extraEnvironment: [String: String] = [:]
  // One credential per process, including all warm turns on the resident process.

  @ObservationIgnored var colleague: ColleagueConnection?
  var controlToken: String? { colleague?.token }
  private func revokeControlToken() {
    colleague?.revoke()
    colleague = nil
  }

  public var ephemeralSession = false
  var allowsEmptyReply = false

  @discardableResult public func abort() -> Bool {
    guard runtime == .pi, !terminal, process.isRunning else { return false }
    do { try send(["type": "abort"]) } catch { return false }
    // Allow Pi to flush the session before releasing its process slot.
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(5))
      if self?.running == true { self?.cancel() }
    }
    return true
  }

  public var keepsProcessAlive = false
  @ObservationIgnored var environment = ProcessInfo.processInfo.environment

  // A resident CLI reads its model settings at launch. Only the active selection and
  // its own alias target matter, not unrelated edits to the model picker or settings.
  private struct LaunchModel: Equatable {
    let id: String
    var target: String?
  }
  @ObservationIgnored private var launchedModel: LaunchModel?

  private func launchModel(binary: String) -> LaunchModel {
    if runtime == .claude {
      let config = ClaudeModelSettings(settings: ClaudeModelSettings.read(environment), environment: environment)
      let id = model.isEmpty ? config.defaultID ?? "" : model
      return LaunchModel(id: id, target: config.aliasTarget(id))
    }
    if runtime == .pi, model.isEmpty, let selection = PiSelection.read(binary: binary, environment: environment),
      !selection.defaultProvider.isEmpty, !selection.defaultModel.isEmpty,
      !selection.defaultProvider.contains("\0"), !selection.defaultModel.contains("\0") {
      return LaunchModel(id: selection.defaultProvider + "/" + selection.defaultModel)
    }
    return LaunchModel(id: model)
  }

  func needsModelRefresh(binary: String, selection: HarnessModelSelection) -> Bool {
    selection.model != model || selection.effort != effort || launchedModel != launchModel(binary: binary)
  }

  var isRouter = false
  /// When true, Router launch requires a verified zero-tool qualification.
  /// SessionStore integration must set this; fixture tests keep the default off.
  var requireVerifiedRouter = false
  var routerQualification: RouterQualification?
  var onToolInventory: ((Bool) -> Void)?
  /// Side turns use the Router tool restrictions without its reply protocol.
  var toolsDisabled = false
  /// Workers keep the CLI text as produced. Routing must not rewrite it here.
  var preservesRawOutput = true
  private(set) var awaitingProcessExit = false
  var onProcessExit: (() -> Void)?
  @ObservationIgnored private var helpProbe: ClaudeHelpProbe?
  private let runtime: RuntimeKind
  private let process = OwnedProcess()
  @ObservationIgnored private let buffer = NDJSONBuffer()
  @ObservationIgnored private var timeout: Task<Void, Never>?
  @ObservationIgnored private var lastProgressAt = ContinuousClock.now
  @ObservationIgnored private var watchdogWake: ContinuousClock.Instant?
  private let deadline: Duration
  /// Router idle time measures the interval between recognized progress events.
  private let routerIdleDeadline: Duration
  private let toolDeadline: Duration
  private var terminal = false
  @ObservationIgnored private var completed = false
  @ObservationIgnored private var receivedText = false
  @ObservationIgnored private var lastAssistantUsage: ContextWindowUsage?
  @ObservationIgnored private var streamedMessageText = ""
  // Each open operation has an independent deadline.
  @ObservationIgnored private var backgroundTasks: [String: ContinuousClock.Instant] = [:]
  @ObservationIgnored private var openToolCalls: [String: ContinuousClock.Instant] = [:]
  @ObservationIgnored private var backgroundStartedSinceResult = false
  @ObservationIgnored private var separatesBackgroundReply = false
  private var running = false
  /// A busy resident process cannot accept a second ordinary turn.
  public var isRunningTurn: Bool { running }
  @ObservationIgnored private var sessionID: String?
  @ObservationIgnored var piDirectory: URL?
  @ObservationIgnored private var permissionInput: [UUID: [String: Any]] = [:]
  @ObservationIgnored private var emit: (RuntimeEvent) -> Void = { _ in }
  @ObservationIgnored private var session: (String) -> Void = { _ in }

  public convenience init(runtime: RuntimeKind) {
    self.init(runtime: runtime, deadline: .seconds(60))
  }
  init(runtime: RuntimeKind, deadline: Duration, routerIdleDeadline: Duration = .seconds(30),
    toolDeadline: Duration = .seconds(3_600)) {
    self.runtime = runtime
    self.deadline = deadline
    self.routerIdleDeadline = routerIdleDeadline
    self.toolDeadline = toolDeadline
  }
  /// Claude accepts another user record; Pi takes a steer command.
  public var acceptsSteering: Bool { (runtime == .claude || runtime == .pi) && !terminal && running }
  public var awaitingConfirmedExit: Bool { awaitingProcessExit }
  public func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    guard acceptsSteering else { throw RuntimeFailure("当前运行时无法在回复中途接收新输入。") }
    self.emit = emit
    if runtime == .pi { try send(["type": "steer", "message": prompt]) } else {
      try send(["type": "user", "message": ["role": "user", "content": prompt]])
    }
  }
  /// Worker notifications use a follow-up that waits until Pi can handle it.
  func notify(_ note: String) throws {
    guard !terminal, process.isRunning else { throw RuntimeFailure("The CLI process is no longer available.") }
    if runtime == .pi { try send(["type": "follow_up", "message": note]) } else {
      try send(["type": "user", "message": ["role": "user", "content": note]])
    }
  }
  public func start(binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void) throws {
    guard runtime != .local else { throw RuntimeFailure("本地模型不能通过 CLI 启动。") }
    self.emit = emit
    guard !instructions.contains("\0") else {
      throw RuntimeFailure("Agent instructions contain an unsupported NUL character.")
    }
    if runtime == .claude && (!model.isEmpty || !effort.isEmpty || !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
      let probe = ClaudeHelpProbe()
      helpProbe = probe
      try probe.start(binary: binary, directory: directory) { [weak self] result in
        guard let self, !self.terminal else { return }
        self.helpProbe = nil
        do {
          let capabilities = try result.get()
          if !self.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !capabilities.supportsAppendSystemPrompt {
            self.fail("This Claude CLI does not advertise --append-system-prompt. Agent instructions were not sent. Update the CLI or clear instructions to use its default persona.")
            return
          }
          guard capabilities.configured(environment: self.environment).permits(model: self.model, effort: self.effort) else {
            self.fail("Saved Claude model/effort is not advertised by this CLI. Refresh settings or use Runtime default.")
            return
          }
          try self.launch(binary: binary, directory: directory, sessionID: sessionID,
            prompt: prompt, images: images, session: session, emit: emit)
        } catch { self.fail("无法用公开帮助校验 Claude 覆盖项。") }
      }
    } else {
      try launch(binary: binary, directory: directory, sessionID: sessionID,
        prompt: prompt, images: images, session: session, emit: emit)
    }
  }

  private func launch(binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void) throws {
    self.emit = emit
    self.session = session
    // Send Pi images on the prompt command and Claude images in the user content.
    if !images.isEmpty && runtime == .agy {
      throw RuntimeFailure("\(runtime.rawValue) 暂不支持接收图片。请去掉图片，或将此 Bot 切换到 Claude 或 Pi。")
    }
    // Choose Pi’s session ID before launching so a later turn can resume it.
    let resume = sessionID ?? (runtime == .pi && !ephemeralSession ? UUID().uuidString.lowercased() : nil)
    self.sessionID = resume
    if sessionID == nil, let resume { session(resume) }
    let restrictTools = isRouter || toolsDisabled
    if isRouter {
      guard RuntimeCapabilities.canDisableExecutionTools(runtime) else {
        throw RuntimeFailure("This runtime does not support Personal Agent routing.")
      }
      if requireVerifiedRouter {
        guard let qualification = routerQualification, qualification.eligible,
          qualification.runtime == runtime else {
          throw RuntimeFailure(routerQualification?.reason ?? RuntimeCapabilities.noQualifiedRouterNotice)
        }
      } else if let qualification = routerQualification, !qualification.eligible {
        throw RuntimeFailure(qualification.reason)
      }
    }
    let selection = launchModel(binary: binary)
    launchedModel = selection
    // A resumed session may restore the previous model ahead of the current CLI default.
    let requested = sessionID == nil ? model : selection.id
    // Workers keep the bot permission mode, including the default bypass. Only
    // Router and isolated turns force tool denial.
    let hint = runtime == .claude ? colleague.map { "\n" + $0.hint } ?? "" : ""
    var arguments = StreamProtocol.arguments(
      runtime: runtime, sessionID: resume, prompt: prompt, model: requested, effort: effort,
      instructions: instructions + hint, permissionMode: restrictTools ? BotPermissionMode.dontAsk.rawValue : permissionMode)
    if restrictTools {
      switch runtime {
      case .claude, .pi:
        arguments += RuntimeCapabilities.zeroToolArguments(runtime)
      case .codex, .opencode, .agy, .local:
        if isRouter { throw RuntimeFailure("This runtime does not support Personal Agent routing.") }
      }
    }
    if runtime == .pi {
      for path in extraSkills where !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        arguments += ["--skill", path]
      }
      if resume == nil { arguments.append("--no-session") }
      let root = piDirectory ?? PiSessionLog.directory
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      arguments += ["--session-dir", root.path]
    }
    awaitingProcessExit = true
    do {
      try process.start(
      binary: binary, arguments: arguments, directory: directory,
      environment: RuntimeDiscovery.launchEnvironment(runtime, binary: binary,
        base: environment.merging(extraEnvironment) { _, new in new }),
      receive: { [weak self] in self?.receive($0) },
      exited: { [weak self] status in
        guard let self else { return }
        self.processExited(status)
      })
    } catch {
      awaitingProcessExit = false
      throw error
    }
    armTimeout()
    if runtime == .claude || runtime == .pi {
      try sendTurn(prompt, images: images)
      running = true
      // Start measuring Router quiet time after handing off the prompt.
      if isRouter { noteProgress() }
    }
  }

  private func processExited(_ status: Int32) {
    revokeControlToken()
    process.didExit()
    awaitingProcessExit = false
    defer { onProcessExit?() }
    guard !terminal else { return }
    if runtime != .pi, status == 0, completed, sessionID != nil, receivedText {
      completeTurn(keepAlive: false, missingOutput: nil)
    } else {
      fail("CLI 异常退出（状态 \(status)），未得到可续聊的结果。请在终端检查登录与 CLI 版本。")
    }
  }
  /// Retain only the queued wire data beyond the write call.
  private func sendTurn(_ prompt: String, images: [AttachmentStore.Image]) throws {
    if runtime == .pi { try send(piPrompt(prompt, images: images)) } else {
      try send(["type": "user", "message": ["role": "user", "content": blocks(for: prompt, images: images)]])
    }
  }
  private func piPrompt(_ prompt: String, images: [AttachmentStore.Image]) -> [String: Any] {
    var command: [String: Any] = ["type": "prompt", "message": prompt]
    if !images.isEmpty {
      command["images"] = images.map { image in
        [
          "type": "image", "data": image.data.base64EncodedString(),
          "mimeType": image.mediaType,
        ]
      }
    }
    return command
  }
  func beginTurn(prompt: String, images: [AttachmentStore.Image],
    emit: @escaping (RuntimeEvent) -> Void) throws {
    guard runtime == .claude || runtime == .pi, !terminal, process.isRunning else {
      throw RuntimeFailure("The CLI process is no longer available.")
    }
    guard !running else { throw RuntimeFailure("A turn is already running.") }
    self.emit = emit
    allowsEmptyReply = false
    receivedText = false
    lastAssistantUsage = nil
    streamedMessageText = ""
    completed = false
    openToolCalls = [:]
    backgroundTasks = [:]
    backgroundStartedSinceResult = false
    separatesBackgroundReply = false
    try sendTurn(prompt, images: images)
    running = true
    armTimeout()
  }

  private var toolExpiration: ContinuousClock.Instant? {
    let foreground = openToolCalls.values.min()
    let background = backgroundTasks.values.min()
    if let foreground, let background { return min(foreground, background) }
    return foreground ?? background
  }
  private var idleExpiration: ContinuousClock.Instant {
    lastProgressAt.advanced(by: isRouter ? routerIdleDeadline : deadline)
  }
  private func armTimeout() {
    guard permissions.isEmpty else { return }
    lastProgressAt = .now
    let expiration = toolExpiration ?? idleExpiration
    // Rearm on tool or approval changes because they can move the next deadline earlier.
    if let wake = watchdogWake, wake <= expiration { return }
    disarmTimeout()
    watchdogWake = expiration
    timeout = Task { [weak self] in
      var wake = expiration
      while !Task.isCancelled {
        try? await Task.sleep(until: wake, clock: .continuous)
        guard let self, !Task.isCancelled else { return }
        let tool = self.toolExpiration
        wake = tool ?? self.idleExpiration
        guard wake <= .now else {
          self.watchdogWake = wake
          continue
        }
        self.fail(tool != nil
          ? "CLI tool did not finish within its execution limit. Run stopped."
          : self.isRouter
            ? "The assistant went quiet for too long while deciding. Retry this reply."
            : "CLI produced no recognized output within 60 seconds. Run stopped.")
        return
      }
    }
  }

  private func disarmTimeout() {
    timeout?.cancel()
    timeout = nil
    watchdogWake = nil
  }
  private func noteProgress() {
    guard !terminal else { return }
    if timeout == nil { armTimeout() }
    else { lastProgressAt = .now }
  }
  /// Claude accepts a bare string for text-only user content.
  private func blocks(for prompt: String, images: [AttachmentStore.Image]) -> Any {
    guard !images.isEmpty else { return prompt }
    var blocks: [[String: Any]] = images.map { image in
      [
        "type": "image",
        "source": [
          "type": "base64", "media_type": image.mediaType,
          "data": image.data.base64EncodedString(),
        ],
      ]
    }
    if !prompt.isEmpty { blocks.append(["type": "text", "text": prompt]) }
    return blocks
  }

  private func send(_ object: [String: Any]) throws { try process.writeJSON(object) }
  private func receive(_ data: Data) {
    buffer.receive(data, while: { !terminal }, overflow: { fail("CLI frame exceeded 16 MiB") },
      invalid: { _ in fail("CLI stream contained invalid JSON") }, handle: handle)
  }
  private func handle(_ object: [String: Any]) throws {
    let type = object["type"] as? String ?? ""
    if runtime == .pi, type == "response", object["success"] as? Bool == false,
      object["command"] as? String == "prompt" {
      fail(object["error"] as? String ?? "Pi rejected the prompt.")
      return
    }
    let isInventory = (runtime == .claude && type == "system" && object["subtype"] as? String == "init")
      || (runtime == .pi && type == "session_init")
    if isInventory {
      let empty = (object["tools"] as? [Any])?.isEmpty == true
      onToolInventory?(empty)
      if isRouter && !empty {
        fail("Router did not confirm an empty tool inventory.")
        return
      }
    }
    if isRouter, runtime == .claude, type == "system", object["subtype"] as? String == "init" {
      noteProgress()
      if let tools = object["tools"] as? [String], !tools.isEmpty {
        fail("Claude advertised execution tools in the Router session.")
        return
      }
    }
    if let id = object["session_id"] as? String, id != sessionID {
      sessionID = id
      session(id)
      noteProgress()
    }
    if !isRouter, runtime == .claude, type == "system",
      let taskID = object["task_id"] as? String, !taskID.isEmpty {
      let callID = "claude-background:" + taskID
      switch object["subtype"] as? String {
      case "task_started":
        if backgroundTasks[taskID] == nil {
          backgroundTasks[taskID] = ContinuousClock.now.advanced(by: toolDeadline)
          backgroundStartedSinceResult = true
          armTimeout()
          emit(.toolUse(callID: callID, name: "Background command",
            summary: object["description"] as? String ?? "Waiting for command"))
        }
      case "task_notification":
        if backgroundTasks.removeValue(forKey: taskID) != nil {
          let outcome: ToolOutcome
          switch object["status"] as? String {
          case "completed": outcome = .success
          case "failed": outcome = .failure
          case "stopped": outcome = .cancelled
          default: outcome = .unknown
          }
          emit(.toolResult(callID: callID, summary: object["summary"] as? String ?? "", outcome: outcome))
          armTimeout()
        }
      default: break
      }
    }
    let step = object["step_update"] as? [String: Any] ?? [:]
    let result = object["result"] as? [String: Any] ?? [:]
    if let id = object["conversation_id"] as? String ?? step["conversation_id"] as? String
      ?? result["conversation_id"] as? String, id != sessionID {
      sessionID = id
      session(id)
    }
    if type == "control_request", let id = object["request_id"] as? String {
      guard allowsTool("The Router requested an execution tool.") else { return }
      let request = object["request"] as? [String: Any] ?? [:]
      disarmTimeout()
      let pending = PermissionRequest(
        wireID: id, method: request["subtype"] as? String ?? "unknown",
        detail: StreamProtocol.describe(request))
      guard !permissions.contains(where: { $0.requestID == pending.requestID }) else {
        fail("Duplicate pending CLI permission request id. Run stopped without approval.")
        return
      }
      permissionInput[pending.id] = request
      permissions.append(pending)
      return
    }
    if type.lowercased().contains("permission") || type == "approval_request" {
      guard allowsTool("The Router requested an execution tool.") else { return }
      disarmTimeout()
      permissions.append(
        PermissionRequest(
          wireID: UUID().uuidString, method: "unsupported", detail: StreamProtocol.describe(object)))
      return
    }
    if (runtime == .pi && type == "turn_end") || (runtime == .claude && type == "assistant"),
      let message = object["message"] as? [String: Any],
      message["role"] as? String == "assistant" || runtime == .claude,
      let blocks = message["content"] as? [[String: Any]] {
      let final = blocks.filter { $0["type"] as? String == "text" }
        .compactMap { $0["text"] as? String }.joined()
      if !final.isEmpty { reconcileMessageText(final) }
    }
    for event in StreamProtocol.events(object, runtime: runtime) {
      if case .usage(let usage) = event {
        if runtime == .claude, type == "assistant" { lastAssistantUsage = usage }
        // Claude's result can sum several tool rounds. Keep the last request and add the model limit.
        if runtime == .claude, type == "result", let last = lastAssistantUsage {
          emit(.usage(ContextWindowUsage(usedTokens: last.usedTokens, maxTokens: usage.maxTokens ?? last.maxTokens,
            inputTokens: last.inputTokens, cachedInputTokens: last.cachedInputTokens, outputTokens: last.outputTokens)))
        } else {
          emit(event)
        }
        continue
      }
      if case .toolUse(let callID, _, _) = event {
        guard allowsTool("The Router attempted to execute a tool.") else { return }
        if openToolCalls[callID] == nil { openToolCalls[callID] = ContinuousClock.now.advanced(by: toolDeadline) }
        armTimeout()
        emit(event)
        continue
      }
      if case .toolResult(let callID, _, _, _) = event {
        openToolCalls.removeValue(forKey: callID)
        emit(event)
        armTimeout()
        continue
      }
      noteProgress()
      if case .text(let delta) = event {
        receivedText = true
        streamedMessageText += delta
        emitText(delta)
        continue
      }
      emit(event)
    }
    if type == "result" {
      if let status = result["status"] as? String,
        !["", "SUCCESS", "COMPLETED"].contains(status.uppercased()) {
        fail("CLI result status: " + status)
        return
      }
      if object["is_error"] as? Bool == true
        || result["error"] != nil && !(result["error"] is NSNull) {
        fail(
          "CLI reported a failed result. "
            + StreamProtocol.describe(result["error"] ?? object["errors"] ?? object["result"]))
        return
      }
      if let text = object["result"] as? String ?? result["response"] as? String,
        !text.isEmpty, !receivedText || !streamedMessageText.isEmpty {
        reconcileMessageText(text)
      }
      // Claude background tasks can finish before the first result, so wait for the following turn.
      if runtime == .claude, !backgroundTasks.isEmpty || backgroundStartedSinceResult {
        backgroundStartedSinceResult = false
        separatesBackgroundReply = receivedText
        armTimeout()
        return
      }
      completed = true
      if runtime == .claude || runtime == .agy {
        completeTurn(keepAlive: runtime == .claude && keepsProcessAlive,
          missingOutput: sessionID == nil || !(receivedText || allowsEmptyReply) ? "CLI returned no text or resumable session id" : nil)
      }
    }
    // Pi can retry or compact after agent_end; agent_settled closes the turn.
    if runtime == .pi, type == "agent_settled" {
      guard object["aborted"] as? Bool != true else {
        fail("Pi turn was aborted.")
        return
      }
      completeTurn(keepAlive: keepsProcessAlive, missingOutput: receivedText || allowsEmptyReply ? nil : "Pi returned no text.")
      return
    }
    if type == "agent_end" { completed = true }
  }

  private func allowsTool(_ routerError: String) -> Bool {
    guard !isRouter, !toolsDisabled else {
      fail(isRouter ? routerError : "此轮无法使用工具。")
      return false
    }
    return true
  }
  private func completeTurn(keepAlive: Bool, missingOutput: String?) {
    if let missingOutput { fail(missingOutput); return }
    disarmTimeout()
    if keepAlive {
      receivedText = false
      completed = false
      running = false
      emit(.done)
    } else {
      terminal = true
      emit(.done)
      process.stop()
    }
  }

  private func reconcileMessageText(_ final: String) {
    let partial = streamedMessageText
    streamedMessageText = ""
    receivedText = true
    noteProgress()
    if final.hasPrefix(partial) {
      let tail = String(final.dropFirst(partial.count))
      if !tail.isEmpty { emitText(tail) }
    } else if preservesRawOutput, isRouter {
      emit(.replaceTextTail(partial: partial, final: final))
    } else if preservesRawOutput {
      // Keep the streamed worker text. The final CLI record is appended only
      // when it continues that text; otherwise the already emitted bytes stay.
      if partial.isEmpty { emitText(final) }
    } else { emit(.replaceTextTail(partial: partial, final: final)) }
  }
  private func emitText(_ text: String) {
    guard !text.isEmpty else { return }
    if separatesBackgroundReply {
      separatesBackgroundReply = false
      emit(.text("\n\n"))
    }
    emit(.text(text))
  }
  public func answer(_ request: PermissionRequest, approve: Bool) {
    guard !terminal,
      permissions.contains(where: { $0.matches(request) }) else { return }
    guard runtime == .claude, let input = permissionInput[request.id],
      request.method == "can_use_tool" else {
      fail(
        "This CLI permission request needs its interactive client. Run stopped without approval.")
      return
    }
    do {
      let response: [String: Any] =
        approve
        ? ["behavior": "allow", "updatedInput": input["input"] as? [String: Any] ?? [:]]
        : ["behavior": "deny", "message": "User declined in Loki"]
      try send([
        "type": "control_response",
        "response": ["subtype": "success", "request_id": request.wireID, "response": response],
      ])
      permissions.removeAll { $0.id == request.id }
      permissionInput.removeValue(forKey: request.id)
      armTimeout()
    } catch { fail("无法发送 CLI 权限响应") }
  }
  public func cancel() {
    revokeControlToken()
    disarmTimeout()
    terminal = true
    helpProbe?.cancel()
    helpProbe = nil
    permissions = []
    process.stop()
  }
  private func fail(_ message: String) {
    guard !terminal else { return }
    emit(.error(message))
    cancel()
  }
}
