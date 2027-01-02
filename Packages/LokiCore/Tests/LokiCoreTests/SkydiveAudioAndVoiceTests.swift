import Foundation
import Synchronization
import Testing
@testable import LokiCore

private actor MockVoiceSocket: DuplexWebSocketTransport {
    private(set) var request: URLRequest?
    private(set) var sent = [String]()
    private var frames = [String]()
    private var pending: CheckedContinuation<String, Error>?
    private var closed = false
    func connect(_ request: URLRequest) { self.request = request; closed = false }
    func send(_ text: String) { sent.append(text) }
    func receive() async throws -> String {
        if closed { throw VoiceError.disconnected }
        if !frames.isEmpty { return frames.removeFirst() }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }
    func inject(_ text: String) {
        if let pending {
            self.pending = nil
            pending.resume(returning: text)
        } else { frames.append(text) }
    }
    func disconnect() {
        closed = true
        pending?.resume(throwing: VoiceError.disconnected)
        pending = nil
    }
}

private final class FakeSpeech: LocalSpeechOutput, Sendable {
    let state = Mutex<[String]>([])
    func speak(_ text: String, config: SkydiveVoiceConfig) { state.withLock { $0.append(text) } }
    var isSpeaking: Bool { state.withLock { $0.last == "hello" } }
    func stop() { state.withLock { $0.append("stop") } }
}

@Suite(.timeLimit(.minutes(1)))
struct SkydiveAudioAndVoiceTests {
    private func frame(_ amplitude: Int16, rate: Int = 16000) -> Data {
        Array(repeating: amplitude, count: rate / 100).withUnsafeBytes { Data($0) }
    }

    @Test func calibrationEchoAndHysteresis() throws {
        for rate in [16000, 24000] {
            var vad = LocalVoiceActivityDetector(sampleRate: rate, threshold: 0.02, minSilenceFrames: 4)
            var history = Data()
            for i in 0..<30 {
                let audio = frame(Int16(i + 1), rate: rate)
                history.append(audio)
                #expect(vad.process(audio, timestampMs: UInt64(i * 10)) == nil)
            }
            #expect(vad.noiseFloor > 0 && vad.noiseFloor < 0.001)
            for i in 30..<35 {
                let echo = frame(800, rate: rate)
                history.append(echo)
                #expect(vad.process(echo, timestampMs: UInt64(i * 10), isPlaying: true) == nil)
            }
            let loud = frame(3000, rate: rate)
            for i in 35..<38 {
                history.append(loud)
                let event = vad.process(loud, timestampMs: UInt64(i * 10), isPlaying: true)
                if i < 37 { #expect(event == nil) }
                else {
                    #expect(event == .speechStarted(preBufferedPCM: Data(history.suffix(rate / 2)), timestampMs: 370))
                }
            }
            for i in 38..<41 { #expect(vad.process(frame(0, rate: rate), timestampMs: UInt64(i * 10)) == nil) }
            #expect(vad.process(frame(0, rate: rate), timestampMs: 410) == .speechEnded(timestampMs: 410))
        }
    }

    @Test func renderedCursor() {
        var cursor = PlaybackCursor()
        #expect(cursor.schedule(frames: 48000, generation: 0, itemID: "a") == true)
        cursor.updateRenderedFrames(6010)
        cursor.updateRenderedFrames(12)
        #expect(cursor.playedAudioMs == 250)
        let start = ContinuousClock.now
        let cut = cursor.halt()
        #expect(start.duration(to: .now) < .milliseconds(50))
        #expect(cut.audioEndMs == 250 && cut.itemID == "a")
        #expect(cursor.schedule(frames: 12, generation: 0, itemID: "a") == false)
        #expect(cursor.playbackGeneration == 1)
        #expect(cursor.schedule(frames: 2400, generation: 1, itemID: "b") == true)
        cursor.updateRenderedFrames(99999)
        #expect(cursor.halt().audioEndMs == 100)
    }

    @Test func openAIRealtime() async throws {
        let ws = MockVoiceSocket()
        let backend = OpenAIRealtimeVoiceBackend(transport: ws, keyStore: InMemorySkydiveKeyStore([.openAIRealtime: "test"]))
        var events = backend.events.makeAsyncIterator()
        try await backend.connect(config: .init(provider: .openAIRealtime), systemContext: "sys",
                                  tools: [.init(name: "show", description: "show")])
        let request = await ws.request
        #expect(request?.value(forHTTPHeaderField: "Authorization") == "Bearer test")
        #expect(request?.value(forHTTPHeaderField: "OpenAI-Beta") == "realtime=v1")
        #expect(request?.url?.query == "model=gpt-realtime")
        await ws.inject(#"{"type":"session.updated"}"#)
        #expect(await events.next() == .connected)
        try await backend.sendAudioChunk(Data([0, 1]), sampleRate: 24000)
        await ws.inject(#"{"type":"response.created","response":{"id":"old"}}"#)
        await ws.inject(#"{"type":"response.audio.delta","item_id":"i","response_id":"old","delta":"AAE="}"#)
        #expect(await events.next() == .agentAudioDelta(pcm16: Data([0,1]), sampleRate: 24000, itemID: "i"))
        let call = #"{"type":"response.function_call_arguments.done","response_id":"old","name":"show","arguments":"{}","call_id":"c"}"#
        await ws.inject(call)
        #expect(await events.next() == .toolCall(callID: "c", name: "show", argumentsJSON: "{}"))
        try await backend.cancelAndTruncate(itemID: "i", audioEndMs: 250)
        try await backend.sendToolResult(callID: "c", outputJSON: "{}")
        await ws.inject(#"{"type":"response.created","response":{"id":"new"}}"#)
        await ws.inject(call.replacingOccurrences(of: #""c""#, with: #""late""#))
        await ws.inject(#"{"type":"response.audio.delta","response_id":"old","delta":"AAE="}"#)
        await ws.inject(#"{"type":"response.audio_transcript.delta","response_id":"new","delta":"ok"}"#)
        #expect(await events.next() == .agentTranscriptDelta("ok"))
        let sent = try await ws.sent.map(parseMap)
        #expect(sent.compactMap { $0["type"] as? String } == ["session.update", "input_audio_buffer.append",
                                                             "response.cancel", "conversation.item.truncate"])
        let session = try #require(sent[0]["session"] as? JSONMap)
        #expect((session["turn_detection"] as? JSONMap)?["interrupt_response"] as? Bool == false)
        #expect(session["input_audio_format"] as? String == "pcm16")
        #expect(sent[1]["audio"] as? String == "AAE=")
        #expect(sent[3]["audio_end_ms"] as? Int == 250)
        #expect(sent[3]["item_id"] as? String == "i")
        await backend.disconnect()
    }

    @Test func geminiLive() async throws {
        let ws = MockVoiceSocket()
        let backend = GeminiLiveVoiceBackend(transport: ws, keyStore: InMemorySkydiveKeyStore([.geminiLive: "test"]))
        var events = backend.events.makeAsyncIterator()
        try await backend.connect(config: .init(provider: .geminiLive), systemContext: "sys",
                                  tools: [.init(name: "show", description: "show")])
        await ws.inject(#"{"setupComplete":{}}"#)
        #expect(await events.next() == .connected)
        try await backend.sendAudioChunk(Data([0,1]), sampleRate: 16000)
        try await backend.sendScreenFrame(jpegData: Data([1]), observationID: 2, summary: nil)
        let audio = #"{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"data":"AAE=","mimeType":"audio/pcm;rate=24000"}}]}}}"#
        let call = #"{"toolCall":{"functionCalls":[{"id":"c","name":"show","args":{}}]}}"#
        await ws.inject(audio)
        #expect(await events.next() == .agentAudioDelta(pcm16: Data([0,1]), sampleRate: 24000, itemID: nil))
        await backend.cancelAndTruncate(itemID: nil, audioEndMs: 10)
        await ws.inject(audio)
        await ws.inject(call)
        await ws.inject(#"{"serverContent":{"interrupted":true}}"#)
        #expect(await events.next() == .serverInterrupted)
        await ws.inject(call)
        #expect(await events.next() == .toolCall(callID: "c", name: "show", argumentsJSON: "{}"))
        try await backend.sendToolResult(callID: "c", outputJSON: #"{"ok":true}"#)
        await ws.inject(#"{"serverContent":{"inputTranscription":{"text":"hi"},"outputTranscription":{"text":"yes"},"turnComplete":true}}"#)
        #expect(await events.next() == .userTranscriptDelta("hi"))
        #expect(await events.next() == .agentTranscriptDelta("yes"))
        #expect(await events.next() == .userTranscriptFinal("hi"))
        #expect(await events.next() == .agentTranscriptFinal("yes"))
        let sent = try await ws.sent.map(parseMap)
        let setup = try #require(sent[0]["setup"] as? JSONMap)
        #expect((setup["generationConfig"] as? JSONMap)?["responseModalities"] as? [String] == ["AUDIO"])
        for (index, mime) in [(1, "audio/pcm;rate=16000"), (2, "image/jpeg")] {
            let chunks = (sent[index]["realtimeInput"] as? JSONMap)?["mediaChunks"] as? [JSONMap]
            #expect(chunks?.first?["mimeType"] as? String == mime)
        }
        let results = (sent[3]["toolResponse"] as? JSONMap)?["functionResponses"] as? [JSONMap]
        #expect(results?.first?["name"] as? String == "show")
        #expect(results?.first?["id"] as? String == "c")
        await backend.disconnect()
    }

    @Test func openAIContextAndToolLifecycle() async throws {
        let ws = MockVoiceSocket()
        let keys = InMemorySkydiveKeyStore()
        let backend = OpenAIRealtimeVoiceBackend(transport: ws, keyStore: keys)
        do {
            try await backend.connect(config: .init(), systemContext: "", tools: [])
            Issue.record("Missing credential accepted")
        } catch VoiceError.missingKey {}
        #expect(await ws.request == nil)
        keys.setKey("mock", for: .openAIRealtime)
        try await backend.connect(config: .init(), systemContext: "", tools: [])
        try await backend.sendScreenFrame(jpegData: Data([1]), observationID: 42, summary: "page")
        try await backend.sendTextContext("question", triggerResponse: true)
        var events = backend.events.makeAsyncIterator()
        let call = #"{"type":"response.output_item.done","item":{"type":"function_call","name":"search","call_id":"x","arguments":"{}"}}"#
        await ws.inject(call)
        #expect(await events.next() == .toolCall(callID: "x", name: "search", argumentsJSON: "{}"))
        try await backend.sendToolResult(callID: "x", outputJSON: "{}")
        await ws.inject(call)
        await ws.inject(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"done"}"#)
        #expect(await events.next() == .userTranscriptFinal("done"))
        let sent = try await ws.sent.map(parseMap)
        let image = (sent[1]["item"] as? JSONMap)?["content"] as? [JSONMap]
        #expect(image?.last?["image_url"] as? String == "data:image/jpeg;base64,AQ==")
        #expect(sent[3]["type"] as? String == "response.create")
        #expect((sent[4]["item"] as? JSONMap)?["type"] as? String == "function_call_output")
        #expect(sent[5]["type"] as? String == "response.create")
        await backend.disconnect()
    }

    @Test func localInterrupt() async {
        let fake = FakeSpeech()
        let backend = LocalSpeechDuplexBackend(output: fake)
        await backend.speakLocalText("hello")
        #expect(await backend.activeSpeechGeneration == 0)
        await backend.cancelAndTruncate(itemID: nil, audioEndMs: 0)
        #expect(await backend.activeSpeechGeneration == nil)
        #expect(await backend.speechGeneration == 1)
        #expect(fake.state.withLock { $0 } == ["hello", "stop"])
    }
}
