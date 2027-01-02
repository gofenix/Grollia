import CryptoKit
import Foundation
import SwiftData

public struct HostRuntimeStatus: Equatable, Sendable {
  public var pid: Int32
  public var role: HostRole
  public var claiming: Bool
  public var accepting: Bool
  public var lockHeld: Bool
  public var storeOpened: Bool
  public var claimCount: Int
  public var cursor: WorkspaceCursor
}

/// Single-writer Host that opens the store only after the exclusive lock is held.
@MainActor
public final class HostRuntime: HostWorkspaceServing {
  public let configuration: HostConfiguration
  public private(set) var lock: HostLock?
  public private(set) var container: ModelContainer?
  public private(set) var store: SessionStore?
  public private(set) var journal: HostJournal?
  public private(set) var claiming = false
  public private(set) var accepting = false
  public private(set) var storeOpened = false
  private var modelActor: HostModelActor?
  private var background: Task<Void, Never>?
  private var openedBeforeContainer = false
  public private(set) var subscriptionNotifications: SubscriptionNotificationBridge?
  private var homeLab: HomeLabHostController?

  public func startIndependentHomeLab() {
    guard configuration.role == .independent, accepting, lock?.isHeld == true,
      homeLab == nil, let store else { return }
    do {
      let config = try HomeLabConfig.load()
      guard config.enabled else { return }
      let controller = HomeLabHostController(store: store, config: config)
      homeLab = controller
      controller.start()
    } catch {
      NSLog("LokiHost Home Lab configuration failed: %@", error.localizedDescription)
    }
  }

  private var handlingWake = false

  public init(configuration: HostConfiguration) {
    self.configuration = configuration
  }

  public var cursor: WorkspaceCursor {
    store?.workspaceCursor ?? journal?.cursor ?? WorkspaceCursor()
  }

  public var status: HostRuntimeStatus {
    HostRuntimeStatus(
      pid: getpid(), role: configuration.role, claiming: claiming, accepting: accepting,
      lockHeld: lock?.isHeld == true, storeOpened: storeOpened, claimCount: claimCount(),
      cursor: cursor)
  }

  /// Test seam: true only after the lock succeeded and before/without a failed pre-open.
  public var didAcquireLockBeforeOpen: Bool { openedBeforeContainer && lock?.isHeld == true }

  @discardableResult
  public func start(seed: Bool = true, runBackground: Bool = true) throws -> SessionStore {
    guard store == nil else { return store! }
    let acquired = try HostLock.acquire(storeURL: configuration.storeURL)
    lock = acquired
    openedBeforeContainer = true
    do {
      let container = try HostPersistence.makeContainer(at: configuration.storeURL)
      let context = ModelContext(container)
      context.autosaveEnabled = false
      let store = SessionStore(context: context)
      if seed { try store.seedIfNeeded() }
      self.container = container
      self.store = store
      self.journal = try HostJournal(url: configuration.journalURL)
      self.modelActor = HostModelActor(modelContainer: container)
      storeOpened = true
      accepting = true
      claiming = true
      store.resumePendingWork()
      store.refreshWorkspaceAfterExternalChange()
      if runBackground { startBackgroundLoop() }
      return store
    } catch {
      releaseStore()
      journal = nil
      acquired.release()
      lock = nil
      openedBeforeContainer = false
      throw error
    }
  }

  public func startBackgroundLoop() {
    background?.cancel()
    background = Task { @MainActor [weak self] in
      while let self, !Task.isCancelled {
        try? await Task.sleep(for: self.configuration.backgroundInterval)
        guard !Task.isCancelled, self.accepting, self.claiming, let store = self.store else { break }
        store.tickDelegation()
        store.checkInitiative()
        await self.subscriptionNotifications?.flush()
        store.refreshWorkspaceAfterExternalChange()
        _ = try? self.journal?.bump(kind: "tick")
      }
    }
  }

  /// Independent Host scheduling entry. Tests inject a fake center; production uses the system center.
  @discardableResult
  public func installSubscriptionNotifications(
    center: any SubscriptionNotificationCenter
  ) -> SubscriptionNotificationBridge? {
    guard claiming, let store else { return nil }
    if let subscriptionNotifications { return subscriptionNotifications }
    let bridge = SubscriptionNotificationBridge(store: store, center: center)
    subscriptionNotifications = bridge
    return bridge
  }

  public func startSubscriptionNotifications() async {
    await subscriptionNotifications?.start()
  }

  /// Sleep/wake: reconcile OS receipts for the same identifier, then tick immediately.
  public func handleWake() async {
    guard accepting, claiming, !handlingWake else { return }
    handlingWake = true
    defer { handlingWake = false }
    if let subscriptionNotifications {
      await subscriptionNotifications.handleWake()
    } else {
      store?.tickSubscriptions()
    }
    store?.tickDelegation()
    await subscriptionNotifications?.flush()
  }

  public func stopAccepting() {
    accepting = false
    claiming = false
    store?.shuttingDown = true
  }

  public func drain() async {
    stopAccepting()
    background?.cancel()
    background = nil
    let deadline = ContinuousClock.now + configuration.drainTimeout
    while ContinuousClock.now < deadline {
      guard let store else { break }
      if store.workerAdapters.isEmpty && store.active.isEmpty { break }
      try? await Task.sleep(for: .milliseconds(50))
    }
    store?.cancelAll()
    _ = store?.save()
    store?.refreshWorkspaceAfterExternalChange()
  }

  public func releaseStore() {
    store = nil
    container = nil
    modelActor = nil
    storeOpened = false
  }

  public func releaseLock() {
    lock?.release()
    lock = nil
    openedBeforeContainer = false
  }

  /// Stop claiming, drain in-flight work, flush, then release the exclusive lock.
  public func stop() async {
    stopAccepting()
    async let shutdown: Void = homeLab?.stop() ?? ()
    await drain()
    await shutdown
    homeLab = nil
    await subscriptionNotifications?.flush()
    subscriptionNotifications?.detach()
    subscriptionNotifications = nil
    releaseStore()
    journal = nil
    releaseLock()
  }

  public func handoff() throws -> WorkspaceHandoff {
    guard let store else { throw HostError.notOpen }
    return HostSnapshotBuilder.handoff(store: store)
  }

  public func catalog() throws -> WorkspaceCatalog {
    guard let store else { throw HostError.notOpen }
    return HostSnapshotBuilder.catalog(store: store)
  }

  public func conversation(threadID: UUID) throws -> WorkspaceConversation {
    guard let store else { throw HostError.notOpen }
    guard let conversation = HostSnapshotBuilder.conversation(store: store, threadID: threadID) else {
      throw HostError.snapshotUnavailable
    }
    return conversation
  }

  public func deltas(after cursor: WorkspaceCursor) throws -> WorkspaceDeltaBatch {
    guard let store else { throw HostError.notOpen }
    return HostSnapshotBuilder.deltas(store: store, after: cursor)
  }

  public func recover(from cursor: WorkspaceCursor) throws -> WorkspaceHandoff {
    let batch = try deltas(after: cursor)
    if batch.gap || cursor.revision == 0 { return try handoff() }
    return try handoff()
  }

  public func submit(_ command: WorkspaceCommand) throws -> WorkspaceCommandResult {
    guard accepting, let store, let journal else { throw HostError.stopped }
    let fingerprint = try fingerprint(for: command)
    if let replay = try journal.begin(commandID: command.id, fingerprint: fingerprint) {
      return replay
    }
    do {
      let result = store.applyWorkspaceCommand(command)
      try journal.complete(commandID: command.id, result: result)
      try journal.bump(kind: "command", threadID: threadID(of: command.body))
      return result
    } catch {
      try? journal.markInDoubt(commandID: command.id)
      throw error
    }
  }

  @discardableResult
  public func injectCallback(_ callback: DelegationCallback) throws -> Bool {
    guard accepting, let store, let journal else { throw HostError.stopped }
    let receipt = try journal.recordCallback(callback)
    if receipt.duplicate { return true }
    let accepted = store.recordDelegationCallback(callback)
    store.refreshWorkspaceAfterExternalChange()
    try journal.bump(kind: "callback")
    return accepted
  }

  public func checkInitiative(now: Date = .now) throws {
    guard accepting, claiming, let store else { throw HostError.stopped }
    store.tickDelegation(now: now)
    store.checkInitiative(now: now)
    store.refreshWorkspaceAfterExternalChange()
    try journal?.bump(kind: "initiative")
  }

  public func resumePendingWork() throws {
    guard accepting, claiming, let store else { throw HostError.stopped }
    store.resumePendingWork()
    store.refreshWorkspaceAfterExternalChange()
  }

  public func handle(_ request: HostRequest) async -> HostResponse {
    do {
      switch request {
      case .hello:
        return .hello(
          HostHello(
            pid: getpid(), role: configuration.role, cursor: cursor,
            storePath: configuration.storeURL.path, claiming: claiming))
      case .handoff:
        return .handoff(try handoff())
      case .catalog:
        return .catalog(try catalog())
      case .conversation(let id):
        return .conversation(try conversation(threadID: id))
      case .deltas(let cursor):
        return .deltas(try deltas(after: cursor))
      case .recover:
        return .handoff(try handoff())
      case .submit(let command):
        return .command(try submit(command))
      case .callback(let callback):
        let duplicate = journal?.callbackReceipts().contains {
          $0.source == callback.source && $0.scope == callback.scope
            && $0.externalEventID == callback.externalEventID
        } ?? false
        _ = try injectCallback(callback)
        return .callback(duplicate: duplicate)
      case .checkInitiative:
        try checkInitiative()
        return .ok
      case .resumePendingWork:
        try resumePendingWork()
        return .ok
      case .stop:
        await stop()
        return .ok
      }
    } catch {
      return .failed(error.localizedDescription)
    }
  }

  public func claimCount() -> Int {
    guard let store else { return 0 }
    let attempts = (try? store.context.fetch(FetchDescriptor<DelegationAttempt>())) ?? []
    return attempts.filter { $0.status == .running || $0.status == .claimed }.count
  }

  private func fingerprint(for command: WorkspaceCommand) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return Data(SHA256.hash(data: try encoder.encode(command))).base64EncodedString()
  }

  private func threadID(of body: WorkspaceCommandBody) -> UUID? {
    switch body {
    case .send(let threadID, _, _, _, _), .steer(let threadID, _), .cancelReply(let threadID),
      .archive(let threadID, _), .renameThread(let threadID, _),
      .updateRoomMembers(let threadID, _, _), .updateThreadComputer(let threadID, _, _),
      .markRepliesRead(let threadID, _), .markTaskUpdatesRead(let threadID),
      .recallQueued(let threadID, _), .retryReply(let threadID, _),
      .teachTask(let threadID, _, _, _, _), .pauseTask(let threadID, _, _),
      .removeTask(let threadID, _), .runTask(let threadID, _), .selectHarness(let threadID, _, _, _),
      .syncDraft(let threadID):
      return threadID
    case .persistDraft(let draft):
      return draft.threadID
    default:
      return nil
    }
  }
}

public enum HostBootstrap {
  /// Default app path stays in-process. Independent Host is opt-in and never auto-registers.
  @MainActor
  public static func openInProcess(
    configuration: HostConfiguration, seed: Bool = true, runBackground: Bool = false
  ) throws -> HostRuntime {
    var configuration = configuration
    configuration.role = .inProcess
    configuration.preferIndependentHost = false
    configuration.allowLoginItemRegistration = false
    let runtime = HostRuntime(configuration: configuration)
    try runtime.start(seed: seed, runBackground: runBackground)
    return runtime
  }
}
