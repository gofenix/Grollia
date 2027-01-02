import Foundation
import SwiftData
import Testing
@testable import LokiCore

private actor RelayBackend: DuplexVoiceBackend {
  nonisolated let (events, source) = AsyncStream<DuplexVoiceEvent>.makeStream()
  var trace = [String]()
  var tools = [String]()
  func connect(config: SkydiveVoiceConfig, systemContext: String, tools: [DuplexToolDefinition]) {
    self.tools = tools.map(\.name)
    source.yield(.connected)
  }
  func disconnect() { trace.append("stop"); source.finish() }
  func sendAudioChunk(_ pcm16: Data, sampleRate: Int) { trace.append("\(sampleRate):\(pcm16.count)") }
  func sendScreenFrame(jpegData: Data, observationID: UInt64, summary: String?) {}
  func sendTextContext(_ text: String, triggerResponse: Bool) {}
  func cancelAndTruncate(itemID: String?, audioEndMs: Int) { trace.append("\(itemID ?? ""):\(audioEndMs)") }
  func sendToolResult(callID: String, outputJSON: String) {}
}

private actor PhoneFrames {
  var captions = [String]()
  var pcm = [Data]()
  var phases = [String]()
  var audio = [String]()
  func append(_ event: String, _ data: Data) throws {
    let fields = try parseMap(String(decoding: data, as: UTF8.self))
    if let phase = fields["phase"] as? String { phases.append(phase) }
    if event == "voice.caption" {
      captions.append("\(fields["role"] as? String ?? ""):\(fields["text"] as? String ?? ""):\(fields["final"] as? Bool == true)")
    }
    if event == "voice.agent_audio" {
      #expect(fields["sample_rate"] as? Int == 24000)
      if let encoded = fields["pcm16_base64"] as? String, let data = Data(base64Encoded: encoded) {
        pcm.append(data)
      }
      audio.append("\(fields["item_id"] as? String ?? ""):\(fields["generation"] as? Int ?? -1)")
    }
  }
}

@MainActor struct HomeLabVoiceRelayTests {
  @Test(arguments: [SkydiveVoiceProvider.openAIRealtime, .geminiLive])
  func duplex(_ provider: SkydiveVoiceProvider) async throws {
    let db = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: db.mainContext)
    let agent = Agent(name: "Core", runtime: .pi)
    db.mainContext.insert(agent)
    let thread = try #require(store.homeThread(for: agent))
    let backend = RelayBackend(), phone = PhoneFrames()
    let shared = Set([thread.id])
    let relay = HomeLabVoiceRelay(store: store, authorize: { shared.contains($0) },
      configuration: { .init(provider: provider) }, factory: { _ in backend })
    func send(_ event: String, _ fields: JSONMap = [:]) async throws {
      let data = try JSONSerialization.data(withJSONObject: fields.merging(["voice_session_id":"call"]) { a,_ in a })
      await relay.receive("voice." + event, data: data) { try await phone.append($0, $1) }
    }
    let start: JSONMap = ["thread_id": thread.id.uuidString, "sample_rate": 16000]
    try await send("start", start)
    for _ in 0..<200 {
      if await phone.phases.last == "listening" { break }
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await phone.phases == ["connecting", "listening"])
    #expect(await backend.tools.contains("job_start"))
    #expect(await backend.tools.allSatisfy { $0.hasPrefix("job_") })
    let data = Data(repeating: 1, count: 320)
    try await send("audio", ["pcm16_base64": data.base64EncodedString(), "sample_rate": 16000])
    try await send("barge_in", ["item_id":"old", "audio_end_ms":37, "pre_buffer_base64":data.base64EncodedString()])
    backend.source.yield(.agentAudioDelta(pcm16: data, sampleRate: 24000, itemID: "old"))
    backend.source.yield(.userTranscriptFinal("hello"))
    backend.source.yield(.agentAudioDelta(pcm16: data, sampleRate: 24000, itemID: "new"))
    backend.source.yield(.agentTranscriptFinal("world"))
    for _ in 0..<200 {
      if thread.messages.count == 2 { break }
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await phone.audio == ["new:1"])
    #expect(thread.orderedMessages.map(\.text) == ["hello", "world"])
    #expect(thread.orderedMessages.last?.sourceMessageIDs == [thread.orderedMessages.first?.id].compactMap { $0 })
    try await send("stop")
    let chunk = provider == .openAIRealtime ? "24000:480" : "16000:320"
    #expect(await backend.trace == [chunk, "old:37", chunk, "stop"])
    try await send("start", ["thread_id": UUID().uuidString, "sample_rate": 16000])
    #expect(await phone.phases.last == "error")
  }
}

private struct PhoneASR: LocalPCMTranscriber {
  let isAvailable = true
  func transcribe(pcm16: Data, sampleRate: Int) async -> String { "hello" }
}

@MainActor private final class PhoneRuntime: RuntimeConnection {
  var permissions = [PermissionRequest]()
  var acceptsSteering = false
  var emit: ((RuntimeEvent) -> Void)?
  func start(binary: String, directory: String, sessionID: String?, prompt: String,
             images: [AttachmentStore.Image], session: @escaping (String) -> Void,
             emit: @escaping (RuntimeEvent) -> Void) throws {
    session(UUID().uuidString)
    self.emit = emit
    emit(.text("Hi!"))
  }
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {}
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() { emit = nil }
}

extension HomeLabVoiceRelayTests {
  @Test func localPCMCall() async throws {
    let db = try Persistence.makeContainer(inMemory: true)
    let runtime = PhoneRuntime()
    let store = SessionStore(context: db.mainContext, makeCodex: { _ in runtime })
    defer { store.cancelAll() }
    let agent = Agent(name: "Core", runtime: .codex)
    agent.defaultWorkdir = "/tmp"
    db.mainContext.insert(agent)
    let thread = try #require(store.homeThread(for: agent))
    thread.binaryPath = "/bin/echo"
    let phone = PhoneFrames()
    let backend = LocalSpeechDuplexBackend(transcriber: PhoneASR())
    let first = AsyncStream<Data>.makeStream()
    let frame = Data(repeating: 5, count: 1920)
    var rendered = [String]()
    let relay = HomeLabVoiceRelay(store: store, authorize: { $0 == thread.id },
      configuration: { .init(provider: .localSpeech) }, renderer: { text, _ in
        rendered.append(text)
        if rendered.count == 1 { return first.stream }
        return AsyncStream { $0.yield(frame); $0.finish() }
      }, factory: { _ in backend })
    func send(_ event: String, _ fields: JSONMap) async throws {
      var payload = fields
      payload["voice_session_id"] = "local"
      await relay.receive("voice." + event, data: try JSONSerialization.data(withJSONObject: payload)) {
        try await phone.append($0, $1)
      }
    }
    try await send("start", ["sample_rate": 16000, "thread_id": thread.id.uuidString])
    for _ in 0..<200 where await phone.phases.last != "listening" {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await phone.phases == ["connecting", "listening"])
    let speech = Data(repeating: 22, count: 320 * 12)
    let silence = Data(count: 320 * 55)
    for _ in 0..<8 { first.continuation.yield(Data(frame.prefix(480))) }
    try await send("audio", ["sample_rate": 16000, "pcm16_base64": (speech + silence).base64EncodedString()])
    for _ in 0..<400 where await phone.audio.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
    #expect(await phone.captions == ["user:hello:true", "agent:Hi!:false"])
    #expect(await phone.pcm == [frame, frame])
    let item = try #require(thread.orderedMessages.last?.id.uuidString)
    #expect(await phone.audio == [item + ":0", item + ":0"])
    runtime.emit?(.done)
    for _ in 0..<200 where await phone.captions.last != "agent:Hi!:true" {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await phone.captions.last == "agent:Hi!:true")
    #expect(thread.orderedMessages.map(\.text) == ["hello", "Hi!"])
    let start = ContinuousClock.now
    try await send("barge_in", ["audio_end_ms": 25, "item_id": item, "pre_buffer_base64": speech.base64EncodedString()])
    #expect(start.duration(to: .now) < .milliseconds(50))
    #expect(await phone.phases.last == "held")
    first.continuation.yield(Data(count: 320))
    first.continuation.finish()
    try await send("audio", ["sample_rate": 16000, "pcm16_base64": silence.base64EncodedString()])
    for _ in 0..<400 where await phone.audio.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
    runtime.emit?(.done)
    for _ in 0..<200 where await phone.phases.last != "listening" {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await phone.phases.last == "listening")
    #expect(await phone.pcm == [frame, frame, frame])
    #expect(await phone.audio.last == thread.orderedMessages.last?.id.uuidString.appending(":1"))
    #expect(rendered == ["Hi!", "Hi!"])
    await relay.stop()
  }
}
