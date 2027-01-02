import Foundation
import SwiftData

public enum BotEventKind: String, Codable, Sendable {
  case userMessage, workerProgress, workerFinished, workerEscalated, subscriptionChanged, externalCallback, timerFired, peerBotMessage
}

public enum BotEventStatus: String, Codable, Sendable {
  case pending, inFlight, consumed, discarded
}

@Model public final class BotEvent {
  @Attribute(.unique) public var id: UUID
  public var botID: UUID
  public var threadID: UUID
  public var kindRaw: String
  public var dedupeKey: String
  public var statusRaw: String
  public var payloadJSON: String
  public var wakeInputID: UUID?
  public var sourceMessageID: UUID?
  public var jobID: UUID?
  public var jobRevision: Int?
  public var createdAt: Date
  public var updatedAt: Date
  public var consumedAt: Date?

  public var kind: BotEventKind {
    get { BotEventKind(rawValue: kindRaw) ?? .externalCallback }
    set { kindRaw = newValue.rawValue }
  }

  public var status: BotEventStatus {
    get { BotEventStatus(rawValue: statusRaw) ?? .discarded }
    set { statusRaw = newValue.rawValue }
  }

  public init(id: UUID = UUID(), botID: UUID, threadID: UUID, kind: BotEventKind,
    dedupeKey: String, status: BotEventStatus = .pending, payloadJSON: String = "{}",
    sourceMessageID: UUID? = nil, jobID: UUID? = nil, jobRevision: Int? = nil,
    createdAt: Date = .now, updatedAt: Date? = nil, consumedAt: Date? = nil) {
    self.id = id
    self.botID = botID
    self.threadID = threadID
    kindRaw = kind.rawValue
    self.dedupeKey = dedupeKey
    statusRaw = status.rawValue
    self.payloadJSON = payloadJSON
    self.sourceMessageID = sourceMessageID
    self.jobID = jobID
    self.jobRevision = jobRevision
    self.createdAt = createdAt
    self.updatedAt = updatedAt ?? createdAt
    self.consumedAt = consumedAt
  }

  public static func dedupeKey(kind: BotEventKind, sourceID: UUID, revision: Int? = nil) -> String {
    "\(kind.rawValue):\(sourceID.uuidString)" + (revision.map { ":\($0)" } ?? "")
  }

  /// Call from the single writer before saving its transaction.
  @MainActor @discardableResult public func insertIfNew(in context: ModelContext) throws -> Bool {
    let bot = botID, thread = threadID, key = dedupeKey
    var query = FetchDescriptor<BotEvent>(predicate: #Predicate {
      $0.botID == bot && $0.threadID == thread && $0.dedupeKey == key
    })
    query.fetchLimit = 1
    guard try context.fetch(query).isEmpty else { return false }
    context.insert(self)
    return true
  }

  public func markInFlight(at date: Date = .now) {
    guard status == .pending else { return }
    status = .inFlight
    updatedAt = date
  }

  public func markConsumed(at date: Date = .now) {
    guard status == .inFlight else { return }
    status = .consumed
    updatedAt = date
    consumedAt = date
  }

  public func markDiscarded(at date: Date = .now) {
    guard status == .pending || status == .inFlight else { return }
    status = .discarded
    updatedAt = date
  }
}

public struct BotControlContext: Codable, Sendable, Equatable {
  public let botID: UUID
  public let threadID: UUID
  public let runID: UUID?
  public let jobID: UUID?
  public let isWorker: Bool

  public init(botID: UUID, threadID: UUID, runID: UUID? = nil, jobID: UUID? = nil, isWorker: Bool = false) {
    self.botID = botID
    self.threadID = threadID
    self.runID = runID
    self.jobID = jobID
    self.isWorker = isWorker
  }
}

public enum DesktopControlAction: Codable, Sendable, Equatable {
  case status, observe, act(DesktopCommand), annotate(DesktopAnnotation), hold(reason: String?), resume(generation: UInt64), receipt(actionID: UUID)
}

public enum BotControlAction: Codable, Sendable, Equatable {
  case desktop(DesktopControlAction)
  case jobStart(goal: String, priority: String?)
  case jobList
  case jobShow(id: UUID)
  case jobSteer(id: UUID, note: String, expectedRevision: Int?)
  case jobPause(id: UUID, reason: String?, expectedRevision: Int?)
  case jobResume(id: UUID, note: String?, expectedRevision: Int?)
  case jobCancel(id: UUID, expectedRevision: Int?)
  case jobProgress(String)
  case jobWait(id: UUID?, waitFor: String, summary: String, nextStep: String?)
  case jobEscalate(id: UUID?, question: String)
  case remind(afterSeconds: Int, note: String, jobID: UUID?)
  case watch(source: String, locator: String, jobID: UUID?, criteria: String?)
  case silent(note: String?)
}

public struct BotControlRequest: Codable, Sendable {
  public let token: String?
  public let argv: [String]
  public let stdin: String?

  public init(token: String?, argv: [String], stdin: String? = nil) {
    self.stdin = stdin
    self.token = token
    self.argv = argv
  }
}

public struct BotControlResponse: Codable, Sendable {
  public let exitCode: Int
  public let ok: Bool
  public let output: String
  public let payload: [String: String]?
  public let error: String?

  public init(exitCode: Int = 0, ok: Bool? = nil, output: String = "",
    payload: [String: String]? = nil, error: String? = nil) {
    self.exitCode = exitCode
    self.ok = ok ?? (exitCode == 0)
    self.output = output
    self.payload = payload
    self.error = error
  }
}
