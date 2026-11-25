import Foundation
import Testing

@testable import GrolliaCore

/// Attachment bytes live on disk beside the store, so the rules that matter are
/// about where they land and what happens when a turn cannot take them.
@MainActor struct AttachmentTests {
  private func temporaryRoot() -> URL {
    FileManager.default.temporaryDirectory
      .appending(path: "GrolliaAttachmentTests-\(UUID().uuidString)", directoryHint: .isDirectory)
  }

  @Test func aStoredFileIsReachableFromItsRecord() throws {
    let pending = AttachmentStore.Pending(
      filename: "note.txt", mimeType: "text/plain", data: Data("hello".utf8))
    let stored = try AttachmentStore.store(pending)
    defer { AttachmentStore.remove(stored) }
    #expect(FileManager.default.fileExists(atPath: stored.url.path))
    #expect(try Data(contentsOf: stored.url) == Data("hello".utf8))
    #expect(!stored.isImage)
  }

  @Test func removingAnAttachmentTakesItsDirectoryWithIt() throws {
    let pending = AttachmentStore.Pending(
      filename: "shot.png", mimeType: "image/png", data: Data([0x89, 0x50]))
    let stored = try AttachmentStore.store(pending)
    let directory = stored.url.deletingLastPathComponent()
    #expect(FileManager.default.fileExists(atPath: directory.path))
    AttachmentStore.remove(stored)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

  @Test func onlyImagesTravelInsideTheTurn() throws {
    let image = try AttachmentStore.store(
      .init(filename: "a.png", mimeType: "image/png", data: Data([1, 2, 3])))
    let document = try AttachmentStore.store(
      .init(filename: "b.pdf", mimeType: "application/pdf", data: Data([4, 5])))
    defer {
      AttachmentStore.remove(image)
      AttachmentStore.remove(document)
    }
    let images = AttachmentStore.images(of: [image, document])
    #expect(images.count == 1)
    #expect(images.first?.mediaType == "image/png")
    #expect(images.first?.data == Data([1, 2, 3]))
  }

  @Test func aFileTheRuntimeCannotOpenIsSkippedRatherThanFailingTheTurn() throws {
    let image = try AttachmentStore.store(
      .init(filename: "gone.png", mimeType: "image/png", data: Data([7])))
    AttachmentStore.remove(image)
    #expect(AttachmentStore.images(of: [image]).isEmpty)
  }

  @Test func oversizedFilesAreRefusedRatherThanTruncated() throws {
    let url = temporaryRoot().appending(path: "big.bin")
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 0, count: 2048).write(to: url)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    #expect(throws: (any Error).self) {
      _ = try AttachmentStore.pending(at: url, limit: 1024)
    }
  }

  /// Handoff copies on disk; it must not re-read the whole file into memory just to
  /// write it again under the working directory.
  @Test func handoffCopiesTheFileWithoutLoadingItAsPendingData() throws {
    let document = try AttachmentStore.store(
      .init(filename: "notes.txt", mimeType: "text/plain", data: Data("payload".utf8)))
    defer { AttachmentStore.remove(document) }
    let work = temporaryRoot()
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }
    let turn = UUID()
    let paths = AttachmentStore.handoff([document], to: work.path, turn: turn)
    #expect(paths.count == 1)
    let copied = try #require(paths.first)
    #expect(FileManager.default.fileExists(atPath: copied))
    #expect(try String(contentsOfFile: copied, encoding: .utf8) == "payload")
    #expect(copied.contains(".grollia-attachments"))
    #expect(copied.hasSuffix("notes.txt"))
  }

  @Test func handoffPreservesBothFilesWithTheSameName() throws {
    let first = try AttachmentStore.store(
      .init(filename: "notes.txt", mimeType: "text/plain", data: Data("first note".utf8)))
    defer { AttachmentStore.remove(first) }
    let second = try AttachmentStore.store(
      .init(filename: "notes.txt", mimeType: "text/plain", data: Data("second note".utf8)))
    defer { AttachmentStore.remove(second) }
    let work = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: work) }
    let turn = UUID()

    let paths = AttachmentStore.handoff([first, second], to: work.path, turn: turn)

    #expect(Set(paths).count == 2)
    #expect(paths.allSatisfy { URL(filePath: $0).lastPathComponent == "notes.txt" })
    #expect(try paths.map { try String(contentsOfFile: $0, encoding: .utf8) }
      == ["first note", "second note"])
    #expect(AttachmentStore.handoff([first, second], to: work.path, turn: turn) == paths)
  }
}
