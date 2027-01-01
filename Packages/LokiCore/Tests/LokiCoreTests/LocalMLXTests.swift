import Foundation
import Testing
@testable import LokiCore

struct LocalMLXTests {
  @Test func preservesInstructionsAndLatestRequest() throws {
    let system = ["role": "system", "content": "中文回答"]
    let user = ["role": "user", "content": "记得吗？"]
    let history = (0..<60).map { ["role": $0.isMultiple(of: 2) ? "user" : "assistant", "content": "\($0)"] }
    let bounded = try LocalMLX.bounded([system] + history + [user])
    #expect(bounded.first == system)
    #expect(bounded.last == user)
    #expect(bounded.count == 26)
    #expect(bounded[1] == history[36])
    #expect(throws: LocalMLXError.self) {
      try LocalMLX.bounded([["role": "user", "content": String(repeating: "字", count: 9000)]])
    }
    #expect(throws: LocalMLXError.self) { try LocalMLX.bounded([]) }
  }

  @Test func missingSnapshotDoesNotDownloadOrStartInference() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let engine = LocalMLX(files: .init(directory: directory))
    await #expect(throws: LocalMLXError.self) {
      _ = try await engine.generate(messages: [["role": "user", "content": "Hi"]])
    }
    let status = await engine.status()
    #expect(!status.loaded && !status.installed && !status.busy && status.progress == nil)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

  @Test func damagedAssetFailsIntegrityCheck() throws {
    let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let asset = LocalMLXFiles.assets[0]
    try Data(repeating: 0, count: Int(asset.bytes)).write(to: file)
    #expect(throws: LocalMLXError.self) { try asset.verify(file) }
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["LOKI_LIVE_MLX_DOWNLOAD"] == "1"))
func cancelLiveModelDownload() async throws {
  let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let engine = LocalMLX(files: .init(directory: root.appending(path: "model")))
  let worker = Task { try await engine.download() }
  defer { worker.cancel() }
  for _ in 0..<300 {
    if let progress = await engine.status().progress, progress > 0 { break }
    try await Task.sleep(for: .milliseconds(100))
  }
  let state = await engine.status()
  #expect((state.progress ?? 0) > 0 && state.busy)
  await engine.cancelDownload()
  await #expect(throws: CancellationError.self) { try await worker.value }
  let finished = await engine.status()
  #expect(!finished.installed && !finished.busy && finished.progress == nil)
  #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
}
