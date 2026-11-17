import Foundation
import Observation

@MainActor public protocol RuntimeConnection: AnyObject {
  var permissions: [PermissionRequest] { get }
  /// Whether the running turn accepts more input without being restarted.
  var acceptsSteering: Bool { get }
  func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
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
  public static func arguments(runtime: RuntimeKind, sessionID: String?, prompt: String, model: String = "", effort: String = "", instructions: String = "") -> [String]
  {
    switch runtime {
    case .claude:
      // Grollia runs the CLI the way its owner already runs it: no approval
      // round-trips. bypassPermissions is the CLI's own YOLO mode - it executes
      // tools directly, which is why the routing flags
      // (--permission-prompts host --permission-prompt-tool stdio) are gone.
      // Keeping them alongside bypassPermissions would leave the prompt path in
      // argv while never being used, which reads as if the app might still ask.
      return [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        "--include-partial-messages", "--permission-mode", "bypassPermissions",
      ]
        + (sessionID.map { ["--resume", $0] } ?? [])
        + (model.isEmpty ? [] : ["--model", model])
        + (effort.isEmpty ? [] : ["--effort", effort])
        + (instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : ["--append-system-prompt", instructions])
    case .agy:
      return ["-p", prompt, "--output-format", "stream-json"]
        + (sessionID.map { ["--conversation", $0] } ?? [])
    case .pi:
      return ["-p", "--mode", "json"] + (sessionID.map { ["--session", $0] } ?? []) + [prompt]
    case .codex: return []
    }
  }

  public static func events(_ object: [String: Any], runtime: RuntimeKind) -> [RuntimeEvent] {
    let type = object["type"] as? String ?? ""
    if type == "error" { return [.error(describe(object["error"] ?? object["message"]))] }
    if runtime == .pi {
      if type == "turn_end", let message = object["message"] as? [String: Any],
        ["error", "aborted"].contains(message["stopReason"] as? String ?? "")
      {
        return [.error(message["errorMessage"] as? String ?? "Pi turn failed or aborted")]
      }
      let update = object["assistantMessageEvent"] as? [String: Any] ?? [:]
      if type == "message_update", let delta = update["delta"] as? String {
        return update["type"] as? String == "thinking_delta"
          ? [.thinking(delta)] : update["type"] as? String == "text_delta" ? [.text(delta)] : []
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
        return [.toolResult(callID: id, summary: describe(object["result"]))]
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
  private var helpProbe: ClaudeHelpProbe?
  private let runtime: RuntimeKind
  private let process = OwnedProcess()
  private var buffer = Data()
  private var timeout: Task<Void, Never>?
  private var deadline: Duration = .seconds(60)
  private var terminal = false
  private var completed = false
  private var receivedText = false
  private var sessionID: String?
  private var piDirectory: URL?
  private var permissionInput: [UUID: [String: Any]] = [:]
  private var emit: (RuntimeEvent) -> Void = { _ in }
  private var session: (String) -> Void = { _ in }

  public init(runtime: RuntimeKind) { self.runtime = runtime }
  init(runtime: RuntimeKind, deadline: Duration) {
    self.runtime = runtime
    self.deadline = deadline
  }

  /// Only Claude keeps stdin open in a shape the model reads mid-turn; the other
  /// adapters either close stdin or never read it again.
  public var acceptsSteering: Bool { runtime == .claude && !terminal }

  public func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    guard acceptsSteering else { throw RuntimeFailure("This runtime cannot accept new input mid-turn.") }
    self.emit = emit
    try send(["type": "user", "message": ["role": "user", "content": prompt]])
  }

  public func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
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
            prompt: prompt, session: session, emit: emit)
        } catch { self.fail("Could not validate Claude overrides using public help.") }
      }
    } else {
      try launch(binary: binary, directory: directory, sessionID: sessionID, prompt: prompt, session: session, emit: emit)
    }
  }

  private func launch(
    binary: String, directory: String, sessionID: String?, prompt: String,
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
  ) throws {
    self.emit = emit
    self.session = session
    self.sessionID = sessionID
    var arguments = StreamProtocol.arguments(runtime: runtime, sessionID: sessionID, prompt: prompt, model: model, effort: effort, instructions: instructions)
    if runtime == .pi && sessionID == nil {
      let root = try FileManager.default.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
      )
      .appending(path: "Grollia/PiSessions/\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      piDirectory = root
      arguments.insert(contentsOf: ["--session-dir", root.path], at: arguments.count - 1)
    }
    try process.start(
      binary: binary, arguments: arguments, directory: directory,
      receive: { [weak self] in self?.receive($0) },
      exited: { [weak self] status in
        guard let self else { return }
        self.process.didExit()
        guard !self.terminal else { return }
        if self.runtime == .pi, let root = self.piDirectory,
          let file = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil
          ).first(where: { $0.pathExtension == "jsonl" })
        {
          self.sessionID = file.path
          self.session(file.path)
        }
        if status == 0 && self.completed && self.sessionID != nil && self.receivedText {
          self.terminal = true
          self.timeout?.cancel()
          self.emit(.done)
        } else {
          self.fail(
            "CLI exited without a successful, resumable result (status \(status)). Check login and CLI version in Terminal."
          )
        }
      })
    timeout = Task { [weak self] in
      try? await Task.sleep(for: self?.deadline ?? .seconds(60))
      guard !Task.isCancelled else { return }
      self?.fail("CLI produced no recognized output within 60 seconds. Run stopped.")
    }
    if runtime == .claude {
      try send(["type": "user", "message": ["role": "user", "content": prompt]])
    }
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
    if let id = object["session_id"] as? String {
      sessionID = id
      session(id)
    }
    let step = object["step_update"] as? [String: Any] ?? [:]
    let result = object["result"] as? [String: Any] ?? [:]
    if let id = object["conversation_id"] as? String ?? step["conversation_id"] as? String
      ?? result["conversation_id"] as? String
    {
      sessionID = id
      session(id)
    }
    if type == "control_request", let id = object["request_id"] as? String {
      let request = object["request"] as? [String: Any] ?? [:]
      timeout?.cancel()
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
      timeout?.cancel()
      permissions.append(
        PermissionRequest(
          wireID: UUID().uuidString, method: "unsupported", detail: StreamProtocol.describe(object))
      )
      return
    }
    for event in StreamProtocol.events(object, runtime: runtime) {
      timeout?.cancel()
      if case .text = event { receivedText = true }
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
      if !receivedText, let text = object["result"] as? String ?? result["response"] as? String {
        emit(.text(text))
        receivedText = true
      }
      completed = true
      // Claude stream-json keeps stdin open for control responses. End the
      // app-owned process only after its explicit result event.
      if runtime == .claude || runtime == .agy {
        guard sessionID != nil, receivedText else {
          fail("CLI returned no text or resumable session id")
          return
        }
        terminal = true
        timeout?.cancel()
        emit(.done)
        process.stop()
      }
    }
    if type == "agent_end" { completed = true }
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
        : ["behavior": "deny", "message": "User declined in Grollia"]
      try send([
        "type": "control_response",
        "response": ["subtype": "success", "request_id": request.wireID, "response": response],
      ])
      permissions.removeAll { $0.id == request.id }
      permissionInput.removeValue(forKey: request.id)
    } catch { fail("Could not send CLI permission response") }
  }
  public func cancel() {
    timeout?.cancel()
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
