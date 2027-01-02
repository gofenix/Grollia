import AVFoundation
import Foundation
import SwiftData
import Testing
@testable import LokiCore
@testable import LokiMLXEngine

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
  var transcripts = [[String: String]]()
  var captions = [String]()
  var pcm = [Data]()
  var phases = [String]()
  var audio = [String]()
  func append(_ event: String, _ data: Data) throws {
    let fields = try parseMap(String(decoding: data, as: UTF8.self))
    if let phase = fields["phase"] as? String { phases.append(phase) }
    if event == "voice.transcript" {
      transcripts.append(try JSONDecoder().decode([String: String].self, from: data))
    }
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
  @Test func geminiLiveFrames() async throws {
    let db = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: db.mainContext)
    let agent = Agent(name: "Core", runtime: .pi)
    db.mainContext.insert(agent)
    let thread = try #require(store.homeThread(for: agent))
    let socket = MockVoiceSocket(), phone = PhoneFrames()
    let backend = GeminiLiveVoiceBackend(transport: socket, keyStore: InMemorySkydiveKeyStore([.geminiLive: "mock"]))
    let relay = HomeLabVoiceRelay(store: store, authorize: { $0 == thread.id },
      configuration: { .init(provider: .geminiLive) }, factory: { _ in backend })
    func send(_ event: String, _ fields: JSONMap) async throws {
      let data = try JSONSerialization.data(withJSONObject: fields.merging(["voice_session_id":"call"]) { a,_ in a })
      await relay.receive("voice." + event, data: data) { try await phone.append($0, $1) }
    }
    func waitForPhase(_ count: Int, _ phase: String) async throws {
      for _ in 0..<200 {
        if await phone.phases.count >= count { break }
        try await Task.sleep(for: .milliseconds(5))
      }
      #expect(await phone.phases.count == count)
      #expect(await phone.phases.last == phase)
    }
    try await send("start", ["thread_id": thread.id.uuidString, "sample_rate": 16000])
    await socket.inject(#"{"setupComplete":{}}"#)
    try await waitForPhase(2, "listening")
    try await send("audio", ["pcm16_base64":"AAE=", "sample_rate":16000])
    let audio = #"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"data":"AgM=","mimeType":"audio/pcm;rate=24000"}}]}}}"#
    await socket.inject(audio)
    await socket.inject(#"{"serverContent":{"inputTranscription":{"text":"one"},"turnComplete":true}}"#)
    try await waitForPhase(4, "listening")
    await socket.inject(audio)
    await socket.inject(#"{"serverContent":{"outputTranscription":{"text":"two"},"turnComplete":true}}"#)
    try await waitForPhase(6, "listening")
    #expect(thread.messages.isEmpty)
    await socket.inject(audio)
    await socket.inject(#"{"serverContent":{"inputTranscription":{"text":"aborted"},"interrupted":true}}"#)
    try await waitForPhase(8, "held")
    await socket.inject(audio)
    try await waitForPhase(9, "speaking")
    try await send("barge_in", ["audio_end_ms":37, "pre_buffer_base64":"BAU="])
    await socket.inject(audio)
    await socket.inject(#"{"serverContent":{"interrupted":true}}"#)
    await socket.inject(audio)
    await socket.inject(#"{"serverContent":{"inputTranscription":{"text":"hi"},"outputTranscription":{"text":"yes"},"turnComplete":true}}"#)
    try await waitForPhase(12, "listening")
    #expect(await phone.audio == [":0", ":0", ":0", ":1", ":2"])
    #expect(await phone.pcm == Array(repeating: Data([2,3]), count: 5))
    #expect(await phone.captions.suffix(4) == ["user:hi:false", "agent:yes:false", "user:hi:true", "agent:yes:true"])
    #expect(thread.orderedMessages.map(\.text) == ["hi", "yes"])
    let frames = try await socket.sent.dropFirst().map(parseMap)
    let chunks = frames.compactMap { (($0["realtimeInput"] as? JSONMap)?["mediaChunks"] as? [JSONMap])?.first }
    #expect(chunks.compactMap { $0["data"] as? String } == ["AAE=", "BAU="])
    #expect(chunks.allSatisfy { $0["mimeType"] as? String == "audio/pcm;rate=16000" })
    await relay.stop()
  }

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
  var answerText = "Hi!"
  var emit: ((RuntimeEvent) -> Void)?
  func start(binary: String, directory: String, sessionID: String?, prompt: String,
             images: [AttachmentStore.Image], session: @escaping (String) -> Void,
             emit: @escaping (RuntimeEvent) -> Void) throws {
    session(UUID().uuidString)
    self.emit = emit
    emit(.text(answerText))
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
    #expect(await phone.phases == ["connecting", "listening", "thinking", "speaking"])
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

extension HomeLabVoiceRelayTests {
  @Test func automaticVoices() throws {
    let config = SkydiveVoiceConfig(voiceName: "", localeIdentifier: "en_SG")
    let english = try #require(SpeechVoiceSelector.voice(for: "This is an English sentence.", config: config))
    #expect(english.language.hasPrefix("en-"))
    var override = config
    override.voiceName = english.identifier
    let chinese = try #require(SpeechVoiceSelector.voice(for: "Hello, Loki 现在能用语音回复你。", config: override))
    #expect(chinese.language == "zh-CN")
    let installed = AVSpeechSynthesisVoice.speechVoices()
    for voice in [english, chinese] {
      #expect(!voice.identifier.contains(".eloquence."))
      #expect(!voice.identifier.contains(".speech.synthesis.voice."))
      let alternatives = installed.filter { voice === chinese ? $0.language == "zh-CN" : $0.language.hasPrefix("en-") }
      #expect(voice.quality.rawValue == alternatives.map { $0.quality.rawValue }.max())
    }
    if let explicit = installed.first(where: { $0.name == "Tingting" }) {
      override.voiceName = explicit.identifier
      #expect(SpeechVoiceSelector.voice(for: "你好。", config: override)?.identifier == explicit.identifier)
    }
    if installed.contains(where: { $0.language == "zh-TW" }) {
      #expect(SpeechVoiceSelector.voice(for: "請問現在可以用語音回覆嗎？", config: config)?.language == "zh-TW")
    }
  }

  @Test(.timeLimit(.minutes(1))) func realChineseSpeechEnergy() async throws {
    let db = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: db.mainContext)
    let relay = HomeLabVoiceRelay(store: store, authorize: { _ in false })
    let config = SkydiveVoiceConfig(voiceName: "", localeIdentifier: "en_SG")
    let text = "你好，我现在可以用语音回复你。"
    let voice = try #require(SpeechVoiceSelector.voice(for: text, config: config))
    var audio = Data()
    for await chunk in relay.synthesize(text, config) { audio.append(chunk) }
    let samples = audio.withUnsafeBytes { $0.bindMemory(to: Int16.self).map { Double($0) / 32768 } }
    let duration = Double(samples.count) / 24000
    let peak = samples.map(abs).max() ?? 0
    let rms = sqrt(samples.reduce(0) { $0 + $1 * $1 } / Double(max(1, samples.count)))
    print("Chinese PCM \(voice.identifier) duration=\(duration) peak=\(peak) rms=\(rms)")
    #expect(duration > 1.0)
    #expect(peak > 0.15)
    #expect(rms > 0.02)
  }

  @Test(arguments: [AVAudioCommonFormat.pcmFormatFloat32, .pcmFormatInt16, .pcmFormatInt32])
  func pcmConversion(_ kind: AVAudioCommonFormat) throws {
    let format = try #require(AVAudioFormat(commonFormat: kind, sampleRate: 48000, channels: 1, interleaved: false))
    let converter = SpeechPCMConverter()
    var result = Data()
    for _ in 0..<20 {
      let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 241))
      input.frameLength = 241
      for i in 0..<241 {
        input.floatChannelData?[0][i] = -0.5
        input.int16ChannelData?[0][i] = -16384
        input.int32ChannelData?[0][i] = -1073741824
      }
      result.append(try #require(converter.convert(input)))
    }
    result.append(try #require(converter.convert(nil)))
    let values = result.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    try #require(abs(values.count - 2410) <= 1)
    #expect(values.dropFirst(100).dropLast(100).allSatisfy { abs(Int($0) + 16384) < 8 })
  }
}

private actor DictationASR: LocalPCMTranscriber {
  let isAvailable = true
  var recordings = [Data]()
  var waiting: CheckedContinuation<String, Never>?
  func transcribe(pcm16: Data, sampleRate: Int) async -> String {
    #expect(sampleRate == 16000)
    recordings.append(pcm16)
    if pcm16 == Data([9, 9]) {
      return await withCheckedContinuation { waiting = $0 }
    }
    return " 你好 "
  }
  func release() { waiting?.resume(returning: "cancelled"); waiting = nil }
}

@MainActor private struct DictationPhone {
  let relay: HomeLabVoiceRelay
  let phone = PhoneFrames()

  init(store: SessionStore, engine: any LocalPCMTranscriber) {
    relay = HomeLabVoiceRelay(store: store, authorize: { _ in false }, configuration: { .init() },
      transcriber: { engine }, factory: { _ in RelayBackend() })
  }

  func send(_ event: String, _ id: String, seq: Int = 0, audio: Data? = nil) async throws {
    var fields: JSONMap = ["request_id": id]
    if event != "cancel" { fields["sample_rate"] = 16000 }
    if let audio {
      fields["pcm16_base64"] = audio.base64EncodedString()
      fields["seq"] = seq
    }
    await relay.receive("voice.transcribe_" + event, data: try JSONSerialization.data(withJSONObject: fields)) {
      [phone] in try await phone.append($0, $1)
    }
  }

  func result(_ id: String, timeout: Duration = .seconds(2)) async throws -> [String: String] {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if let value = await phone.transcripts.first(where: { $0["request_id"] == id }) { return value }
      try await Task.sleep(for: .milliseconds(10))
    }
    throw HomeLabError.disconnected
  }
}

extension HomeLabVoiceRelayTests {
  @Test func orderedDictationAndCancellation() async throws {
    let db = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: db.mainContext)
    let asr = DictationASR()
    let device = DictationPhone(store: store, engine: asr)
    try await device.send("chunk", "a", seq: 1, audio: Data([3, 4]))
    try await device.send("chunk", "b", audio: Data([5, 6]))
    try await device.send("chunk", "c", audio: Data([7, 8]))
    #expect(try await device.result("c")["error"] != nil)
    try await device.send("cancel", "b")
    try await device.send("chunk", "a", audio: Data([1, 2]))
    try await device.send("chunk", "a", audio: Data([1, 2]))
    try await device.send("commit", "a")
    #expect(try await device.result("a") == ["request_id": "a", "text": "你好"])
    #expect(await asr.recordings == [Data([1, 2, 3, 4])])

    try await device.send("chunk", "slow", audio: Data([9, 9]))
    try await device.send("commit", "slow")
    for _ in 0..<200 where await asr.recordings.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
    #expect(await asr.recordings.count == 2)
    try await device.send("cancel", "slow")
    await asr.release()
    try await device.send("commit", "b")
    #expect(try await device.result("b")["error"] != nil)
    try await device.send("chunk", "gap", seq: 1, audio: Data([7, 8]))
    try await device.send("commit", "gap")
    #expect(try await device.result("gap")["error"] != nil)
    #expect(await device.phone.transcripts.allSatisfy { $0["request_id"] != "slow" })
    #expect(await asr.recordings.count == 2)
  }

  @Test func dictationAudioLimitAndDisconnect() async throws {
    let db = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: db.mainContext)
    let asr = DictationASR()
    let device = DictationPhone(store: store, engine: asr)
    let packet = Data(repeating: 1, count: 48000)
    for seq in 0..<20 { try await device.send("chunk", "full", seq: seq, audio: packet) }
    #expect(await device.phone.transcripts.isEmpty)
    try await device.send("chunk", "full", seq: 20, audio: Data([1, 2]))
    #expect(try await device.result("full")["error"] != nil)
    try await device.send("chunk", "stale", audio: packet)
    await device.relay.disconnect()
    try await device.send("commit", "stale")
    #expect(try await device.result("stale")["error"] != nil)
    #expect(await asr.recordings.isEmpty)
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["LOKI_TEST_MLX_DICTATION"] == "1"))
  func chineseMLXRoundTrip() async throws {
    let db = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: db.mainContext)
    let engine = LocalMLXASR()
    try #require(await engine.isAvailable)
    let device = DictationPhone(store: store, engine: engine)
    let config = SkydiveVoiceConfig(voiceName: "", localeIdentifier: "en_SG")
    var audio = Data()
    for await chunk in device.relay.synthesize("你好，我现在可以用语音回复你。", config) { audio.append(chunk) }
    let samples = try ASRAudio.samples(audio, rate: 24000).map { Int16(clamping: Int($0 * 32768)) }
    let pcm = samples.withUnsafeBytes { Data($0) }
    for (seq, offset) in stride(from: 0, to: pcm.count, by: 8000).enumerated() {
      try await device.send("chunk", "mlx", seq: seq, audio: pcm.dropFirst(offset).prefix(8000))
    }
    try await device.send("commit", "mlx")
    let result = try await device.result("mlx", timeout: .seconds(60))
    await engine.unload()
    print("MLX transcript \(result)")
    #expect(result["error"] == nil)
    #expect(result["text"]?.contains("语音回复") == true)
  }
}

extension HomeLabVoiceRelayTests {
  @Test(arguments: ["/loki invalid-command", "hello"])
  func noReplyReturnsToListening(_ text: String) async throws {
    let db = try Persistence.makeContainer(inMemory: true)
    let runtime = PhoneRuntime()
    runtime.answerText = " "
    let store = SessionStore(context: db.mainContext, makeCodex: { _ in runtime })
    defer { store.cancelAll() }
    let agent = Agent(name: "Core", runtime: .codex)
    agent.defaultWorkdir = "/tmp"
    db.mainContext.insert(agent)
    let thread = try #require(store.homeThread(for: agent))
    thread.binaryPath = "/bin/echo"
    let backend = RelayBackend(), phone = PhoneFrames()
    let relay = HomeLabVoiceRelay(store: store, authorize: { $0 == thread.id },
      configuration: { .init(provider: .localSpeech) }, factory: { _ in backend })
    let fields: JSONMap = ["sample_rate": 16000, "thread_id": thread.id.uuidString, "voice_session_id": "test"]
    await relay.receive("voice.start", data: try JSONSerialization.data(withJSONObject: fields)) {
      try await phone.append($0, $1)
    }
    for _ in 0..<200 where await phone.phases.last != "listening" {
      try await Task.sleep(for: .milliseconds(5))
    }
    backend.source.yield(.userTranscriptFinal(text))
    for _ in 0..<200 where await phone.phases.count < 4 {
      runtime.emit?(.done)
      try await Task.sleep(for: .milliseconds(10))
    }
    let phases = await phone.phases
    #expect(phases == ["connecting", "listening", "thinking", "listening"])
    #expect(await phone.audio.isEmpty)
    #expect((runtime.emit == nil) == text.hasPrefix("/loki"))
    await relay.stop()
  }
}

extension HomeLabVoiceRelayTests {
  @Test func expiredDictationCannotBeCommitted() async throws {
    let asr = DictationASR()
    let dictation = HomeLabDictation(provider: { asr }, timeout: .milliseconds(20))
    let phone = PhoneFrames()
    let send: HomeLabVoiceRelay.Output = { try await phone.append($0, $1) }
    await dictation.receive("voice.transcribe_chunk", [
      "request_id": "expired", "sample_rate": 16000, "seq": 0, "pcm16_base64": "AAA="
    ], send: send)
    try await Task.sleep(for: .milliseconds(100))
    await dictation.receive("voice.transcribe_commit", ["request_id": "expired", "sample_rate": 16000], send: send)
    #expect(await phone.transcripts.first?["error"] != nil)
    #expect(await asr.recordings.isEmpty)
  }
}
