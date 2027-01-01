import AppKit
import Foundation
import SwiftData
import Synchronization

@MainActor final class WorkspaceRuntime {
  var cursor = WorkspaceCursor()
  var revisions: [(cursor: WorkspaceCursor, deltas: [WorkspaceDelta])] = []
  var applied: [UUID: WorkspaceCommandResult] = [:]
  var appliedOrder: [UUID] = []
  var drafts: [UUID: WorkspaceDraft] = [:]
  var restoredDrafts: Set<UUID> = []
  var lastCatalog: WorkspaceCatalog?
  var lastConversations: [UUID: WorkspaceConversation] = [:]
  var catalogThreadIDs: Set<UUID> = []
  var catalogDirty = true
  var dirtyThreads: Set<UUID> = []
  var fullRebuildThreads: Set<UUID> = []
  var dirtyMessagesByThread: [UUID: Set<UUID>] = [:]
  var messageIndexByThread: [UUID: [UUID: Int]] = [:]
  // Keep live models so a status transition is visible even before the next catalog rebuild.
  var delegationStatusesByThread: [UUID: [UUID: DelegationTask]] = [:]
  #if DEBUG
  var delegationFetchCount = 0
  var messageSnapshotCount = 0
  #endif
  var watchedThreadIDs: Set<UUID> = []
  var messageSnapshotCache: [UUID: (key: MessageSnapshotKey, value: WorkspaceMessage)] = [:]
  var estimatedUsageCache: [UUID: ThreadTokenStats] = [:]
  var journalDirty = false
  private var pendingJournalTask: Task<Void, Never>?
  private let journalGeneration = Mutex<UInt64>(0)
  static let journalQueue = DispatchQueue(label: "com.gofenix.Grollia.workspace-journal", qos: .utility)
  let journalURL: URL?
  static let revisionLimit = 64
  static let appliedLimit = 512

  init(store: SessionStore) {
    if let configuration = store.context.container.configurations.first,
      !configuration.isStoredInMemoryOnly {
      journalURL = configuration.url.appendingPathExtension("workspace-journal")
    } else {
      journalURL = nil
    }
    loadJournal()
  }

  func loadJournal() {
    guard let journalURL, let data = try? Data(contentsOf: journalURL),
      let journal = try? JSONDecoder().decode(WorkspaceJournal.self, from: data)
    else { return }
    appliedOrder = journal.appliedCommandIDs
    for id in journal.appliedCommandIDs {
      applied[id] = journal.results[id.uuidString]
        ?? WorkspaceCommandResult(commandID: id, succeeded: true, duplicate: true)
    }
    drafts = Dictionary(uniqueKeysWithValues: journal.drafts.map { ($0.threadID, $0) })
  }

  func makeJournalSnapshot() -> WorkspaceJournal {
    WorkspaceJournal(
      appliedCommandIDs: appliedOrder,
      results: Dictionary(uniqueKeysWithValues: appliedOrder.compactMap { id in
        applied[id].map { (id.uuidString, $0) }
      }),
      drafts: Array(drafts.values))
  }

  func saveJournal(debounced: Bool = false) {
    guard let journalURL else { return }
    pendingJournalTask?.cancel()
    journalDirty = debounced
    if debounced {
      pendingJournalTask = Task { @MainActor [weak self] in
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        self?.flushPendingJournalIfNeeded()
      }
      return
    }
    pendingJournalTask = nil
    let journal = makeJournalSnapshot()
    let generation = journalGeneration.withLock { $0 &+= 1; return $0 }
    Self.journalQueue.async { [self] in
      guard journalGeneration.withLock({ $0 == generation }),
        let data = try? JSONEncoder().encode(journal) else { return }
      try? FileManager.default.createDirectory(
        at: journalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      guard journalGeneration.withLock({ $0 == generation }) else { return }
      try? data.write(to: journalURL, options: .atomic)
    }
  }

  func flushPendingJournalIfNeeded(blocking: Bool = false) {
    if journalDirty { saveJournal() }
    // Also drain immediate writes that are queued but no longer marked dirty.
    if blocking, journalURL != nil { Self.journalQueue.sync {} }
  }

  func remember(_ result: WorkspaceCommandResult) {
    if applied[result.commandID] == nil { appliedOrder.append(result.commandID) }
    applied[result.commandID] = result
    if appliedOrder.count > Self.appliedLimit {
      let drop = appliedOrder.prefix(appliedOrder.count - Self.appliedLimit)
      for id in drop { applied.removeValue(forKey: id) }
      appliedOrder.removeFirst(appliedOrder.count - Self.appliedLimit)
    }
    saveJournal(debounced: true)
  }

  func record(deltas: [WorkspaceDelta]) {
    cursor.revision &+= 1
    let stamped = deltas.map { delta -> WorkspaceDelta in
      switch delta {
      case .conversation(var value):
        value.cursor = cursor
        return .conversation(value)
      case .catalog(var value):
        value.cursor = cursor
        return .catalog(value)
      case .draft: return delta
      }
    }
    revisions.append((cursor, stamped))
    if revisions.count > Self.revisionLimit {
      revisions.removeFirst(revisions.count - Self.revisionLimit)
    }
  }
}

struct ThreadTokenStats {
  private struct MessageStats {
    var quarters = 0
    var trailing = 0

    mutating func append(_ scalars: String.UnicodeScalarView.SubSequence) {
      for scalar in scalars {
        let cost = scalar.isASCII ? 1 : 4
        if CharacterSet.whitespacesAndNewlines.contains(scalar) {
          if quarters > 0 { trailing += cost }
        } else {
          quarters += trailing + cost
          trailing = 0
        }
      }
    }
  }

  private static func hasBytePrefix(_ text: String, _ prefix: String) -> Bool {
    guard !prefix.isEmpty else { return true }
    guard text.utf8.count >= prefix.utf8.count else { return false }
    var text = text, prefix = prefix
    return text.withUTF8 { bytes in
      prefix.withUTF8 { head in
        memcmp(bytes.baseAddress!, head.baseAddress!, head.count) == 0
      }
    }
  }

  private var messages: [UUID: MessageStats] = [:]
  private(set) var quarters = 0

  mutating func update(_ next: WorkspaceMessage, replacing old: WorkspaceMessage? = nil) {
    let previous = messages[next.id]
    quarters -= previous?.quarters ?? 0
    guard !next.hidden, !next.isInFlightWorker else {
      messages.removeValue(forKey: next.id)
      return
    }
    var stats = MessageStats()
    var start = next.text.startIndex
    // A replacement can grow too. Verify bytes exactly, even for canonically
    // equivalent spellings, then count only the newly appended scalars.
    if let previous, let old, Self.hasBytePrefix(next.text, old.text) {
      stats = previous
      start = next.text.utf8.index(start, offsetBy: old.text.utf8.count)
    }
    stats.append(next.text.unicodeScalars[start...])
    messages[next.id] = stats
    quarters += stats.quarters
  }
}

struct MessageSnapshotKey: Equatable {
  let role: MessageRole
  let sequence: Int
  let hidden: Bool
  let senderName: String?
  let senderRuntime: String?
  let senderModel: String?
  let senderAgentID: UUID?
  let isProactive: Bool
  let replyToID: UUID?
  let dispatchedTask: String?
  let savedTaskID: UUID?
  let reaction: String?
  let artifactsByteCount: Int
  let hasRejectedArtifacts: Bool?
  let delivery: MessageDelivery?
  let sourceMessageIDs: [UUID]?
  let previousWorkerID: UUID?
  let kind: MessageKind
  let attachmentsCount: Int
  let runID: UUID?
  let runStatus: RunStatus?
  let runErrorMessage: String?
  let runDuration: Double?
  let runCLISessionID: String?
  let runIsDemo: Bool?
  let runStepsCount: Int
  let runSegmentsCount: Int
  let quotedID: UUID?
  let quotedSenderName: String?
  let quotedIsWorkerTask: Bool?
  let quotedRole: MessageRole?
  let delegationStatus: DelegationStatus?
}

struct WorkspaceJournal: Codable, Sendable {
  var appliedCommandIDs: [UUID]
  var results: [String: WorkspaceCommandResult]
  var drafts: [WorkspaceDraft]
}

@MainActor enum WorkspaceRuntimeRegistry {
  private struct Entry {
    weak var store: SessionStore?
    var runtime: WorkspaceRuntime
  }
  private static var runtimes: [ObjectIdentifier: Entry] = [:]
  static func runtime(for store: SessionStore) -> WorkspaceRuntime {
    let key = ObjectIdentifier(store)
    if let existing = runtimes[key], existing.store === store { return existing.runtime }
    let created = WorkspaceRuntime(store: store)
    runtimes[key] = Entry(store: store, runtime: created)
    return created
  }
  static func existing(for store: SessionStore) -> WorkspaceRuntime? {
    let key = ObjectIdentifier(store)
    guard let existing = runtimes[key], existing.store === store else { return nil }
    return existing.runtime
  }
}

extension SessionStore {
  var workspaceRuntime: WorkspaceRuntime { WorkspaceRuntimeRegistry.runtime(for: self) }

  public var workspaceCursor: WorkspaceCursor { workspaceRuntime.cursor }

  public func workspaceCatalog() -> WorkspaceCatalog {
    refreshWorkspaceIfNeeded()
    return workspaceRuntime.lastCatalog ?? WorkspaceCatalog(
      cursor: workspaceRuntime.cursor, agents: [], threads: [])
  }

  public func workspaceConversation(_ threadID: UUID) -> WorkspaceConversation? {
    refreshWorkspaceIfNeeded()
    if let cached = workspaceRuntime.lastConversations[threadID] { return cached }
    guard let conversation = buildConversation(threadID) else { return nil }
    workspaceRuntime.lastConversations[threadID] = conversation
    return conversation
  }

  public func workspaceDeltas(since cursor: WorkspaceCursor) -> WorkspaceDeltaBatch {
    refreshWorkspaceIfNeeded()
    let current = workspaceRuntime.cursor
    if cursor == current {
      return WorkspaceDeltaBatch(from: cursor, to: current, gap: false, deltas: [])
    }
    if cursor > current {
      return WorkspaceDeltaBatch(from: cursor, to: current, gap: true, deltas: [])
    }
    guard let first = workspaceRuntime.revisions.first else {
      return WorkspaceDeltaBatch(from: cursor, to: current, gap: true, deltas: [])
    }
    if cursor.revision + 1 < first.cursor.revision {
      return WorkspaceDeltaBatch(from: cursor, to: current, gap: true, deltas: [])
    }
    let deltas = workspaceRuntime.revisions
      .filter { $0.cursor > cursor }
      .flatMap(\.deltas)
    if deltas.isEmpty && cursor < current {
      return WorkspaceDeltaBatch(from: cursor, to: current, gap: true, deltas: [])
    }
    return WorkspaceDeltaBatch(from: cursor, to: current, gap: false, deltas: deltas)
  }

  public func workspaceHandoff(threadIDs: [UUID]? = nil) -> WorkspaceHandoff {
    let catalog = workspaceCatalog()
    let ids = threadIDs ?? catalog.threads.map(\.id)
    return WorkspaceHandoff(
      cursor: catalog.cursor,
      catalog: catalog,
      conversations: ids.compactMap { workspaceConversation($0) },
      drafts: Array(workspaceRuntime.drafts.values))
  }

  public func encodeWorkspaceHandoff(threadIDs: [UUID]? = nil) throws -> Data {
    try JSONEncoder().encode(workspaceHandoff(threadIDs: threadIDs))
  }

  public func applyWorkspaceHandoff(_ data: Data) throws -> WorkspaceHandoff {
    try JSONDecoder().decode(WorkspaceHandoff.self, from: data)
  }

  public func workspaceSearch(query: String, archived: Bool, limit: Int = 40) -> [WorkspaceSearchMatch]? {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }
    var descriptor = FetchDescriptor<Message>(
      predicate: #Predicate<Message> {
        !$0.hidden && $0.thread?.archived == archived && $0.text.localizedStandardContains(trimmed)
      },
      sortBy: [SortDescriptor(\Message.createdAt, order: .reverse)])
    descriptor.fetchLimit = 80
    guard let messages = try? context.fetch(descriptor) else { return nil }
    return Array(messages.lazy.compactMap { message -> WorkspaceSearchMatch? in
      guard let thread = message.thread, !message.isInFlightWorker else { return nil }
      return WorkspaceSearchMatch(
        id: message.id, threadID: thread.id, title: thread.title,
        excerpt: self.workspaceSearchExcerpt(message.text, query: trimmed))
    }.prefix(limit))
  }

  public func workspaceRoster(archived: Bool) -> [WorkspaceRosterEntry] {
    let catalog = workspaceCatalog()
    let claimed = Dictionary(
      uniqueKeysWithValues: catalog.agents.compactMap { bot in bot.botThreadID.map { ($0, bot) } })
    return catalog.threads.filter { $0.archived == archived }
      .compactMap { thread in
        let bot = claimed[thread.id]
        if !archived, bot?.enabled == false { return nil }
        return bot.map { WorkspaceRosterEntry.bot($0, thread) } ?? .thread(thread)
      }
      .sorted { $0.thread.updatedAt > $1.thread.updatedAt }
  }

  public func workspaceAgent(_ id: UUID) -> WorkspaceAgent? {
    workspaceCatalog().agents.first { $0.id == id }
  }

  public func workspaceThread(_ id: UUID) -> WorkspaceThread? {
    workspaceCatalog().threads.first { $0.id == id }
  }

  public func workspaceComposerDraft(in threadID: UUID) -> ComposerDraftContent {
    if let existing = composerDrafts[threadID], workspaceRuntime.restoredDrafts.contains(threadID) {
      return existing
    }
    guard let thread = fetchThread(threadID) else { return ComposerDraftContent() }
    let draft = composerDraft(in: thread)
    let runtime = workspaceRuntime
    if runtime.restoredDrafts.insert(threadID).inserted, let saved = runtime.drafts[threadID] {
      if draft.text.isEmpty, !saved.text.isEmpty { draft.text = saved.text }
      if draft.attachments.isEmpty {
        draft.attachments = saved.attachments.map(\.pending)
      }
      if draft.replyToID == nil { draft.replyToID = saved.replyToID }
    }
    return draft
  }

  public func persistWorkspaceDraft(
    in threadID: UUID, pendingCommandID: UUID? = nil, debounced: Bool = false
  ) {
    let draft: ComposerDraftContent
    if let existing = composerDrafts[threadID] {
      draft = existing
    } else if let thread = fetchThread(threadID) {
      draft = composerDraft(in: thread)
    } else {
      return
    }
    workspaceRuntime.drafts[threadID] = WorkspaceDraft(
      threadID: threadID, text: draft.text, replyToID: draft.replyToID,
      attachments: draft.attachments.map(WorkspacePendingAttachment.init),
      pendingCommandID: pendingCommandID ?? workspaceRuntime.drafts[threadID]?.pendingCommandID)
    workspaceRuntime.saveJournal(debounced: debounced)
  }

  public func workspaceDraft(_ threadID: UUID) -> WorkspaceDraft? {
    workspaceRuntime.drafts[threadID]
  }

  public func workspaceActivity(forThread threadID: UUID) -> LiveActivity? {
    ensureLiveIndexBootstrapped()
    guard let state = liveByThread[threadID], let latest = state.latest,
      let base = state.activity.read({ state.latest.flatMap { self.baseActivity(for: $0.reply) } })
    else { return nil }
    let adapter = latest.isWorker || latest.reply.isGuestReply
      ? workerAdapters[latest.reply.id] : active[threadID]
    return withPermissionStatus(base, adapter: adapter)
  }

  public func workspaceActivity(forMessage messageID: UUID) -> LiveActivity? {
    ensureLiveIndexBootstrapped()
    guard let message = activeReplyByID[messageID] else { return nil }
    return activity(for: message)
  }

  public func workspaceIsBusy(_ threadID: UUID) -> Bool {
    if groupTasks[threadID] != nil || started[threadID] != nil { return true }
    ensureLiveIndexBootstrapped()
    return !(liveByThread[threadID]?.foreground.isEmpty ?? true)
  }

  public func workspaceActiveWorkerIDs(in threadID: UUID) -> [UUID] {
    ensureLiveIndexBootstrapped()
    return liveByThread[threadID]?.workers.map(\.id) ?? []
  }

  public func workspaceQueuedMessageIDs(in threadID: UUID) -> Set<UUID> {
    if let conversation = workspaceRuntime.lastConversations[threadID] {
      ensureLiveIndexBootstrapped()
      let activeGroupInput = groupInputIDs[threadID]
      let activeSources = Set(
        (liveByThread[threadID]?.foreground ?? []).flatMap { $0.sourceMessageIDs ?? [] })
      return Set(conversation.messages.lazy.filter {
        $0.role == .user && !$0.hidden && $0.delivery == .pending
          && $0.id != activeGroupInput && !activeSources.contains($0.id)
      }.map(\.id))
    }
    guard let thread = fetchThread(threadID) else { return [] }
    return queuedMessageIDs(in: thread)
  }

  public func workspaceContextUsage(for threadID: UUID) -> ContextWindowUsage? {
    if let usage = contextUsageByThread[threadID] { return usage }
    let runtime = workspaceRuntime
    if runtime.fullRebuildThreads.contains(threadID) { publishWorkspaceSnapshotIfDirty() }
    if runtime.estimatedUsageCache[threadID] == nil {
      guard let conversation = workspaceConversation(threadID) else { return nil }
      var stats = ThreadTokenStats()
      for message in conversation.messages { stats.update(message) }
      runtime.estimatedUsageCache[threadID] = stats
    }
    guard let quarters = runtime.estimatedUsageCache[threadID]?.quarters, quarters > 0 else { return nil }
    return ContextWindowUsage(usedTokens: (quarters + 3) / 4, isEstimated: true)
  }

  public func workspaceComposerSkills(agentID: UUID?, workingDirectory: String) -> [ComposerSkillItem] {
    let local = ComposerSkillCatalog.localSkills(workingDirectory: workingDirectory)
    // SkillRecord.botID is required by the current schema. Never expose another bot's skills.
    guard let agentID else { return local }
    let records = personalAgentSkills(agentID: agentID).filter { $0.status != .disabled }
    guard !records.isEmpty else { return local }
    let versions = (try? context.fetch(FetchDescriptor<SkillVersion>())) ?? []
    let bySkill = Dictionary(grouping: versions, by: \.skillID)
    let knowledge = records.map { skill in
      let version = bySkill[skill.id]?.first { $0.version == skill.currentVersion }
      let steps = version?.steps.map(\.instruction) ?? []
      return ComposerSkillItem(id: skill.id.uuidString, name: skill.name,
        description: steps.first ?? version?.verificationMethod ?? "", source: "knowledge",
        instruction: steps.isEmpty ? nil : steps.joined(separator: "\n"))
    }
    return ComposerSkillCatalog.merged(local: local, knowledge: knowledge)
  }

  public func workspacePromptHistory(in threadID: UUID, limit: Int = 40) -> [String] {
    guard limit > 0 else { return [] }
    if workspaceRuntime.fullRebuildThreads.contains(threadID) { publishWorkspaceSnapshotIfDirty() }
    var prompts: [String] = []
    func collect(_ raw: String) -> Bool {
      let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if !text.isEmpty, prompts.last != text { prompts.append(text) }
      return prompts.count == limit
    }
    if let conversation = workspaceRuntime.lastConversations[threadID] {
      for message in conversation.messages.reversed() where !message.hidden && message.role == .user {
        if collect(message.text) { break }
      }
    } else if let thread = fetchThread(threadID) {
      for message in thread.orderedMessages.reversed() where !message.hidden && message.role == .user {
        if collect(message.text) { break }
      }
    }
    return prompts.reversed()
  }

  private func queuedMessageNeedsContext(_ messageID: UUID, in threadID: UUID) -> Bool? {
    guard workspaceQueuedMessageIDs(in: threadID).contains(messageID) else { return nil }
    if let conversation = workspaceRuntime.lastConversations[threadID] {
      return conversation.messages.first { $0.id == messageID }.map { !$0.attachments.isEmpty || $0.replyToID != nil }
    }
    return fetchThread(threadID)?.messages.first { $0.id == messageID }.map {
      !$0.attachments.isEmpty || $0.replyToID != nil
    }
  }

  public func workspaceCanSteerQueuedMessage(_ messageID: UUID, in threadID: UUID) -> Bool {
    workspaceIsBusy(threadID) && workspaceCanSteer(threadID)
      && queuedMessageNeedsContext(messageID, in: threadID) == false
  }

  public func workspaceQueuedPromoteHint(_ messageID: UUID, in threadID: UUID) -> String {
    if workspaceCanSteerQueuedMessage(messageID, in: threadID) { return "立即补充到当前回复" }
    if queuedMessageNeedsContext(messageID, in: threadID) == true { return "含附件或引用的消息将在当前回复完成后优先发送" }
    return "当前运行时尚未就绪，将置顶待本轮完成后发送"
  }

  public func workspaceCanSteer(_ threadID: UUID) -> Bool {
    guard active[threadID]?.acceptsSteering == true else { return false }
    if let cached = workspaceRuntime.lastCatalog?.threads.first(where: { $0.id == threadID }) {
      return cached.kind == .direct && !cached.archived
    }
    guard let thread = fetchThread(threadID) else { return false }
    return canSteer(thread)
  }

  /// Pi direct chats accept a new turn while earlier replies are still running.
  /// Reads the observable catalog snapshot, so calling it on every keystroke never fetches.
  public func workspaceAllowsConcurrentSend(_ threadID: UUID) -> Bool {
    let client = workspaceClient
    guard let thread = client.thread(threadID), thread.kind == .direct, !thread.archived,
      let agentID = thread.agentID else { return false }
    return client.agent(agentID)?.runtime == .pi
  }

  public func workspaceHasUnreadReply(in threadID: UUID) -> Bool {
    workspaceThread(threadID)?.firstUnreadReplySequence != nil
  }

  public func workspaceOriginPrompt(for workerID: UUID, in threadID: UUID) -> String {
    if let conversation = workspaceRuntime.lastConversations[threadID],
      let worker = conversation.messages.first(where: { $0.id == workerID })
    {
      if let ids = worker.sourceMessageIDs {
        for id in ids {
          guard let origin = conversation.messages.first(where: {
            $0.id == id && $0.role == .user && !$0.hidden
          }) else { continue }
          let trimmed = origin.text.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty {
            let parts = QuotedText.splitLeadingQuote(trimmed)
            if !parts.body.isEmpty { return parts.body.replacingOccurrences(of: "\n", with: " ") }
            if let quote = parts.quote, !quote.isEmpty { return quote.replacingOccurrences(of: "\n", with: " ") }
            return trimmed
          }
        }
      }
      return worker.dispatchedTask ?? "Background task"
    }
    guard let thread = fetchThread(threadID), let worker = fetchMessage(workerID) else {
      return "Background task"
    }
    return originPrompt(for: worker, in: thread)
  }

  public func workspaceCanRetryWorker(_ messageID: UUID) -> Bool {
    ensureLiveIndexBootstrapped()
    if let live = activeReplyByID[messageID], live.run == nil || live.run?.status == .running {
      return false
    }
    guard let message = fetchMessage(messageID) else { return false }
    return canRetryWorker(message)
  }

  public func workspaceCanStopWorker(_ messageID: UUID) -> Bool {
    ensureLiveIndexBootstrapped()
    if let live = activeReplyByID[messageID] { return canStopWorker(live) }
    for conv in workspaceRuntime.lastConversations.values {
      if let message = conv.messages.first(where: { $0.id == messageID }) {
        return message.dispatchedTask != nil && (message.run == nil || message.run?.status == .running)
      }
    }
    guard let message = fetchMessage(messageID) else { return false }
    return canStopWorker(message)
  }

  public func workspaceWorkerPermission(for messageID: UUID) -> PermissionRequest? {
    guard let message = fetchMessage(messageID) else { return nil }
    return workerPermission(for: message)
  }

  public func workspaceAnswerWorkerPermission(
    _ request: PermissionRequest, for messageID: UUID, approve: Bool
  ) {
    guard let message = fetchMessage(messageID) else { return }
    answerWorkerPermission(request, for: message, approve: approve)
    publishWorkspaceSnapshot()
  }

  public func workspaceMentionCandidates(excluding hostID: UUID?)
    -> (agents: [WorkspaceAgent], groups: [WorkspaceThread]) {
    let catalog = workspaceCatalog()
    let agents = catalog.agents.filter { RuntimeCapabilities.supportsWorker($0.runtime) && $0.id != hostID }
    let groups = catalog.threads.filter { $0.kind == .group && !$0.archived }
    return (agents, groups)
  }

  public func workspaceReadableMention(agentID: UUID, inThread threadID: UUID) -> String {
    guard let thread = fetchThread(threadID),
      let agent = fetchAgent(agentID) else { return "@Bot" }
    if thread.kind == .group {
      return RoomPolicy.readableMention(agent, in: thread.members)
    }
    let agents = (try? context.fetch(FetchDescriptor<Agent>())) ?? []
    return CrossMention.readableMention(agent, among: agents)
  }

  public func workspaceReadableGroupMention(threadID: UUID) -> String {
    guard let room = fetchThread(threadID) else { return "@群聊" }
    let rooms = ((try? context.fetch(FetchDescriptor<ChatThread>())) ?? []).filter {
      $0.kind == .group && !$0.archived
    }
    return CrossMention.readableGroupMention(room, among: rooms)
  }

  public func workspaceHarnessSwitchBlock(_ threadID: UUID) -> String? {
    guard let thread = workspaceThread(threadID) else { return "会话已不存在。" }
    if thread.archived { return "恢复会话后才能切换。" }
    if workspaceIsBusy(threadID) { return "等当前回复结束，或停止回复后再切换。" }
    let workerIDs = workspaceActiveWorkerIDs(in: threadID).filter {
      delegationTask(forWorker: $0)?.launchRuntime == nil
    }
    guard let workerID = workerIDs.first else { return nil }
    if workerIDs.count > 1 {
      return "还有 \(workerIDs.count) 个后台任务，等任务结束或停止后再切换。"
    }
    let worker = workspaceConversation(threadID)?.messages.first { $0.id == workerID }
    let title = thread.savedTasks.first(where: { $0.id == worker?.savedTaskID })?.name
      ?? String(workspaceOriginPrompt(for: workerID, in: threadID).prefix(32))
    return "「\(title)」还未结束。任务结束或停止后可以切换。"
  }

  @discardableResult
  public func applyWorkspaceCommand(_ command: WorkspaceCommand) -> WorkspaceCommandResult {
    if let previous = workspaceRuntime.applied[command.id] {
      var duplicate = previous
      duplicate.duplicate = true
      return duplicate
    }
    let result = performWorkspaceCommand(command)
    if result.succeeded { workspaceRuntime.remember(result) }
    publishWorkspaceSnapshot()
    return result
  }

  public func refreshWorkspaceAfterExternalChange() {
    let runtime = workspaceRuntime
    runtime.catalogDirty = true
    runtime.dirtyThreads.formUnion(runtime.watchedThreadIDs)
    runtime.dirtyThreads.formUnion(runtime.lastConversations.keys)
    runtime.fullRebuildThreads.formUnion(runtime.dirtyThreads)
    runtime.dirtyMessagesByThread.removeAll(keepingCapacity: true)
    runtime.messageSnapshotCache.removeAll(keepingCapacity: true)
    runtime.estimatedUsageCache.removeAll(keepingCapacity: true)
    publishWorkspaceSnapshot()
  }

  func publishWorkspaceSnapshotIfDirty() {
    let runtime = workspaceRuntime
    if runtime.lastCatalog == nil || runtime.catalogDirty || !runtime.dirtyThreads.isEmpty {
      publishWorkspaceSnapshot()
    }
  }

  func fetchThread(_ id: UUID) -> ChatThread? {
    let descriptor = FetchDescriptor<ChatThread>(predicate: #Predicate { $0.id == id })
    return try? context.fetch(descriptor).first
  }

  func fetchAgent(_ id: UUID) -> Agent? {
    let descriptor = FetchDescriptor<Agent>(predicate: #Predicate { $0.id == id })
    return try? context.fetch(descriptor).first
  }

  func fetchMessage(_ id: UUID) -> Message? {
    let descriptor = FetchDescriptor<Message>(predicate: #Predicate { $0.id == id })
    return try? context.fetch(descriptor).first
  }
}

extension SessionStore {
  fileprivate func refreshWorkspaceIfNeeded() {
    if workspaceRuntime.lastCatalog == nil { publishWorkspaceSnapshot() }
  }

  fileprivate func publishWorkspaceSnapshot() {
    let runtime = workspaceRuntime
    let initial = runtime.lastCatalog == nil
    let needsCatalog = initial || runtime.catalogDirty
    if needsCatalog { runtime.delegationStatusesByThread.removeAll(keepingCapacity: true) }
    let catalog = needsCatalog ? buildCatalog() : (runtime.lastCatalog ?? buildCatalog())
    let changedCatalog = initial || (needsCatalog && (runtime.lastCatalog.map {
      $0.agents != catalog.agents || $0.threads != catalog.threads
    } ?? true))
    var deltas: [WorkspaceDelta] = []
    if changedCatalog {
      deltas.append(.catalog(catalog))
      runtime.catalogThreadIDs = Set(catalog.threads.map(\.id))
    }
    let existingIDs = runtime.catalogThreadIDs
    let candidateIDs = runtime.dirtyThreads
      .union(runtime.watchedThreadIDs.filter { runtime.lastConversations[$0] == nil })
      .union(initial ? Set(catalog.threads.filter { !$0.archived }.prefix(8).map(\.id)) : [])
    if changedCatalog {
      for id in runtime.lastConversations.keys where !existingIDs.contains(id) {
        runtime.lastConversations.removeValue(forKey: id)
        runtime.messageIndexByThread.removeValue(forKey: id)
        runtime.estimatedUsageCache.removeValue(forKey: id)
      }
    }
    var changedThreadIDs: [UUID] = []
    for id in candidateIDs {
      guard existingIDs.contains(id) else {
        runtime.lastConversations.removeValue(forKey: id)
        runtime.messageIndexByThread.removeValue(forKey: id)
        runtime.estimatedUsageCache.removeValue(forKey: id)
        continue
      }
      if !runtime.fullRebuildThreads.contains(id),
        let existing = runtime.lastConversations[id],
        let dirtyIDs = runtime.dirtyMessagesByThread[id], !dirtyIDs.isEmpty,
        let indexMap = runtime.messageIndexByThread[id],
        let patched = patchConversation(existing, dirtyIDs: dirtyIDs, indexMap: indexMap)
      {
        if patched.changed {
          deltas.append(.conversation(patched.conversation))
          changedThreadIDs.append(id)
        }
        runtime.lastConversations[id] = patched.conversation
        continue
      }
      guard let conversation = buildConversation(id) else {
        runtime.lastConversations.removeValue(forKey: id)
        runtime.messageIndexByThread.removeValue(forKey: id)
        runtime.estimatedUsageCache.removeValue(forKey: id)
        continue
      }
      if let previous = runtime.lastConversations[id],
        previous.thread == conversation.thread, previous.messages == conversation.messages {
        continue
      }
      deltas.append(.conversation(conversation))
      changedThreadIDs.append(id)
      runtime.lastConversations[id] = conversation
    }
    runtime.catalogDirty = false
    runtime.dirtyThreads.removeAll(keepingCapacity: true)
    runtime.fullRebuildThreads.removeAll(keepingCapacity: true)
    runtime.dirtyMessagesByThread.removeAll(keepingCapacity: true)
    if !deltas.isEmpty || initial {
      runtime.lastCatalog = catalog
      if runtime.cursor.revision == 0 && runtime.revisions.isEmpty {
        runtime.cursor.revision = 1
        var stamped = catalog
        stamped.cursor = runtime.cursor
        runtime.lastCatalog = stamped
        runtime.revisions.append((runtime.cursor, [.catalog(stamped)]))
        for id in runtime.lastConversations.keys {
          runtime.lastConversations[id]?.cursor = runtime.cursor
        }
      } else if !deltas.isEmpty {
        runtime.record(deltas: deltas)
        runtime.lastCatalog?.cursor = runtime.cursor
        for id in changedThreadIDs {
          runtime.lastConversations[id]?.cursor = runtime.cursor
        }
      }
    } else {
      runtime.lastCatalog = catalog
    }
  }

  fileprivate func buildCatalog() -> WorkspaceCatalog {
    let agents = ((try? context.fetch(FetchDescriptor<Agent>(sortBy: [SortDescriptor(\.name)]))) ?? [])
      .map(snapshot(agent:))
    let threads = ((try? context.fetch(
      FetchDescriptor<ChatThread>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]))) ?? [])
      .map(snapshot(thread:))
    return WorkspaceCatalog(cursor: workspaceRuntime.cursor, agents: agents, threads: threads)
  }

  fileprivate func patchConversation(
    _ existing: WorkspaceConversation, dirtyIDs: Set<UUID>, indexMap: [UUID: Int]
  ) -> (conversation: WorkspaceConversation, changed: Bool)? {
    var updated = existing.messages
    var changed = false
    for msgID in dirtyIDs {
      guard let index = indexMap[msgID],
        let model = activeReplyByID[msgID]
      else { return nil }
      let quoted: WorkspaceQuotedMessage?
      if let id = model.replyToID, let sourceIndex = indexMap[id] {
        guard !dirtyIDs.contains(id) else { return nil }
        let source = existing.messages[sourceIndex]
        quoted = WorkspaceQuotedMessage(id: id, quotePreviewText: source.quotePreviewText,
          senderName: source.senderName, isWorkerTask: source.isWorkerTask, role: source.role)
      } else {
        quoted = nil
      }
      let status = model.isWorkerTask ? delegationStatus(for: model.id, in: existing.thread.id) : nil
      let next = snapshot(message: model, quoted: quoted, delegationStatus: status)
      let old = existing.messages[index]
      let textChanged = old.text.utf8.count != next.text.utf8.count
        || !old.text.utf8.elementsEqual(next.text.utf8)
      if textChanged || old != next {
        if textChanged || old.hidden != next.hidden || old.isInFlightWorker != next.isInFlightWorker {
          workspaceRuntime.estimatedUsageCache[existing.thread.id]?.update(next, replacing: old)
        }
        updated[index] = next
        changed = true
      }
    }
    let conversation = changed
      ? WorkspaceConversation(cursor: workspaceRuntime.cursor, thread: existing.thread, messages: updated)
      : existing
    return (conversation, changed)
  }

  fileprivate func buildConversation(_ threadID: UUID) -> WorkspaceConversation? {
    workspaceRuntime.estimatedUsageCache.removeValue(forKey: threadID)
    workspaceRuntime.delegationStatusesByThread.removeValue(forKey: threadID)
    guard let thread = fetchThread(threadID) else { return nil }
    let messageByID = Dictionary(thread.messages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let messages = thread.orderedMessages.map { message in
      let quoted = message.replyToID.flatMap { messageByID[$0] }.map {
        WorkspaceQuotedMessage(id: $0.id, quotePreviewText: $0.quotePreviewText,
          senderName: $0.senderName, isWorkerTask: $0.isWorkerTask, role: $0.role)
      }
      return snapshot(message: message, quoted: quoted,
        delegationStatus: message.isWorkerTask ? delegationStatus(for: message.id, in: threadID) : nil)
    }
    workspaceRuntime.messageIndexByThread[threadID] = Dictionary(
      messages.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    return WorkspaceConversation(
      cursor: workspaceRuntime.cursor, thread: snapshot(thread: thread), messages: messages)
  }

  fileprivate func snapshot(agent: Agent) -> WorkspaceAgent {
    var models: [String: HarnessModelSelection] = [:]
    for runtime in RuntimeKind.allCases {
      models[runtime.rawValue] = agent.modelSelection(for: runtime)
    }
    return WorkspaceAgent(
      id: agent.id, name: agent.name, model: agent.model, effort: agent.effort, about: agent.about,
      domain: agent.domain, defaultWorkdir: agent.defaultWorkdir, runtime: agent.runtime,
      avatarShape: agent.avatarShape, avatarColor: agent.avatarColor, botThreadID: agent.botThreadID,
      proactiveMinutes: agent.proactiveMinutes, enabled: agent.enabled,
      permissionMode: agent.permissionMode, harnessModels: models)
  }

  fileprivate func snapshot(thread: ChatThread) -> WorkspaceThread {
    var binaries: [String: String] = [:]
    for runtime in RuntimeKind.allCases {
      binaries[runtime.rawValue] = thread.binaryPath(for: runtime)
    }
    return WorkspaceThread(
      id: thread.id, title: thread.title, kind: thread.kind, createdAt: thread.createdAt,
      updatedAt: thread.updatedAt, archived: thread.archived,
      hasUnreadTaskUpdate: thread.hasUnreadTaskUpdate, hasUnreadTaskFailure: thread.hasUnreadTaskFailure,
      firstUnreadReplySequence: thread.firstUnreadReplySequence, savedTasks: thread.savedTasks,
      members: thread.members.map { WorkspaceMember(id: $0.id, agentID: $0.agent?.id, position: $0.position) },
      draft: thread.draft, workingDirectory: thread.workingDirectory, binaryPath: thread.binaryPath,
      agentID: thread.agent?.id, preview: thread.preview, harnessBinaries: binaries,
      messageCount: thread.messages.count)
  }

  /// Job status keyed by each job's current worker message. One fetch covers the whole thread, and
  /// messages replaced by a resume or retry get no status, so a job never appears twice.
  private func delegationStatus(for workerID: UUID, in threadID: UUID) -> DelegationStatus? {
    let runtime = workspaceRuntime
    if runtime.delegationStatusesByThread[threadID] == nil {
      let query = FetchDescriptor<DelegationTask>(predicate: #Predicate { $0.threadID == threadID })
      #if DEBUG
      runtime.delegationFetchCount += 1
      #endif
      guard let tasks = try? context.fetch(query) else { return nil }
      runtime.delegationStatusesByThread[threadID] = Dictionary(
        tasks.compactMap { task in task.workerMessageID.map { ($0, task) } },
        uniquingKeysWith: { first, _ in first })
    }
    guard let task = runtime.delegationStatusesByThread[threadID]?[workerID],
      task.modelContext != nil, !task.isDeleted, task.workerMessageID == workerID else { return nil }
    return task.status
  }

  fileprivate func snapshot(
    message: Message, quoted: WorkspaceQuotedMessage?, delegationStatus: DelegationStatus?
  ) -> WorkspaceMessage {
    #if DEBUG
    workspaceRuntime.messageSnapshotCount += 1
    #endif
    let runModel = message.run
    let key = MessageSnapshotKey(
      role: message.role,
      sequence: message.sequence,
      hidden: message.hidden,
      senderName: message.senderName,
      senderRuntime: message.senderRuntime, senderModel: message.senderModel,
      senderAgentID: message.senderAgentID,
      isProactive: message.isProactive,
      replyToID: message.replyToID,
      dispatchedTask: message.dispatchedTask,
      savedTaskID: message.savedTaskID,
      reaction: message.reaction,
      artifactsByteCount: message.artifactsData?.count ?? 0,
      hasRejectedArtifacts: message.hasRejectedArtifacts,
      delivery: message.delivery,
      sourceMessageIDs: message.sourceMessageIDs,
      previousWorkerID: message.previousWorkerID,
      kind: message.kind,
      attachmentsCount: message.attachments.count,
      runID: runModel?.id,
      runStatus: runModel?.status,
      runErrorMessage: runModel?.errorMessage,
      runDuration: runModel?.duration,
      runCLISessionID: runModel?.cliSessionID,
      runIsDemo: runModel?.isDemo,
      runStepsCount: runModel?.steps.count ?? 0,
      runSegmentsCount: runModel?.segments.count ?? 0,
      quotedID: quoted?.id,
      quotedSenderName: quoted?.senderName,
      quotedIsWorkerTask: quoted?.isWorkerTask,
      quotedRole: quoted?.role,
      delegationStatus: delegationStatus)
    let runtime = workspaceRuntime
    if runModel?.status != .running,
      let cached = runtime.messageSnapshotCache[message.id],
      cached.key == key,
      cached.value.text == message.text,
      cached.value.thinking == message.thinking,
      cached.value.quotedMessage?.quotePreviewText == quoted?.quotePreviewText
    {
      return cached.value
    }
    let run = runModel.map { run in
      WorkspaceRun(
        id: run.id, errorMessage: run.errorMessage, status: run.status, duration: run.duration,
        cliSessionID: run.cliSessionID, isDemo: run.isDemo,
        steps: run.orderedSteps.map {
          WorkspaceToolStep(
            id: $0.id, callID: $0.callID, name: $0.name, summary: $0.summary, result: $0.result,
            duration: $0.duration, outcome: $0.outcome)
        })
    }
    let built = WorkspaceMessage(
      id: message.id, role: message.role, text: message.text, sequence: message.sequence,
      createdAt: message.createdAt, hidden: message.hidden, senderName: message.senderName,
      senderRuntime: message.senderRuntime, senderModel: message.senderModel, senderAgentID: message.senderAgentID,
      thinking: message.thinking, isProactive: message.isProactive, replyToID: message.replyToID,
      dispatchedTask: message.dispatchedTask, savedTaskID: message.savedTaskID,
      reaction: message.reaction, artifacts: message.artifacts,
      hasRejectedArtifacts: message.hasRejectedArtifacts, delivery: message.delivery,
      sourceMessageIDs: message.sourceMessageIDs, previousWorkerID: message.previousWorkerID,
      kind: message.kind,
      attachments: message.attachments.map {
        WorkspaceAttachment(
          id: $0.id, filename: $0.filename, mimeType: $0.mimeType, relativePath: $0.relativePath,
          byteCount: $0.byteCount, createdAt: $0.createdAt)
      },
      run: run, displayReplyText: message.displayReplyText, quotePreviewText: message.quotePreviewText,
      isTranscriptReply: message.isTranscriptReply,
      bubbles: message.bubbles.map {
        WorkspaceBubble(id: $0.id, text: $0.text, rows: $0.rows.map(WorkspaceTraceRow.init),
          thinkingDuration: $0.thinkingDuration)
      },
      traceRows: message.traceRows.map(WorkspaceTraceRow.init),
      quotedMessage: quoted, delegationStatus: delegationStatus)
    if runModel?.status != .running {
      runtime.messageSnapshotCache[message.id] = (key, built)
    }
    return built
  }

  fileprivate func workspaceSearchExcerpt(_ text: String, query: String) -> String {
    guard let match = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
      locale: .current) else {
      return String(text.prefix(120))
    }
    let start = text.index(match.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
    let end = text.index(match.upperBound, offsetBy: 64, limitedBy: text.endIndex) ?? text.endIndex
    let excerpt = String(text[start..<end].prefix(180))
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return (start > text.startIndex ? "…" : "") + excerpt + (end < text.endIndex ? "…" : "")
  }

  fileprivate func performWorkspaceCommand(_ command: WorkspaceCommand) -> WorkspaceCommandResult {
    func ok(_ created: UUID? = nil) -> WorkspaceCommandResult {
      WorkspaceCommandResult(commandID: command.id, succeeded: true, createdID: created)
    }
    func fail(_ message: String? = nil) -> WorkspaceCommandResult {
      WorkspaceCommandResult(
        commandID: command.id, succeeded: false, errorMessage: message ?? errorMessage)
    }
    func edit(_ action: QueueEdit, _ threadID: UUID, _ messageID: UUID) -> WorkspaceCommandResult {
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      return editQueue(action, messageID: messageID, in: thread) ? ok() : fail()
    }
    func controlJob(
      _ messageID: UUID, _ action: (DelegationTask, ChatThread) -> DelegationCommandResult
    ) -> WorkspaceCommandResult {
      guard let thread = fetchMessage(messageID)?.thread else { return fail("消息已不存在。") }
      guard let task = delegationTask(forWorker: messageID) else { return fail("找不到任务。") }
      let result = action(task, thread)
      guard result.accepted else { return fail(result.reason) }
      markWorkspaceDirty(threadID: thread.id)
      return ok()
    }
    switch command.body {
    case .promoteQueued(let threadID, let messageID):
      return edit(.promote, threadID, messageID)
    case .deleteQueued(let threadID, let messageID):
      return edit(.delete, threadID, messageID)
    case .reorderQueued(let threadID, let messageID, let moveUp):
      return edit(.reorder(moveUp: moveUp), threadID, messageID)
    case .updateQueued(let threadID, let messageID, let text):
      return edit(.update(text), threadID, messageID)
    case .freshSession(let threadID):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      return freshSession(in: thread) ? ok() : fail()
    case .send(let threadID, let prompt, let attachments, let replyTo, let preservingDraft):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      persistWorkspaceDraft(in: threadID, pendingCommandID: command.id)
      let sent = send(prompt, in: thread, attachments: attachments.map(\.pending),
        replyingTo: replyTo, preservingDraft: preservingDraft)
      if sent {
        workspaceRuntime.drafts[threadID] = WorkspaceDraft(threadID: threadID)
        workspaceRuntime.saveJournal()
      }
      return sent ? ok() : fail()
    case .steer(let threadID, let prompt):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      persistWorkspaceDraft(in: threadID, pendingCommandID: command.id)
      let steered = steer(prompt, in: thread)
      if steered {
        workspaceRuntime.drafts[threadID] = WorkspaceDraft(threadID: threadID)
        workspaceRuntime.saveJournal()
      }
      return steered ? ok() : fail()
    case .cancelReply(let threadID):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      cancelReply(in: thread)
      return ok()
    case .archive(let threadID, let archived):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      archive(thread, archived: archived)
      return ok()
    case .renameThread(let threadID, let title):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      rename(thread, to: title)
      return ok()
    case .renameBot(let agentID, let name):
      guard let bot = fetchAgent(agentID) else { return fail("Bot 已不存在。") }
      return renameBot(bot, to: name) ? ok() : fail()
    case .createBot(let name, let runtime, let workdir, let shape, let color, let model, let effort):
      guard let bot = createBot(
        name: name, runtime: runtime, workdir: workdir,
        shape: shape.flatMap(AvatarShape.init(rawValue:)),
        color: color.flatMap(AvatarColor.init(rawValue:)),
        selection: .init(model: model, effort: effort))
      else { return fail() }
      return ok(bot.id)
    case .createRoom(let title, let agentIDs):
      let agents = agentIDs.compactMap(fetchAgent)
      guard agents.count == agentIDs.count, let room = createRoom(title: title, agents: agents)
      else { return fail() }
      return ok(room.id)
    case .updateRoomMembers(let threadID, let agentIDs, let expectedMemberIDs):
      guard let room = fetchThread(threadID) else { return fail("会话已不存在。") }
      let agents = agentIDs.compactMap(fetchAgent)
      guard agents.count == agentIDs.count else { return fail() }
      return updateRoomMembers(room, agents: agents, expectedMemberIDs: expectedMemberIDs) ? ok() : fail()
    case .setBotEnabled(let agentID, let enabled):
      guard let bot = fetchAgent(agentID) else { return fail("Bot 已不存在。") }
      return setBotEnabled(enabled, for: bot) ? ok() : fail()
    case .setReaction(let messageID, let reaction):
      guard let message = fetchMessage(messageID) else { return fail("消息已不存在。") }
      message.reaction = reaction
      return save() ? ok() : fail()
    case .updateBot(let agentID, let settings):
      guard let bot = fetchAgent(agentID) else { return fail("Bot 已不存在。") }
      if let about = settings.about { bot.about = about }
      if let workdir = settings.defaultWorkdir { bot.defaultWorkdir = workdir }
      if let minutes = settings.proactiveMinutes { bot.proactiveMinutes = minutes }
      if let mode = settings.permissionMode { bot.permissionMode = mode }
      if let shape = settings.avatarShape { bot.avatarShape = shape }
      if let color = settings.avatarColor { bot.avatarColor = color }
      return save() ? ok() : fail()
    case .updateThreadComputer(let threadID, let workingDirectory, let binaryPath):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      if let workingDirectory { thread.workingDirectory = workingDirectory }
      if let binaryPath { thread.binaryPath = binaryPath }
      return save() ? ok() : fail()
    case .markRepliesRead(let threadID, let through):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      markRepliesRead(in: thread, through: through)
      return ok()
    case .markTaskUpdatesRead(let threadID):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      markTaskUpdatesRead(in: thread)
      return ok()
    case .recallQueued(let threadID, let messageID):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      let recalled = recallQueuedMessage(messageID, in: thread)
      if recalled { persistWorkspaceDraft(in: threadID) }
      return recalled ? ok() : fail()
    case .retryReply(let threadID, let messageID):
      guard let thread = fetchThread(threadID), let message = fetchMessage(messageID)
      else { return fail("消息已不存在。") }
      retryReply(message, in: thread)
      return ok()
    case .retryWorker(let messageID):
      guard let message = fetchMessage(messageID) else { return fail("消息已不存在。") }
      retryWorker(message)
      return ok()
    case .stopWorker(let messageID):
      guard let message = fetchMessage(messageID) else { return fail("消息已不存在。") }
      // A suspended job has no live run, so stopWorker would ignore it. Cancel the job itself.
      if let task = delegationTask(forWorker: messageID), task.workerMessageID == messageID,
        task.status == .paused || task.status == .waiting {
        return controlJob(messageID) { task, thread in
          let result = colleagueCancelJob(id: task.id, expectedRevision: task.revision, in: thread)
          if result.accepted, !message.hidden,
            message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            message.hidden = true
            save()
          }
          return result
        }
      }
      stopWorker(message)
      return ok()
    case .pauseWorker(let messageID):
      return controlJob(messageID) { task, thread in
        colleaguePauseJob(
          id: task.id, reason: "Paused by user", expectedRevision: task.revision, in: thread)
      }
    case .resumeWorker(let messageID):
      return controlJob(messageID) { task, thread in
        colleagueResumeJob(id: task.id, note: nil, expectedRevision: task.revision, in: thread)
      }
    case .teachTask(let threadID, let editing, let name, let prompt, let dailyMinute):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      return teachTask(editing: editing, name: name, prompt: prompt, dailyMinute: dailyMinute, in: thread)
        ? ok() : fail("未能保存。请确认常用任务没有正在运行后重试。")
    case .pauseTask(let threadID, let taskID, let paused):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      pauseTask(taskID, paused: paused, in: thread)
      return ok()
    case .removeTask(let threadID, let taskID):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      removeTask(taskID, in: thread)
      return ok()
    case .runTask(let threadID, let taskID):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      runTask(taskID, in: thread)
      return ok()
    case .selectHarness(let threadID, let runtime, let model, let effort):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      return selectHarness(runtime, model: .init(model: model, effort: effort), in: thread) ? ok() : fail()
    case .persistDraft(let draft):
      workspaceRuntime.drafts[draft.threadID] = draft
      if let thread = fetchThread(draft.threadID) {
        let live = composerDraft(in: thread)
        live.text = draft.text
        live.replyToID = draft.replyToID
        live.attachments = draft.attachments.map(\.pending)
      }
      workspaceRuntime.saveJournal()
      return ok()
    case .syncDraft(let threadID):
      guard let thread = fetchThread(threadID) else { return fail("会话已不存在。") }
      persistWorkspaceDraft(in: threadID)
      syncComposerDraft(in: thread)
      return save() ? ok() : fail()
    case .ensureHomeThread(let agentID):
      guard let bot = fetchAgent(agentID) else { return fail("Bot 已不存在。") }
      guard let thread = homeThread(for: bot) else { return fail() }
      return ok(thread.id)
    }
  }
}

// Shared by the native editor and the TextKit regression benchmark. Attribute runs are
// the cache: NSTextStorage shifts and splits them with edits, including undo and paste.
@_spi(Composer) @MainActor public struct ComposerTokenStyle {
  private static let pattern = try! NSRegularExpression(
    pattern: #"(?<!\S)(@"(?:[^"\r\n]+)"|@\S+|\$[\p{L}\p{N}_-]+)"#)
  private static let markers = CharacterSet(charactersIn: "@$")
  private let ink: NSColor
  private let link: NSColor
  private let mention: NSColor
  private let skill: NSColor

  public init(ink: NSColor, link: NSColor, mention: NSColor, skill: NSColor) {
    self.ink = ink
    self.link = link
    self.mention = mention
    self.skill = skill
  }

  public func tokenEnding(at end: Int, in storage: NSTextStorage) -> NSRange? {
    guard end > 0 else { return nil }
    let range = storage.mutableString.paragraphRange(for: NSRange(location: end - 1, length: 1))
    return tokens(storage.mutableString, range).first { NSMaxRange($0.0) == end }?.0
  }

  private func tokens(_ text: NSString, _ range: NSRange) -> [(NSRange, Bool)] {
    guard text.rangeOfCharacter(from: Self.markers, range: range).location != NSNotFound else { return [] }
    // Bound the string bridge as well as the regex search to the edited paragraphs.
    let local = text.substring(with: range)
    return Self.pattern.matches(in: local, range: NSRange(location: 0, length: range.length)).map {
      let absolute = NSRange(location: range.location + $0.range.location, length: $0.range.length)
      return (absolute, text.character(at: absolute.location) == 0x40)
    }
  }

  @discardableResult public func apply(to storage: NSTextStorage, edit: NSRange? = nil) -> Bool {
    let text = storage.mutableString
    // A newline inserted into a token also changes the paragraph after the newline.
    let range = edit.map { edit in
      let caret = NSRange(location: NSMaxRange(edit), length: 0)
      return NSUnionRange(text.paragraphRange(for: edit), text.paragraphRange(for: caret))
    } ?? NSRange(location: 0, length: storage.length)
    guard range.length > 0 else { return false }
    let matches = tokens(text, range)
    if edit != nil {
      if matches.isEmpty {
        var run = NSRange()
        if storage.attribute(.backgroundColor, at: range.location, effectiveRange: &run) == nil,
          NSMaxRange(run) >= NSMaxRange(range) { return false }
      }
      var index = 0
      var unchanged = true
      storage.enumerateAttribute(.backgroundColor, in: range) { color, run, stop in
        guard let color else { return }
        guard index < matches.count, matches[index].0 == run,
          color as? NSColor == (matches[index].1 ? mention : skill) else {
          unchanged = false
          stop.pointee = true
          return
        }
        index += 1
      }
      if unchanged && index == matches.count { return false }
    }
    storage.beginEditing()
    defer { storage.endEditing() }
    storage.removeAttribute(.backgroundColor, range: range)
    storage.addAttribute(.foregroundColor, value: ink, range: range)
    for (run, isMention) in matches {
      storage.addAttributes([
        .foregroundColor: isMention ? link : ink,
        .backgroundColor: isMention ? mention : skill,
      ], range: run)
    }
    return true
  }
}
