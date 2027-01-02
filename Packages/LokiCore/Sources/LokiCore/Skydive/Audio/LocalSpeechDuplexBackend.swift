import AVFoundation
import Speech
import Synchronization

public protocol LocalPCMTranscriber: Sendable {
    var isAvailable: Bool { get async }
    func transcribe(pcm16: Data, sampleRate: Int) async throws -> String
}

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
    private lazy var speechFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                                  channels: 1, interleaved: false)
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

    public typealias TranscriberProvider = @Sendable () -> (any LocalPCMTranscriber)?
    private static let provider = Mutex<TranscriberProvider?>(nil)
    public static var defaultTranscriber: TranscriberProvider? {
        get { provider.withLock { $0 } }
        set { provider.withLock { $0 = newValue } }
    }

    private let injected: (any LocalPCMTranscriber)?
    private var transcriber: (any LocalPCMTranscriber)?
    private var utterance = Data()
    private var transcriptions: [UInt64: Task<Void, Never>] = [:]
    private var lastID: UInt64 = 0

    public init(transcriber: (any LocalPCMTranscriber)? = nil) {
        (events, sink) = AsyncStream.makeStream()
        injected = transcriber
    }

    init(output: sending any LocalSpeechOutput) {
        (events, sink) = AsyncStream.makeStream()
        injected = nil
        self.output = output
    }

    public func connect(config: SkydiveVoiceConfig, systemContext: String, tools: [DuplexToolDefinition]) async throws {
        if recognizer != nil || transcriber != nil { disconnect() }
        recognitionGeneration &+= 1
        let connection = recognitionGeneration
        let candidate = injected ?? Self.defaultTranscriber?()
        let available = await candidate?.isAvailable == true
        try Task.checkCancellation()
        guard connection == recognitionGeneration else { throw CancellationError() }
        self.config = config
        pending.removeAll()
        if available {
            transcriber = candidate
            detector = .init(threshold: config.vadThreshold, preBufferMs: 250, minSilenceFrames: 55)
            sink.yield(.connected)
            return
        }
        let permission = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard connection == recognitionGeneration else { throw CancellationError() }
        guard permission == .authorized,
              let recognizer = SFSpeechRecognizer(locale: Locale(identifier: config.localeIdentifier)),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else { throw VoiceError.speechUnavailable }
        self.recognizer = recognizer
        detector = .init(threshold: config.vadThreshold, preBufferMs: config.preBufferMs, minSilenceFrames: 60)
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
                sink.yield(.userTranscriptFinal(value))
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
            sink.yield(.userTranscriptFinal(partial))
            if let failure { sink.yield(.error(failure)) }
            task = nil
            request = nil
            recognitionGeneration &+= 1
        }
    }

    public func sendAudioChunk(_ pcm16: Data, sampleRate: Int) throws {
        guard recognizer != nil || transcriber != nil else { throw VoiceError.disconnected }
        guard sampleRate == 16000, pcm16.count.isMultiple(of: 2) else { throw VoiceError.audioFormat }
        pending.append(pcm16)
        while pending.count >= 320 {
            let frame = Data(pending.prefix(320))
            pending.removeFirst(320)
            let event = detector.process(frame, timestampMs: DispatchTime.now().uptimeNanoseconds / 1_000_000,
                                         isPlaying: activeSpeechGeneration != nil)
            if case .speechStarted = event, activeSpeechGeneration != nil {
                interruptOutputAndRecognition()
                sink.yield(.serverInterrupted)
            }
            if let transcriber {
                if case let .speechStarted(opening, _) = event {
                    utterance = opening
                } else if detector.isSpeaking || !utterance.isEmpty {
                    utterance.append(frame)
                }
                // Keep the detector active across a 30s split so speech continues without a new onset.
                if !utterance.isEmpty && (!detector.isSpeaking || utterance.count >= 30 * 16000 * 2) {
                    submit(utterance, to: transcriber)
                    utterance = Data()
                }
                continue
            }
            var audio = frame
            if request == nil {
                guard case let .speechStarted(opening, _) = event else { continue }
                beginRecognition()
                if !opening.isEmpty { audio = opening }
            }
            let count = AVAudioFrameCount(audio.count / 2)
            guard let format = speechFormat,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { throw VoiceError.audioFormat }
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

    // Serialize utterances without blocking capture. A cancelled model may still return a result.
    private func submit(_ audio: Data, to transcriber: any LocalPCMTranscriber) {
        let previous = transcriptions[lastID]
        lastID &+= 1
        let id = lastID
        transcriptions[id] = Task {
            defer { self.transcriptions[id] = nil }
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                let text = try await transcriber.transcribe(pcm16: audio, sampleRate: 16000)
                guard !Task.isCancelled else { return }
                self.sink.yield(.userTranscriptFinal(text.trimmingCharacters(in: .whitespacesAndNewlines)))
            } catch {
                if !Task.isCancelled { self.sink.yield(.error(error.localizedDescription)) }
            }
        }
    }

    private func expire(_ id: UInt64) {
        guard let (task, text) = finishing.removeValue(forKey: id) else { return }
        task.cancel()
        sink.yield(.userTranscriptFinal(text))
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
        interruptOutputAndRecognition()
        // An external barge-in supplies a fresh opening buffer. An onset detected
        // inside sendAudioChunk must keep its current detector and pending frames.
        if transcriber != nil {
            utterance = Data()
            pending.removeAll()
            detector = .init(threshold: config.vadThreshold, preBufferMs: 250, minSilenceFrames: 55)
        }
    }

    private func interruptOutputAndRecognition() {
        speechGeneration &+= 1
        chunker.reset()
        speaking = nil
        output?.stop()
        for transcription in transcriptions.values { transcription.cancel() }
        transcriptions.removeAll()
        for (task, _) in finishing.values { task.cancel() }
        finishing.removeAll()
    }

    public func disconnect() {
        cancelAndTruncate(itemID: nil, audioEndMs: 0)
        transcriber = nil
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
