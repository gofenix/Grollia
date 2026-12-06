import Foundation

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
    case .runningCommand: "在跑命令"
    case .readingFiles: "在读文件"
    case .searchingCode: "在搜代码"
    case .makingEdits: "在改文件"
    case .searchingWeb: "在搜网页"
    case .usingTool: "在用工具"
    case .working: "在忙"
    }
  }
  public var mayMutate: Bool {
    switch self {
    case .readingFiles, .searchingCode, .searchingWeb: false
    case .runningCommand, .makingEdits, .usingTool, .working: true
    }
  }
  /// Normalizes both Codex item types and Claude/Pi tool names.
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

public enum RunStage: Equatable, Sendable {
  case starting
  case thinking
  case writing
  case waitingForBackgroundCommand
  case waitingForApproval
  case tool(ToolActivity)

  public var label: String {
    switch self {
    case .starting: "在准备"
    case .thinking: "在想"
    case .writing: "在写"
    case .waitingForBackgroundCommand: "等后台命令"
    case .waitingForApproval: "等你点头"
    case .tool(let activity): activity.label
    }
  }
}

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

public func formatElapsed(_ seconds: TimeInterval) -> String {
  let total = max(0, Int(seconds.rounded()))
  if total < 60 { return "\(total)s" }
  let minutes = total / 60
  let remainder = total % 60
  return remainder == 0 ? "\(minutes)m" : "\(minutes)m \(remainder)s"
}
