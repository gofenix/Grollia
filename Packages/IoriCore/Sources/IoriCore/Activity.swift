import Foundation

/// What a running tool step is doing, in the words a reader scans for.
///
/// This intentionally mirrors the small, fixed vocabulary a chat status pill needs;
/// it is presentation data derived from runtime tool names, never a contract with
/// the CLIs, so unknown names fall back to `working` instead of failing.
public enum ToolActivity: String, Equatable, Sendable, CaseIterable {
  case runningCommand
  case readingFiles
  case searchingCode
  case makingEdits
  case searchingWeb
  case usingTool
  case working

  public var label: String {
    switch self {
    case .runningCommand: "Running command"
    case .readingFiles: "Reading files"
    case .searchingCode: "Searching code"
    case .makingEdits: "Making edits"
    case .searchingWeb: "Searching the web"
    case .usingTool: "Using a tool"
    case .working: "Working"
    }
  }

  /// Whether this tool category can modify files or external state. Pure lookup
  /// tools stay `false` so the Router knows stopping or redirecting won't discard
  /// side effects.
  public var mayMutate: Bool {
    switch self {
    case .readingFiles, .searchingCode, .searchingWeb: false
    case .runningCommand, .makingEdits, .usingTool, .working: true
    }
  }

  /// Maps Codex (`commandExecution`, `fileChange`, `webSearch`, `mcpToolCall`) and
  /// Claude/Pi (`Bash`, `Read`, `Grep`, `Edit`, `WebSearch`, …) names to one action.
  ///
  /// The name is authoritative; the summary is only consulted for names that say
  /// nothing (`Tool`, `Task`), so a command that happens to mention "run" cannot
  /// relabel a `Read` step. A generic tool name is weak evidence too, which is why
  /// `Tool` + `grep TODO` still reads as searching code.
  public static func classify(name: String, summary: String = "") -> ToolActivity {
    func match(_ text: String) -> ToolActivity? {
      let lowered = text.lowercased()
      func has(_ words: [String]) -> Bool { words.contains { lowered.contains($0) } }
      if has(["web", "fetch"]) { return .searchingWeb }
      if has(["grep", "search"]) { return .searchingCode }
      if has(["edit", "write", "patch", "change", "replace"]) { return .makingEdits }
      if has(["command", "exec", "bash", "shell", "terminal", "zsh"]) { return .runningCommand }
      if has(["read", "glob", "file", "list", "view", "cat"]) { return .readingFiles }
      if has(["mcp", "tool"]) { return .usingTool }
      return nil
    }
    let named = match(name)
    if let named, named != .usingTool { return named }
    if let bySummary = match(summary) { return bySummary }
    return named ?? .working
  }
}

/// One live stage of a run, shown while the bot is working.
public enum RunStage: Equatable, Sendable {
  case starting
  case thinking
  case writing
  case waitingForBackgroundCommand
  case waitingForApproval
  case tool(ToolActivity)

  public var label: String {
    switch self {
    case .starting: "Starting"
    case .thinking: "Thinking"
    case .writing: "Writing"
    case .waitingForBackgroundCommand: "Waiting for background command"
    case .waitingForApproval: "Waiting for approval"
    case .tool(let activity): activity.label
    }
  }
}

/// A snapshot of what the running reply is doing right now.
public struct LiveActivity: Equatable, Sendable {
  public let stage: RunStage
  public let startedAt: Date
  public let sender: String?

  public init(stage: RunStage, startedAt: Date, sender: String? = nil) {
    self.stage = stage
    self.startedAt = startedAt
    self.sender = sender
  }
}

/// `12s` under a minute, then `1m 15s`, dropping a zero remainder to keep `3m` short.
///
/// The live status line and the finished `Replied in …` caption share this so the
/// number never appears to jump when the run ends.
public func formatElapsed(_ seconds: TimeInterval) -> String {
  let total = max(0, Int(seconds.rounded()))
  if total < 60 { return "\(total)s" }
  let minutes = total / 60
  let remainder = total % 60
  return remainder == 0 ? "\(minutes)m" : "\(minutes)m \(remainder)s"
}
