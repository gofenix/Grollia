import Foundation
import Testing

@testable import IoriCore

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

  @Test func codexCarriesAnImageOnlyTurnThroughAppServer() async throws {
    let stored = try AttachmentStore.store(
      .init(filename: "screenshot with spaces.png", mimeType: "image/png", data: Data([1, 2, 3])))
    defer { AttachmentStore.remove(stored) }
    let work = temporaryRoot()
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }
    let executable = work.appending(path: "codex-image-fixture")
    try #"""
      #!/usr/bin/python3 -u
      import json, pathlib, sys
      def send(payload): print(json.dumps(payload), flush=True)
      for line in sys.stdin:
          request = json.loads(line)
          if request['method'] == 'initialized': continue
          if request['method'] == 'initialize': result = {}
          elif request['method'] == 'account/read': result = {'requiresOpenaiAuth': False}
          elif request['method'] == 'thread/resume':
              assert request['params']['threadId'] == 'saved-thread'
              result = {'thread': {'id': 'saved-thread'}}
          elif request['method'] == 'turn/start':
              native, inline = request['params']['input']
              path = pathlib.Path(native['path'])
              assert native['type'] == 'localImage' and path.is_absolute()
              assert path.name == 'screenshot with spaces.png' and path.read_bytes() == bytes([1,2,3])
              assert inline == {'type': 'image', 'url': 'data:image/png;base64,BAU='}
              result = {'turn': {'id': 'new-turn'}}
          else: raise AssertionError('unexpected request: ' + request['method'])
          send({'id': request['id'], 'result': result})
          if request['method'] == 'turn/start':
              send({'method': 'turn/completed', 'params': {'turn': {'status': 'completed'}}})
      """#.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

    let adapter = CodexAdapter()
    var done = false
    var failure: String?
    let local = AttachmentStore.images(of: [stored], includeBytes: false)
    #expect(local.first?.localFileURL == stored.url)
    #expect(local.first?.data.isEmpty == true)
    try adapter.start(binary: executable.path, directory: work.path, sessionID: "saved-thread",
      prompt: "", images: local + [.init(mediaType: "image/png", data: Data([4, 5]))],
      session: { _ in }, emit: { event in
          if case .done = event { done = true }
          if case .error(let message) = event { failure = message }
        })
    defer { adapter.cancel() }
    for _ in 0..<150 where !done && failure == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(done, "\(failure ?? "No completion from fixture")")
  }

  @Test func codexImageKeepsThePromptOnTheSameTurn() throws {
    let request = CodexProtocol.turnRequest(sessionID: "current", prompt: "Explain this chart",
      images: [.init(mediaType: "image/png", data: Data([7]))], model: "model", effort: "low")
    let input = try #require(request["input"] as? [[String: Any]])
    #expect(input.count == 2)
    #expect(input.first?["type"] as? String == "text")
    #expect(input.first?["text"] as? String == "Explain this chart")
    #expect(input.last?["url"] as? String == "data:image/png;base64,Bw==")
    #expect(request["model"] as? String == "model")
    #expect(request["effort"] as? String == "low")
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
