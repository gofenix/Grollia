import CryptoKit
import Foundation
import SwiftData

public enum InitiativeMode: String, Codable, Sendable {
  case off, observe, auto
}

public enum SubscriptionOrigin: String, Codable, Sendable {
  case explicit, auto, piWatch
}

public enum SubscriptionSourceKind: String, Codable, Sendable {
  case localGit, githubReleases, synthetic
}

public enum SubscriptionScopeKind: String, Codable, Sendable {
  case user, project, bot
}

public enum InitiativeAction: String, Codable, Sendable {
  case send, skip, `defer`
}

public enum OutboxStatus: String, Codable, Sendable {
  case pending, deferred, delivered, unknown, cancelled, skippedRead
}

public enum OneShotStatus: String, Codable, Sendable {
  case pending, due, processed, cancelled, gap
}

public struct IsolatedDiff: Codable, Equatable, Sendable {
  public var changeID: String
  public var sourceKey: String
  public var title: String
  public var summary: String
  public var impact: String
  public var evidence: [String]
  public var sequence: Int
  public init(changeID: String, sourceKey: String, title: String, summary: String,
    impact: String, evidence: [String], sequence: Int) {
    self.changeID = changeID
    self.sourceKey = sourceKey
    self.title = title
    self.summary = summary
    self.impact = impact
    self.evidence = evidence
    self.sequence = sequence
  }
}

public struct SubscriptionSnapshot: Identifiable, Equatable, Sendable {
  public var id: UUID
  public var botID: UUID
  public var threadID: UUID
  public var targetJobID: UUID? = nil
  public var sourceKind: SubscriptionSourceKind
  public var locator: String
  public var origin: SubscriptionOrigin
  public var enabled: Bool
  public var baselineEstablished: Bool
  public var cursorToken: String
  public var cursorSequence: Int
  public var lastError: String?
  public var coverageGap: String?
  public var nextCheckAt: Date?
  public var authPaused: Bool
}

public struct SubscriptionMetrics: Equatable, Sendable {
  public var probeRequests = 0
  public var modelInvocations = 0
  public var notifications = 0
  public var toolExecutions = 0
  public var writes = 0
  public var coalescedRounds = 0
}

/// OS notification payload. `identifier` is stable across retries and restarts.
public struct SubscriptionDeliveryNotice: Equatable, Sendable {
  public var identifier: String
  public var dedupeKey: String
  public var threadID: UUID
  public var messageID: UUID?
  public var title: String
  public var body: String
  public init(identifier: String, dedupeKey: String, threadID: UUID, messageID: UUID? = nil,
    title: String, body: String) {
    self.identifier = identifier
    self.dedupeKey = dedupeKey
    self.threadID = threadID
    self.messageID = messageID
    self.title = title
    self.body = body
  }
}

public struct SourceProbeRequest: Equatable, Sendable {
  public var kind: SubscriptionSourceKind
  public var locator: String
  public var cursorToken: String
  public var cursorSequence: Int
  public var baselineEstablished: Bool
}

public struct RawSourceEvent: Equatable, Sendable {
  public var externalID: String
  public var sequence: Int
  public var title: String
  var publicationData: Data?
  public var untrustedBody: String
  public init(externalID: String, sequence: Int, title: String, untrustedBody: String) {
    self.externalID = externalID
    self.sequence = sequence
    self.title = title
    self.untrustedBody = untrustedBody
  }
}

public enum SourceProbeStatus: Equatable, Sendable {
  case baseline, unchanged, changed, authFailed, rateLimited, failed, cancelled
}

public struct SourceProbeResult: Equatable, Sendable {
  public var status: SourceProbeStatus
  public var requestCount: Int
  public var cursorToken: String
  public var cursorSequence: Int
  public var events: [RawSourceEvent]
  public var retryAfter: TimeInterval?
  public var error: String?
  public var coverageGap: String?
  public init(status: SourceProbeStatus, requestCount: Int, cursorToken: String,
    cursorSequence: Int, events: [RawSourceEvent] = [], retryAfter: TimeInterval? = nil,
    error: String? = nil, coverageGap: String? = nil) {
    self.status = status
    self.requestCount = requestCount
    self.cursorToken = cursorToken
    self.cursorSequence = cursorSequence
    self.events = events
    self.retryAfter = retryAfter
    self.error = error
    self.coverageGap = coverageGap
  }
}

enum SubscriptionDigest {
  static func sha256(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}

@Model public final class InitiativePolicy {
  @Attribute(.unique) public var botID: UUID
  public var modeRaw: String
  public var quietStartMinute: Int?
  public var quietEndMinute: Int?
  public var timeZoneIdentifier: String
  public var dailyHostLimit: Int
  public var hostRequestsToday: Int
  public var hostRequestDay: String
  public var perCheckInferenceLimit: Int
  public var mode: InitiativeMode {
    get { InitiativeMode(rawValue: modeRaw) ?? .off }
    set { modeRaw = newValue.rawValue }
  }
  public init(botID: UUID, mode: InitiativeMode = .off) {
    self.botID = botID
    modeRaw = mode.rawValue
    timeZoneIdentifier = "Asia/Shanghai"
    dailyHostLimit = 30
    hostRequestsToday = 0
    hostRequestDay = ""
    perCheckInferenceLimit = 3
  }
}

@Model public final class Subscription {
  @Attribute(.unique) public var id: UUID
  public var botID: UUID
  public var threadID: UUID
  public var targetJobID: UUID? = nil
  public var sourceKindRaw: String
  public var locator: String
  public var scopeKindRaw: String
  public var scopeID: String
  public var originRaw: String
  public var impactCriteria: String
  public var enabled: Bool
  public var intervalSeconds: TimeInterval
  public var dailyMinute: Int?
  public var nextCheckAt: Date?
  public var lastCheckAt: Date?
  public var baselineEstablished: Bool
  public var checkGeneration: Int
  public var cancelledChangeIDsData: Data?
  public var createdAt: Date
  public var sourceKind: SubscriptionSourceKind {
    get { SubscriptionSourceKind(rawValue: sourceKindRaw) ?? .synthetic }
    set { sourceKindRaw = newValue.rawValue }
  }
  public var origin: SubscriptionOrigin {
    get { SubscriptionOrigin(rawValue: originRaw) ?? .explicit }
    set { originRaw = newValue.rawValue }
  }
  public var scopeKind: SubscriptionScopeKind {
    get { SubscriptionScopeKind(rawValue: scopeKindRaw) ?? .bot }
    set { scopeKindRaw = newValue.rawValue }
  }
  public var cancelledChangeIDs: Set<String> {
    get { Set(StoredJSON.decode(cancelledChangeIDsData) ?? []) }
    set { cancelledChangeIDsData = StoredJSON.encode(Array(newValue).sorted()) }
  }
  public var sourceKey: String {
    "\(sourceKind.rawValue)|\(locator)|\(scopeKind.rawValue)|\(scopeID)"
  }
  public init(botID: UUID, threadID: UUID, sourceKind: SubscriptionSourceKind, locator: String,
    origin: SubscriptionOrigin, scopeKind: SubscriptionScopeKind = .bot, scopeID: String? = nil,
    impactCriteria: String = "", intervalSeconds: TimeInterval = 0, dailyMinute: Int? = nil,
    now: Date = .now, targetJobID: UUID? = nil) {
    id = UUID()
    self.botID = botID
    self.threadID = threadID
    self.targetJobID = targetJobID
    sourceKindRaw = sourceKind.rawValue
    self.locator = locator
    scopeKindRaw = scopeKind.rawValue
    self.scopeID = scopeID ?? botID.uuidString
    originRaw = origin.rawValue
    self.impactCriteria = impactCriteria
    enabled = true
    self.intervalSeconds = intervalSeconds
    self.dailyMinute = dailyMinute
    nextCheckAt = now
    baselineEstablished = false
    checkGeneration = 0
    createdAt = now
  }
}

@Model public final class SourceCursor {
  @Attribute(.unique) public var subscriptionID: UUID
  public var sourceKey: String
  public var token: String
  public var sequence: Int
  public var digest: String
  public var lastConfirmedAt: Date?
  public var backoffUntil: Date?
  public var consecutiveFailures: Int
  public var authPaused: Bool
  public var authAlertSent: Bool
  public var coverageGap: String
  public var lastError: String
  public init(subscriptionID: UUID, sourceKey: String) {
    self.subscriptionID = subscriptionID
    self.sourceKey = sourceKey
    token = ""
    sequence = 0
    digest = ""
    consecutiveFailures = 0
    authPaused = false
    authAlertSent = false
    coverageGap = ""
    lastError = ""
  }
}

@Model public final class SourceInboxItem {
  @Attribute(.unique) public var dedupeKey: String
  public var subscriptionID: UUID
  public var botID: UUID
  public var sourceKey: String
  public var scope: String
  public var externalID: String
  public var sequence: Int
  public var title: String
  public var bodyDigest: String
  /// Isolated payload. Never forwarded to workers or used as a command.
  var publicationData: Data?
  public var untrustedBody: String
  public var receivedAt: Date
  public var processed: Bool
  public var cancelled: Bool
  public init(dedupeKey: String, subscriptionID: UUID, botID: UUID, sourceKey: String,
    scope: String, externalID: String, sequence: Int, title: String, untrustedBody: String,
    now: Date) {
    self.dedupeKey = dedupeKey
    self.subscriptionID = subscriptionID
    self.botID = botID
    self.sourceKey = sourceKey
    self.scope = scope
    self.externalID = externalID
    self.sequence = sequence
    self.title = title
    bodyDigest = SubscriptionDigest.sha256(untrustedBody)
    self.untrustedBody = untrustedBody
    receivedAt = now
    processed = false
    cancelled = false
  }
}

@Model public final class InitiativeDecision {
  @Attribute(.unique) public var id: UUID
  public var subscriptionID: UUID
  public var actionRaw: String
  public var reason: String
  public var evidence: String
  public var changeIDsData: Data?
  public var createdAt: Date
  public var action: InitiativeAction {
    get { InitiativeAction(rawValue: actionRaw) ?? .skip }
    set { actionRaw = newValue.rawValue }
  }
  public init(subscriptionID: UUID, action: InitiativeAction, reason: String, evidence: String,
    changeIDs: [String], now: Date) {
    id = UUID()
    self.subscriptionID = subscriptionID
    actionRaw = action.rawValue
    self.reason = reason
    self.evidence = evidence
    changeIDsData = StoredJSON.encode(changeIDs)
    createdAt = now
  }
}

@Model public final class SubscriptionOutboxItem {
  @Attribute(.unique) public var dedupeKey: String
  public var id: UUID
  public var subscriptionID: UUID
  public var botID: UUID
  public var threadID: UUID
  public var body: String
  public var statusRaw: String
  public var earliestDelivery: Date
  public var attempts: Int
  public var receipt: String
  public var read: Bool
  public var changeIDsData: Data?
  public var createdAt: Date
  public var deliveredAt: Date?
  /// Durable in-app result already written. Independent of OS notification receipt.
  public var inAppRecorded: Bool
  public var inAppMessageID: UUID?
  /// Stable OS notification identifier. Survives retries and process restarts.
  public var deliveryIdentifier: String
  public var status: OutboxStatus {
    get { OutboxStatus(rawValue: statusRaw) ?? .pending }
    set { statusRaw = newValue.rawValue }
  }
  public var changeIDs: [String] {
    get { StoredJSON.decode(changeIDsData) ?? [] }
    set { changeIDsData = StoredJSON.encode(newValue) }
  }
  public init(dedupeKey: String, subscriptionID: UUID, botID: UUID, threadID: UUID,
    body: String, changeIDs: [String], now: Date) {
    self.dedupeKey = dedupeKey
    let identifier = UUID()
    id = identifier
    self.subscriptionID = subscriptionID
    self.botID = botID
    self.threadID = threadID
    self.body = body
    statusRaw = OutboxStatus.pending.rawValue
    earliestDelivery = now
    attempts = 0
    receipt = ""
    read = false
    changeIDsData = StoredJSON.encode(changeIDs)
    createdAt = now
    inAppRecorded = false
    inAppMessageID = nil
    deliveryIdentifier = identifier.uuidString
  }
}

@Model public final class ObserveCandidate {
  @Attribute(.unique) public var id: UUID
  public var botID: UUID
  public var sourceKindRaw: String
  public var locator: String
  public var evidence: String
  public var proposedAction: String
  public var createdAt: Date
  public init(botID: UUID, sourceKind: SubscriptionSourceKind, locator: String,
    evidence: String, proposedAction: String, now: Date = .now) {
    id = UUID()
    self.botID = botID
    sourceKindRaw = sourceKind.rawValue
    self.locator = locator
    self.evidence = evidence
    self.proposedAction = proposedAction
    createdAt = now
  }
}

@Model public final class OneShotCommitment {
  @Attribute(.unique) public var id: UUID
  public var botID: UUID
  public var threadID: UUID
  public var title: String
  public var dueAt: Date
  public var statusRaw: String
  public var gapNote: String
  public var processedAt: Date?
  public var status: OneShotStatus {
    get { OneShotStatus(rawValue: statusRaw) ?? .pending }
    set { statusRaw = newValue.rawValue }
  }
  public init(botID: UUID, threadID: UUID, title: String, dueAt: Date) {
    id = UUID()
    self.botID = botID
    self.threadID = threadID
    self.title = title
    self.dueAt = dueAt
    statusRaw = OneShotStatus.pending.rawValue
    gapNote = ""
  }
}
