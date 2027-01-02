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
  var phases = [String]()
  var audio = [String]()
  func append(_ event: String, _ data: Data) throws {
    let fields = try parseMap(String(decoding: data, as: UTF8.self))
    if let phase = fields["phase"] as? String { phases.append(phase) }
    if event == "voice.agent_audio" {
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
