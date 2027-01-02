import Foundation

public struct WorkspaceCursor: Codable, Equatable, Sendable, Hashable, Comparable {
  public var revision: UInt64
  public init(revision: UInt64 = 0) { self.revision = revision }
  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.revision < rhs.revision }
}

public struct WorkspaceAgent: Identifiable, Equatable, Sendable, Codable {
  public var id: UUID
  public var name: String
  public var model: String
  public var effort: String
  public var about: String
  public var domain: String
  public var defaultWorkdir: String
  public var runtime: RuntimeKind
  public var avatarShape: String
  public var avatarColor: String
  public var botThreadID: UUID?
  public var proactiveMinutes: Int
  public var enabled: Bool
  public var permissionMode: String
  public var harnessModels: [String: HarnessModelSelection]

  public init(
    id: UUID, name: String, model: String, effort: String, about: String, domain: String,
    defaultWorkdir: String, runtime: RuntimeKind, avatarShape: String, avatarColor: String,
    botThreadID: UUID?, proactiveMinutes: Int, enabled: Bool, permissionMode: String,
    harnessModels: [String: HarnessModelSelection]
  ) {
    self.id = id
    self.name = name
    self.model = model
    self.effort = effort
    self.about = about
    self.domain = domain
    self.defaultWorkdir = defaultWorkdir
    self.runtime = runtime
    self.avatarShape = avatarShape
    self.avatarColor = avatarColor
    self.botThreadID = botThreadID
    self.proactiveMinutes = proactiveMinutes
    self.enabled = enabled
    self.permissionMode = permissionMode
    self.harnessModels = harnessModels
  }

  public var avatarStyle: AvatarStyle {
    AvatarStyle.resolve(name: name, shape: avatarShape, color: avatarColor)
  }

  public func modelSelection(for harness: RuntimeKind) -> HarnessModelSelection {
    if harness == runtime { return .init(model: model, effort: effort) }
    return harnessModels[harness.rawValue] ?? .init()
  }
}

public struct WorkspaceMember: Identifiable, Equatable, Sendable, Codable {
  public var id: UUID
  public var agentID: UUID?
  public var position: Int

  public init(id: UUID, agentID: UUID?, position: Int) {
    self.id = id
    self.agentID = agentID
    self.position = position
  }
}

public struct WorkspaceAttachment: Identifiable, Equatable, Sendable, Codable {
  public var id: UUID
  public var filename: String
  public var mimeType: String
  public var relativePath: String
  public var byteCount: Int
  public var createdAt: Date
  /// Available only while the optimistic row has no file on disk.
  public var previewData: Data? = nil
  public var isImage: Bool { mimeType.hasPrefix("image/") }
  public var url: URL { AttachmentStore.root.appending(path: relativePath) }
}

public struct WorkspaceToolStep: Identifiable, Equatable, Sendable, Codable {
  public var id: UUID
  public var callID: String
  public var name: String
  public var summary: String
  public var result: String?
  public var duration: Double
  public var outcome: ToolOutcome
}

public struct WorkspaceRun: Identifiable, Equatable, Sendable, Codable {
  public var id: UUID
  public var errorMessage: String?
  public var status: RunStatus
  public var duration: Double
  public var cliSessionID: String?
  public var isDemo: Bool
  public var steps: [WorkspaceToolStep]
}

public enum WorkspaceTraceRow: Identifiable, Equatable, Sendable, Codable {
  case thinking(id: UUID, text: String, isLegacy: Bool)
  case tool(id: UUID, stepID: UUID, name: String, summary: String, outcome: ToolOutcome,
    duration: Double, durationSource: String?, result: String?, callID: String)

  public var id: UUID {
    switch self {
    case .thinking(let id, _, _), .tool(let id, _, _, _, _, _, _, _, _): return id
    }
  }

  public var traceRow: TraceRow {
    switch self {
    case .thinking(let id, let text, let isLegacy):
      return .thinking(id: id, text: text, isLegacy: isLegacy)
    case .tool(let id, let stepID, let name, let summary, let outcome, let duration,
      let durationSource, let result, let callID):
      return .tool(id: id, stepID: stepID, name: name, summary: summary, outcome: outcome,
        duration: duration, durationSource: durationSource, result: result, callID: callID)
    }
  }

  public init(_ row: TraceRow) {
    switch row {
    case .thinking(let id, let text, let isLegacy):
      self = .thinking(id: id, text: text, isLegacy: isLegacy)
    case .tool(let id, let stepID, let name, let summary, let outcome, let duration,
      let durationSource, let result, let callID):
      self = .tool(id: id, stepID: stepID, name: name, summary: summary, outcome: outcome,
        duration: duration, durationSource: durationSource, result: result, callID: callID)
    }
  }
}

public struct WorkspaceBubble: Identifiable, Equatable, Sendable, Codable {
  public var id: UUID
  public var text: String
  public var rows: [WorkspaceTraceRow]
  public var thinkingDuration: Double? = nil
  public var replyBubble: ReplyBubble {
    ReplyBubble(id: id, text: text, rows: rows.map(\.traceRow), thinkingDuration: thinkingDuration)
  }
}

public struct WorkspaceQuotedMessage: Equatable, Sendable, Codable {
  public var id: UUID
  public var quotePreviewText: String
  public var senderName: String?
  public var isWorkerTask: Bool
  public var role: MessageRole
}

public struct WorkspaceMessage: Identifiable, Equatable, Sendable, Codable {
  public var id: UUID
  public var role: MessageRole
  public var text: String
  public var sequence: Int
  public var createdAt: Date
  public var hidden: Bool
  public var senderName: String?
  public var senderRuntime: String?
  public var senderModel: String? = nil
  public var senderAgentID: UUID?
  public var thinking: String
  public var isProactive: Bool
  public var replyToID: UUID?
  public var dispatchedTask: String?
  public var savedTaskID: UUID?
  public var reaction: String?
  public var artifacts: [ConversationArtifact]
  public var hasRejectedArtifacts: Bool?
  public var delivery: MessageDelivery?
  public var sourceMessageIDs: [UUID]?
  public var previousWorkerID: UUID?
  public var kind: MessageKind
  public var attachments: [WorkspaceAttachment]
  public var run: WorkspaceRun?
  public var displayReplyText: String
  public var quotePreviewText: String
  public var isTranscriptReply: Bool
  public var bubbles: [WorkspaceBubble]
  public var traceRows: [WorkspaceTraceRow]
  public var quotedMessage: WorkspaceQuotedMessage?
  public var delegationStatus: DelegationStatus? = nil

  public var isWorkerTask: Bool { kind == .workerTask }
  public var isInFlightWorker: Bool { isWorkerTask && (run == nil || run?.status == .running) }
  public var isActiveBackgroundJob: Bool {
    isWorkerTask && (isInFlightWorker || delegationStatus == .paused || delegationStatus == .waiting)
  }
  public var orderedAttachments: [WorkspaceAttachment] {
    attachments.sorted { $0.createdAt < $1.createdAt }
  }
  public var liveBubbles: [ReplyBubble] { bubbles.map(\.replyBubble) }
  public var liveTraceRows: [TraceRow] { traceRows.map(\.traceRow) }

  /// Short-circuit on cheap scalar fields and UTF-8 counts before deep value comparisons.
  public static func == (lhs: Self, rhs: Self) -> Bool {
    guard lhs.id == rhs.id,
      lhs.sequence == rhs.sequence,
      lhs.role == rhs.role,
      lhs.kind == rhs.kind,
      lhs.hidden == rhs.hidden,
      lhs.reaction == rhs.reaction,
      lhs.delivery == rhs.delivery,
      lhs.delegationStatus == rhs.delegationStatus,
      lhs.run?.status == rhs.run?.status,
      lhs.run?.duration == rhs.run?.duration,
      lhs.text.utf8.count == rhs.text.utf8.count,
      lhs.thinking.utf8.count == rhs.thinking.utf8.count,
      lhs.bubbles.count == rhs.bubbles.count,
      lhs.traceRows.count == rhs.traceRows.count,
      lhs.attachments.count == rhs.attachments.count
    else { return false }
    return lhs.createdAt == rhs.createdAt
      && lhs.senderName == rhs.senderName
      && lhs.senderRuntime == rhs.senderRuntime
      && lhs.senderModel == rhs.senderModel
      && lhs.senderAgentID == rhs.senderAgentID
      && lhs.isProactive == rhs.isProactive
      && lhs.replyToID == rhs.replyToID
      && lhs.dispatchedTask == rhs.dispatchedTask
      && lhs.savedTaskID == rhs.savedTaskID
      && lhs.hasRejectedArtifacts == rhs.hasRejectedArtifacts
      && lhs.sourceMessageIDs == rhs.sourceMessageIDs
      && lhs.previousWorkerID == rhs.previousWorkerID
      && lhs.isTranscriptReply == rhs.isTranscriptReply
      && lhs.run == rhs.run
      && lhs.quotedMessage == rhs.quotedMessage
      && lhs.attachments == rhs.attachments
      && lhs.artifacts == rhs.artifacts
      && lhs.bubbles == rhs.bubbles
      && lhs.traceRows == rhs.traceRows
      && lhs.text == rhs.text
      && lhs.thinking == rhs.thinking
      && lhs.displayReplyText == rhs.displayReplyText
      && lhs.quotePreviewText == rhs.quotePreviewText
  }
}

public struct WorkspaceThread: Identifiable, Equatable, Sendable, Codable {
  public var id: UUID
  public var title: String
  public var kind: ThreadKind
  public var createdAt: Date
  public var updatedAt: Date
  public var archived: Bool
  public var hasUnreadTaskUpdate: Bool?
  public var hasUnreadTaskFailure: Bool?
  public var firstUnreadReplySequence: Int?
  public var savedTasks: [BotTask]
  public var members: [WorkspaceMember]
  public var draft: String
  public var workingDirectory: String
  public var binaryPath: String
  public var agentID: UUID?
  public var preview: String
  public var harnessBinaries: [String: String]
  public var messageCount: Int

  public init(
    id: UUID, title: String, kind: ThreadKind, createdAt: Date, updatedAt: Date, archived: Bool,
    hasUnreadTaskUpdate: Bool?, hasUnreadTaskFailure: Bool?, firstUnreadReplySequence: Int?,
    savedTasks: [BotTask], members: [WorkspaceMember], draft: String, workingDirectory: String,
    binaryPath: String, agentID: UUID?, preview: String, harnessBinaries: [String: String],
    messageCount: Int
  ) {
    self.id = id
    self.title = title
    self.kind = kind
    self.createdAt = createdAt
    self.updatedAt = updatedAt
    self.archived = archived
    self.hasUnreadTaskUpdate = hasUnreadTaskUpdate
    self.hasUnreadTaskFailure = hasUnreadTaskFailure
    self.firstUnreadReplySequence = firstUnreadReplySequence
    self.savedTasks = savedTasks
    self.members = members
    self.draft = draft
    self.workingDirectory = workingDirectory
    self.binaryPath = binaryPath
    self.agentID = agentID
    self.preview = preview
    self.harnessBinaries = harnessBinaries
    self.messageCount = messageCount
  }

  public func binaryPath(for harness: RuntimeKind, agentRuntime: RuntimeKind?) -> String {
    if harness == agentRuntime { return binaryPath }
    return harnessBinaries[harness.rawValue] ?? ""
  }
}

public struct WorkspaceCatalog: Equatable, Sendable, Codable {
  public var cursor: WorkspaceCursor
  public var agents: [WorkspaceAgent]
  public var threads: [WorkspaceThread]
}

public struct WorkspaceConversation: Equatable, Sendable, Codable {
  public var cursor: WorkspaceCursor
  public var thread: WorkspaceThread
  public var messages: [WorkspaceMessage]
}

public enum WorkspaceRosterEntry: Identifiable, Equatable, Sendable, Codable {
  case bot(WorkspaceAgent, WorkspaceThread)
  case thread(WorkspaceThread)

  public var id: UUID { thread.id }
  public var thread: WorkspaceThread {
    switch self {
    case .bot(_, let thread), .thread(let thread): return thread
    }
  }
  public var bot: WorkspaceAgent? {
    switch self {
    case .bot(let bot, _): return bot
    case .thread: return nil
    }
  }
}

public struct WorkspacePendingAttachment: Equatable, Sendable, Codable {
  public var id: UUID
  public var filename: String
  public var mimeType: String
  public var data: Data
  public init(id: UUID = UUID(), filename: String, mimeType: String, data: Data) {
    self.id = id
    self.filename = filename
    self.mimeType = mimeType
    self.data = data
  }
  public init(_ pending: AttachmentStore.Pending) {
    id = pending.id
    filename = pending.filename
    mimeType = pending.mimeType
    data = pending.data
  }
  public var pending: AttachmentStore.Pending {
    AttachmentStore.Pending(filename: filename, mimeType: mimeType, data: data)
  }
  public var isImage: Bool { mimeType.hasPrefix("image/") }
}

public struct WorkspaceDraft: Equatable, Sendable, Codable {
  public var threadID: UUID
  public var text: String
  public var replyToID: UUID?
  public var attachments: [WorkspacePendingAttachment]
  public var pendingCommandID: UUID?
  public init(threadID: UUID, text: String = "", replyToID: UUID? = nil,
    attachments: [WorkspacePendingAttachment] = [], pendingCommandID: UUID? = nil) {
    self.threadID = threadID
    self.text = text
    self.replyToID = replyToID
    self.attachments = attachments
    self.pendingCommandID = pendingCommandID
  }
}

public struct WorkspaceBotSettings: Equatable, Sendable, Codable {
  public var about: String?
  public var defaultWorkdir: String?
  public var proactiveMinutes: Int?
  public var permissionMode: String?
  public var avatarShape: String?
  public var avatarColor: String?
  public init(about: String? = nil, defaultWorkdir: String? = nil, proactiveMinutes: Int? = nil,
    permissionMode: String? = nil, avatarShape: String? = nil, avatarColor: String? = nil) {
    self.about = about
    self.defaultWorkdir = defaultWorkdir
    self.proactiveMinutes = proactiveMinutes
    self.permissionMode = permissionMode
    self.avatarShape = avatarShape
    self.avatarColor = avatarColor
  }
}

public enum WorkspaceCommandBody: Equatable, Sendable, Codable {
  // HostRuntime pattern-matches a five-field send. Keep that shape and the legacy
  // Boolean wire representation for commands without preallocated message IDs.
  public struct SendOptions: Equatable, Sendable, Codable {
    public let preservingDraft: Bool
    public let userMessageID: UUID?
    public let assistantMessageID: UUID?

    fileprivate init(preservingDraft: Bool, userMessageID: UUID?, assistantMessageID: UUID?) {
      self.preservingDraft = preservingDraft
      self.userMessageID = userMessageID
      self.assistantMessageID = assistantMessageID
    }

    private enum CodingKeys: CodingKey { case preservingDraft, userMessageID, assistantMessageID }
    public init(from decoder: Decoder) throws {
      if let flag = try? decoder.singleValueContainer().decode(Bool.self) {
        self.init(preservingDraft: flag, userMessageID: nil, assistantMessageID: nil)
        return
      }
      let values = try decoder.container(keyedBy: CodingKeys.self)
      self.init(preservingDraft: try values.decode(Bool.self, forKey: .preservingDraft),
        userMessageID: try values.decodeIfPresent(UUID.self, forKey: .userMessageID),
        assistantMessageID: try values.decodeIfPresent(UUID.self, forKey: .assistantMessageID))
    }

    public func encode(to encoder: Encoder) throws {
      if userMessageID == nil && assistantMessageID == nil {
        var value = encoder.singleValueContainer()
        try value.encode(preservingDraft)
        return
      }
      var values = encoder.container(keyedBy: CodingKeys.self)
      try values.encode(preservingDraft, forKey: .preservingDraft)
      try values.encodeIfPresent(userMessageID, forKey: .userMessageID)
      try values.encodeIfPresent(assistantMessageID, forKey: .assistantMessageID)
    }
  }

  private enum SendCodingKeys: String, CodingKey {
    case threadID, prompt, attachments, replyTo, options = "preservingDraft"
  }
  case send(threadID: UUID, prompt: String, attachments: [WorkspacePendingAttachment],
    replyTo: UUID?, options: SendOptions)

  public static func send(threadID: UUID, prompt: String, attachments: [WorkspacePendingAttachment],
    replyTo: UUID?, preservingDraft: Bool, userMessageID: UUID? = nil, assistantMessageID: UUID? = nil
  ) -> Self {
    .send(threadID: threadID, prompt: prompt, attachments: attachments, replyTo: replyTo,
      options: SendOptions(preservingDraft: preservingDraft, userMessageID: userMessageID,
        assistantMessageID: assistantMessageID))
  }
  case steer(threadID: UUID, prompt: String)
  case cancelReply(threadID: UUID)
  case archive(threadID: UUID, archived: Bool)
  case renameThread(threadID: UUID, title: String)
  case renameBot(agentID: UUID, name: String)
  case createBot(name: String, runtime: RuntimeKind, workdir: String, shape: String?, color: String?,
    model: String, effort: String)
  case createRoom(title: String, agentIDs: [UUID])
  case updateRoomMembers(threadID: UUID, agentIDs: [UUID], expectedMemberIDs: [UUID])
  case setBotEnabled(agentID: UUID, enabled: Bool)
  case setReaction(messageID: UUID, reaction: String?)
  case updateBot(agentID: UUID, settings: WorkspaceBotSettings)
  case updateThreadComputer(threadID: UUID, workingDirectory: String?, binaryPath: String?)
  case markRepliesRead(threadID: UUID, through: Int)
  case markTaskUpdatesRead(threadID: UUID)
  case recallQueued(threadID: UUID, messageID: UUID)
  case promoteQueued(threadID: UUID, messageID: UUID)
  case deleteQueued(threadID: UUID, messageID: UUID)
  case reorderQueued(threadID: UUID, messageID: UUID, moveUp: Bool)
  case updateQueued(threadID: UUID, messageID: UUID, text: String)
  case freshSession(threadID: UUID)
  case retryReply(threadID: UUID, messageID: UUID)
  case retryWorker(messageID: UUID)
  case stopWorker(messageID: UUID)
  case pauseWorker(messageID: UUID)
  case resumeWorker(messageID: UUID)
  case teachTask(threadID: UUID, editing: UUID?, name: String, prompt: String, dailyMinute: Int?)
  case pauseTask(threadID: UUID, taskID: UUID, paused: Bool)
  case removeTask(threadID: UUID, taskID: UUID)
  case runTask(threadID: UUID, taskID: UUID)
  case selectHarness(threadID: UUID, runtime: RuntimeKind, model: String, effort: String)
  case persistDraft(WorkspaceDraft)
  case syncDraft(threadID: UUID)
  case ensureHomeThread(agentID: UUID)
}

public struct WorkspaceCommand: Equatable, Sendable, Codable, Identifiable {
  public var id: UUID
  public var body: WorkspaceCommandBody
  public init(id: UUID = UUID(), body: WorkspaceCommandBody) {
    self.id = id
    self.body = body
  }
}

public struct WorkspaceCommandResult: Equatable, Sendable, Codable {
  public var commandID: UUID
  public var succeeded: Bool
  public var duplicate: Bool
  public var createdID: UUID?
  public var errorMessage: String?
  public init(commandID: UUID, succeeded: Bool, duplicate: Bool = false, createdID: UUID? = nil,
    errorMessage: String? = nil) {
    self.commandID = commandID
    self.succeeded = succeeded
    self.duplicate = duplicate
    self.createdID = createdID
    self.errorMessage = errorMessage
  }
}

public enum WorkspaceDelta: Equatable, Sendable, Codable {
  case catalog(WorkspaceCatalog)
  case conversation(WorkspaceConversation)
  case draft(WorkspaceDraft)
}

public struct WorkspaceDeltaBatch: Equatable, Sendable, Codable {
  public var from: WorkspaceCursor
  public var to: WorkspaceCursor
  public var gap: Bool
  public var deltas: [WorkspaceDelta]
  public init(from: WorkspaceCursor, to: WorkspaceCursor, gap: Bool, deltas: [WorkspaceDelta]) {
    self.from = from
    self.to = to
    self.gap = gap
    self.deltas = deltas
  }
}

public struct WorkspaceHandoff: Equatable, Sendable, Codable {
  public var cursor: WorkspaceCursor
  public var catalog: WorkspaceCatalog
  public var conversations: [WorkspaceConversation]
  public var drafts: [WorkspaceDraft]
}

public struct WorkspaceSearchMatch: Identifiable, Equatable, Sendable, Codable {
  public var id: UUID
  public var threadID: UUID
  public var title: String
  public var excerpt: String
}

extension NewBotDefaults {
  @MainActor public static func resolve(
    selected: WorkspaceThread?, recent: [WorkspaceThread], agents: [WorkspaceAgent],
    binary: (RuntimeKind) -> String? = { RuntimeDiscovery.find($0) }
  ) -> Self {
    let agentsByID = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })
    func defaults(for thread: WorkspaceThread) -> Self? {
      guard thread.kind == .direct, !thread.archived, let agentID = thread.agentID,
        let bot = agentsByID[agentID], bot.enabled else { return nil }
      if bot.runtime == .local { return Self(runtime: .local, selection: bot.modelSelection(for: .local)) }
      guard availableRuntimes.contains(bot.runtime), let path = binary(bot.runtime) else { return nil }
      if !thread.binaryPath.isEmpty,
        URL(fileURLWithPath: thread.binaryPath).resolvingSymlinksInPath()
          != URL(fileURLWithPath: path).resolvingSymlinksInPath() { return nil }
      return Self(runtime: bot.runtime, selection: bot.modelSelection(for: bot.runtime))
    }
    if let selected, let value = defaults(for: selected) { return value }
    for thread in recent where thread.id != selected?.id {
      if let value = defaults(for: thread) { return value }
    }
    let installed = availableRuntimes.first { binary($0) != nil }
    return Self(runtime: installed ?? .pi, selection: .init())
  }
}
