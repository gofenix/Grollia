import Foundation
import Synchronization

struct ManagedPublicationSnapshot: Codable, Equatable, Sendable {
  var drafts: [ManagedPublicationDraft]
  var publications: [ManagedPublicationRecord]
  var effects: [ManagedPublicationEffect]
  var ci: [ManagedPublicationCITrack]
  var unmatchedCallbacks: [ManagedPublicationCICallback]
  init(
    drafts: [ManagedPublicationDraft] = [], publications: [ManagedPublicationRecord] = [],
    effects: [ManagedPublicationEffect] = [], ci: [ManagedPublicationCITrack] = [],
    unmatchedCallbacks: [ManagedPublicationCICallback] = []
  ) {
    self.drafts = drafts
    self.publications = publications
    self.effects = effects
    self.ci = ci
    self.unmatchedCallbacks = unmatchedCallbacks
  }
}

final class ManagedPublicationStore: @unchecked Sendable {
  let directory: URL
  private let file: URL
  private let lock = Mutex(false)

  init(directory: URL) throws {
    self.directory = directory
    self.file = directory.appending(path: "publication-store.json")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    if !FileManager.default.fileExists(atPath: file.path) {
      try persistLocked(ManagedPublicationSnapshot())
    }
  }

  func load() throws -> ManagedPublicationSnapshot {
    try lock.withLock { _ in try loadLocked() }
  }

  /// Close this owner's journal before the host releases its single-writer lease.
  func stopWriting() { lock.withLock { $0 = true } }

  func update(_ mutate: (inout ManagedPublicationSnapshot) throws -> Void) throws -> ManagedPublicationSnapshot {
    try lock.withLock { stopped in
      guard !stopped else { throw ManagedPublicationError.frozen("Publication owner stopped") }
      var snapshot = try loadLocked()
      try mutate(&snapshot)
      try persistLocked(snapshot)
      return snapshot
    }
  }

  private func loadLocked() throws -> ManagedPublicationSnapshot {
    do {
      let data = try Data(contentsOf: file)
      return try ManagedPublicationJSON.decoder.decode(ManagedPublicationSnapshot.self, from: data)
    } catch {
      throw ManagedPublicationError.persistence("Cannot read publication store: \(error.localizedDescription)")
    }
  }

  private func persistLocked(_ snapshot: ManagedPublicationSnapshot) throws {
    let data = try ManagedPublicationJSON.encoder.encode(snapshot)
    let temporary = directory.appending(path: "publication-store.json.tmp")
    try data.write(to: temporary, options: .atomic)
    if FileManager.default.fileExists(atPath: file.path) {
      _ = try FileManager.default.replaceItemAt(file, withItemAt: temporary)
    } else {
      try FileManager.default.moveItem(at: temporary, to: file)
    }
  }
}
