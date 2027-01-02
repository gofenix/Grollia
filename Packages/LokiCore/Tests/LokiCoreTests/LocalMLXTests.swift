import Foundation
import MLXLMCommon
import Testing
@testable import LokiCore

struct LocalMLXTests {
  @Test func appendOnlyTurnReusesPromptAndReplyWithoutTrimming() {
    let plan = LocalMLXPrefixCachePlan(cachedTokens: [1, 2, 3, 4], promptTokens: [1, 2, 3, 4, 5, 6],
      cacheOffset: 4, canTrim: false)
    #expect(plan == .reuse(keep: 4, trim: 0))
  }

  @Test func divergentTurnTrimsEveryLayerToSharedPrefix() {
    let plan = LocalMLXPrefixCachePlan(cachedTokens: [1, 2, 3, 4], promptTokens: [1, 2, 9],
      cacheOffset: 4, canTrim: true)
    #expect(plan == .reuse(keep: 2, trim: 2))
    let layers = [KVCacheSimple(), KVCacheSimple(), KVCacheSimple()]
    for layer in layers { layer.offset = 4 }
    #expect(plan.apply(to: layers) == 2)
    #expect(layers.map(\.offset) == [2, 2, 2])
  }

  @Test func matchingPromptAlwaysLeavesOneTokenForLogits() {
    #expect(LocalMLXPrefixCachePlan(cachedTokens: [1, 2], promptTokens: [1, 2],
      cacheOffset: 2, canTrim: true) == .reuse(keep: 1, trim: 1))
    #expect(LocalMLXPrefixCachePlan(cachedTokens: [1, 2], promptTokens: [1],
      cacheOffset: 2, canTrim: true) == .reuse(keep: 0, trim: 2))
  }

  @Test func nonTrimmableDivergenceRequiresFullPrefill() {
    #expect(LocalMLXPrefixCachePlan(cachedTokens: [1, 2], promptTokens: [1, 3],
      cacheOffset: 2, canTrim: false) == .fresh)
  }

  @Test func invalidCacheOffsetsRequireFullPrefill() {
    for offset in [nil, 1, 3] as [Int?] {
      #expect(LocalMLXPrefixCachePlan(cachedTokens: [1, 2], promptTokens: [1, 2, 3],
        cacheOffset: offset, canTrim: true) == .fresh)
    }
    let layers = [KVCacheSimple(), KVCacheSimple()]
    layers[0].offset = 2
    layers[1].offset = 1
    #expect(LocalMLXPrefixCachePlan.reuse(keep: 2, trim: 0).apply(to: layers) == nil)
  }

  @Test func qwenHistoryPreservesTheNonThinkingGenerationPrefix() {
    let system = ["role": "system", "content": "Persona"]
    let user = ["role": "user", "content": "One"]
    let reply = ["role": "assistant", "content": "Answer"]
    let next = ["role": "user", "content": "Two"]
    let history = LocalMLX.templateMessages([system, user, reply, next])
    #expect(history == [system, user, ["role": "assistant", "reasoning_content": "",
      "content": "<think>\n\n</think>\n\nAnswer"], next])
  }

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

  @Test func fastVerifyFallsBackWhenMissingOrStale() throws {
    let dir = URL.temporaryDirectory.appending(path: "loki-mlx-fast-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let files = LocalMLXFiles(directory: dir)
    #expect(throws: LocalMLXError.self) { try files.verifyFast() }
    // Even with a bogus manifest present, missing/wrong-sized assets must fail.
    try Data("{\"revision\":\"bad\",\"assets\":[]}".utf8)
      .write(to: dir.appending(path: ".verified-manifest.json"))
    #expect(throws: LocalMLXError.self) { try files.verifyFast() }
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
