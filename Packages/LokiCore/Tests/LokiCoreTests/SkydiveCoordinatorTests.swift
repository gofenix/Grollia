import CoreGraphics
import Foundation
import SwiftData
import Synchronization
import Testing
@testable import LokiCore

private actor TestAudio: DuplexAudioIO {
  nonisolated let events = AsyncStream<DuplexAudioEvent> { $0.finish() }
  nonisolated let micAudio = AsyncStream<Data> { $0.finish() }
  var playbackGeneration: UInt64 = 0
  var starts = 0
  func start() { starts += 1 }
  func stop() {}
  func setMuted(_ muted: Bool) {}
  func enqueueOutputPCM(_ pcm: Data, generation: UInt64, itemID: String?) {}
  func haltPlaybackImmediately() -> (itemID: String?, audioEndMs: Int) {
    playbackGeneration += 1
    return ("played", 75)
  }
}

private actor TestVoice: DuplexVoiceBackend {
  nonisolated let events = AsyncStream<DuplexVoiceEvent> { $0.finish() }
  var names: [String] = []
  var trace: [String] = []
  var outputs: [String: String] = [:]
  func connect(config: SkydiveVoiceConfig, systemContext: String, tools: [DuplexToolDefinition]) {
    names = tools.map(\.name)
  }
  func disconnect() { trace.append("disconnect") }
  func sendAudioChunk(_ pcm16: Data, sampleRate: Int) { trace.append(pcm16.base64EncodedString()) }
  func sendScreenFrame(jpegData: Data, observationID: UInt64, summary: String?) {}
  func sendTextContext(_ text: String, triggerResponse: Bool) {}
  func cancelAndTruncate(itemID: String?, audioEndMs: Int) { trace.append("\(itemID ?? ""):\(audioEndMs)") }
  func sendToolResult(callID: String, outputJSON: String) { outputs[callID] = outputJSON }
}

private actor TestFrames: ScreenFrameSource {
  var starts = 0
  var ids: Set<CGWindowID> = []
  func frames(excluding ids: Set<CGWindowID>) -> AsyncStream<ScreenFrame> {
    self.ids = ids
    starts += 1
    return AsyncStream { $0.finish() }
  }
  func boost() {}
  func stop() {}
}

private actor TestDesktop: DesktopActionExecuting {
  var label = "Delete"
  var calls = 0
  nonisolated let releases = Mutex(0)
  func mutate() { label = "Other" }
  func target(for command: DesktopCommand) -> DesktopTargetContext? {
    .init(label: label, bounds: [4, 5, 30, 40])
  }
  func execute(_ command: DesktopCommand, context: DesktopTargetContext,
    permit: DesktopDispatchPermit) -> DesktopReceiptStatus {
    calls += 1
    return .executed
  }
  nonisolated func releaseAll() -> [String] { releases.withLock { $0 += 1 }; return [] }
}

@MainActor struct SkydiveCoordinatorTests {
  private func fixture(runtime: RuntimeKind = .pi, _ body: @MainActor (SkydiveCoordinator, TestAudio, TestVoice, TestFrames, TestDesktop, ChatThread) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: db.mainContext, controlBridgeBaseDirectory: root)
    defer { store.cancelAll() }
    let bot = try #require(store.createBot(name: "Voice", runtime: runtime, workdir: root.path))
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/usr/bin/false"
    let audio = TestAudio(), voice = TestVoice(), frames = TestFrames(), desktop = TestDesktop()
    let screen = MacScreenPerception(source: frames, readAX: { .init() }, changes: { AsyncStream { $0.finish() } })
    let c = try SkydiveCoordinator(store: store, threadID: thread.id, config: .init(provider: .openAIRealtime),
      audio: audio, backend: voice, screen: screen, arbiter: .init(executor: desktop))
    #expect(await audio.starts == 0)
    #expect(await frames.starts == 0)
    #expect(await voice.names.isEmpty)
    #expect(store.desktopObserveHandler == nil)
    try await c.start(excluding: [42, 43])
    do { try await body(c, audio, voice, frames, desktop, thread) }
    catch { await c.shutdown(); throw error }
    await c.shutdown()
    #expect(store.desktopObserveHandler == nil)
    #expect(await voice.trace.last == "disconnect")
  }

  @Test func idleAndObservation() async throws {
    try await fixture { c, audio, voice, frames, _, _ in
      #expect(await audio.starts == 1)
      #expect(await frames.ids == [42, 43])
      #expect(await voice.names.count == 12)
      let observe = try #require(c.store.desktopObserveHandler)
      let first = try await observe()
      let second = try await observe()
      let a = try JSONDecoder().decode(MacObservation.self, from: Data(first.utf8))
      let b = try JSONDecoder().decode(MacObservation.self, from: Data(second.utf8))
      #expect(b.observationID == a.observationID)
    }
  }

  @Test func interruption() async throws {
    try await fixture { c, _, voice, _, _, _ in
      let event = DuplexAudioEvent.bargeIn(audioEndMs: 91, itemID: "a", preBufferedPCM: Data([1,2]))
      await c.handle(event)
      #expect(await c.arbiter.state == .softHeld)
      #expect(await voice.trace == ["a:91","AQI="])
      await c.receive(.userTranscriptFinal(" [noise] "))
      #expect(await c.arbiter.state == .running)
      await c.handle(event)
      let generation = await c.arbiter.generation
      await c.receive(.userTranscriptFinal("换一个"))
      #expect(await c.arbiter.generation == generation + 1)
      #expect(await c.arbiter.state == .replanning)
      await c.arbiter.recordObservation(1)
      await c.handle(event)
      await c.receive(.userTranscriptFinal("停止。"))
      #expect(c.phase == .humanHeld)
      #expect(await c.arbiter.state == .stopped)
    }
  }

  @Test func toolsAndRevalidation() async throws {
    try await fixture { c, _, voice, _, desktop, thread in
      await c.receive(.toolCall(callID: "1", name: "job_start", argumentsJSON: #"{"goal":"Review changes"}"#))
      #expect(c.store.colleagueListJobs(in: thread).first?.prompt == "Review changes")
      await c.receive(.toolCall(callID: "2", name: "desktop_observe", argumentsJSON: "{}"))
      let result = try #require(await voice.outputs["2"])
      let frame = try JSONDecoder().decode(MacObservation.self, from: Data(result.utf8))
      var rect: CGRect?
      c.pulse = { bounds, _ in rect = bounds }
      let args = try jsonString(["kind":"pointerClick","generation":await c.arbiter.generation,"observationID":frame.observationID])
      await c.receive(.toolCall(callID: "3", name: "desktop_act", argumentsJSON: args))
      for _ in 0..<100 where c.pending == nil { await Task.yield() }
      #expect(rect == CGRect(x: 4, y: 5, width: 26, height: 35))
      #expect(c.pending?.riskCategory == .delete)
      await desktop.mutate()
      let receipt = await c.confirm(true)
      #expect(receipt?.status == .staleObservation)
      #expect(await desktop.calls == 0)
    }
  }

  @Test func physicalTakeover() async throws {
    try await fixture { c, audio, voice, _, desktop, _ in
      for reason in [PreemptReason.doubleEsc, .humanMouseMove, .humanClickOrKey] {
        let old = await c.arbiter.generation
        await c.takeover(reason)
        #expect(c.phase == .humanHeld)
        await c.receive(.userTranscriptFinal(""))
        #expect(c.phase == .humanHeld)
        await c.resume()
        let result = await c.arbiter.submit(.init(generation: old, observationID: 0, kind: .pointerClick))
        #expect(result.status == .staleGeneration)
      }
      #expect(await audio.playbackGeneration == 3)
      #expect(await voice.trace == Array(repeating: "played:75", count: 3))
      #expect(desktop.releases.withLock { $0 } == 3)
      #expect(await desktop.calls == 0)
    }
  }

  @Test func localDirectAndFastPath() async throws {
    try await fixture(runtime: .local) { c, _, voice, _, desktop, thread in
      #expect(c.phase == .listening)
      #expect(Set(await voice.names) == ["desktop_observe","desktop_act","desktop_act_sequence","desktop_annotate","desktop_hold"])
      await desktop.mutate()
      let before = thread.orderedMessages.count
      let start = ContinuousClock.now
      await c.receive(.userTranscriptFinal("打开 Safari"))
      print("Coordinator fast path (stub executor): \(start.duration(to: .now))")
      #expect(await desktop.calls == 1)
      #expect(c.fastPathBadge?.hasSuffix("ms · 打开 Safari") == true)
      #expect(thread.orderedMessages.count == before)
      await c.receive(.toolCall(callID: "duplicate", name: "desktop_act", argumentsJSON: "{}"))
      #expect(await voice.outputs["duplicate"]?.contains("skipped") == true)
      await c.handle(.bargeIn(audioEndMs: 0, itemID: nil, preBufferedPCM: Data()))
      await c.receive(.userTranscriptFinal("刷新"))
      #expect(await desktop.calls == 2)
      await c.handle(.speechStarted(preBufferedPCM: Data(), timestampMs: 0))
      await c.receive(.userTranscriptDelta("别动"))
      #expect(c.phase == .humanHeld)
    }
  }

  @Test func guideAndBackground() async throws {
    try await fixture { c, _, _, _, desktop, _ in
      await desktop.mutate()
      await c.setControlMode(.guideOnly)
      var mark: DesktopAnnotation?
      c.annotation = { mark = $0 }
      _ = await c.dispatch("desktop_annotate", #"{"rect":[1,2,3,4],"label":"Next"}"#)
      for _ in 0..<100 where mark == nil { await Task.yield() }
      #expect(mark?.label == "Next")
      _ = await c.dispatch("desktop_observe", "{}")
      let status = await c.arbiter.status()
      func act(_ kind: String) async throws -> DesktopReceiptStatus {
        let args = try jsonString(["generation":status.generation,"observationID":status.latestObservationID,"kind":kind])
        let output = await c.dispatch("desktop_act", args)
        return try JSONDecoder().decode(DesktopActionReceipt.self, from: Data(output.utf8)).status
      }
      let guide = try await act("pointerClick")
      #expect(guide == .rejected)
      await c.setControlMode(.backgroundOnly)
      let pointer = try await act("pointerClick")
      #expect(pointer == .rejected)
      let ax = try await act("axClick")
      #expect(ax == .executed)
      #expect(await desktop.calls == 1)
    }
  }

  @Test func sequenceBargeIn() async throws {
    try await fixture { c, _, _, _, desktop, _ in
      await desktop.mutate()
      _ = await c.dispatch("desktop_observe", "{}")
      let status = await c.arbiter.status()
      let args = try jsonString(["generation":status.generation,"observationID":status.latestObservationID,
        "steps":[["kind":"axClick"],["kind":"axClick"]],"interStepDelayMs":500])
      let task = Task { await c.dispatch("desktop_act_sequence", args) }
      for _ in 0..<100 where await desktop.calls == 0 { try await Task.sleep(for: .milliseconds(2)) }
      await c.handle(.bargeIn(audioEndMs: 0, itemID: nil, preBufferedPCM: Data()))
      let receipt = try JSONDecoder().decode(DesktopSequenceReceipt.self, from: Data(await task.value.utf8))
      #expect(receipt.completedSteps == 1)
      #expect(receipt.stoppedEarlyReason != nil)
      #expect(await desktop.calls == 1)
    }
  }
}
