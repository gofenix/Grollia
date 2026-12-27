import Foundation
import SwiftData

enum DelegationSchema {
  static let version = 1
  static let defaultSteerAckTimeout: TimeInterval = 30
  static let defaultLeaseDuration: TimeInterval = 120
  static let agingInterval: TimeInterval = 5 * 60
  static let agingCap: TimeInterval = 10 * 60
  static let maxPriority = 2
}

public enum DelegationStatus: String, Codable, Sendable {
  case queued, running, waiting, paused, cancelled, succeeded, failed, frozen, isolated
}

public enum DelegationPriority: Int, Codable, Sendable {
  case routine = 0
  case commitment = 1
  case named = 2
}

public enum DelegationAttemptStatus: String, Codable, Sendable {
  case claimed, running, completed, failed, cancelled, expired, superseded
}

public enum DelegationEffectStatus: String, Codable, Sendable {
  case intent, inFlight, confirmed, uncertain, skipped
}

public enum DelegationOutboxStatus: String, Codable, Sendable {
  case pending, delivering, delivered, unknown
}

public enum DelegationInboxKind: String, Codable, Sendable {
  case command, callback, event
}

public enum DelegationInboxStatus: String, Codable, Sendable {
  case pending, consumed, discarded, unmatched
}

public enum DelegationCommandKind: String, Codable, Sendable {
  case start, steer, revise, cancel, pause, resume, retry, wait, confirmUncertain
}

public enum DelegationUncertaintyResolution: String, Codable, Sendable {
  case noWrite, wrote, unknown
}

public struct DelegationTaskSnapshot: Codable, Equatable, Sendable {
  public let id: UUID
  public let revision: Int
  public let status: DelegationStatus
  public let workerMessageID: UUID?
  public let threadID: UUID
  public let prompt: String
  public let mayMutate: Bool
  public let fenceToken: Int
  public let freezeReason: String?
  public let sourceMessageIDs: [UUID]
  public let workerSessionID: String?
  public let resultSummary: String?
}

public struct DelegationCommand: Codable, Equatable, Sendable {
  public var kind: DelegationCommandKind
  public var taskID: UUID?
  public var expectedRevision: Int?
  public var threadID: UUID?
  public var prompt: String?
  public var note: String?
  public var sourceMessageIDs: [UUID]
  public var correlationID: String?
  public var resolution: DelegationUncertaintyResolution?

  public init(
    kind: DelegationCommandKind, taskID: UUID? = nil, expectedRevision: Int? = nil,
    threadID: UUID? = nil, prompt: String? = nil, note: String? = nil,
    sourceMessageIDs: [UUID] = [], correlationID: String? = nil,
    resolution: DelegationUncertaintyResolution? = nil
  ) {
    self.kind = kind
    self.taskID = taskID
    self.expectedRevision = expectedRevision
    self.threadID = threadID
    self.prompt = prompt
    self.note = note
    self.sourceMessageIDs = sourceMessageIDs
    self.correlationID = correlationID
    self.resolution = resolution
  }
}

public struct DelegationCommandResult: Codable, Equatable, Sendable {
  public let accepted: Bool
  public let reason: String?
  public let snapshot: DelegationTaskSnapshot?
}

public struct DelegationCallback: Codable, Equatable, Sendable {
  public var source: String
  public var scope: String
  public var externalEventID: String
  public var correlationID: String
  public var revision: Int
  public var upstreamSequence: Int
  public var payload: String

  public init(
    source: String, scope: String, externalEventID: String, correlationID: String,
    revision: Int, upstreamSequence: Int, payload: String = ""
  ) {
    self.source = source
    self.scope = scope
    self.externalEventID = externalEventID
    self.correlationID = correlationID
    self.revision = revision
    self.upstreamSequence = upstreamSequence
    self.payload = payload
  }
}

struct DelegationFence: Equatable {
  var taskID: UUID
  var revision: Int
  var token: Int
  var workerMessageID: UUID
}

struct PendingDelegationSteer {
  var taskID: UUID
  var workerMessageID: UUID
  var revision: Int
  var token: Int
  var deadline: Date
}

@Model public final class DelegationTask {
  @Attribute(.unique) public var id: UUID
  public var schemaVersion: Int
  public var revision: Int
  public var statusRaw: String
  public var prompt: String
  public var sourceMessageIDsData: Data?
  public var userLabel: String
  public var botID: UUID
  public var threadID: UUID
  public var workspace: String
  var launchRuntime: String?
  var launchBinary: String?
  var launchModel: String?
  var launchEffort: String?
  public var authorizationScope: String
  public var workerMessageID: UUID?
  public var workerSessionID: String?
  public var resultSummary: String?
  public var originWorkerMessageID: UUID?
  public var previousWorkerMessageIDsData: Data?
  public var savedTaskID: UUID?
  public var priorityRaw: Int
  public var queuedAt: Date
  public var nextWakeAt: Date?
  public var budgetRemaining: Int
  public var mayMutate: Bool
  public var freezeReason: String?
  public var resourceKey: String
  public var fenceToken: Int
  public var leaseExpiresAt: Date?
  public var waitCorrelationID: String?
  public var waitRevision: Int?
  public var lastCallbackSequence: Int
  public var createdAt: Date
  public var updatedAt: Date

  public init(
    id: UUID = UUID(), prompt: String, botID: UUID, threadID: UUID, workspace: String,
    sourceMessageIDs: [UUID] = [], at: Date = .now
  ) {
    self.id = id
    schemaVersion = DelegationSchema.version
    revision = 1
    statusRaw = DelegationStatus.queued.rawValue
    self.prompt = prompt
    sourceMessageIDsData = StoredJSON.encode(sourceMessageIDs)
    userLabel = ""
    self.botID = botID
    self.threadID = threadID
    self.workspace = workspace
    authorizationScope = "explicit"
    workerMessageID = id
    originWorkerMessageID = id
    previousWorkerMessageIDsData = nil
    savedTaskID = nil
    priorityRaw = DelegationPriority.named.rawValue
    queuedAt = at
    nextWakeAt = nil
    budgetRemaining = 3
    mayMutate = true
    freezeReason = nil
    resourceKey = threadID.uuidString
    fenceToken = 0
    leaseExpiresAt = nil
    waitCorrelationID = nil
    waitRevision = nil
    lastCallbackSequence = 0
    createdAt = at
    updatedAt = at
  }

  public var status: DelegationStatus {
    get { DelegationStatus(rawValue: statusRaw) ?? .queued }
    set { statusRaw = newValue.rawValue }
  }
  public var priority: DelegationPriority {
    get { DelegationPriority(rawValue: priorityRaw) ?? .named }
    set { priorityRaw = newValue.rawValue }
  }
  public var sourceMessageIDs: [UUID] {
    get { StoredJSON.decode(sourceMessageIDsData) ?? [] }
    set { sourceMessageIDsData = StoredJSON.encode(newValue) }
  }
  public var previousWorkerMessageIDs: [UUID] {
    get { StoredJSON.decode(previousWorkerMessageIDsData) ?? [] }
    set { previousWorkerMessageIDsData = StoredJSON.encode(newValue) }
  }
  public var snapshot: DelegationTaskSnapshot {
    DelegationTaskSnapshot(
      id: id, revision: revision, status: status, workerMessageID: workerMessageID,
      threadID: threadID, prompt: prompt, mayMutate: mayMutate, fenceToken: fenceToken,
      freezeReason: freezeReason, sourceMessageIDs: sourceMessageIDs,
      workerSessionID: workerSessionID, resultSummary: resultSummary)
  }
}

@Model public final class DelegationAttempt {
  @Attribute(.unique) public var id: UUID
  public var schemaVersion: Int
  public var taskID: UUID
  public var revision: Int
  public var token: Int
  public var statusRaw: String
  public var executor: String
  public var harness: String
  public var nativeSessionID: String?
  public var runID: UUID?
  public var workerMessageID: UUID
  public var mayMutate: Bool
  public var leaseExpiresAt: Date
  public var startedAt: Date
  public var endedAt: Date?
  public var rawOutput: String
  public var evidence: String

  public init(
    taskID: UUID, revision: Int, token: Int, workerMessageID: UUID, harness: String,
    mayMutate: Bool, leaseExpiresAt: Date, at: Date = .now
  ) {
    id = UUID()
    schemaVersion = DelegationSchema.version
    self.taskID = taskID
    self.revision = revision
    self.token = token
    statusRaw = DelegationAttemptStatus.claimed.rawValue
    executor = "local-host"
    self.harness = harness
    nativeSessionID = nil
    runID = nil
    self.workerMessageID = workerMessageID
    self.mayMutate = mayMutate
    self.leaseExpiresAt = leaseExpiresAt
    startedAt = at
    endedAt = nil
    rawOutput = ""
    evidence = ""
  }

  public var status: DelegationAttemptStatus {
    get { DelegationAttemptStatus(rawValue: statusRaw) ?? .claimed }
    set { statusRaw = newValue.rawValue }
  }
}

@Model public final class DelegationCheckpoint {
  @Attribute(.unique) public var id: UUID
  public var schemaVersion: Int
  public var taskID: UUID
  public var taskRevision: Int
  public var completedStepsData: Data?
  public var artifactRefsData: Data?
  public var nextStep: String
  public var waitCondition: String?
  public var callbackCorrelationID: String?
  public var createdAt: Date

  public init(
    taskID: UUID, taskRevision: Int, completedSteps: [String] = [], artifactRefs: [String] = [],
    nextStep: String = "", waitCondition: String? = nil, callbackCorrelationID: String? = nil,
    at: Date = .now
  ) {
    id = UUID()
    schemaVersion = DelegationSchema.version
    self.taskID = taskID
    self.taskRevision = taskRevision
    completedStepsData = StoredJSON.encode(completedSteps)
    artifactRefsData = StoredJSON.encode(artifactRefs)
    self.nextStep = nextStep
    self.waitCondition = waitCondition
    self.callbackCorrelationID = callbackCorrelationID
    createdAt = at
  }

  public var completedSteps: [String] {
    get { StoredJSON.decode(completedStepsData) ?? [] }
    set { completedStepsData = StoredJSON.encode(newValue) }
  }
  public var artifactRefs: [String] {
    get { StoredJSON.decode(artifactRefsData) ?? [] }
    set { artifactRefsData = StoredJSON.encode(newValue) }
  }
}

@Model public final class DelegationEffect {
  @Attribute(.unique) public var id: UUID
  public var schemaVersion: Int
  @Attribute(.unique) public var operationKey: String
  public var taskID: UUID
  public var inputDigest: String
  public var authorizationRevision: Int
  public var externalID: String?
  public var statusRaw: String
  public var evidence: String
  public var createdAt: Date
  public var updatedAt: Date

  public init(
    operationKey: String, taskID: UUID, inputDigest: String, authorizationRevision: Int,
    at: Date = .now
  ) {
    id = UUID()
    schemaVersion = DelegationSchema.version
    self.operationKey = operationKey
    self.taskID = taskID
    self.inputDigest = inputDigest
    self.authorizationRevision = authorizationRevision
    externalID = nil
    statusRaw = DelegationEffectStatus.intent.rawValue
    evidence = ""
    createdAt = at
    updatedAt = at
  }

  public var status: DelegationEffectStatus {
    get { DelegationEffectStatus(rawValue: statusRaw) ?? .intent }
    set { statusRaw = newValue.rawValue }
  }
}

@Model public final class DelegationOutbox {
  @Attribute(.unique) public var id: UUID
  public var schemaVersion: Int
  @Attribute(.unique) public var dedupeKey: String
  public var taskID: UUID
  public var targetThreadID: UUID
  public var targetMessageID: UUID?
  public var rawOutputRef: String
  public var earliestDeliveryAt: Date
  public var attemptCount: Int
  public var statusRaw: String
  public var receipt: String?
  public var createdAt: Date
  public var updatedAt: Date

  public init(
    dedupeKey: String, taskID: UUID, targetThreadID: UUID, targetMessageID: UUID?,
    rawOutputRef: String, at: Date = .now
  ) {
    id = UUID()
    schemaVersion = DelegationSchema.version
    self.dedupeKey = dedupeKey
    self.taskID = taskID
    self.targetThreadID = targetThreadID
    self.targetMessageID = targetMessageID
    self.rawOutputRef = rawOutputRef
    earliestDeliveryAt = at
    attemptCount = 0
    statusRaw = DelegationOutboxStatus.pending.rawValue
    receipt = nil
    createdAt = at
    updatedAt = at
  }

  public var status: DelegationOutboxStatus {
    get { DelegationOutboxStatus(rawValue: statusRaw) ?? .pending }
    set { statusRaw = newValue.rawValue }
  }
}

@Model public final class DelegationInbox {
  @Attribute(.unique) public var id: UUID
  public var schemaVersion: Int
  @Attribute(.unique) public var dedupeKey: String
  public var kindRaw: String
  public var source: String
  public var scope: String
  public var externalEventID: String
  public var threadID: UUID?
  public var taskID: UUID?
  public var sequence: Int
  public var revision: Int?
  public var correlationID: String?
  public var upstreamSequence: Int?
  public var payload: String
  public var statusRaw: String
  public var createdAt: Date

  public init(
    kind: DelegationInboxKind, source: String, scope: String, externalEventID: String,
    threadID: UUID?, taskID: UUID?, sequence: Int, revision: Int? = nil,
    correlationID: String? = nil, upstreamSequence: Int? = nil, payload: String, at: Date = .now
  ) {
    id = UUID()
    schemaVersion = DelegationSchema.version
    dedupeKey = "\(source)|\(scope)|\(externalEventID)"
    kindRaw = kind.rawValue
    self.source = source
    self.scope = scope
    self.externalEventID = externalEventID
    self.threadID = threadID
    self.taskID = taskID
    self.sequence = sequence
    self.revision = revision
    self.correlationID = correlationID
    self.upstreamSequence = upstreamSequence
    self.payload = payload
    statusRaw = DelegationInboxStatus.pending.rawValue
    createdAt = at
  }

  public var kind: DelegationInboxKind {
    get { DelegationInboxKind(rawValue: kindRaw) ?? .event }
    set { kindRaw = newValue.rawValue }
  }
  public var status: DelegationInboxStatus {
    get { DelegationInboxStatus(rawValue: statusRaw) ?? .pending }
    set { statusRaw = newValue.rawValue }
  }
}
