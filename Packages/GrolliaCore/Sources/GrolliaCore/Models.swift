import Foundation
import SwiftData

public enum RuntimeKind: String, Codable, CaseIterable, Sendable {
  case codex, claude, pi, agy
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

public enum RuntimeEvent: Sendable {
  case text(String)
  case thinking(String)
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
  @Relationship(deleteRule: .nullify, inverse: \ChatThread.agent)
  public var threads: [ChatThread] = []
  public init(name: String, runtime: RuntimeKind) {
    id = UUID()
    self.name = name
    self.runtime = runtime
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
  public init(status: RunStatus, duration: Double = 0, isDemo: Bool = false) {
    id = UUID()
    self.status = status
    self.duration = duration
    self.isDemo = isDemo
  }
  public var orderedSteps: [ToolStep] { steps.sorted { $0.sequence < $1.sequence } }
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
