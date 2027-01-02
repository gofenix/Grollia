import AVFoundation
import Foundation
import Synchronization

public enum DuplexAudioEvent: Sendable, Equatable {
    case speechStarted(preBufferedPCM: Data, timestampMs: UInt64)
    case speechEnded(timestampMs: UInt64)
    case bargeIn(audioEndMs: Int, itemID: String?, preBufferedPCM: Data)
    case levels(mic: Float, speaker: Float)
}

public protocol DuplexAudioIO: Sendable {
    var micAudio: AsyncStream<Data> { get }
    var events: AsyncStream<DuplexAudioEvent> { get }
    var playbackGeneration: UInt64 { get async }
    func start() async throws
    func stop() async
    func setMuted(_ muted: Bool) async
    func enqueueOutputPCM(_ pcm: Data, generation: UInt64, itemID: String?) async
    @discardableResult func haltPlaybackImmediately() async -> (itemID: String?, audioEndMs: Int)
}

public actor MacDuplexAudioEngine: DuplexAudioIO {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
    private let config: SkydiveVoiceConfig
    public nonisolated let sampleRate: Int
    private var detector: LocalVoiceActivityDetector
    private var cursor = PlaybackCursor()
    private var muted = false
    private var worker: Task<Void, Never>?
    private var pending = Data()
    private var lastLevel: UInt64 = 0
    private var speaker: Float = 0
    private struct Segment {
        let start: Int64
        let count: Int64
        let itemID: String?
        let level: Float
    }
    private var queue: [Segment] = []
    private var renderedBeforeSegment: Int64 = 0
    private var lastScheduledEnd: Int64 = 0
    private var session: UInt64 = 0
    public var playbackGeneration: UInt64 { cursor.playbackGeneration }
    public nonisolated let micAudio: AsyncStream<Data>
    public nonisolated let events: AsyncStream<DuplexAudioEvent>
    private let audioSink: AsyncStream<Data>.Continuation
    private let eventSink: AsyncStream<DuplexAudioEvent>.Continuation

    public init(config: SkydiveVoiceConfig = .init()) {
        self.config = config
        sampleRate = config.provider == .openAIRealtime ? 24000 : 16000
        detector = .init(sampleRate: sampleRate, threshold: config.vadThreshold, preBufferMs: config.preBufferMs)
        (micAudio, audioSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(200))
        (events, eventSink) = AsyncStream.makeStream()
    }

    public func start() throws {
        guard worker == nil else { return }
        let input = engine.inputNode
        try input.setVoiceProcessingEnabled(true)
        let source = input.outputFormat(forBus: 0)
        guard source.channelCount > 0, source.commonFormat == .pcmFormatFloat32, !source.isInterleaved,
              let mono = AVAudioFormat(standardFormatWithSampleRate: source.sampleRate, channels: 1),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate),
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: mono, to: target) else { throw VoiceError.audioFormat }
        if player.engine == nil { engine.attach(player) }
        try engine.connectNode(player, to: engine.mainMixerNode, format: format)
        let (stream, sink) = AsyncStream<AVReadOnlyAudioPCMBuffer>.makeStream(bufferingPolicy: .bufferingNewest(10))
        try input.installAudioTap(onBus: 0, bufferSize: AVAudioFrameCount(source.sampleRate / 100),
                         format: source, tapProvider: { buffer, _ in sink.yield(buffer) })
        do { try engine.start(); try player.playAudio() } catch {
            engine.stop()
            input.removeTap(onBus: 0)
            throw error
        }
        let token = session
        worker = Task { [weak self] in
            for await data in stream {
                guard let self, !Task.isCancelled else { break }
                await self.consume(data, converter: converter, token: token)
            }
        }
    }

    private func consume(_ data: AVReadOnlyAudioPCMBuffer, converter: AVAudioConverter, token: UInt64) {
        guard token == session else { return }
        let count = AVAudioFrameCount(data.frameLength)
        let capacity = ceil(Double(count) * Double(sampleRate) / converter.inputFormat.sampleRate) + 32
        guard count > 0, let input = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: count),
              let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: AVAudioFrameCount(capacity))
        else { return }
        input.frameLength = count
        data.withUnsafeAudioBufferList { list in
            input.floatChannelData![0].update(from: list.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self),
                                               count: data.frameLength)
        }
        let feed = ConverterFeed(input)
        let status = converter.convert(to: output, error: nil) { _, state in feed.next(state) }
        guard status != .error else { return }
        if muted {
            let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
            if now - lastLevel >= 50 {
                refresh()
                lastLevel = now
                eventSink.yield(.levels(mic: 0, speaker: cursor.isPlaying ? speaker : 0))
            }
            return
        }
        pending.append(Data(bytes: output.int16ChannelData![0], count: Int(output.frameLength) * 2))
        let size = sampleRate / 50
        while pending.count >= size {
            let frame = Data(pending.prefix(size))
            pending.removeFirst(size)
            let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
            refresh()
            switch detector.process(frame, timestampMs: now, isPlaying: cursor.isPlaying) {
            case let .speechStarted(pcm, time):
                if cursor.isPlaying {
                    let cut = haltPlaybackImmediately()
                    eventSink.yield(.bargeIn(audioEndMs: cut.audioEndMs, itemID: cut.itemID, preBufferedPCM: pcm))
                } else {
                    eventSink.yield(.speechStarted(preBufferedPCM: pcm, timestampMs: time))
                }
            case let .speechEnded(time): eventSink.yield(.speechEnded(timestampMs: time))
            case nil: break
            }
            audioSink.yield(frame)
            if now - lastLevel >= 50 {
                lastLevel = now
                eventSink.yield(.levels(mic: Float(detector.rms), speaker: cursor.isPlaying ? speaker : 0))
            }
        }
    }

    private func playerFrame() -> Int64? {
        guard let time = player.lastRenderTime else { return nil }
        return player.playerTime(forNodeTime: time)?.sampleTime
    }

    private func refresh() {
        guard let time = playerFrame() else { return }
        while let segment = queue.first {
            speaker = segment.level
            let frames = min(segment.count, max(0, time - segment.start))
            cursor.updateRenderedFrames(renderedBeforeSegment + frames)
            guard frames == segment.count else { break }
            queue.removeFirst()
            renderedBeforeSegment = cursor.renderedFrames
            if let next = queue.first, next.itemID != segment.itemID {
                renderedBeforeSegment = 0
                for chunk in queue.prefix(while: { $0.itemID == next.itemID }) {
                    cursor.schedule(frames: chunk.count, generation: playbackGeneration, itemID: chunk.itemID)
                }
            }
        }
    }

    public func enqueueOutputPCM(_ pcm: Data, generation: UInt64, itemID: String?) {
        guard worker != nil, generation == playbackGeneration, !pcm.isEmpty, pcm.count.isMultiple(of: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count / 2))
        else { return }
        buffer.frameLength = buffer.frameCapacity
        let samples = buffer.floatChannelData![0]
        pcm.withUnsafeBytes { bytes in
            for i in 0..<Int(buffer.frameLength) {
                samples[i] = Float(bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)) / 32768
            }
        }
        refresh()
        let start = max(lastScheduledEnd, playerFrame() ?? 0)
        let segment = Segment(start: start, count: Int64(buffer.frameLength),
                              itemID: itemID ?? queue.last?.itemID ?? cursor.itemID,
                              level: Float(LocalVoiceActivityDetector.energy(pcm)))
        if queue.isEmpty {
            if segment.itemID != cursor.itemID { renderedBeforeSegment = 0 }
            speaker = segment.level
        }
        // Do not switch truncation targets when the next item is only queued.
        if queue.isEmpty || segment.itemID == cursor.itemID {
            cursor.schedule(frames: segment.count, generation: generation, itemID: segment.itemID)
        }
        queue.append(segment)
        lastScheduledEnd = start + segment.count
        player.scheduleBuffer(buffer)
    }

    @discardableResult public func haltPlaybackImmediately() -> (itemID: String?, audioEndMs: Int) {
        refresh()
        let result = cursor.halt()
        queue.removeAll()
        renderedBeforeSegment = 0
        lastScheduledEnd = 0
        player.stop()
        player.reset()
        if engine.isRunning { try? player.playAudio() }
        return result
    }

    public func setMuted(_ muted: Bool) {
        self.muted = muted
        pending.removeAll()
        detector = .init(sampleRate: sampleRate, threshold: config.vadThreshold, preBufferMs: config.preBufferMs)
        if muted { eventSink.yield(.levels(mic: 0, speaker: 0)) }
    }

    public func stop() {
        guard let worker else { return }
        session &+= 1
        worker.cancel()
        self.worker = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        haltPlaybackImmediately()
        setMuted(muted)
    }
}

// Supply the owned source exactly once, even when the resampler asks for more input.
private final class ConverterFeed: Sendable {
    private let input: Mutex<AVAudioPCMBuffer?>
    init(_ input: sending AVAudioPCMBuffer) { self.input = Mutex(input) }
    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        input.withLock { buffer in
            status.pointee = buffer == nil ? .noDataNow : .haveData
            let owned = buffer
            buffer = nil
            return owned
        }
    }
}
