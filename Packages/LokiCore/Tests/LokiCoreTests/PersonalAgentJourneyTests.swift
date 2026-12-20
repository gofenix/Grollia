import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor private final class JourneyWorker: RuntimeConnection {
  var permissions: [PermissionRequest] = []
  var acceptsSteering: Bool { true }
  var events: [(RuntimeEvent) -> Void] = []
  func start(binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image], session: @escaping (String) -> Void,
    emit: @escaping (RuntimeEvent) -> Void) throws {
    session(UUID().uuidString)
    events.append(emit)
  }
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws { events.append(emit) }
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() {}
}

/// Simulated calendar and sources. No model, notification center, credentials or live forge.
@MainActor struct PersonalAgentJourneyTests {
  @Test func sevenDaysWithInterruptedPublication() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let repo = root.appending(path: "repo")
    try FileManager.default.createDirectory(at: repo.appending(path: "Sources"), withIntermediateDirectories: true)
    let git = ManagedPublicationIsolation.resolveGitBinary()
    func run(_ args: [String]) throws {
      _ = try ManagedPublicationGit.run(args, directory: repo.path, gitBinary: git,
        environment: ManagedPublicationIsolation.sanitizedEnvironment(home: root.path, scratch: root.path))
    }
    try run(["init", "-b", "main"])
    try "old".write(to: repo.appending(path: "Sources/Adapter.swift"), atomically: true, encoding: .utf8)
    try run(["add", "-A"])
    try run(["-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "baseline"])
    let baseline = try ManagedPublicationGit.head(repository: repo.path, gitBinary: git)
    let start = try #require(ISO8601DateFormatter().date(from: "2030-05-06T09:00:00+08:00"))
    func day(_ d: Int, _ minutes: Int = 0) -> Date {
      start.addingTimeInterval(Double((d - 1) * 86400 + minutes * 60))
    }
    let worker = JourneyWorker()
    let db = root.appending(path: "journey.store")
    let forgeFile = root.appending(path: "fake.json")
    let source = SyntheticSource()
    var deliveries: [SubscriptionDeliveryNotice] = []
    func open(_ forge: ManagedPublicationFakeForge) throws -> (ModelContainer, SessionStore) {
      let container = try Persistence.makeContainer(at: db)
      let store = SessionStore(context: container.mainContext, makeCodex: { _ in worker })
      store.publicationForge = forge
      store.publicationRoot = root.appending(path: "managed")
      store.installSubscriptionSources(SubscriptionSourceCatalog(synthetic: source))
      store.noticePreferences.mute = false
      store.setSubscriptionDeliveryHandler { [weak store] notice in
        deliveries.append(notice)
        _ = store?.acknowledgeSubscriptionDelivery(notice.identifier, receipt: "fake-" + notice.identifier)
      }
      return (container, store)
    }
    func feed(_ name: String, _ revisions: [Int]) {
      let events = revisions.map { n in
        RawSourceEvent(externalID: name + String(n), sequence: n,
          title: name + String(n), untrustedBody: "session restore impacts Loki")
      }
      let last = revisions.max() ?? 0
      source.setSnapshot(locator: name, snapshot: .init(cursorToken: name + String(last),
        cursorSequence: last, events: events))
    }
    let tID: UUID, gID: UUID, factID: UUID
    do {
      let forge = ManagedPublicationFakeForge(stateURL: forgeFile)
      let (container, store) = try open(forge)
      defer { withExtendedLifetime(container) {} }
      let bot = try #require(store.createBot(name: "Tracker", runtime: .codex, workdir: repo.path))
      let thread = try #require(store.homeThread(for: bot))
      thread.binaryPath = "/bin/echo"
      factID = try #require(store.rememberWikiFact(WikiDraft(key: "preference.summary",
        value: "unique-old-preference", scope: .bot(bot.id), botID: bot.id, origin: .userStated,
        sourceKind: .user, sourceID: "D1", confirm: true))).id
      feed("T", [0])
      feed("G", [0])
      tID = try #require(store.createExplicitSubscription(bot: bot, thread: thread,
        sourceKind: .synthetic, locator: "T", now: day(1)))
      gID = try #require(store.createExplicitSubscription(bot: bot, thread: thread,
        sourceKind: .synthetic, locator: "G", now: day(1)))
      store.tickSubscriptions(now: day(1))
      #expect(deliveries.isEmpty)
      feed("G", [2, 2, 1])
      store.tickSubscriptions(now: day(2))
      #expect(deliveries.count == 1)
      #expect(deliveries.last?.body.contains("G2") == true)

      feed("T", [1])
      store.tickSubscriptions(now: day(3))
      let first = try #require(store.applyDelegationCommand(.init(kind: .start, threadID: thread.id,
        prompt: "T1 analysis")).snapshot)
      let next = store.applyDelegationCommand(.init(kind: .steer, taskID: first.id,
        expectedRevision: first.revision, note: "这次仅摘要"))
      #expect(next.accepted)
      try #require(worker.events.count == 2)
      worker.events[0](.text("STALE"))
      worker.events[1](.text("T1 summary"))
      worker.events[1](.done)
      #expect(!thread.messages.contains { $0.text.contains("STALE") })
      #expect(thread.messages.contains { $0.text.contains("T1 summary") })
      #expect(deliveries.count == 2)

      store.noticePreferences.mute = true
      feed("T", [2])
      store.forceSyntheticProbe(locator: "T", result: .init(status: .rateLimited, requestCount: 1,
        cursorToken: "T1", cursorSequence: 1, retryAfter: 60))
      store.tickSubscriptions(now: day(4))
      store.forceSyntheticProbe(locator: "T", result: nil)
      store.tickSubscriptions(now: day(4).addingTimeInterval(30))
      #expect(store.subscriptionSnapshots(for: bot).first { $0.id == tID }?.cursorToken == "T1")
      store.tickSubscriptions(now: day(4, 2))
      let auth = ManagedPublicationAuthorization(repository: repo.path, targetBranch: "main",
        baselineCommit: baseline, allowedPathPrefixes: ["Sources"], allowedActions: [.push, .createPR],
        authorizationVersion: 1, instructionVersion: 1, changeID: "T2",
        trustedTestCommand: ["/usr/bin/grep", "-q", "restored", "Sources/Adapter.swift"])
      let diff = """
        {"schema":"loki.managed-publication.diff.v1","schemaVersion":1,"changeID":"T2",
         "sourceID":"\(tID.uuidString)","title":"Restore","summary":"T2 session restore",
         "files":[{"path":"Sources/Adapter.swift","action":"modify","contents":"restored"}],
         "evidence":[{"kind":"commit","locator":"T2","detail":"isolated"}]}
        """
      let draft = try await store.preparePublication(subscriptionID: tID, authorization: auth,
        analysis: diff, publishAt: day(5, 30))
      try store.approvePublication(subscriptionID: tID, changeID: "T2", patchHash: draft.patchHash)
      #expect(store.cancelSubscriptionCheck(tID))
      #expect(store.publicationChanges(subscriptionID: tID).first { $0.externalID == "T2" }?.status == "scheduled")
      for notice in store.pendingSubscriptionNotices() {
        _ = store.markSubscriptionNoticeRead(notice.dedupeKey)
      }
      #expect(deliveries.count == 2)
      store.noticePreferences.mute = false
      await store.tickPublications(now: day(5, 29))
      #expect(forge.snapshot.pushRequests == 0)
      forge.update { $0.crashAfterPullRequest = true }
      await store.tickPublications(now: day(5, 30))
      #expect(forge.snapshot.pullRequestRequests == 1)
    }
    let forge = ManagedPublicationFakeForge(stateURL: forgeFile)
    forge.update { $0.crashAfterPullRequest = false }
    let (container, store) = try open(forge)
    defer { withExtendedLifetime(container) {} }
    let bot = try #require(try store.context.fetch(FetchDescriptor<Agent>()).first)
    await store.tickPublications(now: day(5, 31))
    store.tickSubscriptions(now: day(5, 31))
    #expect(deliveries.count == 3)
    #expect(deliveries.last?.dedupeKey.hasPrefix("publication|") == true)
    let publication = try #require(store.publicationChanges(subscriptionID: tID).first { $0.externalID == "T2" })
    #expect(publication.status == "waitingForCI")
    #expect(publication.prID != nil)
    let home = try #require(store.homeThread(for: bot))
    let eventCount = worker.events.count
    let pending = try #require(store.applyDelegationCommand(.init(kind: .start, threadID: home.id,
      prompt: "G3 analysis")).snapshot)
    try #require(worker.events.count == eventCount + 1)
    feed("G", [3])
    #expect(store.cancelSubscriptionCheck(gID, changeIDs: ["G3"]))
    store.tickSubscriptions(now: day(6, 240))
    let cancelled = store.applyDelegationCommand(.init(kind: .cancel, taskID: pending.id, expectedRevision: pending.revision))
    #expect(cancelled.accepted)
    worker.events[eventCount](.text("LATE-G3"))
    worker.events[eventCount](.done)
    #expect(!home.messages.contains { $0.text.contains("LATE-G3") })
    #expect(store.delegationSnapshot(for: pending.id)?.status == .cancelled)
    store.tickSubscriptions(now: day(6, 241))
    #expect(deliveries.count == 3)
    #expect(store.subscriptionSnapshots(for: bot).first { $0.id == gID }?.enabled == true)
    #expect(store.forgetWikiFact(factID) != nil)
    feed("G", [4])
    feed("T", [2])
    store.tickSubscriptions(now: day(7))
    await store.tickPublications(now: day(7))
    #expect(deliveries.count == 4)
    #expect(Set(deliveries.map(\.identifier)).count == 4)
    #expect(deliveries.last?.body.contains("G4") == true)
    #expect(store.searchWiki(query: "summary", scope: WikiQueryScope(botID: bot.id)).isEmpty)
    #expect(forge.snapshot.pushRequests == 1)
    #expect(forge.snapshot.pullRequestRequests == 1)
    #expect(store.subscriptionMetrics().modelInvocations == 0)
    let cursors = store.subscriptionSnapshots(for: bot)
    #expect(cursors.first { $0.id == tID }?.cursorToken == "T2")
    #expect(cursors.first { $0.id == gID }?.cursorToken == "G4")
    #expect(!store.knowledgeTurnInjection(agent: bot, thread: home, query: "summary", resident: false)
      .promptSuffix.contains("unique-old-preference"))
    #expect(store.pendingSubscriptionNotices().isEmpty)
  }
}
