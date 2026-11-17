import Foundation
import SwiftData

public enum RuntimeKind: String, Codable, CaseIterable, Sendable {
  case codex, claude, pi, agy
}

/// A single roster row. A bot row carries the bot and its own long-running
/// conversation; a plain thread row is a room or leftover history.
public enum RosterEntry: Identifiable {
  case bot(Agent, ChatThread)
  case thread(ChatThread)

  public var id: UUID {
    switch self {
    case .bot(_, let thread): return thread.id
    case .thread(let thread): return thread.id
    }
  }

  public var thread: ChatThread {
    switch self {
    case .bot(_, let thread): return thread
    case .thread(let thread): return thread
    }
  }

  public var bot: Agent? {
    switch self {
    case .bot(let bot, _): return bot
    case .thread: return nil
    }
  }
}
public enum ThreadKind: String, Codable, Sendable { case direct, group }
public enum MessageRole: String, Codable, Sendable { case user, assistant }
public enum RunStatus: String, Codable, Sendable {
  case completed, unavailable, running, failed, cancelled
}

public struct FollowUp: Codable, Hashable, Sendable {
  public var label: String
  public var prompt: String
  public init(label: String, prompt: String) {
    self.label = label
    self.prompt = prompt
  }
}

/// Normalized in-process events emitted by the local runtime adapters.
public enum ToolOutcome: String, Codable, Sendable {
  case running, success, failure, cancelled, unknown
}

/// Chronological trace kinds. Thinking and tool work interleave in one timeline.
public enum TraceKind: String, Codable, Sendable {
  case thinking, tool
}

/// One row of the interleaved reasoning/tool timeline owned by a Run.
///
/// `sequence` counts only segments, independently of `ToolStep.sequence`, so the
/// existing ordered-step contract and its stored legacy values stay untouched.
@Model public final class TraceSegment {
  @Attribute(.unique) public var id: UUID
  public var kindRaw: String
  public var sequence: Int
  public var text: String = ""
  public var run: Run?
  public var step: ToolStep?
  public var kind: TraceKind {
    get { TraceKind(rawValue: kindRaw) ?? .thinking }
    set { kindRaw = newValue.rawValue }
  }
  public init(kind: TraceKind, sequence: Int, text: String = "", step: ToolStep? = nil) {
    id = UUID()
    kindRaw = kind.rawValue
    self.sequence = sequence
    self.text = text
    self.step = step
  }
}

/// A renderable timeline row. Derived from stored segments so ordering and the
/// legacy fallback stay testable without a UI.
public enum TraceRow: Identifiable, Sendable {
  case thinking(id: UUID, text: String, isLegacy: Bool)
  case tool(id: UUID, stepID: UUID, name: String, summary: String, outcome: ToolOutcome,
    duration: Double, durationSource: String?, result: String?, callID: String)
  public var id: UUID {
    switch self {
    case .thinking(let id, _, _): return id
    case .tool(let id, _, _, _, _, _, _, _, _): return id
    }
  }
  public var isRunning: Bool {
    switch self {
    case .thinking: return false
    case .tool(_, _, _, _, let outcome, _, _, _, _): return outcome == .running
    }
  }
}

public enum RuntimeEvent: Sendable {
  case text(String)
  case thinking(String)
  /// A reasoning block began without any text yet; the CLI may fill it later.
  case thinkingStarted
  case toolUse(callID: String, name: String, summary: String)
  case toolResult(callID: String, summary: String, outcome: ToolOutcome = .unknown, duration: Double? = nil)
  case error(String)
  case done
  case followUps([FollowUp])
}

@Model public final class Agent {
  @Attribute(.unique) public var id: UUID
  public var name: String
  public var model: String = ""
  public var effort: String = ""
  public var instructions: String = ""
  public var domain: String = "general"
  public var defaultWorkdir: String = FileManager.default.homeDirectoryForCurrentUser.path
  public var runtime: RuntimeKind
  /// Chosen avatar mark. Empty means "derive it from the name".
  public var avatarShape: String = ""
  public var avatarColor: String = ""
  /// The Bot's one long-lived conversation. Nil until seeded or created.
  public var botThreadID: UUID?
  @Relationship(deleteRule: .nullify, inverse: \ChatThread.agent)
  public var threads: [ChatThread] = []
  public init(name: String, runtime: RuntimeKind) {
    id = UUID()
    self.name = name
    self.runtime = runtime
  }
  public var avatarStyle: AvatarStyle {
    AvatarStyle.resolve(name: name, shape: avatarShape, color: avatarColor)
  }
}

/// Named ChatThread to avoid a collision with Foundation.Thread.
@Model public final class ChatThread {
  @Attribute(.unique) public var id: UUID
  public var title: String
  public var kind: ThreadKind
  public var createdAt: Date
  public var updatedAt: Date
  public var archived: Bool = false
  @Relationship(deleteRule: .cascade, inverse: \RoomMember.room)
  public var members: [RoomMember] = []
  public var draft: String = ""
  public var workingDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
  public var contextKey: String?
  public var contextCursor: Int = -1
  public var sessionRuntime: String?
  public var cliSessionID: String?
  public var binaryPath: String = ""
  public var agent: Agent?
  @Relationship(deleteRule: .cascade, inverse: \Message.thread)
  public var messages: [Message] = []
  public init(title: String, agent: Agent, kind: ThreadKind = .direct, at: Date = .now) {
    id = UUID()
    self.title = title
    self.agent = agent
    self.kind = kind
    createdAt = at
    updatedAt = at
  }
  public var orderedMessages: [Message] { messages.sorted { $0.sequence < $1.sequence } }
  public var preview: String {
    orderedMessages.last(where: { !$0.hidden })?.text.replacingOccurrences(of: "\n", with: " ")
      ?? "Start a conversation"
  }
}
@Model public final class Message {
  @Attribute(.unique) public var id: UUID
  public var role: MessageRole
  public var text: String
  public var sequence: Int
  public var createdAt: Date
  public var hidden: Bool = false
  public var senderName: String?
  public var senderRuntime: String?
  public var senderAgentID: UUID?
  public var thinking: String = ""
  public var followUps: [FollowUp]
  public var thread: ChatThread?
  @Relationship(deleteRule: .cascade, inverse: \Run.message)
  public var run: Run?
  public init(
    role: MessageRole, text: String, sequence: Int, at: Date = .now, followUps: [FollowUp] = []
  ) {
    id = UUID()
    self.role = role
    self.text = text
    self.sequence = sequence
    createdAt = at
    self.followUps = followUps
  }

  /// Interleaved reasoning/tool rows for this reply.
  ///
  /// Runs written before trace segments existed have no ordering information, so
  /// they fall back to one thinking block followed by the ordered tool steps.
  public var traceRows: [TraceRow] {
    guard let run else { return [] }
    if !run.segments.isEmpty {
      let ordered = run.orderedSegments
      // A reasoning block the model is still writing into stays visible while it
      // runs, even before its first character arrives; everything else that trims
      // to empty is hidden so finished turns never show a blank row.
      let liveThinkingID = run.status == .running ? ordered.last?.id : nil
      return ordered.compactMap { segment in
        switch segment.kind {
        case .thinking:
          let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !text.isEmpty || segment.id == liveThinkingID else { return nil }
          return .thinking(id: segment.id, text: segment.text, isLegacy: false)
        case .tool:
          guard let step = segment.step else { return nil }
          return .tool(
            id: segment.id, stepID: step.id, name: step.name, summary: step.summary,
            outcome: step.outcome, duration: step.duration,
            durationSource: step.durationSource, result: step.result, callID: step.callID)
        }
      }
    }
    var rows: [TraceRow] = []
    if !thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      rows.append(.thinking(id: id, text: thinking, isLegacy: true))
    }
    rows.append(
      contentsOf: run.orderedSteps.map { step in
        .tool(
          id: step.id, stepID: step.id, name: step.name, summary: step.summary,
          outcome: step.outcome, duration: step.duration,
          durationSource: step.durationSource, result: step.result, callID: step.callID)
      })
    return rows
  }
}

@Model public final class Run {
  @Attribute(.unique) public var id: UUID
  public var errorMessage: String?
  public var status: RunStatus
  public var duration: Double
  public var cliSessionID: String?
  public var isDemo: Bool
  public var message: Message?
  @Relationship(deleteRule: .cascade, inverse: \ToolStep.run)
  public var steps: [ToolStep] = []
  @Relationship(deleteRule: .cascade, inverse: \TraceSegment.run)
  public var segments: [TraceSegment] = []
  public init(status: RunStatus, duration: Double = 0, isDemo: Bool = false) {
    id = UUID()
    self.status = status
    self.duration = duration
    self.isDemo = isDemo
  }
  public var orderedSteps: [ToolStep] { steps.sorted { $0.sequence < $1.sequence } }
  public var orderedSegments: [TraceSegment] { segments.sorted { $0.sequence < $1.sequence } }
}

@Model public final class ToolStep {
  @Attribute(.unique) public var id: UUID
  /// Scoped to a run: tool_use and tool_result share this call_id.
  public var startedAt: Date = Date.now
  public var outcomeRaw: String?
  public var finishedAt: Date?
  public var observedStart: Bool = false
  public var durationSource: String?
  public var outcome: ToolOutcome {
    get { outcomeRaw.flatMap(ToolOutcome.init(rawValue:)) ?? .unknown }
    set { outcomeRaw = newValue.rawValue }
  }
  public var callID: String
  public var name: String
  public var summary: String
  public var result: String?
  public var duration: Double
  public var sequence: Int
  public var run: Run?
  public init(
    callID: String, name: String, summary: String, result: String? = nil,
    duration: Double, sequence: Int
  ) {
    id = UUID()
    self.callID = callID
    self.name = name
    self.summary = summary
    self.result = result
    self.duration = duration
    self.sequence = sequence
  }
}

@Model public final class RoomMember {
  @Attribute(.unique) public var id: UUID
  public var agent: Agent?
  public var room: ChatThread?
  public var contextKey: String?
  public var sessionID: String?
  public var cursor: Int = -1
  public var position: Int = 0
  public init(agent: Agent, position: Int) {
    id = UUID()
    self.agent = agent
    self.position = position
  }
}
