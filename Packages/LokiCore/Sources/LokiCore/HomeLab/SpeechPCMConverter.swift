import AVFoundation
import Synchronization
import os

/// Keep one resampler per utterance so small callbacks don't discard fractional
/// samples. AVAudioConverter normalizes Float32, Int16 and Int32 and mixes to mono.
final class SpeechPCMConverter: Sendable {
  private let converter = Mutex<AVAudioConverter?>(nil)

  func convert(_ input: AVAudioPCMBuffer?) -> Data? {
    let length = input?.frameLength ?? 0
    let source = input?.format
    // convert(to:) pulls synchronously under the lock. The buffer stays
    // borrowed from AVSpeech for this callback and is supplied exactly once.
    let feed = OSAllocatedUnfairLock(uncheckedState: input)
    let flushing = input == nil
    return converter.withLock { current in
      if let source, current?.inputFormat != source {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000,
                                         channels: 1, interleaved: false) else { return nil }
        current = AVAudioConverter(from: source, to: format)
        current?.downmix = true
      }
      guard let current else { return nil }
      let capacity = ceil(Double(length) * 24000 / current.inputFormat.sampleRate) + 256
      guard let output = AVAudioPCMBuffer(pcmFormat: current.outputFormat,
                                           frameCapacity: AVAudioFrameCount(capacity)) else { return nil }
      var data = Data()
      while true {
        let status = current.convert(to: output, error: nil) { _, state in
          feed.withLockUnchecked { buffer in
            defer { buffer = nil }
            state.pointee = flushing ? .endOfStream : (buffer == nil ? .noDataNow : .haveData)
            return buffer
          }
        }
        guard status != .error else { return nil }
        if output.frameLength > 0 {
          data.append(Data(bytes: output.int16ChannelData![0], count: Int(output.frameLength) * 2))
        }
        if status != .haveData || output.frameLength == 0 { return data }
      }
    }
  }
}
