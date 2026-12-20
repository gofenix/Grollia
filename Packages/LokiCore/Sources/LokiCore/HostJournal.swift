import Foundation

struct HostJournalRecord: Codable, Equatable, Sendable {
  enum State: String, Codable, Sendable { case started, completed, inDoubt }
  var commandID: UUID
  var state: State
  var fingerprint: String
  var result: WorkspaceCommandResult?
  var recordedAt: Date
}

struct HostJournalState: Codable, Equatable, Sendable {
  var cursor: UInt64
  var oldestCursor: UInt64
  var commands: [String: HostJournalRecord]
  var callbacks: [String: HostCallbackReceipt]
  var events: [HostJournalEvent]
}

struct HostJournalEvent: Codable, Equatable, Sendable {
  var cursor: UInt64
  var kind: String
  var threadID: UUID?
}

public struct HostCallbackReceipt: Codable, Equatable, Sendable {
  public var source: String
  public var scope: String
  public var externalEventID: String
  public var delivered: Bool
  public var recordedAt: Date
}

/// Persistent request idempotency, snapshot cursor and callback receipts.
public final class HostJournal: @unchecked Sendable {
  public let url: URL
  private let io = NSLock()
  private var state: HostJournalState
  private let eventLimit = 256

  public init(url: URL) throws {
    self.url = url
    if FileManager.default.fileExists(atPath: url.path) {
      let data = try Data(contentsOf: url)
      state = try JSONDecoder().decode(HostJournalState.self, from: data)
    } else {
      state = HostJournalState(
        cursor: 0, oldestCursor: 0, commands: [:], callbacks: [:], events: [])
      try persistLocked()
    }
  }

  public var cursor: WorkspaceCursor {
    io.lock()
    defer { io.unlock() }
    return WorkspaceCursor(revision: state.cursor)
  }

  public func begin(commandID: UUID, fingerprint: String) throws -> WorkspaceCommandResult? {
    io.lock()
    defer { io.unlock() }
    if let existing = state.commands[commandID.uuidString] {
      guard existing.fingerprint == fingerprint else {
        throw HostError.commandRejected("同一命令 ID 对应不同内容。")
      }
      if existing.state == .completed, let result = existing.result {
        var duplicate = result
        duplicate.duplicate = true
        return duplicate
      }
      throw HostError.inDoubt(commandID)
    }
    state.commands[commandID.uuidString] = HostJournalRecord(
      commandID: commandID, state: .started, fingerprint: fingerprint, result: nil,
      recordedAt: .now)
    try persistLocked()
    return nil
  }

  public func complete(commandID: UUID, result: WorkspaceCommandResult) throws {
    io.lock()
    defer { io.unlock() }
    state.commands[commandID.uuidString] = HostJournalRecord(
      commandID: commandID, state: .completed, fingerprint: state.commands[commandID.uuidString]?
        .fingerprint ?? "",
      result: result, recordedAt: .now)
    try persistLocked()
  }

  public func markInDoubt(commandID: UUID) throws {
    io.lock()
    defer { io.unlock() }
    guard var record = state.commands[commandID.uuidString] else { return }
    record.state = .inDoubt
    state.commands[commandID.uuidString] = record
    try persistLocked()
  }

  @discardableResult
  public func bump(kind: String, threadID: UUID? = nil) throws -> WorkspaceCursor {
    io.lock()
    defer { io.unlock() }
    state.cursor += 1
    state.events.append(HostJournalEvent(cursor: state.cursor, kind: kind, threadID: threadID))
    if state.events.count > eventLimit {
      state.events.removeFirst(state.events.count - eventLimit)
      state.oldestCursor = state.events.first?.cursor ?? state.cursor
    }
    try persistLocked()
    return WorkspaceCursor(revision: state.cursor)
  }

  func deltas(after cursor: WorkspaceCursor) -> (gap: Bool, from: WorkspaceCursor, to: WorkspaceCursor, events: [HostJournalEvent]) {
    io.lock()
    defer { io.unlock() }
    let current = WorkspaceCursor(revision: state.cursor)
    if cursor.revision == state.cursor {
      return (false, cursor, current, [])
    }
    if cursor.revision > state.cursor || cursor.revision < state.oldestCursor {
      return (true, cursor, current, [])
    }
    let events = state.events.filter { $0.cursor > cursor.revision }
    let contiguous = events.first?.cursor == cursor.revision + 1
      && events.last?.cursor == state.cursor
    if !contiguous && !events.isEmpty {
      return (true, cursor, current, [])
    }
    if events.isEmpty && cursor.revision < state.cursor {
      return (true, cursor, current, [])
    }
    return (false, cursor, current, events)
  }

  public func recordCallback(_ callback: DelegationCallback) throws -> (accepted: Bool, duplicate: Bool) {
    io.lock()
    defer { io.unlock() }
    let key = "\(callback.source)|\(callback.scope)|\(callback.externalEventID)"
    if state.callbacks[key] != nil {
      return (true, true)
    }
    state.callbacks[key] = HostCallbackReceipt(
      source: callback.source, scope: callback.scope, externalEventID: callback.externalEventID,
      delivered: true, recordedAt: .now)
    try persistLocked()
    return (true, false)
  }

  public func callbackReceipts() -> [HostCallbackReceipt] {
    io.lock()
    defer { io.unlock() }
    return Array(state.callbacks.values)
  }

  public func completedResult(for commandID: UUID) -> WorkspaceCommandResult? {
    io.lock()
    defer { io.unlock() }
    guard let record = state.commands[commandID.uuidString], record.state == .completed else {
      return nil
    }
    return record.result
  }

  private func persistLocked() throws {
    let data = try JSONEncoder().encode(state)
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let temporary = url.appendingPathExtension("tmp")
    try data.write(to: temporary, options: .atomic)
    if FileManager.default.fileExists(atPath: url.path) {
      _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
    } else {
      try FileManager.default.moveItem(at: temporary, to: url)
    }
  }
}
