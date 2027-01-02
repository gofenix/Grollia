import AVFoundation
import Speech

public struct SentenceSpeechChunker: Sendable {
    private var pending = ""

    public init() {}

    public mutating func append(_ delta: String) -> [String] {
        var chunks: [String] = []
        for character in delta {
            pending.append(character)
            if character.isNewline || "。！？.!?".contains(character), let text = finish() {
                chunks.append(text)
            }
        }
        return chunks
    }

    public mutating func finish() -> String? {
        let text = pending.trimmingCharacters(in: .whitespacesAndNewlines)
        pending.removeAll(keepingCapacity: true)
        return text.isEmpty ? nil : text
    }

    public mutating func reset() { pending.removeAll() }
}

protocol LocalSpeechOutput: AnyObject {
    func speak(_ text: String, config: SkydiveVoiceConfig)
    var isSpeaking: Bool { get }
    func stop()
}

private final class SystemSpeechOutput: LocalSpeechOutput {
    private let synth = AVSpeechSynthesizer()

    func speak(_ text: String, config: SkydiveVoiceConfig) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(identifier: config.voiceName)
            ?? AVSpeechSynthesisVoice(language: config.localeIdentifier.replacingOccurrences(of: "_", with: "-"))
        synth.speak(utterance)
    }

    var isSpeaking: Bool { synth.isSpeaking }
    func stop() { synth.stopSpeaking(at: .immediate) }
}

public actor LocalSpeechDuplexBackend: DuplexVoiceBackend {
    public nonisolated let events: AsyncStream<DuplexVoiceEvent>
    private let sink: AsyncStream<DuplexVoiceEvent>.Continuation
    private var config = SkydiveVoiceConfig()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var output: (any LocalSpeechOutput)?
    private var recognitionGeneration: UInt64 = 0
    public private(set) var speechGeneration: UInt64 = 0
    private var chunker = SentenceSpeechChunker()
    private var speaking: UInt64?
    public var activeSpeechGeneration: UInt64? { output?.isSpeaking == true ? speaking : nil }
    private var finishing: [UInt64: (SFSpeechRecognitionTask, String)] = [:]
    private var partial = ""
    private var detector = LocalVoiceActivityDetector()
    private var pending = Data()

    public init() { (events, sink) = AsyncStream.makeStream() }

    init(output: sending any LocalSpeechOutput) {
        (events, sink) = AsyncStream.makeStream()
        self.output = output
    }

    public func connect(config: SkydiveVoiceConfig, systemContext: String, tools: [DuplexToolDefinition]) async throws {
        if recognizer != nil { disconnect() }
        let connection = recognitionGeneration
        let permission = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard connection == recognitionGeneration else { throw CancellationError() }
        guard permission == .authorized,
              let recognizer = SFSpeechRecognizer(locale: Locale(identifier: config.localeIdentifier)),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else { throw VoiceError.speechUnavailable }
        self.config = config
        self.recognizer = recognizer
        detector = .init(threshold: config.vadThreshold, preBufferMs: config.preBufferMs, minSilenceFrames: 60)
        pending.removeAll()
        sink.yield(.connected)
    }

    private func beginRecognition() {
        recognitionGeneration &+= 1
        task?.cancel()
        partial = ""
        guard let recognizer else { return }
        let generation = recognitionGeneration
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        self.request = request
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            let failure = error?.localizedDescription
            Task { await self?.accept(text, final: final, failure: failure, generation: generation) }
        }
    }

    private func accept(_ text: String?, final: Bool, failure: String?, generation: UInt64) {
        if let (previous, last) = finishing[generation] {
            let value = text ?? last
            if final || failure != nil {
                finishing[generation] = nil
                if !value.isEmpty { sink.yield(.userTranscriptFinal(value)) }
                if let failure, value.isEmpty { sink.yield(.error(failure)) }
            } else {
                finishing[generation] = (previous, value)
            }
            return
        }
        guard generation == recognitionGeneration else { return }
        if let text, text != partial {
            sink.yield(.userTranscriptDelta(text.hasPrefix(partial) ? String(text.dropFirst(partial.count)) : text))
            partial = text
        }
        if final || failure != nil {
            if !partial.isEmpty { sink.yield(.userTranscriptFinal(partial)) }
            if let failure { sink.yield(.error(failure)) }
            task = nil
            request = nil
            recognitionGeneration &+= 1
        }
    }

    public func sendAudioChunk(_ pcm16: Data, sampleRate: Int) throws {
        guard recognizer != nil else { throw VoiceError.disconnected }
        guard sampleRate == 16000, pcm16.count.isMultiple(of: 2),
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)
        else { throw VoiceError.audioFormat }
        pending.append(pcm16)
        while pending.count >= 320 {
            let frame = Data(pending.prefix(320))
            pending.removeFirst(320)
            let event = detector.process(frame, timestampMs: DispatchTime.now().uptimeNanoseconds / 1_000_000,
                                         isPlaying: activeSpeechGeneration != nil)
            if case .speechStarted = event, activeSpeechGeneration != nil {
                cancelAndTruncate(itemID: nil, audioEndMs: 0)
                sink.yield(.serverInterrupted)
            }
            var audio = frame
            if request == nil {
                guard case let .speechStarted(opening, _) = event else { continue }
                beginRecognition()
                if !opening.isEmpty { audio = opening }
            }
            let count = AVAudioFrameCount(audio.count / 2)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { throw VoiceError.audioFormat }
            buffer.frameLength = count
            audio.copyBytes(to: UnsafeMutableRawBufferPointer(start: buffer.int16ChannelData![0], count: audio.count))
            request?.append(buffer)
            if case .speechEnded = event, let task {
                let id = recognitionGeneration
                finishing[id] = (task, partial)
                request?.endAudio()
                request = nil
                self.task = nil
                recognitionGeneration &+= 1
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    await self?.expire(id)
                }
            }
        }
    }

    private func expire(_ id: UInt64) {
        guard let (task, text) = finishing.removeValue(forKey: id) else { return }
        task.cancel()
        if !text.isEmpty { sink.yield(.userTranscriptFinal(text)) }
    }

    // AVSpeechSynthesizer owns the FIFO of completed utterances. Keep only
    // the unfinished clause here so stop(.immediate) clears the entire queue.
    public func enqueueStreamingDelta(_ delta: String) {
        guard !Task.isCancelled else { return }
        for sentence in chunker.append(delta) { speakLocalText(sentence) }
    }

    public func finishStreamingSpeech() {
        guard !Task.isCancelled else { chunker.reset(); return }
        if let tail = chunker.finish() { speakLocalText(tail) }
    }

    public func speakLocalText(_ text: String) {
        guard !text.isEmpty else { return }
        if output == nil { output = SystemSpeechOutput() }
        speaking = speechGeneration
        output?.speak(text, config: config)
    }

    public func cancelAndTruncate(itemID: String?, audioEndMs: Int) {
        speechGeneration &+= 1
        chunker.reset()
        speaking = nil
        output?.stop()
    }

    public func disconnect() {
        cancelAndTruncate(itemID: nil, audioEndMs: 0)
        for (task, _) in finishing.values { task.cancel() }
        finishing.removeAll()
        recognizer = nil
        recognitionGeneration &+= 1
        task?.cancel()
        task = nil
        request = nil
        sink.yield(.disconnected(nil))
    }

    // Pi owns text, screen context and tool execution in local mode.
    public func sendScreenFrame(jpegData: Data, observationID: UInt64, summary: String?) {}
    public func sendTextContext(_ text: String, triggerResponse: Bool) {}
    public func sendToolResult(callID: String, outputJSON: String) {}
}
