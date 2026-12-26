import Foundation
import Observation
import SwiftData

@MainActor @Observable public final class WorkspaceClient {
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

  public func conversation(_ id: UUID) -> WorkspaceConversation? {
    _ = cursor
    let cached = conversations[id]
    if watchedThreads.insert(id).inserted || cached?.cursor != cursor {
      scheduleWatchedSync()
    }
    return cached ?? store.workspaceConversation(id)
  }

  public func messages(in threadID: UUID) -> [WorkspaceMessage] {
    conversation(threadID)?.messages ?? []
  }

  public func roster(archived: Bool) -> [WorkspaceRosterEntry] {
    store.workspaceRoster(archived: archived)
  }

  public func search(query: String, archived: Bool) -> [WorkspaceSearchMatch]? {
    store.workspaceSearch(query: query, archived: archived)
  }

  @discardableResult
  public func apply(_ body: WorkspaceCommandBody, id: UUID = UUID()) -> WorkspaceCommandResult {
    let result = store.applyWorkspaceCommand(WorkspaceCommand(id: id, body: body))
    pull(from: store.workspaceCursor)
    return result
  }

  public func persistDraft(in threadID: UUID, pendingCommandID: UUID? = nil) {
    store.persistWorkspaceDraft(in: threadID, pendingCommandID: pendingCommandID)
  }

  public func composerDraft(in threadID: UUID) -> ComposerDraftContent {
    store.workspaceComposerDraft(in: threadID)
  }

  public func syncDraft(in threadID: UUID) {
    _ = apply(.syncDraft(threadID: threadID))
  }

  public func syncAllDrafts() {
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
    if target == cursor, catalog.cursor == cursor {
      refreshWatchedConversations()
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
    catalog = store.workspaceCatalog()
    cursor = store.workspaceCursor
    var next: [UUID: WorkspaceConversation] = [:]
    for id in watchedThreads {
      if let conversation = store.workspaceConversation(id) { next[id] = conversation }
    }
    conversations = next
  }

  private func apply(_ batch: WorkspaceDeltaBatch) {
    for delta in batch.deltas {
      switch delta {
      case .catalog(let catalog):
        self.catalog = catalog
      case .conversation(let conversation):
        conversations[conversation.thread.id] = conversation
        if let index = catalog.threads.firstIndex(where: { $0.id == conversation.thread.id }) {
          catalog.threads[index] = conversation.thread
        }
      case .draft:
        break
      }
    }
    cursor = batch.to
    catalog.cursor = batch.to
    refreshWatchedConversations()
  }

  private func refreshWatchedConversations() {
    for id in watchedThreads {
      if let conversation = store.workspaceConversation(id) {
        conversations[id] = conversation
      }
    }
    catalog = store.workspaceCatalog()
    cursor = store.workspaceCursor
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
      if let conversation = store.workspaceConversation(id) {
        conversations[id] = conversation
      }
    }
    rearmObservation()
  }

  private func startObserving() {
    guard !observing else { return }
    observing = true
    observeOnce()
  }

  private func rearmObservation() {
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
        self.store.refreshWorkspaceAfterExternalChange()
        self.pull()
        self.observeOnce()
      }
    }
  }

  private func touchStore() {
    _ = store.workspaceLiveTick
    _ = store.contextUsageByThread
    _ = store.errorMessage
    _ = store.notificationsDenied
    _ = store.active.count
    _ = store.groupTasks.count
    _ = store.nextRoomResponder
    let agents = (try? store.context.fetch(FetchDescriptor<Agent>())) ?? []
    for agent in agents {
      _ = agent.name
      _ = agent.runtime
      _ = agent.enabled
      _ = agent.avatarShape
      _ = agent.avatarColor
      _ = agent.about
      _ = agent.defaultWorkdir
      _ = agent.proactiveMinutes
      _ = agent.permissionMode
      _ = agent.model
      _ = agent.effort
      _ = agent.botThreadID
    }
    let threads = (try? store.context.fetch(FetchDescriptor<ChatThread>())) ?? []
    for thread in threads {
      _ = thread.title
      _ = thread.updatedAt
      _ = thread.archived
      _ = thread.draft
      _ = thread.preview
      _ = thread.hasUnreadTaskUpdate
      _ = thread.hasUnreadTaskFailure
      _ = thread.firstUnreadReplySequence
      _ = thread.workingDirectory
      _ = thread.binaryPath
      _ = thread.savedTasks
      _ = thread.agent?.id
      for member in thread.members { _ = member.position; _ = member.agent?.id }
      if watchedThreads.contains(thread.id) {
        for message in thread.messages {
          _ = message.text
          _ = message.thinking
          _ = message.hidden
          _ = message.reaction
          _ = message.sequence
          _ = message.delivery
          _ = message.artifacts
          _ = message.dispatchedTask
          _ = message.sourceMessageIDs
          _ = message.kind
          _ = message.run?.status
          _ = message.run?.duration
          _ = message.run?.errorMessage
          if let run = message.run {
            for segment in run.segments {
              _ = segment.text
              _ = segment.kind
              _ = segment.sequence
            }
            for step in run.steps {
              _ = step.name
              _ = step.outcome
              _ = step.summary
              _ = step.result
              _ = step.duration
            }
          }
        }
        _ = store.activity(for: thread)
        for worker in store.activeWorkers(in: thread) {
          _ = store.activity(for: worker)
        }
      }
    }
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
