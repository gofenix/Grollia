import Foundation
import SwiftData
import Testing
import UserNotifications

@testable import LokiCore

@MainActor
final class FakeSubscriptionNotificationCenter: SubscriptionNotificationCenter {
  var status: SubscriptionNotificationAuthorization = .authorized
  var grantOnRequest = true
  var addError: Error?
  var pending: Set<String> = []
  var delivered: Set<String> = []
  var added: [UNNotificationRequest] = []
  var authorizationRequests = 0

  func authorizationStatus() async -> SubscriptionNotificationAuthorization { status }

  func requestAuthorization() async -> Bool {
    authorizationRequests += 1
    status = grantOnRequest ? .authorized : .denied
    return grantOnRequest
  }

  func add(_ request: UNNotificationRequest) async throws {
    if let addError { throw addError }
    added.append(request)
    delivered.insert(request.identifier)
  }

  func pendingIdentifiers() async -> Set<String> { pending }
  func deliveredIdentifiers() async -> Set<String> { delivered }
}

@MainActor @Suite(.serialized) struct SubscriptionNotificationBridgeTests {
  @Test func successfulAddUsesNoticeIdentifierAndAcknowledges() async throws {
    let fixture = try makeFixture()
    defer { fixture.cleanup() }
    try await fixture.dispatchImpact()
    let identifier = try #require(fixture.store.pendingSubscriptionNotices().first?.deliveryIdentifier)
    await fixture.bridge.flush()
    #expect(fixture.center.added.count == 1)
    #expect(fixture.center.added[0].identifier == identifier)
    #expect(fixture.center.added[0].content.userInfo["thread"] as? String == fixture.thread.id.uuidString)
    #expect(fixture.store.pendingSubscriptionNotices().isEmpty)
    let item = try #require(fixture.outboxItem())
    #expect(item.status == .delivered)
    #expect(item.receipt == fixture.deliveryID)
  }

  @Test func failedAddKeepsUnknownAndDoesNotResend() async throws {
    let fixture = try makeFixture()
    defer { fixture.cleanup() }
    fixture.center.addError = HostError.transport("add failed")
    try await fixture.dispatchImpact()
    await fixture.bridge.flush()
    #expect(fixture.center.added.isEmpty)
    let pending = try #require(fixture.store.pendingSubscriptionNotices().first)
    #expect(pending.status == .unknown)
    #expect(pending.receipt.isEmpty)
    fixture.store.checkInitiative()
    await fixture.bridge.flush()
    #expect(fixture.center.added.isEmpty)
    #expect(fixture.store.pendingSubscriptionNotices().first?.status == .unknown)
  }

  @Test func startReconcilesPendingAndDeliveredWithoutReposting() async throws {
    let fixture = try makeFixture(attachOnCreate: false)
    defer { fixture.cleanup() }
    try await fixture.dispatchImpact()
    await fixture.bridge.flush()
    #expect(fixture.center.added.isEmpty)
    let pending = try #require(fixture.store.pendingSubscriptionNotices().first)
    #expect(pending.status == .unknown)
    fixture.center.pending.insert(pending.deliveryIdentifier)
    await fixture.bridge.start()
    #expect(fixture.center.added.isEmpty)
    #expect(fixture.store.pendingSubscriptionNotices().isEmpty)
    #expect(fixture.outboxItem()?.status == .delivered)
  }

  @Test func missingOSRecordKeepsUnknownAndDoesNotResend() async throws {
    let fixture = try makeFixture(attachOnCreate: false)
    defer { fixture.cleanup() }
    try await fixture.dispatchImpact()
    await fixture.bridge.flush()
    await fixture.bridge.start()
    #expect(fixture.center.added.isEmpty)
    #expect(fixture.store.pendingSubscriptionNotices().first?.status == .unknown)
    fixture.store.checkInitiative()
    await fixture.bridge.flush()
    #expect(fixture.center.added.isEmpty)
  }

  @Test func authorizationIsRequestedOnlyForAnActualNotice() async throws {
    let fixture = try makeFixture()
    defer { fixture.cleanup() }
    fixture.center.status = .notDetermined
    await fixture.bridge.start()
    #expect(fixture.center.authorizationRequests == 0)
    try await fixture.dispatchImpact()
    await fixture.bridge.flush()
    #expect(fixture.center.authorizationRequests == 1)
    #expect(fixture.center.added.count == 1)
  }

  @Test func muteAndDeniedSkipPosting() async throws {
    let muted = try makeFixture()
    defer { muted.cleanup() }
    muted.store.noticePreferences.mute = true
    try await muted.dispatchImpact()
    await muted.bridge.flush()
    #expect(muted.center.added.isEmpty)

    let denied = try makeFixture()
    defer { denied.cleanup() }
    denied.center.status = .denied
    await denied.bridge.refreshAuthorization()
    #expect(denied.store.notificationsDenied)
    try await denied.dispatchImpact()
    await denied.bridge.flush()
    #expect(denied.center.added.isEmpty)
  }

  @Test func wakeReconcilesThenTicksWithoutDuplicateAttach() async throws {
    let fixture = try makeFixture()
    defer { fixture.cleanup() }
    fixture.bridge.attach()
    fixture.bridge.attach()
    try await fixture.dispatchImpact()
    await fixture.bridge.flush()
    #expect(fixture.center.added.count == 1)
    let probes = fixture.synthetic.probeCount
    await fixture.bridge.handleWake()
    #expect(fixture.synthetic.probeCount >= probes)
    #expect(fixture.center.added.count == 1)
  }

  @Test func independentHostWakeUsesRealSessionStoreAndFakeCenter() async throws {
    let directory = try isolatedDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let runtime = HostRuntime(
      configuration: HostConfiguration(
        storeURL: directory.appending(path: "HostNotify.store"), role: .independent))
    let store = try runtime.start(seed: true, runBackground: false)
    let center = FakeSubscriptionNotificationCenter()
    runtime.installSubscriptionNotifications(center: center)
    runtime.installSubscriptionNotifications(center: center)
    await runtime.startSubscriptionNotifications()
    let bot = Agent(name: "Host Tracker", runtime: .pi)
    store.context.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    store.installSubscriptionSources(SubscriptionSourceCatalog())
    store.setSyntheticSnapshot(
      locator: "t3", snapshot: .init(cursorToken: "T0", cursorSequence: 0, events: []))
    _ = store.createExplicitSubscription(
      bot: bot, thread: thread, sourceKind: .synthetic, locator: "t3")
    try runtime.checkInitiative()
    store.setSyntheticSnapshot(
      locator: "t3",
      snapshot: .init(
        cursorToken: "T1", cursorSequence: 1,
        events: [RawSourceEvent(externalID: "T1", sequence: 1, title: "T1", untrustedBody: "impact")]
      ))
    await runtime.handleWake()
    #expect(center.added.count == 1)
    #expect(store.pendingSubscriptionNotices().isEmpty)
    await runtime.handleWake()
    #expect(center.added.count == 1)
    await runtime.stop()
  }

  private func makeFixture(attachOnCreate: Bool = true) throws -> Fixture {
    SubscriptionNetworkGate.allowNetwork = false
    let directory = try isolatedDirectory()
    let container = try Persistence.makeContainer(
      at: directory.appending(path: "Notify.store"))
    let store = SessionStore(context: container.mainContext)
    let bot = Agent(name: "Tracker", runtime: .pi)
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    let synthetic = SyntheticSource()
    store.installSubscriptionSources(SubscriptionSourceCatalog(synthetic: synthetic))
    store.setSyntheticSnapshot(
      locator: "t3", snapshot: .init(cursorToken: "T0", cursorSequence: 0, events: []))
    _ = store.createExplicitSubscription(
      bot: bot, thread: thread, sourceKind: .synthetic, locator: "t3")
    store.checkInitiative()
    let center = FakeSubscriptionNotificationCenter()
    let bridge = SubscriptionNotificationBridge(store: store, center: center)
    if attachOnCreate { bridge.attach() }
    return Fixture(
      directory: directory, container: container, store: store, thread: thread,
      synthetic: synthetic, center: center, bridge: bridge)
  }
}

@MainActor
private struct Fixture {
  let directory: URL
  let container: ModelContainer
  let store: SessionStore
  let thread: ChatThread
  let synthetic: SyntheticSource
  let center: FakeSubscriptionNotificationCenter
  let bridge: SubscriptionNotificationBridge
  var deliveryID: String {
    store.pendingSubscriptionNotices().first?.deliveryIdentifier
      ?? center.added.first?.identifier ?? ""
  }

  func dispatchImpact() async throws {
    store.setSyntheticSnapshot(
      locator: "t3",
      snapshot: .init(
        cursorToken: "T1", cursorSequence: 1,
        events: [RawSourceEvent(externalID: "T1", sequence: 1, title: "T1", untrustedBody: "impact")]
      ))
    store.checkInitiative()
  }

  func outboxItem() -> SubscriptionOutboxItem? {
    (try? container.mainContext.fetch(FetchDescriptor<SubscriptionOutboxItem>()))?.first
  }

  func cleanup() {
    bridge.detach()
    try? FileManager.default.removeItem(at: directory)
  }
}
