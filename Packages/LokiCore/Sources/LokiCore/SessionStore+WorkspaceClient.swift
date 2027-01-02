import Foundation
import Observation
import SwiftData

public typealias PendingAttachment = AttachmentStore.Pending

@MainActor @Observable public final class WorkspaceClient {
  @MainActor @Observable fileprivate final class ThreadBox {
    var value: WorkspaceConversation?
    init(_ value: WorkspaceConversation?) { self.value = value }
  }

  @MainActor @Observable fileprivate final class LiveMessageStreamBox {
    var text: String?
  }

  @ObservationIgnored private var liveStreamBoxes: [UUID: LiveMessageStreamBox] = [:]
  @ObservationIgnored private var threadBoxes: [UUID: ThreadBox] = [:]
  @ObservationIgnored private var optimisticIDs: [UUID: (user: UUID, assistant: UUID)] = [:]
  public let store: SessionStore
  public private(set) var catalog: WorkspaceCatalog
  public private(set) var conversations: [UUID: WorkspaceConversation] = [:]
  public private(set) var cursor: WorkspaceCursor
  public private(set) var lastGapRecovery = false
  @ObservationIgnored private var observing = false
  @ObservationIgnored private var watchedThreads: Set<UUID> = []
  @ObservationIgnored private var observationGeneration: UInt64 = 0
  @ObservationIgnored private var pendingWatchSync = false

  public init(store: SessionStore) {
    self.store = store
    store.refreshWorkspaceAfterExternalChange()
    catalog = store.workspaceCatalog()
    cursor = store.workspaceCursor
    store.workspaceRuntime.attach(self)
    startObserving()
  }

  public func thread(_ id: UUID) -> WorkspaceThread? {
    catalog.threads.first { $0.id == id }
  }

  public func agent(_ id: UUID) -> WorkspaceAgent? {
    catalog.agents.first { $0.id == id }
  }

  public func bot(of thread: WorkspaceThread) -> WorkspaceAgent? {
    thread.kind == .direct ? thread.agentID.flatMap(agent) : nil
  }

  public func memberAgents(of thread: WorkspaceThread) -> [WorkspaceAgent] {
    thread.members.sorted { $0.position < $1.position }.compactMap { $0.agentID.flatMap(agent) }
  }

  private func threadBox(for id: UUID) -> ThreadBox {
    if let box = threadBoxes[id] { return box }
    let box = ThreadBox(store.workspaceConversation(id))
    threadBoxes[id] = box
    return box
  }

  private func liveStreamBox(for id: UUID) -> LiveMessageStreamBox {
    if let box = liveStreamBoxes[id] { return box }
    let box = LiveMessageStreamBox()
    liveStreamBoxes[id] = box
    return box
  }

  /// Returns the live streaming text for a running message if an active stream overlay exists,
  /// observing ONLY that single message's stream box (never invalidating ThreadBox or other rows).
  public func liveStreamingText(for messageID: UUID, fallback: String) -> String {
    liveStreamBox(for: messageID).text ?? fallback
  }

  func setLiveStreamingText(_ text: String, for messageID: UUID) {
    liveStreamBox(for: messageID).text = text
  }

  func clearLiveStreamingText(for messageID: UUID) {
    liveStreamBoxes.removeValue(forKey: messageID)?.text = nil
  }

  public func conversation(_ id: UUID) -> WorkspaceConversation? {
    let value = threadBox(for: id).value
    if watchedThreads.insert(id).inserted {
      store.workspaceRuntime.watchedThreadIDs = watchedThreads
      scheduleWatchedSync()
    } else if value == nil {
      scheduleWatchedSync()
    }
    return value
  }

  private func updateConversation(_ id: UUID, _ incoming: WorkspaceConversation?) {
    // A conversation revision is immutable, including during delta replay.
    if conversations[id]?.cursor != incoming?.cursor { conversations[id] = incoming }
    // Keep accepting authoritative revisions, but don't let a pull or a scheduled
    // watch sync replace the visible pair until its own command has finished.
    guard optimisticIDs[id] == nil else { return }
    if let box = threadBoxes[id], box.value?.cursor != incoming?.cursor { box.value = incoming }
  }

  public func unwatch(_ id: UUID) {
    guard watchedThreads.remove(id) != nil else { return }
    store.workspaceRuntime.watchedThreadIDs = watchedThreads
    store.publishLiveText(in: id)
    pull()
  }

  public func messages(in threadID: UUID) -> [WorkspaceMessage] {
    guard let value = conversation(threadID) else { return [] }
    // Polling callers get current text without subscribing the transcript to leaf updates.
    return store.includingLiveText(value).messages
  }

  public func roster(archived: Bool) -> [WorkspaceRosterEntry] {
    store.workspaceRoster(archived: archived)
  }

  public func search(query: String, archived: Bool) -> [WorkspaceSearchMatch]? {
    store.workspaceSearch(query: query, archived: archived)
  }

  @discardableResult
  public func apply(_ body: WorkspaceCommandBody, id: UUID = UUID()) -> WorkspaceCommandResult {
    let result = store.applyWorkspaceCommand(WorkspaceCommand(id: id, body: body), fromUI: true)
    pull(from: store.workspaceCursor)
    return result
  }

  /// Returns true when scheduled, including sends routed through the normal queue.
  /// Rejections arrive via onError after the authoritative conversation is restored.
  @discardableResult
  public func sendOptimistic(
    threadID: UUID, prompt: String, attachments: [PendingAttachment] = [],
    replyTo: UUID? = nil, preservingDraft: Bool = false,
    onError: (@MainActor (String) -> Void)? = nil
  ) -> Bool {
    let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty || !attachments.isEmpty else { return false }
    let ids = stageOptimisticTurn(in: threadID, text: text, attachments: attachments, replyTo: replyTo)
    // Queue fallbacks here too. A second Enter must never overtake the staged send.
    DispatchQueue.main.async { [self] in
      let commandID = store.workspaceDraft(threadID)?.pendingCommandID ?? UUID()
      let result = apply(.send(threadID: threadID, prompt: prompt,
        attachments: attachments.map(WorkspacePendingAttachment.init), replyTo: replyTo,
        preservingDraft: preservingDraft, userMessageID: ids?.user, assistantMessageID: ids?.assistant),
        id: commandID)
      if let ids {
        optimisticIDs.removeValue(forKey: threadID)
        // A rejection may publish no delta at all. Restore the latest snapshot
        // even when its cursor still equals the one before the optimistic edit.
        threadBoxes[threadID]?.value = store.workspaceConversation(threadID)
        if store.workspaceRuntime.messageIndexByThread[threadID]?[ids.assistant] == nil {
          clearLiveStreamingText(for: ids.assistant)
        }
      }
      if !result.succeeded { onError?(result.errorMessage ?? "未能发送消息。") }
    }
    return true
  }

  private func stageOptimisticTurn(in id: UUID, text: String, attachments: [PendingAttachment],
    replyTo: UUID?) -> (user: UUID, assistant: UUID)? {
    // threadBox(for:) can fault a conversation on a cache miss. Use only
    // cached snapshots or a known-empty catalog entry on the keypress.
    guard optimisticIDs[id] == nil, !text.contains("@"),
      let thread = thread(id), !thread.archived, let agent = bot(of: thread) else { return nil }
    let box: ThreadBox
    if let existing = threadBoxes[id] {
      box = existing
    } else if let cached = conversations[id] {
      box = ThreadBox(cached)
      threadBoxes[id] = box
    } else {
      guard thread.messageCount == 0 else { return nil }
      box = ThreadBox(WorkspaceConversation(cursor: cursor, thread: thread, messages: []))
      threadBoxes[id] = box
    }
    guard var value = box.value, !value.thread.archived, value.thread.kind == .direct,
      !value.messages.contains(where: { $0.run?.status == .running || $0.delivery == .pending })
    else { return nil }
    let quote = replyTo.flatMap { sourceID in
      value.messages.last { $0.id == sourceID }.map {
        WorkspaceQuotedMessage(id: $0.id, quotePreviewText: $0.quotePreviewText,
          senderName: $0.senderName, isWorkerTask: $0.isWorkerTask, role: $0.role)
      }
    }
    let now = Date.now
    let sequence = (value.messages.last?.sequence ?? -1) + 1
    let user = UUID(), assistant = UUID()
    let previews = attachments.map {
      WorkspaceAttachment(id: $0.id, filename: $0.filename, mimeType: $0.mimeType,
        relativePath: "pending/\($0.id.uuidString)", byteCount: $0.byteCount, createdAt: now,
        previewData: $0.data)
    }
    value.messages.reserveCapacity(value.messages.count + 2)
    value.messages.append(WorkspaceMessage(
      id: user, role: .user, text: text, sequence: sequence, createdAt: now,
      hidden: false, senderName: nil, senderRuntime: agent.runtime == .local ? agent.runtime.rawValue : nil,
      senderAgentID: nil, thinking: "", isProactive: false, replyToID: replyTo, dispatchedTask: nil,
      savedTaskID: nil, reaction: nil, artifacts: [], hasRejectedArtifacts: nil, delivery: .pending,
      sourceMessageIDs: nil, previousWorkerID: nil, kind: .chat, attachments: previews, run: nil,
      displayReplyText: text, quotePreviewText: text, isTranscriptReply: false,
      bubbles: text.isEmpty ? [] : [WorkspaceBubble(id: user, text: text, rows: [])],
      traceRows: [], quotedMessage: quote))
    value.messages.append(WorkspaceMessage(
      id: assistant, role: .assistant, text: "", sequence: sequence + 1, createdAt: now,
      hidden: false, senderName: agent.name, senderRuntime: agent.runtime.rawValue,
      senderModel: agent.model.isEmpty ? nil : agent.model, senderAgentID: agent.id,
      thinking: "", isProactive: false, replyToID: nil, dispatchedTask: nil, savedTaskID: nil,
      reaction: nil, artifacts: [], hasRejectedArtifacts: nil, delivery: nil, sourceMessageIDs: [user],
      previousWorkerID: nil, kind: .chat, attachments: [],
      run: WorkspaceRun(id: UUID(), errorMessage: nil, status: .running, duration: 0,
        cliSessionID: nil, isDemo: false, steps: []),
      displayReplyText: "", quotePreviewText: "", isTranscriptReply: false,
      bubbles: [], traceRows: [], quotedMessage: nil))
    value.thread.messageCount = value.messages.count
    value.thread.updatedAt = now
    optimisticIDs[id] = (user, assistant)
    box.value = value
    return (user, assistant)
  }

  public func persistDraft(
    in threadID: UUID, pendingCommandID: UUID? = nil, debounced: Bool = false
  ) {
    store.persistWorkspaceDraft(in: threadID, pendingCommandID: pendingCommandID, debounced: debounced)
  }

  public func composerDraft(in threadID: UUID) -> ComposerDraftContent {
    store.workspaceComposerDraft(in: threadID)
  }

  public func syncDraft(in threadID: UUID) {
    _ = apply(.syncDraft(threadID: threadID))
  }

  public func syncAllDrafts() {
    store.flushPendingSave()
    for thread in catalog.threads {
      store.persistWorkspaceDraft(in: thread.id)
      if let model = store.fetchThread(thread.id) { store.syncComposerDraft(in: model) }
    }
    _ = store.save()
    store.refreshWorkspaceAfterExternalChange()
    pull(from: store.workspaceCursor)
  }

  /// Apply incremental updates. A cursor gap reloads the full snapshot.
  @discardableResult
  public func pull(from remote: WorkspaceCursor? = nil) -> Bool {
    let target = remote ?? store.workspaceCursor
    if target == cursor {
      return true
    }
    let batch = store.workspaceDeltas(since: cursor)
    if batch.gap || batch.from != cursor {
      lastGapRecovery = true
      reloadSnapshot()
      return false
    }
    lastGapRecovery = false
    apply(batch)
    return true
  }

  public func recoverFromGap() {
    lastGapRecovery = true
    store.refreshWorkspaceAfterExternalChange()
    reloadSnapshot()
  }

  private func reloadSnapshot() {
    store.flushPendingSave()
    let nextCatalog = store.workspaceCatalog()
    if catalog != nextCatalog { catalog = nextCatalog }
    let nextCursor = store.workspaceCursor
    if cursor != nextCursor { cursor = nextCursor }
    for id in conversations.keys where !watchedThreads.contains(id) {
      updateConversation(id, nil)
    }
    syncWatchedThreads()
  }

  private func apply(_ batch: WorkspaceDeltaBatch) {
    // Catalog deltas already contain the sorted, authoritative thread summaries.
    // Pure text ticks bypass this path entirely.
    var nextCatalog: WorkspaceCatalog?
    for delta in batch.deltas {
      switch delta {
      case .catalog(let incoming): nextCatalog = incoming
      case .conversation(let conversation): updateConversation(conversation.thread.id, conversation)
      case .draft: break
      }
    }
    if var nextCatalog {
      nextCatalog.cursor = batch.to
      catalog = nextCatalog
      let runtime = store.workspaceRuntime
      if runtime.membershipRevision > batch.from.revision {
        for id in conversations.keys where !runtime.catalogThreadIDs.contains(id) {
          updateConversation(id, nil)
        }
        // Existing watches are already kept current by their conversation deltas.
        // A catalog insertion can only resolve a previously missing watch.
        for id in watchedThreads {
          if !runtime.catalogThreadIDs.contains(id) {
            updateConversation(id, nil)
          } else if threadBoxes[id]?.value == nil {
            updateConversation(id, store.workspaceConversation(id))
          }
        }
      }
    }
    if cursor != batch.to { cursor = batch.to }
  }

  private func scheduleWatchedSync() {
    guard !pendingWatchSync else { return }
    pendingWatchSync = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.pendingWatchSync = false
      self.syncWatchedThreads()
    }
  }

  private func syncWatchedThreads() {
    for id in watchedThreads {
      updateConversation(id, store.workspaceConversation(id))
    }
  }

  private func startObserving() {
    guard !observing else { return }
    observing = true
    observeOnce()
  }

  private func observeOnce() {
    observationGeneration &+= 1
    let gen = observationGeneration
    withObservationTracking {
      touchStore()
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self, self.observationGeneration == gen, !self.store.shuttingDown else { return }
        self.store.publishWorkspaceSnapshotIfDirty(includeLiveText: false)
        self.pull()
        self.observeOnce()
      }
    }
  }

  private func touchStore() {
    _ = store.workspaceMutationToken
    _ = store.workspaceLiveTick
    _ = store.contextUsageByThread
    _ = store.errorMessage
    _ = store.notificationsDenied
    _ = store.active.count
    _ = store.groupTasks.count
    _ = store.nextRoomResponder
  }
}

@MainActor enum WorkspaceClientRegistry {
  private struct Entry {
    weak var store: SessionStore?
    var client: WorkspaceClient
  }
  private static var clients: [ObjectIdentifier: Entry] = [:]
  static func client(for store: SessionStore) -> WorkspaceClient {
    let key = ObjectIdentifier(store)
    if let existing = clients[key], existing.store === store { return existing.client }
    let created = WorkspaceClient(store: store)
    clients[key] = Entry(store: store, client: created)
    return created
  }
  static func remove(for store: SessionStore) {
    clients.removeValue(forKey: ObjectIdentifier(store))
  }
}

extension SessionStore {
  public func makeWorkspaceClient() -> WorkspaceClient { WorkspaceClient(store: self) }
  public var workspaceClient: WorkspaceClient { WorkspaceClientRegistry.client(for: self) }
}
