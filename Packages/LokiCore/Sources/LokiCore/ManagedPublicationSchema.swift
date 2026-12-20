import CryptoKit
import Foundation

/// Fixed schema emitted by isolated analysis. Extra keys are rejected.
public enum ManagedPublicationSchema {
  public static let identifier = "loki.managed-publication.diff.v1"
  public static let version = 1
}

public enum ManagedPublicationError: Error, Equatable, Sendable {
  case invalidSchema(String)
  case isolationFailure(String)
  case validationFailed(String)
  case unauthorized(String)
  case notDue
  case frozen(String)
  case unknownExternalResult(String)
  case missingDraft
  case persistence(String)
}

public struct ManagedPublicationEvidence: Codable, Equatable, Sendable {
  public var kind: String
  public var locator: String
  public var detail: String
  public init(kind: String, locator: String, detail: String) {
    self.kind = kind
    self.locator = locator
    self.detail = detail
  }
}

public struct ManagedPublicationFileChange: Codable, Equatable, Sendable {
  public enum Action: String, Codable, Sendable { case add, modify, delete }
  public var path: String
  public var action: Action
  public var contents: String?
  public init(path: String, action: Action, contents: String? = nil) {
    self.path = path
    self.action = action
    self.contents = contents
  }
}

public struct ManagedPublicationDiff: Codable, Equatable, Sendable {
  public var schema: String
  public var schemaVersion: Int
  public var changeID: String
  public var sourceID: String
  public var title: String
  public var summary: String
  public var files: [ManagedPublicationFileChange]
  public var evidence: [ManagedPublicationEvidence]
  public init(
    schema: String = ManagedPublicationSchema.identifier, schemaVersion: Int = ManagedPublicationSchema.version,
    changeID: String, sourceID: String, title: String, summary: String,
    files: [ManagedPublicationFileChange], evidence: [ManagedPublicationEvidence]
  ) {
    self.schema = schema
    self.schemaVersion = schemaVersion
    self.changeID = changeID
    self.sourceID = sourceID
    self.title = title
    self.summary = summary
    self.files = files
    self.evidence = evidence
  }
}

public enum ManagedPublicationAction: String, Codable, Sendable, CaseIterable {
  case push
  case createPR
}

public struct ManagedPublicationAuthorization: Codable, Equatable, Sendable {
  public var repository: String
  public var targetBranch: String
  public var baselineCommit: String
  public var allowedPathPrefixes: [String]
  public var allowedActions: [ManagedPublicationAction]
  public var authorizationVersion: Int
  public var instructionVersion: Int
  public var changeID: String
  public var trustedTestCommand: [String]
  public init(
    repository: String, targetBranch: String, baselineCommit: String, allowedPathPrefixes: [String],
    allowedActions: [ManagedPublicationAction], authorizationVersion: Int, instructionVersion: Int,
    changeID: String, trustedTestCommand: [String]
  ) {
    self.repository = repository
    self.targetBranch = targetBranch
    self.baselineCommit = baselineCommit
    self.allowedPathPrefixes = allowedPathPrefixes
    self.allowedActions = allowedActions
    self.authorizationVersion = authorizationVersion
    self.instructionVersion = instructionVersion
    self.changeID = changeID
    self.trustedTestCommand = trustedTestCommand
  }
}

/// Subscription-facing publication plan. Host never expands this from page text.
public struct ManagedPublicationPlan: Codable, Equatable, Sendable {
  public var subscriptionID: String
  public var authorization: ManagedPublicationAuthorization
  public var publishAt: Date?
  public init(subscriptionID: String, authorization: ManagedPublicationAuthorization, publishAt: Date? = nil) {
    self.subscriptionID = subscriptionID
    self.authorization = authorization
    self.publishAt = publishAt
  }
}

public enum ManagedPublicationStatus: String, Codable, Sendable {
  case draft
  case validated
  case waiting
  case publishing
  case waitingForCI
  case ciSucceeded
  case ciFailed
  case frozen
  case rejected
}

public struct ManagedPublicationTestEvidence: Codable, Equatable, Sendable {
  public var command: [String]
  public var patchHash: String
  public var exitCode: Int32
  public var passed: Bool
  public var recordedAt: Date
  public init(command: [String], patchHash: String, exitCode: Int32, passed: Bool, recordedAt: Date) {
    self.command = command
    self.patchHash = patchHash
    self.exitCode = exitCode
    self.passed = passed
    self.recordedAt = recordedAt
  }
}

public struct ManagedPublicationDraft: Codable, Equatable, Sendable, Identifiable {
  public var id: String
  public var subscriptionID: String
  public var changeID: String
  public var repository: String
  public var targetBranch: String
  public var baselineCommit: String
  public var authorizationVersion: Int
  public var instructionVersion: Int
  public var worktreePath: String
  public var patchPath: String
  public var patchHash: String
  public var changedPaths: [String]
  public var generatorPID: Int32
  public var tests: ManagedPublicationTestEvidence?
  public var status: ManagedPublicationStatus
  public var rejection: String?
  public init(
    id: String, subscriptionID: String, changeID: String, repository: String, targetBranch: String,
    baselineCommit: String, authorizationVersion: Int, instructionVersion: Int, worktreePath: String,
    patchPath: String, patchHash: String, changedPaths: [String], generatorPID: Int32,
    tests: ManagedPublicationTestEvidence?, status: ManagedPublicationStatus, rejection: String? = nil
  ) {
    self.id = id
    self.subscriptionID = subscriptionID
    self.changeID = changeID
    self.repository = repository
    self.targetBranch = targetBranch
    self.baselineCommit = baselineCommit
    self.authorizationVersion = authorizationVersion
    self.instructionVersion = instructionVersion
    self.worktreePath = worktreePath
    self.patchPath = patchPath
    self.patchHash = patchHash
    self.changedPaths = changedPaths
    self.generatorPID = generatorPID
    self.tests = tests
    self.status = status
    self.rejection = rejection
  }
}

public enum ManagedPublicationEffectStatus: String, Codable, Sendable {
  case intended
  case succeeded
  case failed
  case unknown
}

public struct ManagedPublicationEffect: Codable, Equatable, Sendable, Identifiable {
  public var id: String { key }
  public var key: String
  public var action: ManagedPublicationAction
  public var repository: String
  public var changeID: String
  public var targetBranch: String
  public var inputDigest: String
  public var authorizationVersion: Int
  public var instructionVersion: Int
  public var expectedCommit: String?
  public var externalID: String?
  public var status: ManagedPublicationEffectStatus
  public var evidence: String?
  public var updatedAt: Date
  public init(
    key: String, action: ManagedPublicationAction, repository: String, changeID: String, targetBranch: String,
    inputDigest: String, authorizationVersion: Int, instructionVersion: Int, expectedCommit: String? = nil,
    externalID: String? = nil, status: ManagedPublicationEffectStatus, evidence: String? = nil, updatedAt: Date
  ) {
    self.key = key
    self.action = action
    self.repository = repository
    self.changeID = changeID
    self.targetBranch = targetBranch
    self.inputDigest = inputDigest
    self.authorizationVersion = authorizationVersion
    self.instructionVersion = instructionVersion
    self.expectedCommit = expectedCommit
    self.externalID = externalID
    self.status = status
    self.evidence = evidence
    self.updatedAt = updatedAt
  }
}

public struct ManagedPublicationRecord: Codable, Equatable, Sendable, Identifiable {
  public var id: String
  public var subscriptionID: String
  public var changeID: String
  public var repository: String
  public var targetBranch: String
  public var headBranch: String
  public var baselineCommit: String
  public var patchHash: String
  public var worktreePath: String
  public var commitSHA: String?
  public var pullRequestID: String?
  public var pullRequestURL: String?
  public var authorizationVersion: Int
  public var instructionVersion: Int
  public var status: ManagedPublicationStatus
  public var freezeReason: String?
  public var ciCorrelationID: String?
  public var updatedAt: Date
  public init(
    id: String, subscriptionID: String, changeID: String, repository: String, targetBranch: String,
    headBranch: String, baselineCommit: String, patchHash: String, worktreePath: String,
    commitSHA: String? = nil, pullRequestID: String? = nil, pullRequestURL: String? = nil, authorizationVersion: Int,
    instructionVersion: Int, status: ManagedPublicationStatus, freezeReason: String? = nil,
    ciCorrelationID: String? = nil, updatedAt: Date
  ) {
    self.id = id
    self.subscriptionID = subscriptionID
    self.changeID = changeID
    self.repository = repository
    self.targetBranch = targetBranch
    self.headBranch = headBranch
    self.baselineCommit = baselineCommit
    self.patchHash = patchHash
    self.worktreePath = worktreePath
    self.commitSHA = commitSHA
    self.pullRequestID = pullRequestID
    self.pullRequestURL = pullRequestURL
    self.authorizationVersion = authorizationVersion
    self.instructionVersion = instructionVersion
    self.status = status
    self.freezeReason = freezeReason
    self.ciCorrelationID = ciCorrelationID
    self.updatedAt = updatedAt
  }
}

public enum ManagedPublicationCIState: String, Codable, Sendable {
  case pending, success, failure, unknown
}

public struct ManagedPublicationCITrack: Codable, Equatable, Sendable, Identifiable {
  public var id: String
  public var publicationID: String
  public var correlationID: String
  public var pullRequestID: String
  public var state: ManagedPublicationCIState
  public var lastSequence: Int
  public var delivered: Bool
  public init(
    id: String, publicationID: String, correlationID: String, pullRequestID: String,
    state: ManagedPublicationCIState, lastSequence: Int, delivered: Bool
  ) {
    self.id = id
    self.publicationID = publicationID
    self.correlationID = correlationID
    self.pullRequestID = pullRequestID
    self.state = state
    self.lastSequence = lastSequence
    self.delivered = delivered
  }
}

public struct ManagedPublicationCICallback: Codable, Equatable, Sendable {
  public var correlationID: String
  public var sequence: Int
  public var state: ManagedPublicationCIState
  public init(correlationID: String, sequence: Int, state: ManagedPublicationCIState) {
    self.correlationID = correlationID
    self.sequence = sequence
    self.state = state
  }
}

public struct ManagedPublicationHook: Codable, Equatable, Sendable, Identifiable {
  public enum Kind: String, Codable, Sendable {
    case publication, effect, ci, freeze
  }
  public var id: String
  public var kind: Kind
  public var publicationID: String
  public var title: String
  public var status: String
  public init(id: String, kind: Kind, publicationID: String, title: String, status: String) {
    self.id = id
    self.kind = kind
    self.publicationID = publicationID
    self.title = title
    self.status = status
  }
}

public enum ManagedPublicationLookup<Value: Equatable & Sendable>: Equatable, Sendable {
  case found(Value)
  case notFound
  case unknown(String)
}

public struct ManagedPublicationPushRequest: Equatable, Sendable {
  public var repository: String
  public var worktreePath: String
  public var headBranch: String
  public var commitSHA: String
  public var effectKey: String
  public init(repository: String, worktreePath: String, headBranch: String, commitSHA: String, effectKey: String) {
    self.repository = repository
    self.worktreePath = worktreePath
    self.headBranch = headBranch
    self.commitSHA = commitSHA
    self.effectKey = effectKey
  }
}

public struct ManagedPublicationPushReceipt: Equatable, Sendable, Codable {
  public var commitSHA: String
  public var branch: String
  public init(commitSHA: String, branch: String) {
    self.commitSHA = commitSHA
    self.branch = branch
  }
}

public struct ManagedPublicationPRRequest: Equatable, Sendable {
  public var repository: String
  public var headBranch: String
  public var baseBranch: String
  public var title: String
  public var body: String
  public var commitSHA: String
  public var effectKey: String
  public init(
    repository: String, headBranch: String, baseBranch: String, title: String, body: String,
    commitSHA: String, effectKey: String
  ) {
    self.repository = repository
    self.headBranch = headBranch
    self.baseBranch = baseBranch
    self.title = title
    self.body = body
    self.commitSHA = commitSHA
    self.effectKey = effectKey
  }
}

public struct ManagedPublicationPRReceipt: Equatable, Sendable, Codable {
  public var id: String
  public var url: String
  public var headBranch: String
  public var baseBranch: String
  public var commitSHA: String
  public init(id: String, url: String, headBranch: String, baseBranch: String, commitSHA: String) {
    self.id = id
    self.url = url
    self.headBranch = headBranch
    self.baseBranch = baseBranch
    self.commitSHA = commitSHA
  }
}

public enum ManagedPublicationHash {
  public static func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  public static func sha256(_ text: String) -> String { sha256(Data(text.utf8)) }
}

public enum ManagedPublicationKeys {
  public static func effect(
    repository: String, changeID: String, targetBranch: String, action: ManagedPublicationAction
  ) -> String {
    "publication:\(repository):\(changeID):\(targetBranch):\(action.rawValue)"
  }
  public static func inputDigest(
    repository: String, changeID: String, targetBranch: String, action: ManagedPublicationAction,
    patchHash: String, authorizationVersion: Int, instructionVersion: Int, commitSHA: String?
  ) -> String {
    ManagedPublicationHash.sha256(
      [
        repository, changeID, targetBranch, action.rawValue, patchHash,
        String(authorizationVersion), String(instructionVersion), commitSHA ?? "",
      ].joined(separator: "\u{1e}"))
  }
  public static func headBranch(changeID: String) -> String {
    let safe = changeID.replacingOccurrences(of: "/", with: "-")
    return "loki/\(safe)"
  }
}

enum ManagedPublicationJSON {
  static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }()
  static let decoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }()
}

enum ManagedPublicationSchemaGate {
  static let topLevel: Set<String> = [
    "schema", "schemaVersion", "changeID", "sourceID", "title", "summary", "files", "evidence",
  ]
  static let fileKeys: Set<String> = ["path", "action", "contents"]
  static let evidenceKeys: Set<String> = ["kind", "locator", "detail"]

  static func decode(_ body: String) throws -> ManagedPublicationDiff {
    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let data = trimmed.data(using: .utf8) else {
      throw ManagedPublicationError.invalidSchema("Analysis body is not UTF-8.")
    }
    let object: Any
    do { object = try JSONSerialization.jsonObject(with: data) } catch {
      throw ManagedPublicationError.invalidSchema("Isolated analysis must emit the fixed JSON schema.")
    }
    guard let root = object as? [String: Any] else {
      throw ManagedPublicationError.invalidSchema("Isolated analysis must emit a JSON object.")
    }
    try rejectUnknown(root, allowed: topLevel, label: "diff")
    for key in topLevel where root[key] == nil {
      throw ManagedPublicationError.invalidSchema("Missing schema field \(key).")
    }
    guard let files = root["files"] as? [[String: Any]] else {
      throw ManagedPublicationError.invalidSchema("files must be an array of objects.")
    }
    for file in files {
      try rejectUnknown(file, allowed: fileKeys, label: "file")
      guard file["path"] is String, file["action"] is String else {
        throw ManagedPublicationError.invalidSchema("Each file needs path and action.")
      }
    }
    guard let evidence = root["evidence"] as? [[String: Any]] else {
      throw ManagedPublicationError.invalidSchema("evidence must be an array of objects.")
    }
    for item in evidence { try rejectUnknown(item, allowed: evidenceKeys, label: "evidence") }
    let diff: ManagedPublicationDiff
    do { diff = try ManagedPublicationJSON.decoder.decode(ManagedPublicationDiff.self, from: data) } catch {
      throw ManagedPublicationError.invalidSchema("Schema fields have the wrong types.")
    }
    guard diff.schema == ManagedPublicationSchema.identifier, diff.schemaVersion == ManagedPublicationSchema.version
    else { throw ManagedPublicationError.invalidSchema("Unsupported publication schema.") }
    guard !diff.changeID.isEmpty, !diff.sourceID.isEmpty, !diff.files.isEmpty else {
      throw ManagedPublicationError.invalidSchema("changeID, sourceID and files are required.")
    }
    return diff
  }

  private static func rejectUnknown(_ object: [String: Any], allowed: Set<String>, label: String) throws {
    let extra = Set(object.keys).subtracting(allowed)
    if !extra.isEmpty {
      throw ManagedPublicationError.invalidSchema(
        "\(label) contains non-schema keys: \(extra.sorted().joined(separator: ", ")).")
    }
  }
}

enum ManagedPublicationPath {
  static func normalized(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~") else { return nil }
    let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
    guard parts.first != ".git" else { return nil }
    return parts.joined(separator: "/")
  }

  static func isAllowed(_ path: String, prefixes: [String]) -> Bool {
    guard let path = normalized(path) else { return false }
    return prefixes.contains { prefix in
      guard let prefix = normalized(prefix) ?? (prefix.hasSuffix("/") ? normalized(String(prefix.dropLast())) : nil)
      else { return false }
      return path == prefix || path.hasPrefix(prefix + "/")
    }
  }
}
