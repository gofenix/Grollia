import Foundation

// Value semantics keep the ring and detector confined to their owning audio executor.
public struct PCMPreBuffer: Sendable {
    private var frames: [Data]
    private var next = 0
    public init(milliseconds: Int = 250) {
        frames = Array(repeating: Data(), count: max(0, milliseconds / 10))
    }
    public mutating func append(_ frame: Data) {
        guard !frames.isEmpty else { return }
        frames[next] = frame
        next = (next + 1) % frames.count
    }
    public var pcm: Data {
        var result = Data()
        for index in frames.indices { result.append(frames[(next + index) % frames.count]) }
        return result
    }
}

public enum LocalVADEvent: Sendable, Equatable {
    case speechStarted(preBufferedPCM: Data, timestampMs: UInt64)
    case speechEnded(timestampMs: UInt64)
}

public struct LocalVoiceActivityDetector: Sendable {
    private var ring: PCMPreBuffer
    private let threshold: Double
    private let onset, release, frameBytes: Int
    private var run = 0
    private var calibrated = 0
    public private(set) var noiseFloor = 0.0
    public private(set) var isSpeaking = false
    public private(set) var rms = 0.0

    public init(sampleRate: Int = 16000, threshold: Double = 0.015, preBufferMs: Int = 250,
                minSpeechFrames: Int = 3, minSilenceFrames: Int = 35) {
        precondition(sampleRate == 16000 || sampleRate == 24000)
        frameBytes = sampleRate / 50
        self.threshold = max(0.0001, threshold)
        ring = PCMPreBuffer(milliseconds: preBufferMs)
        onset = max(1, minSpeechFrames)
        release = max(1, minSilenceFrames)
    }

    static func energy(_ pcm: Data) -> Double {
        pcm.withUnsafeBytes { bytes in
            var sum = 0.0
            for offset in stride(from: 0, to: bytes.count - 1, by: 2) {
                let value = Double(bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)) / 32768
                sum += value * value
            }
            return sqrt(sum / Double(max(1, bytes.count / 2)))
        }
    }

    public mutating func process(_ pcm: Data, timestampMs: UInt64, isPlaying: Bool = false) -> LocalVADEvent? {
        guard pcm.count == frameBytes else { return nil }
        ring.append(pcm)
        rms = Self.energy(pcm)
        let gate = max(threshold, noiseFloor * 2.5) * (isPlaying ? 1.45 : 1)
        let voiced = rms >= gate * (isSpeaking ? 0.75 : 1)
        if !voiced && !isSpeaking && !isPlaying {
            calibrated = min(30, calibrated + 1)
            noiseFloor += (rms - noiseFloor) * (calibrated < 30 ? 1 / Double(calibrated) : 0.01)
        }
        run = voiced == isSpeaking ? 0 : run + 1
        guard run >= (isSpeaking ? release : onset) else { return nil }
        isSpeaking.toggle()
        run = 0
        return isSpeaking ? .speechStarted(preBufferedPCM: ring.pcm, timestampMs: timestampMs)
                          : .speechEnded(timestampMs: timestampMs)
    }
}
