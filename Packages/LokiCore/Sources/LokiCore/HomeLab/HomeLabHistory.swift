import Foundation
import SwiftData

/// Captured before a successful commit, emitted only after it reaches disk.
/// No observer or extra history reads when Home Lab is disabled.
public struct HomeLabChanges: Sendable {
  public var catalog = false
  public var dirty = Set<UUID>()
  public var messages: [UUID: Set<UUID>] = [:]
  public var jobs = Set<UUID>()
  public var reset = false

  @MainActor init(context: ModelContext) {
    for value in context.insertedModelsArray + context.changedModelsArray + context.deletedModelsArray {
      switch value {
      case let thread as ChatThread:
        dirty.insert(thread.id)
        catalog = true
      case is Agent: catalog = true
      case let job as DelegationTask:
        dirty.insert(job.threadID)
        jobs.insert(job.threadID)
      case let message as Message: mark(message)
      case let run as Run: mark(run.message)
      case let deletion as WikiRedaction:
        dirty.insert(deletion.threadID)
        messages[deletion.threadID, default: []].insert(deletion.messageID)
      default: break
      }
    }
    if context.deletedModelsArray.contains(where: { $0 is Message || $0 is ChatThread }) { reset = true }
  }

  @MainActor private mutating func mark(_ message: Message?) {
    guard let message, let thread = message.thread else { return }
    dirty.insert(thread.id)
    messages[thread.id, default: []].insert(message.id)
  }
}

public struct HomeLabBot: Codable, Equatable, Sendable, Identifiable {
  public let id: UUID
  public let title: String
  public let local: Bool
  public var preview: String
  public let updated_at_ms: Int64
  enum CodingKeys: String, CodingKey { case id = "thread_id", title, local, preview, updated_at_ms }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id.uuidString.lowercased(), forKey: .id)
    try c.encode(title, forKey: .title)
    try c.encode(local, forKey: .local)
    try c.encode(preview, forKey: .preview)
    try c.encode(updated_at_ms, forKey: .updated_at_ms)
  }
}

public struct HomeLabLine: Codable, Equatable, Sendable {
  public let id: String
  public let role: String
  public let text: String
  public let sequence: Int
  public let status: String
  public let request_id: String?

  @MainActor init(_ m: Message) {
    id = m.id.uuidString.lowercased()
    role = m.role.rawValue
    text = m.text.isEmpty ? (m.run?.errorMessage ?? "") : m.text
    sequence = m.sequence
    request_id = m.role == .user ? id : m.sourceMessageIDs?.first?.uuidString.lowercased()
    switch m.run?.status {
    case .running: status = "running"
    case .unavailable, .failed, .cancelled: status = "failed"
    default: status = m.delivery == .failed ? "failed" : "completed"
    }
  }
}

public struct HomeLabPage: Encodable, Sendable {
  public let thread_id: String
  public let messages: [HomeLabLine]
  public let removed: [String]
  public let jobs: [HomeLabJobSummary]
  public let page: Int
  public let last: Bool
  public let botName: String?
  public let preview: String?
  enum CodingKeys: String, CodingKey {
    case thread_id, messages, removed, jobs, page, last, preview
    case botName = "bot_name"
  }
}

public struct HomeLabHistory: Sendable {
  public let id: UUID
  public var botName: String?
  public var lines: [String: HomeLabLine] = [:]
  public var jobs: [HomeLabJobSummary] = []
  public var preview: String {
    String((lines.values.max(by: { $0.sequence < $1.sequence })?.text ?? "").prefix(100))
  }

  public func pages(since previous: Self?, limit: Int = 200_000) -> [HomeLabPage] {
    let prior = previous?.lines ?? [:]
    let removed = prior.keys.filter { lines[$0] == nil }
    let updates = lines.values.filter { $0 != prior[$0.id] }.sorted { $0.sequence < $1.sequence }
    guard !updates.isEmpty || !removed.isEmpty || previous?.jobs != jobs else { return [] }
    var batches = [[HomeLabLine]()]
    var size = 0
    for line in updates {
      let bytes = line.text.utf8.count + 256
      if size > 0 && size + bytes > limit { batches.append([]); size = 0 }
      batches[batches.count - 1].append(line)
      size += bytes
    }
    let summary = preview
    return batches.enumerated().map { i, lines in
      HomeLabPage(thread_id: id.uuidString.lowercased(), messages: lines,
        removed: i == 0 ? removed : [], jobs: jobs, page: i, last: i == batches.count - 1,
        botName: botName, preview: summary)
    }
  }
}

extension SessionStore {
  public func homeLabBots() -> [HomeLabBot] {
    let query = FetchDescriptor<ChatThread>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
    return ((try? context.fetch(query)) ?? []).compactMap { t in
      guard t.kind == .direct, !t.archived, let agent = t.agent, agent.enabled else { return nil }
      return .init(id: t.id, title: agent.botThreadID == t.id ? agent.name : t.title,
        local: agent.runtime == .local, preview: "", updated_at_ms: Int64(t.updatedAt.timeIntervalSince1970 * 1000))
    }
  }

  public func homeLabHistory(_ bot: HomeLabBot, previous: HomeLabHistory? = nil,
    changed: Set<UUID> = [], jobsChanged: Bool = true) -> HomeLabHistory? {
    guard let t = homeLabThread(bot.id), (t.agent?.runtime == .local) == bot.local else { return nil }
    let id = bot.id
    let filter = FetchDescriptor<WikiRedaction>(predicate: #Predicate { $0.threadID == id })
    guard let redactions = try? context.fetch(filter) else { return nil }
    let omitted = Set(redactions.map(\.messageID))
    var result = previous ?? HomeLabHistory(id: id)
    result.botName = bot.title
    let messages: [Message]
    if previous == nil { messages = t.messages }
    else {
      for mid in changed { result.lines[mid.uuidString.lowercased()] = nil }
      messages = changed.compactMap { fetchMessage($0) }
    }
    for m in messages where m.thread?.id == id && !m.hidden && !m.isWorkerTask &&
      m.isLocalChat == bot.local && !omitted.contains(m.id) && m.run?.isDemo != true {
      let line = HomeLabLine(m)
      result.lines[line.id] = line
    }
    if previous == nil || jobsChanged {
      result.jobs = bot.local ? [] : colleagueListJobs(in: t).map {
        .init(jobID: $0.id.uuidString.lowercased(), title: String($0.prompt.prefix(80)),
          status: $0.status.rawValue, message: $0.resultSummary)
      }
    }
    return result
  }
}
