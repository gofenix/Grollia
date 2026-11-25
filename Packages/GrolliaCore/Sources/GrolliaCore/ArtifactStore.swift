import Foundation

public struct ConversationArtifact: Identifiable, Codable, Equatable, Sendable {
  public enum Kind: String, Codable, CaseIterable, Sendable {
    case page = "Pages"
    case app = "Apps"
  }

  public let id: UUID
  public let kind: Kind
  public let title: String
}

/// Collects web deliverables from a worker-owned output directory. Only the
/// worker's finished result gets references to the collected directories.
public struct ArtifactStore: Sendable {
  public let root: URL
  static let byteLimit = 16 * 1024 * 1024
  static let fileLimit = 128

  public init(root: URL) { self.root = root }

  public func directory(for artifact: ConversationArtifact) -> URL {
    root.appending(path: artifact.id.uuidString, directoryHint: .isDirectory)
  }

  private func stage(_ workerID: UUID) -> URL {
    root.appending(path: ".pending/\(workerID.uuidString)", directoryHint: .isDirectory)
  }

  private var pending: URL { root.appending(path: ".pending", directoryHint: .isDirectory) }

  func prepare(for workerID: UUID) throws -> URL {
    let directory = stage(workerID)
    for kind in ConversationArtifact.Kind.allCases {
      try FileManager.default.createDirectory(
        at: directory.appending(path: kind.rawValue, directoryHint: .isDirectory),
        withIntermediateDirectories: true)
    }
    return directory
  }

  func discardStage(for workerID: UUID) {
    guard isDirectory(root), isDirectory(pending) else { return }
    try? FileManager.default.removeItem(at: stage(workerID))
  }

  func discard(_ artifacts: [ConversationArtifact]) {
    for artifact in artifacts { try? FileManager.default.removeItem(at: directory(for: artifact)) }
  }

  func collect(for workerID: UUID) -> (items: [ConversationArtifact], rejected: Bool) {
    defer { discardStage(for: workerID) }
    let manager = FileManager.default
    let source = stage(workerID)
    guard isDirectory(root), isDirectory(pending), isDirectory(source) else { return ([], false) }
    var items: [ConversationArtifact] = []
    var rejected = false
    for kind in ConversationArtifact.Kind.allCases {
      let section = source.appending(path: kind.rawValue, directoryHint: .isDirectory)
      guard manager.fileExists(atPath: section.path) else { continue }
      guard isDirectory(section),
        let children = try? manager.contentsOfDirectory(at: section,
          includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
      else { rejected = true; continue }
      for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
        guard items.count < 12, isDirectory(child), validate(child) else {
          rejected = true
          continue
        }
        let item = ConversationArtifact(id: UUID(), kind: kind,
          title: child.lastPathComponent.replacingOccurrences(of: "-", with: " "))
        do {
          try manager.moveItem(at: child, to: directory(for: item))
          items.append(item)
        } catch { rejected = true }
      }
    }
    return (items, rejected)
  }

  private func isDirectory(_ url: URL) -> Bool {
    let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    return values?.isDirectory == true && values?.isSymbolicLink == false
  }

  private func validate(_ directory: URL) -> Bool {
    let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey,
      .fileSizeKey, .linkCountKey]
    var unreadable = false
    guard let entries = FileManager.default.enumerator(at: directory,
      includingPropertiesForKeys: Array(keys), errorHandler: { _, _ in
        unreadable = true
        return false
      })
    else { return false }
    var count = 0
    var bytes = 0
    var hasEntryPoint = false
    for case let url as URL in entries {
      count += 1
      guard count <= Self.fileLimit, let values = try? url.resourceValues(forKeys: keys),
        values.isSymbolicLink == false else { return false }
      if values.isDirectory == true { continue }
      guard values.isRegularFile == true, values.linkCount == 1, let size = values.fileSize,
        size <= Self.byteLimit - bytes else { return false }
      bytes += size
      if url.path == directory.appending(path: "index.html").path { hasEntryPoint = true }
    }
    return hasEntryPoint && !unreadable
  }
}
