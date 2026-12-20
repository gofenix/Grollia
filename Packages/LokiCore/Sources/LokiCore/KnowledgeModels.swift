import CryptoKit
import Foundation
import SwiftData

public enum WikiOrigin: String, Codable, Sendable {
  case userStated
  case systemInferred
}

public enum WikiFactStatus: String, Codable, Sendable {
  case candidate
  case confirmed
  case superseded
  case forgotten
  case disputed
}

public enum WikiScopeKind: String, Codable, Sendable {
  case user
  case project
  case bot
  case visitor
}

public enum WikiSourceKind: String, Codable, Sendable {
  case user
  case message
  case run
  case magpie
  case legacyMemory
  case system
}

public enum MagpieSyncState: String, Codable, Sendable {
  case none
  case pending
  case synced
  case unverified
  case offline
}

public enum SkillStatus: String, Codable, Sendable {
  case candidate
  case confirmed
  case enabled
  case disabled
  case retired
}

public struct KnowledgeFlags: Equatable, Sendable {
  public var wikiEnabled: Bool
  public var skillsEnabled: Bool
  public init(wikiEnabled: Bool = true, skillsEnabled: Bool = true) {
    self.wikiEnabled = wikiEnabled
    self.skillsEnabled = skillsEnabled
  }
}

public struct WikiScope: Equatable, Sendable, Hashable {
  public var kind: WikiScopeKind
  public var id: String
  public init(kind: WikiScopeKind, id: String) {
    self.kind = kind
    self.id = id
  }
  public static func user(_ id: String = "local") -> WikiScope { .init(kind: .user, id: id) }
  public static func project(_ path: String) -> WikiScope { .init(kind: .project, id: path) }
  public static func bot(_ id: UUID) -> WikiScope { .init(kind: .bot, id: id.uuidString) }
  public static func visitor(_ id: String) -> WikiScope { .init(kind: .visitor, id: id) }
}

public struct WikiQueryScope: Equatable, Sendable {
  public var userID: String
  public var projectID: String?
  public var botID: UUID
  public var visitorID: String?
  public var includeCandidates: Bool
  public init(
    userID: String = "local", projectID: String? = nil, botID: UUID,
    visitorID: String? = nil, includeCandidates: Bool = false
  ) {
    self.userID = userID
    self.projectID = projectID
    self.botID = botID
    self.visitorID = visitorID
    self.includeCandidates = includeCandidates
  }
  public func allows(_ fact: WikiFact) -> Bool {
    switch fact.scopeKind {
    case .user: return fact.scopeID == userID
    case .project: return projectID != nil && fact.scopeID == projectID
    case .bot: return fact.scopeID == botID.uuidString
    case .visitor: return visitorID != nil && fact.scopeID == visitorID
    }
  }
}

public struct WikiDraft: Equatable, Sendable {
  public var key: String
  public var value: String
  public var scope: WikiScope
  public var botID: UUID?
  public var origin: WikiOrigin
  public var sourceKind: WikiSourceKind
  public var sourceID: String
  public var sourceExcerpt: String
  public var occurredAt: Date
  public var sourceSequence: Int?
  public var confirm: Bool
  public init(
    key: String, value: String, scope: WikiScope, botID: UUID? = nil,
    origin: WikiOrigin, sourceKind: WikiSourceKind, sourceID: String,
    sourceExcerpt: String = "", occurredAt: Date = .now, sourceSequence: Int? = nil,
    confirm: Bool = true
  ) {
    self.key = key
    self.value = value
    self.scope = scope
    self.botID = botID
    self.origin = origin
    self.sourceKind = sourceKind
    self.sourceID = sourceID
    self.sourceExcerpt = sourceExcerpt
    self.occurredAt = occurredAt
    self.sourceSequence = sourceSequence
    self.confirm = confirm
  }
}

public struct WikiFactSnapshot: Equatable, Sendable, Identifiable {
  public var id: UUID
  public var key: String
  public var value: String
  public var scope: WikiScope
  public var botID: UUID?
  public var status: WikiFactStatus
  public var origin: WikiOrigin
  public var version: Int
  public var memoryVersion: Int
  public var updatedAt: Date
}

public struct WikiVersionSnapshot: Equatable, Sendable, Identifiable {
  public var id: UUID
  public var factID: UUID
  public var version: Int
  public var value: String
  public var origin: WikiOrigin
  public var sourceKind: WikiSourceKind
  public var sourceID: String
  public var sourceExcerpt: String
  public var recordedAt: Date
  public var confirmed: Bool
  public var superseded: Bool
}

public struct WikiTurnInjection: Equatable, Sendable {
  public var memoryVersion: Int
  public var mode: Mode
  public var notes: String
  public var factIDs: [UUID]
  public var versions: [UUID: Int]
  public var promptSuffix: String
  public enum Mode: String, Sendable { case none, full, incremental }
  public static let empty = WikiTurnInjection(
    memoryVersion: 0, mode: .none, notes: "", factIDs: [], versions: [:], promptSuffix: "")
}

public struct WikiForgetReport: Equatable, Sendable {
  public var factID: UUID
  public var key: String
  public var retiredSessionIDs: [String]
  public var affectedRunIDs: [UUID]
  public var affectedThreadIDs: [UUID]
  public var redactedMessageIDs: [UUID]
  public var magpieState: MagpieSyncState
}

public struct WikiTombstoneExport: Codable, Equatable, Sendable {
  public var id: UUID
  public var factID: UUID
  public var key: String
  public var scopeKind: String
  public var scopeID: String
  public var valueDigest: String
  public var forgottenAt: Date
}

public struct SkillStep: Codable, Equatable, Sendable {
  public var name: String
  public var instruction: String
  public var tools: [String]
  public init(name: String, instruction: String, tools: [String] = []) {
    self.name = name
    self.instruction = instruction
    self.tools = tools
  }
}

public struct SkillDraft: Equatable, Sendable {
  public var name: String
  public var botID: UUID
  public var scope: WikiScope
  public var inputs: [String]
  public var preconditions: [String]
  public var toolPermissions: [String]
  public var steps: [SkillStep]
  public var verificationMethod: String
  public var source: String
  public init(
    name: String, botID: UUID, scope: WikiScope, inputs: [String] = [],
    preconditions: [String] = [], toolPermissions: [String] = [], steps: [SkillStep] = [],
    verificationMethod: String, source: String
  ) {
    self.name = name
    self.botID = botID
    self.scope = scope
    self.inputs = inputs
    self.preconditions = preconditions
    self.toolPermissions = toolPermissions
    self.steps = steps
    self.verificationMethod = verificationMethod
    self.source = source
  }
}

public struct SkillSnapshot: Equatable, Sendable, Identifiable {
  public var id: UUID
  public var name: String
  public var botID: UUID
  public var status: SkillStatus
  public var currentVersion: Int
  public var lastVerifiedVersion: Int?
}

public struct SkillAuthorization: Equatable, Sendable {
  public var allowed: Bool
  public var reason: String
  public var skillID: UUID?
  public var version: Int?
  public var steps: [SkillStep]
  public static func deny(_ reason: String) -> SkillAuthorization {
    .init(allowed: false, reason: reason, skillID: nil, version: nil, steps: [])
  }
}

/// A completed same-bot run that can be selected as skill verification evidence.
public struct SkillVerificationCandidate: Equatable, Sendable, Identifiable {
  public var id: UUID { runID }
  public var runID: UUID
  public var threadID: UUID?
  public var finishedAt: Date
  public var excerpt: String
  public var evidence: String
}

public enum KnowledgeDigest {
  public static func sha256(_ text: String) -> String {
    let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}

@Model public final class KnowledgeControl {
  @Attribute(.unique) public var id: UUID
  public var wikiEnabled: Bool
  public var skillsEnabled: Bool
  public var memoryVersion: Int
  public init(wikiEnabled: Bool = true, skillsEnabled: Bool = true) {
    id = UUID()
    self.wikiEnabled = wikiEnabled
    self.skillsEnabled = skillsEnabled
    memoryVersion = 0
  }
}

@Model public final class WikiFact {
  @Attribute(.unique) public var id: UUID
  public var key: String
  public var scopeKindRaw: String
  public var scopeID: String
  public var botID: UUID?
  public var statusRaw: String
  public var originRaw: String
  public var currentVersion: Int
  public var currentValue: String
  public var lastSourceSequence: Int
  public var createdAt: Date
  public var updatedAt: Date
  public var scopeKind: WikiScopeKind {
    get { WikiScopeKind(rawValue: scopeKindRaw) ?? .bot }
    set { scopeKindRaw = newValue.rawValue }
  }
  public var status: WikiFactStatus {
    get { WikiFactStatus(rawValue: statusRaw) ?? .candidate }
    set { statusRaw = newValue.rawValue }
  }
  public var origin: WikiOrigin {
    get { WikiOrigin(rawValue: originRaw) ?? .systemInferred }
    set { originRaw = newValue.rawValue }
  }
  public var scope: WikiScope { WikiScope(kind: scopeKind, id: scopeID) }
  public init(key: String, scope: WikiScope, botID: UUID?, origin: WikiOrigin) {
    id = UUID()
    self.key = key
    scopeKindRaw = scope.kind.rawValue
    scopeID = scope.id
    self.botID = botID
    statusRaw = WikiFactStatus.candidate.rawValue
    originRaw = origin.rawValue
    currentVersion = 0
    currentValue = ""
    lastSourceSequence = -1
    createdAt = .now
    updatedAt = .now
  }
  public func snapshot(memoryVersion: Int) -> WikiFactSnapshot {
    WikiFactSnapshot(
      id: id, key: key, value: currentValue, scope: scope, botID: botID, status: status,
      origin: origin, version: currentVersion, memoryVersion: memoryVersion, updatedAt: updatedAt)
  }
}

@Model public final class WikiFactVersion {
  @Attribute(.unique) public var id: UUID
  public var factID: UUID
  public var version: Int
  public var value: String
  public var originRaw: String
  public var sourceKindRaw: String
  public var sourceID: String
  public var sourceExcerpt: String
  public var recordedAt: Date
  public var confirmed: Bool
  public var superseded: Bool
  public var sourceSequence: Int
  public var origin: WikiOrigin {
    get { WikiOrigin(rawValue: originRaw) ?? .systemInferred }
    set { originRaw = newValue.rawValue }
  }
  public var sourceKind: WikiSourceKind {
    get { WikiSourceKind(rawValue: sourceKindRaw) ?? .system }
    set { sourceKindRaw = newValue.rawValue }
  }
  public init(
    factID: UUID, version: Int, value: String, origin: WikiOrigin, sourceKind: WikiSourceKind,
    sourceID: String, sourceExcerpt: String, confirmed: Bool, sourceSequence: Int, at: Date
  ) {
    id = UUID()
    self.factID = factID
    self.version = version
    self.value = value
    originRaw = origin.rawValue
    sourceKindRaw = sourceKind.rawValue
    self.sourceID = sourceID
    self.sourceExcerpt = sourceExcerpt
    recordedAt = at
    self.confirmed = confirmed
    superseded = false
    self.sourceSequence = sourceSequence
  }
  public var snapshot: WikiVersionSnapshot {
    WikiVersionSnapshot(
      id: id, factID: factID, version: version, value: value, origin: origin, sourceKind: sourceKind,
      sourceID: sourceID, sourceExcerpt: sourceExcerpt, recordedAt: recordedAt, confirmed: confirmed,
      superseded: superseded)
  }
}

@Model public final class WikiTombstone {
  @Attribute(.unique) public var id: UUID
  public var factID: UUID
  public var key: String
  public var scopeKindRaw: String
  public var scopeID: String
  public var valueDigest: String
  public var forgottenAt: Date
  public var magpieID: String?
  public var magpieSyncRaw: String
  public init(
    factID: UUID, key: String, scope: WikiScope, valueDigest: String, forgottenAt: Date,
    magpieID: String?, magpieSync: MagpieSyncState
  ) {
    id = UUID()
    self.factID = factID
    self.key = key
    scopeKindRaw = scope.kind.rawValue
    scopeID = scope.id
    self.valueDigest = valueDigest
    self.forgottenAt = forgottenAt
    self.magpieID = magpieID
    magpieSyncRaw = magpieSync.rawValue
  }
  public var magpieSync: MagpieSyncState {
    get { MagpieSyncState(rawValue: magpieSyncRaw) ?? .none }
    set { magpieSyncRaw = newValue.rawValue }
  }
  public var export: WikiTombstoneExport {
    WikiTombstoneExport(
      id: id, factID: factID, key: key, scopeKind: scopeKindRaw, scopeID: scopeID,
      valueDigest: valueDigest, forgottenAt: forgottenAt)
  }
}

@Model public final class WikiIndexEntry {
  @Attribute(.unique) public var id: UUID
  public var factID: UUID
  public var version: Int
  public var tokens: String
  public var scopeKindRaw: String
  public var scopeID: String
  public init(factID: UUID, version: Int, tokens: String, scope: WikiScope) {
    id = UUID()
    self.factID = factID
    self.version = version
    self.tokens = tokens
    scopeKindRaw = scope.kind.rawValue
    scopeID = scope.id
  }
}

@Model public final class WikiInjectionRecord {
  @Attribute(.unique) public var id: UUID
  public var factID: UUID
  public var version: Int
  public var runID: UUID
  public var threadID: UUID
  public var botID: UUID
  public var sessionID: String
  public var injectedAt: Date
  public init(
    factID: UUID, version: Int, runID: UUID, threadID: UUID, botID: UUID, sessionID: String,
    at: Date
  ) {
    id = UUID()
    self.factID = factID
    self.version = version
    self.runID = runID
    self.threadID = threadID
    self.botID = botID
    self.sessionID = sessionID
    injectedAt = at
  }
}

@Model public final class WikiSessionCursor {
  @Attribute(.unique) public var id: UUID
  public var threadID: UUID
  public var botID: UUID
  public var sessionID: String
  public var lastMemoryVersion: Int
  public var injectedFactIDsData: Data?
  public var injectedVersionsData: Data?
  public init(threadID: UUID, botID: UUID, sessionID: String) {
    id = UUID()
    self.threadID = threadID
    self.botID = botID
    self.sessionID = sessionID
    lastMemoryVersion = 0
  }
  public var injectedFactIDs: [UUID] {
    get { StoredJSON.decode(injectedFactIDsData) ?? [] }
    set { injectedFactIDsData = StoredJSON.encode(newValue) }
  }
  public var injectedVersions: [String: Int] {
    get { StoredJSON.decode(injectedVersionsData) ?? [:] }
    set { injectedVersionsData = StoredJSON.encode(newValue) }
  }
}

@Model public final class WikiRedaction {
  @Attribute(.unique) public var id: UUID
  public var messageID: UUID
  public var factID: UUID
  public var threadID: UUID
  public init(messageID: UUID, factID: UUID, threadID: UUID) {
    id = UUID()
    self.messageID = messageID
    self.factID = factID
    self.threadID = threadID
  }
}

@Model public final class WikiScopeLock {
  @Attribute(.unique) public var id: UUID
  public var scopeKindRaw: String
  public var scopeID: String
  public var reason: String
  public var lockedAt: Date
  public init(scope: WikiScope, reason: String, at: Date) {
    id = UUID()
    scopeKindRaw = scope.kind.rawValue
    scopeID = scope.id
    self.reason = reason
    lockedAt = at
  }
}

@Model public final class MagpieMapping {
  @Attribute(.unique) public var id: UUID
  public var factID: UUID
  public var magpieID: String
  public var domain: String
  public init(factID: UUID, magpieID: String, domain: String) {
    id = UUID()
    self.factID = factID
    self.magpieID = magpieID
    self.domain = domain
  }
}

@Model public final class SkillRecord {
  @Attribute(.unique) public var id: UUID
  public var name: String
  public var botID: UUID
  public var scopeKindRaw: String
  public var scopeID: String
  public var statusRaw: String
  public var currentVersion: Int
  public var lastVerifiedVersion: Int
  public var createdAt: Date
  public var updatedAt: Date
  public var status: SkillStatus {
    get { SkillStatus(rawValue: statusRaw) ?? .candidate }
    set { statusRaw = newValue.rawValue }
  }
  public init(name: String, botID: UUID, scope: WikiScope) {
    id = UUID()
    self.name = name
    self.botID = botID
    scopeKindRaw = scope.kind.rawValue
    scopeID = scope.id
    statusRaw = SkillStatus.candidate.rawValue
    currentVersion = 0
    lastVerifiedVersion = 0
    createdAt = .now
    updatedAt = .now
  }
  public var snapshot: SkillSnapshot {
    SkillSnapshot(
      id: id, name: name, botID: botID, status: status, currentVersion: currentVersion,
      lastVerifiedVersion: lastVerifiedVersion == 0 ? nil : lastVerifiedVersion)
  }
}

@Model public final class SkillVersion {
  @Attribute(.unique) public var id: UUID
  public var skillID: UUID
  public var version: Int
  public var inputsData: Data?
  public var preconditionsData: Data?
  public var toolPermissionsData: Data?
  public var stepsData: Data?
  public var verificationMethod: String
  public var source: String
  public var confirmed: Bool
  public var verified: Bool
  public var lastEvidenceDigest: String
  public var verifiedRunHistory: [UUID]?
  public var verifiedEvidenceHistory: [String]?
  public var lastVerifiedRunID: UUID?
  public var confirmedAt: Date?
  public var createdAt: Date
  public init(skillID: UUID, version: Int, draft: SkillDraft, at: Date) {
    id = UUID()
    self.skillID = skillID
    self.version = version
    inputsData = StoredJSON.encode(draft.inputs)
    preconditionsData = StoredJSON.encode(draft.preconditions)
    toolPermissionsData = StoredJSON.encode(draft.toolPermissions)
    stepsData = try? JSONEncoder().encode(draft.steps)
    verificationMethod = draft.verificationMethod
    source = draft.source
    confirmed = false
    verified = false
    lastEvidenceDigest = ""
    createdAt = at
  }
  public var inputs: [String] { StoredJSON.decode(inputsData) ?? [] }
  public var preconditions: [String] { StoredJSON.decode(preconditionsData) ?? [] }
  public var toolPermissions: [String] { StoredJSON.decode(toolPermissionsData) ?? [] }
  public var steps: [SkillStep] {
    stepsData.flatMap { try? JSONDecoder().decode([SkillStep].self, from: $0) } ?? []
  }
}

@Model public final class SkillExecution {
  @Attribute(.unique) public var id: UUID
  public var skillID: UUID
  public var version: Int
  public var runID: UUID
  public var botID: UUID
  public var succeeded: Bool
  public var evidenceDigest: String
  public var recordedAt: Date
  public init(
    skillID: UUID, version: Int, runID: UUID, botID: UUID, succeeded: Bool, evidenceDigest: String,
    at: Date
  ) {
    id = UUID()
    self.skillID = skillID
    self.version = version
    self.runID = runID
    self.botID = botID
    self.succeeded = succeeded
    self.evidenceDigest = evidenceDigest
    recordedAt = at
  }
}

@MainActor public enum KnowledgePersistence {
  public static let schema = Schema([
    Agent.self, ChatThread.self, Message.self, Run.self, ToolStep.self, TraceSegment.self,
    RoomMember.self, Attachment.self, DelegationTask.self, DelegationAttempt.self,
    DelegationCheckpoint.self, DelegationEffect.self, DelegationOutbox.self, DelegationInbox.self,
    KnowledgeControl.self, WikiFact.self, WikiFactVersion.self, WikiTombstone.self,
    WikiIndexEntry.self, WikiInjectionRecord.self, WikiSessionCursor.self, WikiRedaction.self,
    WikiScopeLock.self, MagpieMapping.self,     SkillRecord.self, SkillVersion.self, SkillExecution.self,
    InitiativePolicy.self, Subscription.self, SourceCursor.self, SourceInboxItem.self,
    InitiativeDecision.self, SubscriptionOutboxItem.self, ObserveCandidate.self,
    OneShotCommitment.self,
  ])

  public static func makeContainer(at url: URL? = nil, inMemory: Bool = false) throws
    -> ModelContainer
  {
    let configuration: ModelConfiguration
    if inMemory {
      configuration = ModelConfiguration(
        schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
    } else {
      let storeURL: URL
      if let url { storeURL = url } else {
        storeURL = FileManager.default.temporaryDirectory.appending(path: "loki-knowledge.store")
      }
      try FileManager.default.createDirectory(
        at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      configuration = ModelConfiguration(schema: schema, url: storeURL, cloudKitDatabase: .none)
    }
    let container = try ModelContainer(for: schema, configurations: [configuration])
    container.mainContext.autosaveEnabled = false
    return container
  }
}
