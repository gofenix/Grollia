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
public enum MessageKind: String, Codable, Sendable {
  case chat, workerTask, workerResult, workerFailure, handoff
}
public enum RunStatus: String, Codable, Sendable {
  case completed, unavailable, running, failed, cancelled
}

public enum MessageDelivery: String, Codable, Sendable {
  case pending, handled, failed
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
///
/// `text` marks where the model spoke. A tool call ends one spoken stretch and
/// the next text opens another, which is what lets one turn read as several
/// chat messages instead of one long document.
public enum TraceKind: String, Codable, Sendable {
  case thinking, tool, text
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

/// One spoken stretch of a reply, with the trace that produced it.
///
/// A turn reads as several chat messages rather than one document: the model
/// narrates, acts, then reports, and each spoken stretch is a bubble. The rows
/// attached to a bubble are the reasoning and tool calls that led to it, so the
/// causality stays visible without repeating the whole turn under every bubble.
public struct ReplyBubble: Identifiable, Sendable {
  public let id: UUID
  public let text: String
  public let rows: [TraceRow]
  public init(id: UUID, text: String, rows: [TraceRow]) {
    self.id = id
    self.text = text
    self.rows = rows
  }
}

public enum RuntimeEvent: Sendable {
  case text(String)
  case replaceTextTail(partial: String, final: String)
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
  /// Minutes of quiet before this Bot may speak on its own. Zero keeps it quiet,
  /// which is the default: a colleague who interrupts unprompted is worse than
  /// one who waits.
  public var proactiveMinutes: Int = 0
  /// The last time this Bot started a turn nobody asked for.
  public var lastProactiveAt: Date?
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

public struct BotTask: Identifiable, Codable, Equatable, Sendable {
  public let id: UUID
  public var name: String
  public var prompt: String
  public var dailyMinute: Int?
  public var nextRun: Date?

  public init(name: String, prompt: String, dailyMinute: Int?, now: Date = .now) {
    id = UUID()
    self.name = name
    self.prompt = prompt
    self.dailyMinute = dailyMinute
    schedule(after: now)
  }

  mutating func schedule(after now: Date, calendar: Calendar = .current) {
    nextRun = dailyMinute.flatMap { minute in
      calendar.nextDate(after: now, matching: DateComponents(hour: minute / 60,
        minute: minute % 60, second: 0), matchingPolicy: .nextTime)
    }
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
  public var hasUnreadTaskUpdate: Bool?
  public var hasUnreadTaskFailure: Bool?
  var savedTasksData: Data?
  public var savedTasks: [BotTask] {
    get { savedTasksData.flatMap { try? JSONDecoder().decode([BotTask].self, from: $0) } ?? [] }
    set { savedTasksData = newValue.isEmpty ? nil : try? JSONEncoder().encode(newValue) }
  }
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
  /// The last readable message as one line of prose, with its Markdown syntax
  /// dropped: a roster row shows a sentence, not the source that produced it.
  ///
  /// Empty worker cards (a stopped retry with no body yet) are skipped so the
  /// sidebar keeps showing the previous result instead of "Start a conversation".
  public var preview: String {
    for message in orderedMessages.reversed()
    where !message.hidden && !(message.isWorkerTask && message.run?.status == .running) {
      let plain = ReplyMarkdown.preview(message.displayReplyText)
      if !plain.isEmpty { return plain }
    }
    return "Start a conversation"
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
  /// A prompt the Bot wrote to itself. The transcript says so, because a reader
  /// must never mistake the app's initiative for their own words.
  public var isProactive: Bool = false
  /// The message this one quotes, either in a reader reply or a task result.
  public var replyToID: UUID?
  /// The background task this reply carries the result of, if any.
  ///
  /// Work the bot dispatched runs outside the conversation, so its result
  /// arrives as its own message rather than as part of the reply that started
  /// it. This is what lets the transcript say "the thing you asked for earlier".
  public var dispatchedTask: String?
  public var savedTaskID: UUID?
  public var reaction: String?
  var artifactsData: Data?
  public var artifacts: [ConversationArtifact] {
    get { artifactsData.flatMap { try? JSONDecoder().decode([ConversationArtifact].self, from: $0) } ?? [] }
    set { artifactsData = newValue.isEmpty ? nil : try? JSONEncoder().encode(newValue) }
  }
  public var hasRejectedArtifacts: Bool?
  public var delivery: MessageDelivery?
  public var sourceMessageIDs: [UUID]?
  public var previousWorkerID: UUID?
  public var requiresWorkerConfirmation: Bool?
  public var kindRaw: String?
  public var workerTaskID: UUID?
  public var followUps: [FollowUp]
  @Relationship(deleteRule: .cascade, inverse: \Attachment.message)
  public var attachments: [Attachment] = []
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

  /// The message this one answers, when the reader pointed at one.
  public var quotedMessage: Message? {
    guard let replyToID else { return nil }
    return thread?.messages.first { $0.id == replyToID }
  }
  public var kind: MessageKind {
    get {
      if let kindRaw, let parsed = MessageKind(rawValue: kindRaw) { return parsed }
      if dispatchedTask != nil { return .workerTask }
      if role == .assistant && replyToID != nil && run == nil { return .workerResult }
      return .chat
    }
    set { kindRaw = newValue.rawValue }
  }
  public var isWorkerTask: Bool { kind == .workerTask }
  public var isWorkerResult: Bool { kind == .workerResult || kind == .workerFailure }
  public var isWorkerFailure: Bool { kind == .workerFailure }
  /// Whether this background worker is still queued or running and belongs in
  /// the live status capsule rather than in the message transcript.
  public var isInFlightWorker: Bool {
    isWorkerTask && (run == nil || run?.status == .running)
  }
  public var displayReplyText: String {
    if isWorkerTask && run?.status == .completed {
      let trimmed = workerCompletionText.trimmingCharacters(in: .newlines)
      return trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : trimmed
    }
    return text
  }
  /// Resolves the originating worker task card from either the card itself or
  /// its promoted trailing outcome message.
  public var workerTask: Message? {
    if isWorkerTask { return self }
    let targetID = workerTaskID ?? (isWorkerResult ? replyToID : nil)
    return targetID.flatMap { id in
      thread?.messages.first { $0.id == id && $0.isWorkerTask }
    }
  }
  public var quotePreviewText: String {
    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
    if let dispatchedTask,
      !dispatchedTask.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return dispatchedTask
    }
    if let error = run?.errorMessage,
      !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return error
    }
    return ""
  }
  /// Text of the worker's final non-empty spoken stretch. Earlier bubbles stay
  /// on the task card when the answer is promoted to the end of the chat.
  public var workerCompletionText: String {
    guard let run, run.segments.contains(where: { $0.kind == .text }) else { return text }
    return bubbles.last(where: {
      !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    })?.text ?? ""
  }
  /// Bubbles shown on the original task card once its final spoken answer has
  /// been promoted elsewhere, keeping narration and tool traces intact.
  public var workerProgressBubbles: [ReplyBubble] {
    var result = bubbles
    guard let promotedIndex = result.lastIndex(where: {
      !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }) else {
      return result
    }
    let promoted = result[promotedIndex]
    if promoted.rows.isEmpty {
      result.remove(at: promotedIndex)
    } else {
      result[promotedIndex] = ReplyBubble(id: promoted.id, text: "", rows: promoted.rows)
    }
    return result
  }
  public var orderedAttachments: [Attachment] {
    attachments.sorted { $0.createdAt < $1.createdAt }
  }

  /// Interleaved reasoning/tool rows for this reply.
  ///
  /// Runs written before trace segments existed have no ordering information, so
  /// they fall back to one thinking block followed by the ordered tool steps.
  /// Spoken text is not a trace row: it renders as a bubble instead.
  public var traceRows: [TraceRow] {
    guard let run else { return [] }
    if !run.segments.isEmpty {
      let ordered = run.orderedSegments
      // A reasoning block the model is still writing into stays visible while it
      // runs, even before its first character arrives; everything else that trims
      // to empty is hidden so finished turns never show a blank row.
      let liveThinkingID = run.status == .running ? ordered.last?.id : nil
      return ordered.compactMap { segment in
        traceRow(segment, liveThinkingID: liveThinkingID)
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

  private func traceRow(_ segment: TraceSegment, liveThinkingID: UUID?) -> TraceRow? {
    switch segment.kind {
    case .thinking:
      let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty || segment.id == liveThinkingID else { return nil }
      return .thinking(id: segment.id, text: segment.text, isLegacy: false)
    case .tool:
      guard let step = segment.step else { return nil }
      return .tool(
        id: segment.id, stepID: step.id, name: step.name, summary: step.summary,
        outcome: step.outcome, duration: step.duration,
        durationSource: step.durationSource, result: step.result, callID: step.callID)
    case .text:
      return nil
    }
  }

  /// The reply split into chat-sized bubbles.
  ///
  /// A turn that narrates, acts, then reports speaks in several stretches. Each
  /// stretch is one bubble carrying the reasoning and tool rows that led to it,
  /// which is what makes a single turn read like a colleague messaging you
  /// several times instead of one long document.
  ///
  /// Only a tool call closes a bubble. Pausing to think does not: the reasoning
  /// belongs to the sentence it produced, and splitting there would turn one
  /// reply into a stack of fragments.
  public var bubbles: [ReplyBubble] {
    guard let run, run.segments.contains(where: { $0.kind == .text }) else {
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return [] }
      return [ReplyBubble(id: id, text: text, rows: traceRows)]
    }
    let liveThinkingID = run.status == .running ? run.orderedSegments.last?.id : nil
    var bubbles: [ReplyBubble] = []
    var pendingRows: [TraceRow] = []
    var openID: UUID?
    var openText = ""
    var openRows: [TraceRow] = []
    for segment in run.orderedSegments {
      switch segment.kind {
      case .text:
        if openID == nil {
          openID = segment.id
          openText = segment.text
          openRows = pendingRows
          pendingRows = []
        } else {
          openText += segment.text
        }
      case .thinking:
        guard let row = traceRow(segment, liveThinkingID: liveThinkingID) else { continue }
        if openID == nil { pendingRows.append(row) } else { openRows.append(row) }
      case .tool:
        // A tool call ends the spoken stretch it followed.
        closeBubble(&bubbles, openID: &openID, openText: &openText, openRows: &openRows)
        if let row = traceRow(segment, liveThinkingID: liveThinkingID) { pendingRows.append(row) }
      }
    }
    closeBubble(&bubbles, openID: &openID, openText: &openText, openRows: &openRows)
    // Rows after the last bubble are work in progress: they belong under the tail.
    if !pendingRows.isEmpty {
      if let last = bubbles.last {
        bubbles[bubbles.count - 1] = ReplyBubble(
          id: last.id, text: last.text, rows: last.rows + pendingRows)
      } else {
        bubbles.append(ReplyBubble(id: id, text: "", rows: pendingRows))
      }
    }
    return bubbles
  }

  private func closeBubble(
    _ bubbles: inout [ReplyBubble], openID: inout UUID?, openText: inout String,
    openRows: inout [TraceRow]
  ) {
    guard let id = openID else { return }
    if !openText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      bubbles.append(ReplyBubble(id: id, text: openText, rows: openRows))
    }
    openID = nil
    openText = ""
    openRows = []
  }
}

@Model public final class Run {
  @Attribute(.unique) public var id: UUID
  public var errorMessage: String?
  public var status: RunStatus
  public var duration: Double
  public var cliSessionID: String?
  public var reportedToSessionID: String?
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

/// A file the reader attached to a message.
///
/// The bytes live beside the store, not inside it: a transcript that grows with
/// every screenshot stops being a transcript. `relativePath` is resolved against
/// `AttachmentStore.root`, so moving the library does not orphan the files.
@Model public final class Attachment {
  @Attribute(.unique) public var id: UUID
  public var filename: String
  public var mimeType: String
  public var relativePath: String
  public var byteCount: Int
  public var createdAt: Date
  public var message: Message?
  public init(filename: String, mimeType: String, relativePath: String, byteCount: Int) {
    id = UUID()
    self.filename = filename
    self.mimeType = mimeType
    self.relativePath = relativePath
    self.byteCount = byteCount
    createdAt = .now
  }
  /// Images travel inside the turn; everything else is handed over as a path.
  public var isImage: Bool { mimeType.hasPrefix("image/") }
  public var url: URL { AttachmentStore.root.appending(path: relativePath) }
}
