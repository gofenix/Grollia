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
  nonisolated let events = AsyncStream<DuplexVoiceEvent> { $0.yield(.connected); $0.finish() }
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
  private func fixture(runtime: RuntimeKind = .pi, provider: SkydiveVoiceProvider = .openAIRealtime,
    desktopEnabled: Bool = true, _ body: @MainActor (SkydiveCoordinator, TestAudio, TestVoice, TestFrames, TestDesktop, ChatThread) async throws -> Void) async throws {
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
    let c = try SkydiveCoordinator(store: store, threadID: thread.id, config: .init(provider: provider),
      audio: audio, backend: voice, screen: screen, arbiter: .init(executor: desktop))
    #expect(await audio.starts == 0)
    #expect(await frames.starts == 0)
    #expect(await voice.names.isEmpty)
    #expect(store.desktopObserveHandler == nil)
    try await c.start(excluding: [42, 43], desktopEnabled: desktopEnabled)
    do { try await body(c, audio, voice, frames, desktop, thread) }
    catch { await c.shutdown(); throw error }
    await c.shutdown()
    #expect(store.desktopObserveHandler == nil)
    #expect(await voice.trace.last == "disconnect")
  }

  @Test func voiceOnlySessionNeverStartsDesktop() async throws {
    for provider in [SkydiveVoiceProvider.geminiLive, .localSpeech, .openAIRealtime] {
      try await fixture(provider: provider, desktopEnabled: false) { c, audio, voice, frames, desktop, _ in
        #expect(await audio.starts == 1)
        #expect(await frames.starts == 0)
        #expect(c.store.desktopObserveHandler == nil)
        #expect(Set(await voice.names) == ["job_start", "job_list", "job_pause", "job_steer", "job_cancel"])
        await c.receive(.toolCall(callID: "no", name: "desktop_observe", argumentsJSON: "{}"))
        #expect(await voice.outputs["no"] != nil)
        await c.handle(.bargeIn(audioEndMs: 91, itemID: "a", preBufferedPCM: Data([1,2])))
        #expect(c.phase == .listening)
        await c.takeover(.explicitStop)
        #expect(c.phase == .humanHeld)
        await c.resume()
        #expect(c.phase == .listening)
        #expect(await desktop.calls == 0)
        #expect(await frames.starts == 0)
      }
    }
  }

  @Test func geminiSetupRejectsClosedSessionAndKeepsFollowingAudio() async throws {
    let rejected = AsyncStream<DuplexVoiceEvent> { $0.yield(.error("denied")); $0.finish() }
    do {
      try await SkydiveCoordinator.waitForGeminiSetup(rejected)
      Issue.record("Rejected setup succeeded")
    } catch VoiceError.setupRejected(let reason) { #expect(reason == "denied") }
    let accepted = AsyncStream<DuplexVoiceEvent> {
      $0.yield(.connected)
      $0.yield(.agentTranscriptDelta("hello"))
      $0.finish()
    }
    try await SkydiveCoordinator.waitForGeminiSetup(accepted)
    var iterator = accepted.makeAsyncIterator()
    #expect(await iterator.next() == .agentTranscriptDelta("hello"))
  }

  @Test func completedCloudTurnsReachSharedHistory() async throws {
    for provider in [SkydiveVoiceProvider.openAIRealtime, .geminiLive] {
      try await fixture(provider: provider) { c, _, _, _, _, thread in
        let bot = try #require(c.store.homeLabBots().first { $0.id == thread.id })
        let before = try #require(c.store.homeLabHistory(bot))
        var commits: [HomeLabChanges] = []
        c.store.onHomeLabCommit = { commits.append($0) }
        await c.receive(.userTranscriptDelta("partial"))
        if provider == .openAIRealtime {
          await c.receive(.agentTranscriptFinal(" done "))
          #expect(commits.isEmpty)
          await c.receive(.userTranscriptFinal(" hello "))
        } else {
          await c.receive(.userTranscriptFinal(" hello "))
          #expect(commits.isEmpty)
          await c.receive(.agentTranscriptFinal(" done "))
        }
        await c.receive(.agentTranscriptFinal("done"))
        #expect(commits.count == 1)
        let ids = try #require(commits.first?.messages[thread.id])
        #expect(ids.count == 2)
        let after = try #require(c.store.homeLabHistory(bot, previous: before, changed: ids))
        let page = try #require(after.pages(since: before).first)
        #expect(page.messages.map(\.text) == ["hello", "done"])
        #expect(page.messages.map(\.role) == ["user", "assistant"])
        #expect(page.messages.first?.id == page.messages.last?.request_id)
        #expect(page.botName == "Voice")
        #expect(page.preview == "done")
      }
    }
  }

  @Test func desktopSummaryIsReplacedBySpokenFinal() async throws {
    try await fixture { c, _, _, _, desktop, thread in
      await desktop.mutate()
      await c.receive(.userTranscriptFinal("Click Other"))
      let observed = await c.dispatch("desktop_observe", "{}")
      let frame = try JSONDecoder().decode(MacObservation.self, from: Data(observed.utf8))
      let args = try jsonString(["kind": "pointerClick", "generation": await c.arbiter.generation,
        "observationID": frame.observationID, "summary": "Clicked Other"])
      await c.receive(.toolCall(callID: "click", name: "desktop_act", argumentsJSON: args))
      #expect(thread.orderedMessages.last?.text == "Clicked Other")
      let previous = thread.orderedMessages.map(\.id)
      await c.receive(.agentTranscriptFinal("Done"))
      #expect(thread.orderedMessages.map(\.id) == previous)
      #expect(thread.orderedMessages.last?.text == "Done")
    }
  }

  @Test func idleAndObservation() async throws {
    try await fixture { c, audio, voice, frames, _, _ in
      #expect(await audio.starts == 1)
      #expect(await frames.ids == [42, 43])
      #expect(await voice.names.count == 13)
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
      let start = ContinuousClock.now
      await c.handle(event)
      #expect(ContinuousClock.now - start < .milliseconds(40))
      #expect(await c.arbiter.state == .softHeld)
      #expect(await voice.trace == ["a:91","AQI="])
      await c.receive(.userTranscriptFinal("  \n "))
      #expect(await c.arbiter.state == .running)
      await c.handle(event)
      let generation = await c.arbiter.generation
      await c.receive(.userTranscriptFinal("换一个"))
      #expect(await c.arbiter.generation == generation + 1)
      #expect(await c.arbiter.state == .replanning)
      await c.arbiter.recordObservation(1)
      await c.handle(event)
      await c.receive(.userTranscriptFinal("停止。"))
      #expect(c.phase == .listening)
      #expect(await c.arbiter.state == .replanning)
      _ = await c.dispatch("desktop_hold", "{}")
      #expect(await c.arbiter.state == .humanHeld)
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
      let args = try jsonString(["kind":"pointerClick","declaredRisk":"delete","generation":await c.arbiter.generation,"observationID":frame.observationID])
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
        let start = ContinuousClock.now
        await c.takeover(reason)
        #expect(ContinuousClock.now - start < .milliseconds(50))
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

  @Test func localTranscriptReachesModel() async throws {
    try await fixture(provider: .localSpeech) { c, _, _, _, desktop, thread in
      await c.handle(.bargeIn(audioEndMs: 0, itemID: nil, preBufferedPCM: Data()))
      await c.receive(.userTranscriptFinal("嗯"))
      let count = thread.messages.count
      await c.receive(.agentTranscriptFinal("Already stored"))
      #expect(thread.messages.count == count)
      #expect(thread.orderedMessages.last(where: { $0.role == .user })?.text.hasPrefix("嗯\n") == true)
      #expect(await desktop.calls == 0)
    }
  }

  @Test func noLocalIntentRouting() async throws {
    try await fixture(runtime: .local) { c, _, voice, _, desktop, _ in
      #expect(Set(await voice.names) == ["desktop_observe","desktop_act","desktop_set_mode","desktop_annotate","desktop_hold"])
      await c.receive(.userTranscriptFinal("打开 Safari"))
      await c.receive(.userTranscriptDelta("别动"))
      #expect(c.phase == .listening)
      #expect(await desktop.calls == 0)
    }
  }

  @Test func guideAndBackground() async throws {
    try await fixture { c, _, _, _, desktop, _ in
      await desktop.mutate()
      _ = await c.dispatch("desktop_set_mode", #"{"mode":"guideOnly"}"#)
      #expect(c.controlMode == .guideOnly)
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
      _ = await c.dispatch("desktop_set_mode", #"{"mode":"backgroundOnly"}"#)
      #expect(await c.arbiter.controlMode == .backgroundOnly)
      let pointer = try await act("pointerClick")
      #expect(pointer == .rejected)
      let ax = try await act("axClick")
      #expect(ax == .executed)
      #expect(await desktop.calls == 1)
    }
  }

  @Test func ptcDispatch() async throws {
    try await fixture { c, _, voice, _, _, thread in
      #expect(await voice.names.contains("run_ptc"))
      #expect(await c.dispatch("run_ptc", "{}").contains("error"))
      _ = await c.dispatch("run_ptc", #"{"goal":"Find Next","background":true}"#)
      let job = try #require(c.store.colleagueListJobs(in: thread).first)
      #expect(job.prompt.contains("Find Next"))
      #expect(job.prompt.contains("loki-ctl desktop"))
      _ = await c.dispatch("run_ptc", #"{"script":"loki-ctl desktop observe","background":false}"#)
      #expect(thread.orderedMessages.last(where: { $0.role == .user })?.text.contains("script: loki-ctl desktop observe") == true)
    }
  }

  @Test func bargeInStopsScriptActions() async throws {
    try await fixture { c, _, _, _, desktop, _ in
      _ = await c.dispatch("desktop_observe", "{}")
      let status = await c.arbiter.status()
      let command = DesktopCommand(generation: status.generation, observationID: status.latestObservationID, kind: .axClick)
      await c.handle(.bargeIn(audioEndMs: 0, itemID: nil, preBufferedPCM: Data()))
      let result = await c.arbiter.control(.act(command), observe: c.store.desktopObserveHandler)
      let receipt = try JSONDecoder().decode(DesktopActionReceipt.self, from: Data(result.output.utf8))
      #expect(receipt.status == .staleGeneration)
      #expect(await desktop.calls == 0)
      #expect(desktop.releases.withLock { $0 } == 1)
    }
  }
}
