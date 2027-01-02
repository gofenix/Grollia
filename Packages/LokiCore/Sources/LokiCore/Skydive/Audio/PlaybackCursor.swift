import Foundation

public struct PlaybackCursor: Sendable {
    public private(set) var itemID: String?
    public let sampleRate: Double
    public private(set) var scheduledFrames: Int64 = 0
    public private(set) var renderedFrames: Int64 = 0
    public private(set) var playbackGeneration: UInt64 = 0
    public var playedAudioMs: Int { Int(Double(renderedFrames) * 1000 / sampleRate) }
    public var isPlaying: Bool { renderedFrames < scheduledFrames }

    public init(sampleRate: Double = 24000) {
        precondition(sampleRate > 0)
        self.sampleRate = sampleRate
    }

    @discardableResult
    public mutating func schedule(frames: Int64, generation: UInt64, itemID: String?) -> Bool {
        guard generation == playbackGeneration, frames > 0 else { return false }
        if let itemID, self.itemID != itemID {
            self.itemID = itemID
            scheduledFrames = 0
            renderedFrames = 0
        }
        scheduledFrames += frames
        return true
    }

    public mutating func updateRenderedFrames(_ frames: Int64) {
        renderedFrames = max(renderedFrames, min(scheduledFrames, frames))
    }

    @discardableResult
    public mutating func halt() -> (itemID: String?, audioEndMs: Int) {
        let result = (itemID, playedAudioMs)
        playbackGeneration &+= 1
        itemID = nil
        scheduledFrames = 0
        renderedFrames = 0
        return result
    }
}
