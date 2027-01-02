import Foundation
import MLXLMCommon
import Testing
@testable import LokiCore
@testable import LokiMLXEngine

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
    let layers = (0..<36).map { _ in KVCacheSimple() }
    for layer in layers { layer.offset = 4 }
    #expect(plan.apply(to: layers) == 2)
    #expect(layers.map(\.offset) == Array(repeating: 2, count: 36))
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

@Suite(.timeLimit(.minutes(1)))
struct LocalMLXWorkerTests {
  @Test func helperRespondsWithoutWeightsAndShutsDown() async throws {
    let worker = try MLXWorkerProcess(executable: MLXWorkerProcess.locate())
    let ping = MLXRequest(op: .ping)
    var responses = worker.events.makeAsyncIterator()
    worker.send(ping)
    let ready = try #require(await responses.next())
    #expect(ready.id == ping.id && ready.event == .ready && ready.memoryBytes == 0)
    let missing = MLXRequest(op: .prewarm, modelID: MLXRequest.model,
      directory: URL.temporaryDirectory.appending(path: UUID().uuidString).path)
    worker.send(missing)
    let response = try #require(await responses.next())
    #expect(response.id == missing.id && response.event == .error)
    await worker.shutdown()
    #expect(!worker.isRunning)
  }

  @Test func parentEOFStopsWorker() async throws {
    let child = Process()
    child.executableURL = try MLXWorkerProcess.locate()
    let input = Pipe()
    child.standardInput = input
    child.standardOutput = FileHandle.nullDevice
    try child.run()
    defer { if child.isRunning { child.terminate() } }
    try input.fileHandleForWriting.close()
    for _ in 0..<500 where child.isRunning { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!child.isRunning)
    if !child.isRunning { #expect(child.terminationStatus == 0) }
  }

  // Exercise the real pipes and actor without network access or GPU allocation.
  // Sparse placeholders satisfy the client's size check. Only the real helper
  // verifies hashes, and it is never passed this fixture.
  private func fixture(in root: URL, timeout: Duration = .seconds(300)) throws -> LocalMLX {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for asset in LocalMLXFiles.assets {
      let url = root.appending(path: asset.name)
      try Data().write(to: url)
      let file = try FileHandle(forWritingTo: url)
      try file.truncate(atOffset: UInt64(asset.bytes))
      try file.close()
    }
    let binary = root.appending(path: "worker")
    try #"""
    #!/bin/sh
    cd "$(dirname "$0")" || exit 2
    echo start >> trace
    while IFS= read -r line; do
      id=${line#*'"id":"'}
      id=${id%%'"'*}
      case "$line" in
        *'"op":"prewarm"'*)
          printf '{"id":"%s","event":"ready","memoryBytes":42}\n' "$id" ;;
        *'"op":"infer"'*)
          case "$line" in *'"content":"crash"'*) exit 1 ;; esac
          printf '{"id":"%s","event":"ready","memoryBytes":43}\n' "$id"
          printf '{"id":"%s","event":"token","text":"你' "$id"
          printf '好\\n"}\n'
          case "$line" in
            *'"content":"wait"'*) active="$id" ;;
            *) printf '{"id":"%s","event":"done","memoryBytes":44}\n' "$id" ;;
          esac ;;
        *'"op":"cancel"'*)
          case "$line" in *"$active"*) echo cancel >> trace ;; *) exit 3 ;; esac
          printf '{"id":"%s","event":"error","message":"cancelled"}\n' "$active" ;;
        *'"op":"unload"'*) echo unload >> trace ;;
        *'"op":"shutdown"'*) echo shutdown >> trace; exit 0 ;;
      esac
    done
    """#.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    return LocalMLX(files: .init(directory: root), idleTimeout: timeout, executable: { binary })
  }

  private func answer(_ engine: LocalMLX, _ prompt: String) async throws -> String {
    var text = ""
    for try await chunk in try await engine.generate(messages: [["role": "user", "content": prompt]]) {
      text += chunk
    }
    return text
  }

  @Test func lazyStartupReusesHelperAndRestartsAfterCrash() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let client = try fixture(in: root)
    let trace = root.appending(path: "trace")
    #expect(await client.status().installed)
    #expect(!FileManager.default.fileExists(atPath: trace.path))
    await client.prewarm()
    await client.prewarm()
    #expect(await client.memoryBytes == 42)
    #expect(try await answer(client, "hi") == "你好\n")
    #expect(await client.memoryBytes == 44)
    await #expect(throws: LocalMLXError.self) { try await answer(client, "crash") }
    #expect(await !client.status().loaded)
    #expect(await client.memoryBytes == 0)
    #expect(try await answer(client, "again") == "你好\n")
    await client.unload()
    #expect(await !client.status().loaded)
    #expect(try String(contentsOf: trace, encoding: .utf8) == "start\nstart\nunload\nshutdown\n")
  }

  @Test func cancelledTurnDrainsBeforeNextAndIdleUnloadStopsHelper() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let client = try fixture(in: root, timeout: .milliseconds(250))
    let consumer = Task {
      let stream = try await client.generate(messages: [["role": "user", "content": "wait"]])
      for try await _ in stream {
        withUnsafeCurrentTask { $0?.cancel() }
        break
      }
    }
    try await consumer.value
    #expect(try await answer(client, "again") == "你好\n")
    let trace = root.appending(path: "trace")
    for _ in 0..<300 {
      if try String(contentsOf: trace, encoding: .utf8).contains("shutdown") { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try String(contentsOf: trace, encoding: .utf8) == "start\ncancel\nunload\nshutdown\n")
    #expect(await client.memoryBytes == 0)
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["LOKI_LIVE_MLX_INFERENCE"] == "1"),
  .timeLimit(.minutes(2)))
func liveWorkerReusesQwenPrefixAcrossTurns() async throws {
  let worker = try MLXWorkerProcess(executable: MLXWorkerProcess.locate())
  var responses = worker.events.makeAsyncIterator()
  let directory = LocalMLXFiles().directory.path
  worker.send(MLXRequest(op: .prewarm, modelID: MLXRequest.model, directory: directory))
  let warm = try #require(await responses.next())
  try #require(warm.event == .ready && (warm.memoryBytes ?? 0) > 0, "\(warm.message ?? "No model")")
  var messages = [["role": "user", "content": "只回答数字，2 加 3 是多少？"]]
  var previousPrompt = 0
  for turn in 1...2 {
    let request = MLXRequest(op: .infer, modelID: MLXRequest.model, directory: directory,
      messages: messages, maxTokens: 16, temperature: 0)
    let start = ContinuousClock.now
    worker.send(request)
    var reply = ""
    var metrics: MLXResponse.Metrics?
    while let response = await responses.next() {
      try #require(response.id == request.id)
      try #require(response.event != .error, "\(response.message ?? "Inference error")")
      if let text = response.text {
        if reply.isEmpty { print("MLX turn=\(turn) TTFT=\(start.duration(to: .now))") }
        reply += text
      }
      if response.event == .done {
        metrics = response.metrics
        break
      }
    }
    let result = try #require(metrics)
    #expect(!reply.isEmpty)
    #expect(result.layers == 36)
    if turn == 1 {
      #expect(result.reusedTokens == 0)
      previousPrompt = result.promptTokens
      messages.append(["role": "assistant", "content": reply])
      messages.append(["role": "user", "content": "再加 1 呢？只回答数字。"])
    } else {
      #expect(result.reusedTokens >= previousPrompt)
      print("MLX reused=\(result.reusedTokens)/\(result.promptTokens) layers=\(result.layers)")
    }
  }
  await worker.shutdown()
  #expect(!worker.isRunning)
}
