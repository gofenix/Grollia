import Accelerate
import Foundation
import LokiCore
import MLX

enum ASRAudio {
  static func samples(_ pcm: Data, rate: Int) throws -> [Float] {
    guard [16000, 24000, 48000].contains(rate), pcm.count >= 2, pcm.count.isMultiple(of: 2)
    else { throw LocalMLXError.worker("需要 16、24 或 48 kHz 单声道 PCM16 音频。") }
    var input = [Float](repeating: 0, count: pcm.count / 2)
    pcm.withUnsafeBytes { bytes in
      for i in input.indices {
        input[i] = Float(bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)) / 32768
      }
    }
    if rate == 16000 { return input }
    // Rational 2:3 or 1:3 conversion via a windowed low-pass FIR at 48 kHz.
    let factor = 48000 / rate
    let radius = 48
    let filter = (-radius...radius).map { i -> Float in
      let x = Double(i) * .pi
      let sinc = i == 0 ? 0.31 : sin(0.31 * x) / x
      return Float(sinc * (0.5 + 0.5 * cos(x / Double(radius))) * Double(factor))
    }
    var padded = [Float](repeating: 0, count: input.count * factor + radius * 2)
    for i in input.indices { padded[radius + i * factor] = input[i] }
    var output = [Float](repeating: 0, count: (input.count * factor + 2) / 3)
    vDSP_desamp(padded, 3, filter, &output, vDSP_Length(output.count), vDSP_Length(filter.count))
    return output
  }

  // Slaney scale and area normalization used by the Whisper feature extractor.
  private static let filters: [Float] = {
    let edges = (0...129).map { i -> Double in
      let step = log(6.4) / 27
      let mel = Double(i) * (15 + log(8.0) / step) / 129
      return mel < 15 ? mel * 200 / 3 : 1000 * exp((mel - 15) * step)
    }
    var values = [Float]()
    for bin in 0...200 {
      let hz = Double(bin * 40)
      for i in 0..<128 {
        let a = edges[i], b = edges[i + 1], c = edges[i + 2]
        let height = min((hz - a) / (b - a), (c - hz) / (c - b))
        values.append(Float(max(0, height) * 2 / (c - a)))
      }
    }
    return values
  }()

  static func logMel(_ samples: ArraySlice<Float>) -> MLXArray {
    var signal = Array(samples)
    signal += [Float](repeating: 0, count: max(0, 400 - signal.count))
    let count = signal.count / 160
    let padded = Array(signal[1...200].reversed()) + signal + Array(signal.dropLast().suffix(200).reversed())
    let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: 400, isHalfWindow: false)
    var frames = [Float](repeating: 0, count: count * 400)
    padded.withUnsafeBufferPointer { input in
      frames.withUnsafeMutableBufferPointer { output in
        for i in 0..<count {
          vDSP_vmul(input.baseAddress! + i * 160, 1, window, 1, output.baseAddress! + i * 400, 1, 400)
        }
      }
    }
    let spectrum = MLXFFT.rfft(MLXArray(frames, [count, 400]))
    let mel = matmul(square(abs(spectrum)), MLXArray(filters, [201, 128]))
    let power = log10(maximum(mel, 1e-10))
    return (maximum(power, power.max() - 8) + 4) / 4
  }
}
