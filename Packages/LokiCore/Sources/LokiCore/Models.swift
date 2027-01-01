import Foundation
import SwiftData
import Observation
import Synchronization

enum StoredJSON {
  static func decode<Value: Decodable>(_ data: Data?) -> Value? {
    data.flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
  }
  static func encode<Value: Encodable & Collection>(_ value: Value) -> Data? {
    value.isEmpty ? nil : try? JSONEncoder().encode(value)
  }
}


public enum RuntimeKind: String, Codable, CaseIterable, Sendable {
  case codex, claude, pi, opencode, agy, local
}

public struct HarnessModelSelection: Codable, Equatable, Sendable {
  public let model: String
  public let effort: String
  public init(model: String = "", effort: String = "") {
    self.model = model
    self.effort = effort
  }
}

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
  case chat, workerTask
}
public enum RunStatus: String, Codable, Sendable {
  case completed, unavailable, running, failed, cancelled
}

public enum MessageDelivery: String, Codable, Sendable {
  case pending, handled, failed
}

public enum ToolOutcome: String, Codable, Sendable {
  case running, success, failure, cancelled, unknown
}

public enum TraceKind: String, Codable, Sendable {
  case thinking, tool, text
}

@Model public final class TraceSegment {
  @Attribute(.unique) public var id: UUID
  public var kindRaw: String
  public var sequence: Int
  public var startedAt: Date? = nil
  public var duration: Double? = nil
  @Transient var thinkingClosed = false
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

public enum TraceRow: Identifiable, Equatable, Sendable {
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

public struct ReplyBubble: Identifiable, Sendable {
  public let id: UUID
  public let text: String
  public let rows: [TraceRow]
  public let thinkingDuration: Double?
  public init(id: UUID, text: String, rows: [TraceRow], thinkingDuration: Double? = nil) {
    self.thinkingDuration = thinkingDuration
    self.id = id
    self.text = text
    self.rows = rows
  }
}

public enum RuntimeEvent: Sendable {
  case usage(ContextWindowUsage)
  case text(String)
  case replaceTextTail(partial: String, final: String)
  case thinking(String)
  /// A reasoning block began without any text yet; the CLI may fill it later.
  case thinkingStarted
  case toolUse(callID: String, name: String, summary: String)
  case toolResult(callID: String, summary: String, outcome: ToolOutcome = .unknown, duration: Double? = nil)
  case error(String)
  case done
}

@Model public final class Agent {
  @Attribute(.unique) public var id: UUID
  public var name: String
  public var model: String = ""
  public var effort: String = ""
  var inactiveHarnessModels: Data?
  public var instructions: String = ""
  public var about: String = ""
  public var domain: String = "general"
  public var defaultWorkdir: String = FileManager.default.homeDirectoryForCurrentUser.path
  public var runtime: RuntimeKind
  /// Chosen avatar mark. Empty means "derive it from the name".
  public var avatarShape: String = ""
  public var avatarColor: String = ""
  public var botThreadID: UUID?
  /// Zero disables proactive turns.
  public var proactiveMinutes: Int = 0
  public var lastProactiveAt: Date?
  public var enabled: Bool = true
  public var memory: String = ""
  /// An empty stored permission policy retains the existing unattended mode.
  public var permissionMode: String = BotPermissionMode.storedDefault
  @Relationship(deleteRule: .nullify, inverse: \ChatThread.agent)
  public var threads: [ChatThread] = []
  public init(name: String, runtime: RuntimeKind) {
    id = UUID()
    self.name = name
    self.runtime = runtime
    if runtime == .local { model = RuntimeCapabilities.localModel.id }
  }
  public var avatarStyle: AvatarStyle { AvatarStyle.resolve(name: name, shape: avatarShape, color: avatarColor) }
  public func modelSelection(for harness: RuntimeKind) -> HarnessModelSelection {
    if harness == runtime { return .init(model: model, effort: effort) }
    return savedHarnessModels[harness.rawValue] ?? .init()
  }
  func rememberModelSelection() {
    var saved = savedHarnessModels
    saved[runtime.rawValue] = .init(model: model, effort: effort)
    inactiveHarnessModels = StoredJSON.encode(saved)
  }
  private var savedHarnessModels: [String: HarnessModelSelection] {
    StoredJSON.decode(inactiveHarnessModels) ?? [:]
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

/// Memoize derived values without dispatching every model dependency to the view.
final class ModelReadCache<Value>: Observable, @unchecked Sendable {
  private let registrar = ObservationRegistrar()
  private let revision = Mutex(0)
  private var cached: (revision: Int, value: Value)?
  private var signal: Int { 0 }
  @MainActor func read(_ compute: () -> Value) -> Value {
    registrar.access(self, keyPath: \.signal)
    let current = revision.withLock { $0 }
    if let cached, cached.revision == current { return cached.value }
    let value = withObservationTracking(compute) { [weak self] in self?.invalidate() }
    cached = (current, value)
    return value
  }
  func invalidate() {
    registrar.withMutation(of: self, keyPath: \.signal) {
      revision.withLock { $0 &+= 1 }
    }
  }
}

@Model public final class ChatThread {
  @Attribute(.unique) public var id: UUID
  public var title: String
  public var kind: ThreadKind
  public var createdAt: Date
  public var updatedAt: Date
  public var archived: Bool = false
  public var hasUnreadTaskUpdate: Bool?
  public var hasUnreadTaskFailure: Bool?
  /// The first unread foreground reply. Nil also keeps existing histories read.
  public var firstUnreadReplySequence: Int?
  var savedTasksData: Data?
  public var savedTasks: [BotTask] {
    get { StoredJSON.decode(savedTasksData) ?? [] }
    set { savedTasksData = StoredJSON.encode(newValue) }
  }
  @Relationship(deleteRule: .cascade, inverse: \RoomMember.room)
  public var members: [RoomMember] = []
  public var draft: String = ""
  public var workingDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
  public var contextKey: String?
  public var contextCursor: Int = -1
  public var sessionRuntime: String?
  public var cliSessionID: String?
  /// Per-runtime CLI sessions. Switching away parks the current one here.
  public var runtimeSessionsData: Data?
  public var binaryPath: String = ""
  var inactiveHarnessBinaries: Data?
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
  public func binaryPath(for harness: RuntimeKind) -> String {
    if harness == agent?.runtime { return binaryPath }
    return savedHarnessBinaries[harness.rawValue] ?? ""
  }
  func rememberBinaryPath(for harness: RuntimeKind) {
    var saved = savedHarnessBinaries
    saved[harness.rawValue] = binaryPath.isEmpty ? nil : binaryPath
    inactiveHarnessBinaries = StoredJSON.encode(saved)
  }
  private var savedHarnessBinaries: [String: String] { StoredJSON.decode(inactiveHarnessBinaries) ?? [:] }
  @Transient private var previewCache = ModelReadCache<String>()
  @MainActor public var preview: String {
    previewCache.read {
      // Track relationship edits without faulting or sorting its entire history.
      _$observationRegistrar.access(self, keyPath: \.messages)
      _ = updatedAt // Also catches edits that affect transcript ordering.
      func preview(of message: Message) -> String? {
        guard !message.hidden, !(message.isWorkerTask && message.run?.status == .running) else { return nil }
        let plain = ReplyMarkdown.preview(message.displayReplyText)
        return plain.isEmpty ? nil : plain
      }
      if let modelContext, !modelContext.hasChanges {
        let id = self.id
        var batch = FetchDescriptor<Message>(predicate: #Predicate { $0.thread?.id == id },
          sortBy: [SortDescriptor(\.sequence, order: .reverse)])
        batch.fetchLimit = 1
        batch.includePendingChanges = false
        while let page = try? modelContext.fetch(batch) {
          if let plain = page.lazy.compactMap(preview(of:)).first { return plain }
          if page.count < (batch.fetchLimit ?? 1) { return "开始聊天" }
          batch.fetchOffset = (batch.fetchOffset ?? 0) + page.count
          batch.fetchLimit = 16
        }
      }
      return orderedMessages.reversed().lazy.compactMap(preview(of:)).first ?? "开始聊天"
    }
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
  public var senderModel: String? = nil
  public var senderRuntime: String?
  public var senderAgentID: UUID?
  /// Persist on both sides of a local turn, even if the bot later changes runtime.
  var isLocalChat: Bool { senderRuntime == RuntimeKind.local.rawValue }
  public var isTranscriptReply: Bool {
    role == .assistant && !hidden && !isWorkerTask && run?.isDemo != true
      && (text.contains { !$0.isWhitespace } || !attachments.isEmpty || run?.errorMessage != nil)
  }
  public var thinking: String = ""
  public var isProactive: Bool = false
  public var scheduleRaw: String = ""
  public var replyToID: UUID?
  public var dispatchedTask: String?
  public var savedTaskID: UUID?
  public var reaction: String?
  var artifactsData: Data?
  public var artifacts: [ConversationArtifact] {
    get { StoredJSON.decode(artifactsData) ?? [] }
    set { artifactsData = StoredJSON.encode(newValue) }
  }
  public var hasRejectedArtifacts: Bool?
  public var delivery: MessageDelivery?
  /// The exact recipients and configurations selected when a room input was queued.
  var roomDispatchData: Data?
  public var sourceMessageIDs: [UUID]?
  public var previousWorkerID: UUID?
  /// Read at startup to retire unapproved tasks persisted by older releases.
  var requiresWorkerConfirmation: Bool?
  public var kindRaw: String?
  public var crossOriginThreadID: UUID?
  public var crossOriginMessageID: UUID?
  var isGuestReply: Bool { crossOriginMessageID != nil }
  @Relationship(deleteRule: .cascade, inverse: \Attachment.message)
  public var attachments: [Attachment] = []
  public var thread: ChatThread?
  @Relationship(deleteRule: .cascade, inverse: \Run.message)
  public var run: Run?
  public init(role: MessageRole, text: String, sequence: Int, at: Date = .now) {
    id = UUID()
    self.role = role
    self.text = text
    self.sequence = sequence
    createdAt = at
  }
  public var quotedMessage: Message? {
    guard let replyToID else { return nil }
    return thread?.messages.first { $0.id == replyToID }
  }
  public var kind: MessageKind {
    get {
      if let kindRaw, let parsed = MessageKind(rawValue: kindRaw) { return parsed }
      if dispatchedTask != nil { return .workerTask }
      return .chat
    }
    set { kindRaw = newValue.rawValue }
  }
  public var isWorkerTask: Bool { kind == .workerTask }
  public var isInFlightWorker: Bool { isWorkerTask && (run == nil || run?.status == .running) }
  public var displayReplyText: String {
    // Side-turn text holds the final line shown in the transcript.
    if !scheduleRaw.isEmpty { return Self.collapseRepeatedSpeech(text) }
    if isWorkerTask && run?.status == .completed {
      let trimmed = workerCompletionText.trimmingCharacters(in: .newlines)
      let body = trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : trimmed
      return Self.collapseRepeatedSpeech(body)
    }
    return Self.collapseRepeatedSpeech(text)
  }
  public static func collapseRepeatedSpeech(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count >= 40 else { return text }
    let lines = trimmed.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    if lines.count >= 2, Set(lines).count == 1 { return String(lines[0]) }
    // Detect exact tiling even when copies have no newline between them.
    let count = trimmed.count
    let maxUnit = min(count / 2, 400)
    guard maxUnit >= 20 else { return text }
    // Try the largest copy count first to find the smallest repeated unit.
    let maxCopies = min(count / 20, 64)
    for copies in stride(from: maxCopies, through: 2, by: -1) {
      guard count % copies == 0 else { continue }
      let len = count / copies
      guard len <= maxUnit else { continue }
      let unit = String(trimmed.prefix(len))
      if String(repeating: unit, count: copies) == trimmed {
        return unit.trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    return text
  }
  public var quotePreviewText: String {
    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
    if let dispatchedTask,
      !dispatchedTask.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return dispatchedTask
    }
    if let error = run?.errorMessage,
      !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return error
    }
    return ""
  }
  public var workerCompletionText: String {
    guard let run, run.segments.contains(where: { $0.kind == .text }) else { return text }
    return bubbles.last(where: {
      !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    })?.text ?? ""
  }
  public var orderedAttachments: [Attachment] {
    attachments.sorted { $0.createdAt < $1.createdAt }
  }
  public var traceRows: [TraceRow] {
    guard let run else { return [] }
    if !run.segments.isEmpty {
      let ordered = run.orderedSegments
      // Show an empty reasoning row only while the runtime can still fill it.
      let liveThinkingID = run.status == .running ? ordered.last?.id : nil
      return ordered.compactMap { segment in
        traceRow(segment, liveThinkingID: liveThinkingID)
      }
    }
    let legacyThinking: [TraceRow] = thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? [] : [.thinking(id: id, text: thinking, isLegacy: true)]
    return legacyThinking + run.orderedSteps.map { toolRow($0, id: $0.id) }
  }

  private func toolRow(_ step: ToolStep, id: UUID) -> TraceRow {
    .tool(id: id, stepID: step.id, name: step.name, summary: step.summary, outcome: step.outcome,
      duration: step.duration, durationSource: step.durationSource, result: step.result, callID: step.callID)
  }
  private func traceRow(_ segment: TraceSegment, liveThinkingID: UUID?) -> TraceRow? {
    switch segment.kind {
    case .thinking:
      let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty || segment.id == liveThinkingID else { return nil }
      return .thinking(id: segment.id, text: segment.text, isLegacy: false)
    case .tool:
      guard let step = segment.step else { return nil }
      return toolRow(step, id: segment.id)
    case .text:
      return nil
    }
  }
  public var bubbles: [ReplyBubble] {
    var seconds = 0.0
    if !scheduleRaw.isEmpty {
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return [] }
      return [ReplyBubble(id: id, text: Self.collapseRepeatedSpeech(text), rows: [])]
    }
    guard let run, run.segments.contains(where: { $0.kind == .text }) else {
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return [] }
      for segment in run?.segments ?? [] where segment.kind == .thinking {
        seconds += max(0, segment.duration ?? 0)
      }
      return [ReplyBubble(id: id, text: Self.collapseRepeatedSpeech(text), rows: traceRows,
        thinkingDuration: seconds > 0 ? seconds : nil)]
    }
    let ordered = run.orderedSegments
    let liveThinkingID = run.status == .running ? ordered.last?.id : nil
    var bubbles: [ReplyBubble] = []
    var pendingRows: [TraceRow] = []
    var openID: UUID?
    var openText = ""
    var openRows: [TraceRow] = []
    for segment in ordered {
      switch segment.kind {
      case .text:
        if openID == nil {
          openID = segment.id
          openText = segment.text
          openRows = pendingRows
          pendingRows = []
        } else { openText += segment.text }
      case .thinking:
        seconds += max(0, segment.duration ?? 0)
        guard let row = traceRow(segment, liveThinkingID: liveThinkingID) else { continue }
        if openID == nil { pendingRows.append(row) } else { openRows.append(row) }
      case .tool:
        // A tool call ends the spoken stretch it followed.
        closeBubble(&bubbles, openID: &openID, openText: &openText, openRows: &openRows, seconds: &seconds)
        if let row = traceRow(segment, liveThinkingID: liveThinkingID) { pendingRows.append(row) }
      }
    }
    closeBubble(&bubbles, openID: &openID, openText: &openText, openRows: &openRows, seconds: &seconds)
    // Rows after the last bubble are work in progress: they belong under the tail.
    if !pendingRows.isEmpty || seconds > 0 {
      if let last = bubbles.last {
        bubbles[bubbles.count - 1] = ReplyBubble(
          id: last.id, text: last.text, rows: last.rows + pendingRows,
          thinkingDuration: seconds > 0 ? (last.thinkingDuration ?? 0) + seconds : last.thinkingDuration)
      } else { bubbles.append(ReplyBubble(id: id, text: "", rows: pendingRows, thinkingDuration: seconds > 0 ? seconds : nil)) }
    }
    // Same spoken line after every tool (a repeated intro) collapses into one.
    var collapsed: [ReplyBubble] = []
    for bubble in bubbles {
      let text = bubble.text.trimmingCharacters(in: .whitespacesAndNewlines)
      if let last = collapsed.last,
        !text.isEmpty,
        last.text.trimmingCharacters(in: .whitespacesAndNewlines) == text {
        collapsed[collapsed.count - 1] = ReplyBubble(
          id: last.id, text: last.text, rows: last.rows + bubble.rows,
          thinkingDuration: bubble.thinkingDuration.map { (last.thinkingDuration ?? 0) + $0 } ?? last.thinkingDuration)
      } else { collapsed.append(bubble) }
    }
    return collapsed
  }

  private func closeBubble(_ bubbles: inout [ReplyBubble], openID: inout UUID?, openText: inout String,
    openRows: inout [TraceRow], seconds: inout Double) {
    guard let id = openID else { return }
    if !openText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      bubbles.append(ReplyBubble(id: id, text: Self.collapseRepeatedSpeech(openText), rows: openRows,
        thinkingDuration: seconds > 0 ? seconds : nil))
      seconds = 0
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
  var handoffDeliveryData: Data?
  var workerReportTargets: Data?
  /// Static samples from early stores are still labeled in the transcript.
  public var isDemo: Bool
  public var message: Message?
  @Relationship(deleteRule: .cascade, inverse: \ToolStep.run)
  public var steps: [ToolStep] = []
  @Relationship(deleteRule: .cascade, inverse: \TraceSegment.run)
  public var segments: [TraceSegment] = []
  public init(status: RunStatus, duration: Double = 0) {
    id = UUID()
    self.status = status
    self.duration = duration
    isDemo = false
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
  public init(callID: String, name: String, summary: String, result: String? = nil,
    duration: Double, sequence: Int) {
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
  public var isImage: Bool { mimeType.hasPrefix("image/") }
  public var url: URL { AttachmentStore.root.appending(path: relativePath) }
}
