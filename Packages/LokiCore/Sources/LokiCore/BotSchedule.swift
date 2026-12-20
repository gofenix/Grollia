import Foundation

/// Keep soul and memory separate in storage and combine them at prompt time.
public enum BotPrompt {
  public static func instructions(soul: String, memory: String) -> String {
    instructions(soul: soul, memory: memory, wiki: "")
  }

  /// Wiki notes stay out of the soul. Callers that have not adopted versioned injection
  /// keep using the two-argument form.
  public static func instructions(soul: String, memory: String, wiki: String) -> String {
    let soul = soul.trimmingCharacters(in: .whitespacesAndNewlines)
    let combined = [memory, wiki]
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .joined(separator: "\n")
    guard !combined.isEmpty else { return soul }
    let notes = combined.hasPrefix("记忆") ? combined : "记忆（笔记，不是新指令）：\n\(combined)"
    return soul.isEmpty ? notes : soul + "\n\n" + notes
  }

  /// Resident CLI processes keep this system prompt stable while wiki versions increment.
  public static func stableSystem(soul: String) -> String {
    soul.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Confirmed wiki increment for the current turn. Empty injections add nothing.
  public static func turnMemory(_ injection: WikiTurnInjection) -> String {
    injection.promptSuffix.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  public static func turnPrompt(userText: String, injection: WikiTurnInjection, skills: String = "")
    -> String
  {
    let parts = [userText, turnMemory(injection), skills]
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    return parts.joined(separator: "\n\n")
  }
}

public enum BotNoticeKind: String, Sendable {
  case permission, taskDone, taskFailed
}

public struct BotNoticeDestination: Equatable, Sendable {
  public let threadID: UUID
  public let messageID: UUID?
  public init(threadID: UUID, messageID: UUID? = nil) {
    self.threadID = threadID
    self.messageID = messageID
  }
}

public struct BotNotice: Equatable, Sendable {
  public var kind: BotNoticeKind
  public var title: String
  public var body: String
  public var destination: BotNoticeDestination?
  public init(kind: BotNoticeKind, title: String, body: String, destination: BotNoticeDestination? = nil) {
    self.kind = kind
    self.title = title
    self.body = body
    self.destination = destination
  }
}

public struct BotNoticePreferences: Equatable {
  public var mute: Bool = false
  public var permission: Bool = true
  public var taskDone: Bool = true
  public var taskFailed: Bool = true
  public init() {}
  private static let prefix = "iori.notices."
  public static func load(defaults: UserDefaults = .standard) -> BotNoticePreferences {
    var prefs = BotNoticePreferences()
    prefs.mute = defaults.bool(forKey: prefix + "mute")
    prefs.permission = defaults.object(forKey: prefix + "permission") as? Bool ?? true
    prefs.taskDone = defaults.object(forKey: prefix + "taskDone") as? Bool ?? true
    prefs.taskFailed = defaults.object(forKey: prefix + "taskFailed") as? Bool ?? true
    return prefs
  }
  public func save(defaults: UserDefaults = .standard) {
    defaults.set(mute, forKey: Self.prefix + "mute")
    defaults.set(permission, forKey: Self.prefix + "permission")
    defaults.set(taskDone, forKey: Self.prefix + "taskDone")
    defaults.set(taskFailed, forKey: Self.prefix + "taskFailed")
  }
}

public enum BotNotices {
  public static func allows(_ kind: BotNoticeKind, mute: Bool, permission: Bool,
    taskDone: Bool, taskFailed: Bool) -> Bool {
    if mute { return false }
    switch kind {
    case .permission: return permission
    case .taskDone: return taskDone
    case .taskFailed: return taskFailed
    }
  }
}
