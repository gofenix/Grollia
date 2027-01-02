import Foundation
import Synchronization
import Testing
@testable import LokiCore

actor MockVoiceSocket: DuplexWebSocketTransport {
    private(set) var request: URLRequest?
    private(set) var sent = [String]()
    private var frames = [String]()
    private var pending: CheckedContinuation<String, Error>?
    private var closed = false
    private var failure: VoiceSocketClosed?
    func connect(_ request: URLRequest) { self.request = request; closed = false }
    private var blockNextSend = false
    private var blocked: CheckedContinuation<Void, Never>?
    private let signal = AsyncStream<Void>.makeStream()
    func pauseNextSend() -> AsyncStream<Void> {
        blockNextSend = true
        return signal.stream
    }
    func resumeSend() {
        blocked?.resume()
        blocked = nil
    }
    func send(_ text: String) async {
        sent.append(text)
        if blockNextSend {
            blockNextSend = false
            await withCheckedContinuation {
                blocked = $0
                signal.continuation.yield(())
            }
        }
    }
    func receive() async throws -> String {
        if let failure { throw failure }
        if closed { throw VoiceError.disconnected }
        if !frames.isEmpty { return frames.removeFirst() }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }
    func close(reason: String) {
        let error = VoiceSocketClosed(Data(reason.utf8), request: request)
        failure = error
        pending?.resume(throwing: error)
        pending = nil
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
            for i in 35..<39 {
                history.append(loud)
                let event = vad.process(loud, timestampMs: UInt64(i * 10), isPlaying: true)
                if i < 38 { #expect(event == nil) }
                else {
                    #expect(event == .speechStarted(preBufferedPCM: Data(history.suffix(rate / 2)), timestampMs: 380))
                }
            }
            for i in 39..<42 { #expect(vad.process(frame(0, rate: rate), timestampMs: UInt64(i * 10)) == nil) }
            #expect(vad.process(frame(0, rate: rate), timestampMs: 420) == .speechEnded(timestampMs: 420))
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

    @Test func geminiSavedModel() throws {
        for model in ["gemini-2.5-flash-native-audio-preview", "gemini-3.1-flash-live-preview", "gemini-4-live"] {
            let data = try JSONEncoder().encode(SkydiveVoiceConfig(geminiModel: model))
            let config = try JSONDecoder().decode(SkydiveVoiceConfig.self, from: data)
            #expect(config.geminiModel == (model.hasPrefix("gemini-2.5") ? "gemini-2.5-flash-native-audio-latest" : model))
        }
    }

    @Test func closeReasonProtectsCredentials() {
        var request = URLRequest(url: URL(string: "wss://example.org")!)
        request.setValue("private-value", forHTTPHeaderField: "x-goog-api-key")
        request.setValue("Bearer other-secret", forHTTPHeaderField: "Authorization")
        for reason in ["private-value rejected", "invalid other-secret", "key rejected: ?key=unknown", ""] {
            #expect(VoiceSocketClosed(Data(reason.utf8), request: request).reason == "WebSocket closed")
        }
        #expect(VoiceSocketClosed(Data("Model unavailable".utf8), request: request).reason == "Model unavailable")
    }

    @Test func geminiLive() async throws {
        let ws = MockVoiceSocket()
        let backend = GeminiLiveVoiceBackend(transport: ws, keyStore: InMemorySkydiveKeyStore([.geminiLive: "test"]))
        var events = backend.events.makeAsyncIterator()
        try await backend.connect(config: .init(provider: .geminiLive), systemContext: "sys",
                                  tools: [.init(name: "show", description: "show")])
        let request = try #require(await ws.request)
        #expect(request.url?.absoluteString == "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "test")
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
        #expect(await events.next() == .turnComplete)
        #expect(setup["model"] as? String == "models/gemini-2.5-flash-native-audio-latest")
        #expect((setup["generationConfig"] as? JSONMap)?["speechConfig"] == nil)
        #expect((setup["generationConfig"] as? JSONMap)?["responseModalities"] as? [String] == ["AUDIO"])
        for (index, field, mime, payload) in [(1, "audio", "audio/pcm;rate=16000", "AAE="),
                                              (2, "video", "image/jpeg", "AQ==")] {
            let input = try #require(sent[index]["realtimeInput"] as? JSONMap)
            #expect(input.keys.sorted() == [field])
            let chunk = try #require(input[field] as? JSONMap)
            #expect(chunk["mimeType"] as? String == mime)
            #expect(chunk["data"] as? String == payload)
        }
        let results = (sent[3]["toolResponse"] as? JSONMap)?["functionResponses"] as? [JSONMap]
        #expect(results?.first?["name"] as? String == "show")
        #expect(results?.first?["id"] as? String == "c")
        await ws.close(reason: "Model unavailable")
        #expect(await events.next() == .disconnected("Model unavailable"))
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
        await ws.inject(#"{"type":"conversation.item.input_audio_transcription.delta","delta":""}"#)
        await ws.inject(#"{"type":"conversation.item.input_audio_transcription.delta","delta":"do"}"#)
        await ws.inject(#"{"type":"conversation.item.input_audio_transcription.delta","delta":"ne"}"#)
        #expect(await events.next() == .userTranscriptDelta("do"))
        #expect(await events.next() == .userTranscriptDelta("ne"))
        await ws.inject(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"done"}"#)
        #expect(await events.next() == .userTranscriptFinal("done"))
        let sent = try await ws.sent.map(parseMap)
        let image = (sent[1]["item"] as? JSONMap)?["content"] as? [JSONMap]
        #expect(sent[1]["type"] as? String == "conversation.item.create")
        #expect(image?.first?["type"] as? String == "input_text")
        #expect(image?.first?["text"] as? String == "Observation 42 page")
        #expect(image?.last?["type"] as? String == "input_image")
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

    @Test func fastOnsetAndPlaybackEnvelope() {
        for playing in [false, true] {
            var vad = LocalVoiceActivityDetector(threshold: 0.02)
            if playing {
                for index in 0..<10 {
                    let echo: Int16 = index == 0 ? 800 : 1100
                    #expect(vad.process(frame(echo), timestampMs: UInt64(index * 10), isPlaying: true) == nil)
                }
            }
            let count = playing ? 4 : 2
            for index in 1...count {
                let event = vad.process(frame(4000), timestampMs: UInt64(100 + index * 10), isPlaying: playing)
                if index < count { #expect(event == nil) }
                else { #expect(event != nil) }
            }
            #expect(vad.lastOnsetLatencyMs == count * 10)
            #expect(vad.lastOnsetLatencyMs <= 60)
        }
    }

    @Test func screenBackpressureDoesNotQueueAudio() async throws {
        for provider in [SkydiveVoiceProvider.geminiLive, .openAIRealtime] {
            let ws = MockVoiceSocket()
            let keys = InMemorySkydiveKeyStore([provider: "mock"])
            let backend: any DuplexVoiceBackend
            if provider == .geminiLive { backend = GeminiLiveVoiceBackend(transport: ws, keyStore: keys) }
            else { backend = OpenAIRealtimeVoiceBackend(transport: ws, keyStore: keys) }
            try await backend.connect(config: .init(provider: provider), systemContext: "", tools: [])
            var signal = await ws.pauseNextSend().makeAsyncIterator()
            async let first: Void = backend.sendScreenFrame(jpegData: Data([1]), observationID: 1, summary: nil)
            _ = await signal.next()
            async let last: Void = backend.sendScreenFrame(jpegData: Data([3]), observationID: 3, summary: nil)
            try await backend.sendScreenFrame(jpegData: Data([2]), observationID: 2, summary: nil)
            try await backend.sendAudioChunk(Data([0, 1]), sampleRate: provider == .geminiLive ? 16000 : 24000)
            let before = await ws.sent
            #expect(before.count == 3)
            #expect(before.last?.contains("AAE=") == true)
            await ws.resumeSend()
            _ = try await (first, last)
            let sent = await ws.sent
            #expect(sent.count == 4)
            #expect(sent.last?.contains("Aw==") == true)
            await backend.disconnect()
        }
    }

    @Test func sentenceBoundariesAndInterruption() async {
        var chunks = SentenceSpeechChunker()
        #expect(chunks.append("你好") == [])
        #expect(chunks.append("。继续！ Ready? Next. Yes!\n后") == ["你好。", "继续！", "Ready?", "Next.", "Yes!"])
        #expect(chunks.append("面？line\ntail") == ["后面？", "line"])
        #expect(chunks.finish() == "tail")
        #expect(chunks.finish() == nil)

        let fake = FakeSpeech()
        let backend = LocalSpeechDuplexBackend(output: fake)
        await backend.enqueueStreamingDelta("你好。未")
        #expect(fake.state.withLock { $0 } == ["你好。"])
        await backend.enqueueStreamingDelta("完！ Ready? discard")
        await backend.cancelAndTruncate(itemID: nil, audioEndMs: 0)
        await backend.finishStreamingSpeech()
        #expect(await backend.speechGeneration == 1)
        await backend.enqueueStreamingDelta("fresh")
        await backend.finishStreamingSpeech()
        #expect(fake.state.withLock { $0 } == ["你好。", "未完！", "Ready?", "stop", "fresh"])
    }

    @Test func legacyVoiceSettings() throws {
        let old = #"{"fastPathEnabled":false,"provider":"geminiLive","openAIModel":"old","geminiModel":"live","voiceName":"v","vadThreshold":0.03,"preBufferMs":180,"localeIdentifier":"zh_CN"}"#
        var config = try JSONDecoder().decode(SkydiveVoiceConfig.self, from: Data(old.utf8))
        #expect(config == SkydiveVoiceConfig(provider: .geminiLive, openAIModel: "old", geminiModel: "live",
                                             voiceName: "v", vadThreshold: 0.03, preBufferMs: 180, localeIdentifier: "zh_CN"))
        #expect(config.controlModeRaw == "fullControl" && config.scopedBundleID == nil)
        #expect(config.showScreenBorder && config.showAnimatedCursor)
        config.controlModeRaw = "guideOnly"
        config.scopedBundleID = "com.example.app"
        let encoded = try JSONEncoder().encode(config)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("fastPathEnabled"))
        #expect(try JSONDecoder().decode(SkydiveVoiceConfig.self, from: encoded) == config)
    }
}

private actor TestPCMTranscriber: LocalPCMTranscriber {
    let isAvailable = true
    var received = [Data]()
    private var blocked: CheckedContinuation<String, Never>?

    func transcribe(pcm16: Data, sampleRate: Int) async -> String {
        #expect(sampleRate == 16000)
        received.append(pcm16)
        if received.count == 2 {
            return await withCheckedContinuation { blocked = $0 }
        }
        return "turn \(received.count)"
    }

    func release() {
        blocked?.resume(returning: "stale")
        blocked = nil
    }
}

extension SkydiveAudioAndVoiceTests {
    @Test func pcmEndpointAndCancellation() async throws {
        let model = TestPCMTranscriber()
        let backend = LocalSpeechDuplexBackend(transcriber: model)
        var events = backend.events.makeAsyncIterator()
        let config = SkydiveVoiceConfig(provider: .localSpeech)
        let start = ContinuousClock.now
        try await backend.connect(config: config, systemContext: "", tools: [])
        #expect(start.duration(to: .now) < .milliseconds(20))
        #expect(await events.next() == .connected)
        let silence = Data(count: 320 * 55)
        let speech = frame(6000) + frame(6000)
        let input = silence + speech + silence
        try await backend.sendAudioChunk(input.dropLast(2), sampleRate: 16000)
        #expect(await model.received.isEmpty)
        try await backend.sendAudioChunk(Data(count: 2), sampleRate: 16000)
        #expect(await events.next() == .userTranscriptFinal("turn 1"))
        #expect(await model.received == [Data(count: 320 * 23) + speech + silence])

        try await backend.sendAudioChunk(input, sampleRate: 16000)
        for _ in 0..<200 where await model.received.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await model.received.count == 2)
        await backend.cancelAndTruncate(itemID: nil, audioEndMs: 0)
        await model.release()
        try await backend.sendAudioChunk(input, sampleRate: 16000)
        #expect(await events.next() == .userTranscriptFinal("turn 3"))
        await backend.disconnect()
        #expect(await events.next() == .disconnected(nil))
    }

    @Test func pcmContinuousSpeechSplitsAtThirtySeconds() async throws {
        let model = TestPCMTranscriber()
        let backend = LocalSpeechDuplexBackend(transcriber: model)
        var events = backend.events.makeAsyncIterator()
        try await backend.connect(config: .init(), systemContext: "", tools: [])
        #expect(await events.next() == .connected)
        try await backend.sendAudioChunk(Data(repeating: 24, count: 960000), sampleRate: 16000)
        #expect(await events.next() == .userTranscriptFinal("turn 1"))
        #expect(await model.received.first?.count == 960000)
        await backend.disconnect()
    }
}
