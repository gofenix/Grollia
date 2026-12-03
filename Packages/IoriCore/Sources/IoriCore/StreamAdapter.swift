import Foundation
import Observation

@MainActor public protocol RuntimeConnection: AnyObject {
  var permissions: [PermissionRequest] { get }
  /// Whether the running turn accepts more input without being restarted.
  var acceptsSteering: Bool { get }
  /// `images` travel inside the turn. A runtime that cannot carry them must say
  /// so instead of dropping them, or the reader believes a picture was sent.
  func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void) throws
  /// Adds input to the turn that is already running.
  ///
  /// This is not a queue: the runtime hands the words to the model mid-turn, so
  /// a reader can correct course or add a thought the way they would with a
  /// colleague. Events for the rest of the turn arrive through `emit`.
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws
  func answer(_ request: PermissionRequest, approve: Bool)
  func cancel()
}
extension CodexAdapter: RuntimeConnection {}

public enum StreamProtocol {
  public static func arguments(
    runtime: RuntimeKind, sessionID: String?, prompt: String, model: String = "",
    effort: String = "", instructions: String = "",
    permissionMode: String = BotPermissionMode.storedDefault
  ) -> [String]
  {
    switch runtime {
    case .claude:
      // Default stays YOLO (`bypassPermissions`) so existing bots keep their
      // behaviour. Interactive modes add `--permission-prompt-tool stdio` so
      // `can_use_tool` reaches the chat permission card.
      let mode = BotPermissionMode.resolve(permissionMode)
      var arguments = [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        "--include-partial-messages", "--permission-mode", mode.claudeFlag,
      ]
      if mode.needsHostPermissionPrompt {
        arguments += ["--permission-prompt-tool", "stdio"]
      }
      return arguments
        + (sessionID.map { ["--resume", $0] } ?? [])
        + (model.isEmpty ? [] : ["--model", model])
        + (effort.isEmpty ? [] : ["--effort", effort])
        + (instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : ["--append-system-prompt", instructions])
    case .agy:
      return ["-p", prompt, "--output-format", "stream-json"]
        + (sessionID.map { ["--conversation", $0] } ?? [])
    case .pi:
      // RPC mode, not `-p`: one long-lived process takes every turn over stdin,
      // which is what makes a second message cheap and lets a reply be steered
      // mid-turn. `-p` is one process per turn and reads no further input.
      //
      // The session id is chosen here rather than read back from a session file:
      // `get_state` reports it, and passing it in means the next turn resumes
      // this conversation without scanning a directory.
      var arguments = ["--mode", "rpc"]
      if let sessionID { arguments += ["--session-id", sessionID] }
      if !model.isEmpty { arguments += ["--model", model] }
      if !effort.isEmpty { arguments += ["--thinking", effort] }
      if !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        arguments += ["--append-system-prompt", instructions]
      }
      return arguments
    case .codex: return []
    }
  }

  public static func events(_ object: [String: Any], runtime: RuntimeKind) -> [RuntimeEvent] {
    let type = object["type"] as? String ?? ""
    if type == "error" { return [.error(describe(object["error"] ?? object["message"]))] }
    if runtime == .pi {
      // `stop` is the ordinary finish. `error` and `aborted` are not: a turn the
      // reader stopped never reaches here (cancel closes the stream first), so an
      // abort that does arrive came from the CLI itself and is a failure.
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
            callID: id, name: object["toolName"] as? String ?? "Tool",
            summary: describe(object["args"]))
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
      if type == "error" { return [.error(object["message"] as? String ?? "Pi failed")] }
      return []
    }
    if runtime == .agy, type == "step_update", let step = object["step_update"] as? [String: Any] {
      let kind = step["step_type"] as? String
      if kind == "agent_response", let delta = step["text_delta"] as? String {
        return [.text(delta)]
      }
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
      let content = message["content"] as? [[String: Any]]
    {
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
      let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    else { return "" }
    return String(data: data, encoding: .utf8) ?? ""
  }
}

/// Public JSON CLI protocols. These adapters require environment verification.
@MainActor @Observable public final class StreamAdapter: RuntimeConnection {
  public private(set) var permissions: [PermissionRequest] = []
  public var instructions = ""
  public var model = ""
  public var effort = ""
  public var permissionMode = BotPermissionMode.storedDefault
  /// Keeps the CLI alive after a turn ends, so the next message reuses the same
  /// process instead of paying a cold start. Off by default: a caller that does
  /// not keep the connection would otherwise leak a process per turn.
  public var keepsProcessAlive = false
  var isRouter = false
  /// A look or tidy turn. Tools are stripped the same way as a Router turn, but
  /// the reply is ordinary text, not a route decision. Codex and agy are not
  /// refused for this flag; only a real Router turn refuses them.
  var toolsDisabled = false
  private(set) var awaitingProcessExit = false
  var onProcessExit: (() -> Void)?
  var onProcessLaunch: (() -> Void)?
  private var helpProbe: ClaudeHelpProbe?
  private let runtime: RuntimeKind
  private let process = OwnedProcess()
  private var buffer = Data()
  private var timeout: Task<Void, Never>?
  private var timeoutExpiration: ContinuousClock.Instant?
  /// Invalidates a scheduled timeout after cancellation or renewal.
  private var timeoutGeneration = 0
  private let deadline: Duration
  /// How long a Router turn may sit with no recognized progress before it fails.
  /// Progress (init, text, tool, permission) restarts this idle window. Absolute
  /// cutoffs made ordinary cold starts look hung: Scout's "你好" died at 32s with
  /// "did not finish deciding in 30 seconds" while the status stayed Starting.
  private let routerIdleDeadline: Duration
  private let toolDeadline: Duration
  private var terminal = false
  private var completed = false
  private var receivedText = false
  private var streamedMessageText = ""
  // Each open operation keeps its own deadline so other stream activity cannot
  // extend the lifetime of a stalled tool.
  private var backgroundTasks: [String: ContinuousClock.Instant] = [:]
  private var openToolCalls: [String: ContinuousClock.Instant] = [:]
  private var backgroundStartedSinceResult = false
  private var separatesBackgroundReply = false
  /// A turn is in flight: set when its message is written, cleared on its result.
  private var running = false
  /// Whether this process is mid-turn, so a second turn must not be written into
  /// it. One CLI process runs one turn at a time.
  public var isRunningTurn: Bool { running }
  private var sessionID: String?
  private var piDirectory: URL?
  private var permissionInput: [UUID: [String: Any]] = [:]
  private var emit: (RuntimeEvent) -> Void = { _ in }
  private var session: (String) -> Void = { _ in }

  public convenience init(runtime: RuntimeKind) {
    self.init(runtime: runtime, deadline: .seconds(60))
  }
  init(runtime: RuntimeKind, deadline: Duration, routerIdleDeadline: Duration = .seconds(30),
    toolDeadline: Duration = .seconds(3_600)
  ) {
    self.runtime = runtime
    self.deadline = deadline
    self.routerIdleDeadline = routerIdleDeadline
    self.toolDeadline = toolDeadline
  }

  /// Both resident runtimes read stdin while a turn runs. Claude takes a `user`
  /// message; Pi takes a `steer` command, which it delivers after the current
  /// tool calls and before the next model call.
  ///
  /// A resident process is alive between turns too, and then there is no turn to
  /// steer into: the next message must start a new one.
  public var acceptsSteering: Bool {
    (runtime == .claude || runtime == .pi) && !terminal && running
  }

  public func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    guard acceptsSteering else { throw RuntimeFailure("当前运行时无法在回复中途接收新输入。") }
    self.emit = emit
    if runtime == .pi {
      try send(["type": "steer", "message": prompt])
    } else {
      try send(["type": "user", "message": ["role": "user", "content": prompt]])
    }
  }

  /// Tells the conversation about something that happened outside it.
  ///
  /// A background worker's result is not a turn: the reader asked for no reply
  /// here, and the bot already spoke when it handed the work off. This puts the
  /// result into the bot's own session so the next turn can use it, without
  /// starting a turn of its own.
  func notify(_ note: String) throws {
    guard !terminal, process.isRunning else {
      throw RuntimeFailure("The CLI process is no longer available.")
    }
    if runtime == .pi {
      // A follow-up is queued and delivered when the agent is free, which is
      // exactly what a note is. `steer` would interrupt whatever it is saying.
      try send(["type": "follow_up", "message": note])
    } else {
      try send(["type": "user", "message": ["role": "user", "content": note]])
    }
  }

  public func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
  ) throws {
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
          guard capabilities.permits(model: self.model, effort: self.effort) else {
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

  private func launch(
    binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
  ) throws {
    self.emit = emit
    self.session = session
    // Pi takes a picture inside the `prompt` command; Claude takes it inside the
    // user message. agy has nowhere to put one, so it refuses the send instead
    // of dropping the picture and letting the reader believe it arrived.
    if !images.isEmpty && runtime == .agy {
      throw RuntimeFailure("\(runtime.rawValue) 暂不支持接收图片。请去掉图片，或将此 Bot 切换到 Claude 或 Pi。")
    }
    // Pi is given the session id to create, so the next turn can name the same
    // conversation without reading it back out of a directory listing.
    var resume = sessionID
    if runtime == .pi, resume == nil {
      resume = UUID().uuidString.lowercased()
      self.sessionID = resume
      session(resume!)
    } else {
      self.sessionID = sessionID
    }
    var arguments = StreamProtocol.arguments(
      runtime: runtime, sessionID: resume, prompt: prompt, model: model, effort: effort,
      instructions: instructions, permissionMode: permissionMode)
    if isRouter || toolsDisabled {
      switch runtime {
      case .claude:
        // Side turns never wait on the owner: force dontAsk and drop the host
        // prompt tool so look/tidy/router cannot hang on can_use_tool.
        var stripped: [String] = []
        var index = 0
        while index < arguments.count {
          let value = arguments[index]
          if value == "--permission-mode", index + 1 < arguments.count {
            stripped += [value, "dontAsk"]
            index += 2
            continue
          }
          if value == "--permission-prompt-tool", index + 1 < arguments.count {
            index += 2
            continue
          }
          stripped.append(value)
          index += 1
        }
        arguments = stripped
        arguments += [
          "--tools", "", "--safe-mode", "--strict-mcp-config", "--mcp-config",
          "{\"mcpServers\":{}}", "--disable-slash-commands", "--no-chrome",
        ]
      case .pi:
        arguments += ["--no-tools", "--no-extensions", "--no-mcp", "--no-skills", "--no-context-files"]
      case .codex, .agy:
        if isRouter {
          throw RuntimeFailure("This runtime does not support Personal Agent routing.")
        }
      }
    }
    if runtime == .pi {
      let root = PiSessionLog.directory
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      piDirectory = root
      arguments += ["--session-dir", root.path]
    }
    awaitingProcessExit = true
    do {
      try process.start(
      binary: binary, arguments: arguments, directory: directory,
      receive: { [weak self] in self?.receive($0) },
      exited: { [weak self] status in
        guard let self else { return }
        self.process.didExit()
        self.awaitingProcessExit = false
        defer { self.onProcessExit?() }
        guard !self.terminal else { return }
        if self.runtime != .pi, status == 0, self.completed,
          self.sessionID != nil, self.receivedText
        {
          self.terminal = true
          self.disarmTimeout()
          self.emit(.done)
        } else {
          self.fail(
            "CLI 异常退出（状态 \(status)），未得到可续聊的结果。请在终端检查登录与 CLI 版本。"
          )
        }
      })
    } catch {
      awaitingProcessExit = false
      throw error
    }
    onProcessLaunch?()
    onProcessLaunch = nil
    armTimeout()
    if runtime == .claude || runtime == .pi {
      try sendTurn(prompt, images: images)
      running = true
      // The prompt left the app; measure Router quietness from this hand-off and
      // from later CLI events, not from process spawn alone.
      if isRouter { noteProgress() }
    }
  }

  /// Only the queued wire data needs to outlive the write call. A resident
  /// connection must not hold the original pictures while it waits for the next turn.
  private func sendTurn(_ prompt: String, images: [AttachmentStore.Image]) throws {
    if runtime == .pi {
      try send(piPrompt(prompt, images: images))
    } else {
      try send(["type": "user", "message": ["role": "user", "content": blocks(for: prompt, images: images)]])
    }
  }

  /// Pi's `prompt` command. Pictures travel with the words in the same record.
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

  /// Writes the next turn into a resident process.
  ///
  /// The process was started by an earlier `start`, so the binary, directory and
  /// session are already in place. Only the turn's own state is reset.
  func beginTurn(prompt: String, images: [AttachmentStore.Image],
    emit: @escaping (RuntimeEvent) -> Void) throws {
    guard runtime == .claude || runtime == .pi, !terminal, process.isRunning else {
      throw RuntimeFailure("The CLI process is no longer available.")
    }
    guard !running else { throw RuntimeFailure("A turn is already running.") }
    self.emit = emit
    receivedText = false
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

  private func armTimeout() {
    guard permissions.isEmpty else { return }
    // Tool calls have a longer budget than a silent model. Keep the oldest
    // operation's deadline when other tools or model events make progress.
    let inFlightDeadline = [openToolCalls.values.min(), backgroundTasks.values.min()]
      .compactMap { $0 }.min()
    let idleLimit = isRouter ? routerIdleDeadline : deadline
    let expires = inFlightDeadline ?? ContinuousClock.now.advanced(by: idleLimit)
    guard expires != timeoutExpiration else { return }
    disarmTimeout()
    timeoutExpiration = expires
    let message: String
    if inFlightDeadline != nil {
      message = "CLI tool did not finish within its execution limit. Run stopped."
    } else if isRouter {
      message = "The assistant went quiet for too long while deciding. Retry this reply."
    } else {
      message = "CLI produced no recognized output within 60 seconds. Run stopped."
    }
    let generation = timeoutGeneration
    timeout = Task { [weak self] in
      try? await Task.sleep(until: expires, clock: .continuous)
      guard let self, !Task.isCancelled, generation == self.timeoutGeneration else { return }
      self.fail(message)
    }
  }

  private func disarmTimeout() {
    timeout?.cancel()
    timeout = nil
    timeoutExpiration = nil
    timeoutGeneration += 1
  }

  /// Any recognized progress resets the idle timer. Router turns used to keep the
  /// original 30s absolute deadline, so a cold start that spent most of that window
  /// booting the CLI still looked hung even after text began arriving.
  private func noteProgress() {
    guard !terminal else { return }
    armTimeout()
  }

  /// The turn's content: pictures first, then the words. Claude reads a bare
  /// string as text-only, so the array shape is only used when there is an image.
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

  private func send(_ object: [String: Any]) throws {
    var data = try JSONSerialization.data(withJSONObject: object)
    data.append(10)
    try process.write(data)
  }
  private func receive(_ data: Data) {
    buffer.append(data)
    guard buffer.count < 16 * 1024 * 1024 else {
      fail("CLI frame exceeded 16 MiB")
      return
    }
    while let newline = buffer.firstIndex(of: 10) {
      let line = buffer.prefix(upTo: newline)
      buffer.removeSubrange(...newline)
      guard !terminal else { return }
      do {
        guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
          continue
        }
        try handle(object)
      } catch { fail("CLI stream contained invalid JSON") }
    }
  }
  private func handle(_ object: [String: Any]) throws {
    let type = object["type"] as? String ?? ""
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
      let taskID = object["task_id"] as? String, !taskID.isEmpty
    {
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
      ?? result["conversation_id"] as? String, id != sessionID
    {
      sessionID = id
      session(id)
    }
    if type == "control_request", let id = object["request_id"] as? String {
      if isRouter || toolsDisabled {
        fail(isRouter
          ? "The Router requested an execution tool."
          : "此轮无法使用工具。")
        return
      }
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
      if isRouter || toolsDisabled {
        fail(isRouter
          ? "The Router requested an execution tool."
          : "此轮无法使用工具。")
        return
      }
      disarmTimeout()
      permissions.append(
        PermissionRequest(
          wireID: UUID().uuidString, method: "unsupported", detail: StreamProtocol.describe(object))
      )
      return
    }
    if (runtime == .pi && type == "turn_end") || (runtime == .claude && type == "assistant"),
      let message = object["message"] as? [String: Any],
      message["role"] as? String == "assistant" || runtime == .claude,
      let blocks = message["content"] as? [[String: Any]]
    {
      let final = blocks.filter { $0["type"] as? String == "text" }
        .compactMap { $0["text"] as? String }.joined()
      if !final.isEmpty { reconcileMessageText(final) }
    }
    for event in StreamProtocol.events(object, runtime: runtime) {
      if case .toolUse(let callID, _, _) = event {
        if isRouter || toolsDisabled {
          fail(isRouter
            ? "The Router attempted to execute a tool."
            : "此轮无法使用工具。")
          return
        }
        if openToolCalls[callID] == nil {
          openToolCalls[callID] = ContinuousClock.now.advanced(by: toolDeadline)
        }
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
        !["", "SUCCESS", "COMPLETED"].contains(status.uppercased())
      {
        fail("CLI result status: " + status)
        return
      }
      if object["is_error"] as? Bool == true
        || result["error"] != nil && !(result["error"] is NSNull)
      {
        fail(
          "CLI reported a failed result. "
            + StreamProtocol.describe(result["error"] ?? object["errors"] ?? object["result"]))
        return
      }
      if let text = object["result"] as? String ?? result["response"] as? String,
        !text.isEmpty, !receivedText || !streamedMessageText.isEmpty
      {
        reconcileMessageText(text)
      }
      // Claude emits a result for the model turn that started the task, then a
      // second turn after the task notification. Fast tasks can notify before
      // the first result, so the live set alone cannot identify the final turn.
      if runtime == .claude, !backgroundTasks.isEmpty || backgroundStartedSinceResult {
        backgroundStartedSinceResult = false
        separatesBackgroundReply = receivedText
        armTimeout()
        return
      }
      completed = true
      // Claude stream-json keeps stdin open for control responses. End the
      // app-owned process only after its explicit result event.
      if runtime == .claude || runtime == .agy {
        guard sessionID != nil, receivedText else {
          fail("CLI returned no text or resumable session id")
          return
        }
        disarmTimeout()
        if keepsProcessAlive && runtime == .claude {
          // The turn is over but the process is not: the next message writes into
          // the same stdin and the CLI runs another turn, verified against 2.1.326.
          // `terminal` stays false so `receive` keeps reading, and every field the
          // turn set is cleared so the next one starts clean.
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
    }
    // Pi ends a turn at `agent_settled`: retries, compaction and follow-up work
    // can all run after `agent_end`, so that earlier event is not the finish.
    if runtime == .pi, type == "agent_settled" {
      guard object["aborted"] as? Bool != true else {
        fail("Pi turn was aborted.")
        return
      }
      guard receivedText else {
        fail("Pi returned no text.")
        return
      }
      disarmTimeout()
      if keepsProcessAlive {
        // The process outlives the turn: clear what this turn set and keep
        // reading, so the next message writes into the same stdin.
        receivedText = false
        completed = false
        running = false
        emit(.done)
      } else {
        terminal = true
        emit(.done)
        process.stop()
      }
      return
    }
    if type == "agent_end" { completed = true }
  }
  private func reconcileMessageText(_ final: String) {
    let partial = streamedMessageText
    streamedMessageText = ""
    receivedText = true
    noteProgress()
    if final.hasPrefix(partial) {
      let tail = String(final.dropFirst(partial.count))
      if !tail.isEmpty { emitText(tail) }
    } else {
      emit(.replaceTextTail(partial: partial, final: final))
    }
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
      permissions.contains(where: { $0.matches(request) })
    else { return }
    guard runtime == .claude, let input = permissionInput[request.id],
      request.method == "can_use_tool"
    else {
      fail(
        "This CLI permission request needs its interactive client. Run stopped without approval.")
      return
    }
    do {
      let response: [String: Any] =
        approve
        ? ["behavior": "allow", "updatedInput": input["input"] as? [String: Any] ?? [:]]
        : ["behavior": "deny", "message": "User declined in Iori"]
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
