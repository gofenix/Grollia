import Foundation

/// A starting point for a Bot, not a live parent.
///
/// Choosing one copies its soul, cadence and tasks into a new row once, and
/// leaves an origin stamp so the app can later say where the bot came from.
/// Nothing reads the template again after creation, so editing a template never
/// changes a bot that already exists.
public struct BotTemplate: Identifiable, Codable, Hashable, Sendable {
  public enum Category: String, Codable, CaseIterable, Sendable {
    case engineering, planning, writing, personal

    public var label: String {
      switch self {
      case .engineering: return "工程"
      case .planning: return "规划"
      case .writing: return "写作"
      case .personal: return "个人"
      }
    }
  }

  /// Stable slug. Never reused for a different template, so an origin stamp
  /// keeps meaning the same thing across releases.
  public var id: String
  public var version: Int
  public var category: Category
  public var name: String
  public var line: String
  public var firstChat: String
  public var avatar: AvatarStyleSeed?
  public var domain: String
  public var soul: String
  public var lookAround: LookAroundSeed?
  public var tidy: TidySeed?
  public var tasks: [TaskSeed]
  /// The one thing only the owner can do. Nil means nothing manual is needed.
  public var needsSetup: String?
  /// Exactly two short samples of what this bot's replies look like.
  public var examples: [String]

  public init(
    id: String, version: Int, category: Category, name: String, line: String,
    firstChat: String, avatar: AvatarStyleSeed? = nil, domain: String, soul: String,
    lookAround: LookAroundSeed? = nil, tidy: TidySeed? = nil, tasks: [TaskSeed] = [],
    needsSetup: String? = nil, examples: [String]
  ) {
    self.id = id
    self.version = version
    self.category = category
    self.name = name
    self.line = line
    self.firstChat = firstChat
    self.avatar = avatar
    self.domain = domain
    self.soul = soul
    self.lookAround = lookAround
    self.tidy = tidy
    self.tasks = tasks
    self.needsSetup = needsSetup
    self.examples = examples
  }
}

public struct AvatarStyleSeed: Codable, Hashable, Sendable {
  public var shape: AvatarShape
  public var color: AvatarColor
  public init(shape: AvatarShape, color: AvatarColor) {
    self.shape = shape
    self.color = color
  }
}

public struct LookAroundSeed: Codable, Hashable, Sendable {
  /// One of the cadences `BotSchedule.lookHours` already understands.
  public var every: String
  public var focus: String
  public init(every: String, focus: String) {
    self.every = every
    self.focus = focus
  }
}

public struct TidySeed: Codable, Hashable, Sendable {
  /// `night` or `week`.
  public var every: String
  public init(every: String) {
    self.every = every
  }
}

public struct TaskSeed: Codable, Hashable, Sendable {
  public var name: String
  public var prompt: String
  /// Minutes after midnight, or nil for a task with no daily slot.
  public var dailyMinute: Int?
  public init(name: String, prompt: String, dailyMinute: Int?) {
    self.name = name
    self.prompt = prompt
    self.dailyMinute = dailyMinute
  }
}

public enum BotTemplates {}
