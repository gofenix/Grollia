import Foundation
import Observation
import SwiftData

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
