import Foundation
import LokiCore
import MLX
import MLXLMCommon

actor LocalMLXASREngine {
  private var model: ASRModel?
  private var directory: URL?
  var memoryBytes: Int { model == nil ? 0 : Memory.activeMemory + Memory.cacheMemory }

  func load(_ files: LocalMLXASRFiles) throws {
    if directory == files.directory, model != nil { return }
    unload()
    try files.verify()
    Memory.cacheLimit = 128 * 1024 * 1024
    model = try ASRModel(files.directory)
    directory = files.directory
  }

  func unload() {
    guard model != nil else { return }
    model = nil
    directory = nil
    Memory.clearCache()
  }

  func transcribe(_ pcm: Data, rate: Int) throws -> String {
    guard let model else { throw LocalMLXError.worker("请先加载语音模型。") }
    let samples = try ASRAudio.samples(pcm, rate: rate)
    defer { MLX.Stream().synchronize() }
    var results = [String]()
    for start in stride(from: 0, to: samples.count, by: 480000) {
      try Task.checkCancellation()
      let clip = samples[start..<min(start + 480000, samples.count)]
      guard clip.contains(where: { abs($0) > 0.0001 }) else { continue }
      let audio = try model.encode(ASRAudio.logMel(clip))
      results.append(try model.decode(audio))
    }
    return results.joined(separator: " ")
  }
}

/// Qwen's byte BPE maps non-printable bytes onto consecutive Unicode scalars.
/// Join all token bytes before decoding so split UTF-8 characters survive.
struct ASRVocabulary {
  let bytes: [Int: [UInt8]]

  init(_ vocab: [String: Int]) {
    var inverse = [UInt32: UInt8]()
    var next: UInt32 = 256
    for byte in UInt8.min...UInt8.max {
      if (33...126).contains(byte) || (161...172).contains(byte) || byte >= 174 {
        inverse[UInt32(byte)] = byte
      } else {
        inverse[next] = byte
        next += 1
      }
    }
    bytes = Dictionary(uniqueKeysWithValues: vocab.map { token, id in
      (id, token.unicodeScalars.compactMap { inverse[$0.value] })
    })
  }

  func text(_ ids: [Int]) -> String {
    let start = ids.lastIndex(of: 151704).map { $0 + 1 } ?? 0 // <asr_text>
    let raw = ids[start...].flatMap { bytes[$0] ?? [] }
    return String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// Fixed shapes and tensor names are covered by the SHA-256 pin on the complete
/// safetensors file. Only the decoder and tied embeddings are quantized.
private struct ASRModel {
  let w: [String: MLXArray]
  let vocab: ASRVocabulary

  init(_ root: URL) throws {
    w = try loadArrays(url: root.appending(path: "model.safetensors"))
    let data = try Data(contentsOf: root.appending(path: "vocab.json"))
    vocab = ASRVocabulary(try JSONDecoder().decode([String: Int].self, from: data))
    eval(Array(w.values))
  }

  private func dense(_ x: MLXArray, _ name: String) -> MLXArray {
    let y = matmul(x, w[name + ".weight"]!.T)
    if let bias = w[name + ".bias"] { return y + bias }
    return y
  }

  private func norm(_ x: MLXArray, _ name: String) -> MLXArray {
    MLXFast.layerNorm(x, weight: w[name + ".weight"], bias: w[name + ".bias"], eps: 1e-5)
  }

  private func gelu(_ x: MLXArray) -> MLXArray {
    x * 0.5 * (1 + erf(x / Float(2).squareRoot()))
  }

  func encode(_ mel: MLXArray) throws -> MLXArray {
    // Eight 100-frame CNN chunks attend within one 8-second encoder window.
    var windows = [MLXArray]()
    for start in stride(from: 0, to: mel.dim(0), by: 800) {
      try Task.checkCancellation()
      let count = min(800, mel.dim(0) - start)
      let width = min(100, count), chunks = (count + 99) / 100
      var x = mel[start..<(start + count)].asType(.bfloat16)
      if count < chunks * width {
        x = concatenated([x, MLXArray.zeros([chunks * width - count, 128], dtype: .bfloat16)])
      }
      x = x.reshaped(chunks, width, 128, 1).transposed(0, 2, 1, 3)
      for index in 1...3 {
        let key = "audio_tower.conv2d\(index)"
        x = gelu(conv2d(x, w[key + ".weight"]!, stride: 2, padding: 1) + w[key + ".bias"]!)
      }
      let time = x.dim(2)
      x = dense(x.transposed(0, 2, 3, 1).reshaped(chunks, time, 7680), "audio_tower.conv_out")
      let frequency = exp(MLXArray(0..<448).asType(.float32) * (-log(Float(10000)) / 447))
      let phase = MLXArray(0..<time).reshaped(time, 1) * frequency
      x = x + concatenated([sin(phase), cos(phase)], axis: 1).asType(.bfloat16)
      let length = (chunks - 1) * 13 + (count - (chunks - 1) * 100 + 7) / 8
      x = x.reshaped(-1, 896)[0..<length]
      for layer in 0..<18 {
        let key = "audio_tower.layers.\(layer)."
        let input = norm(x, key + "self_attn_layer_norm")
        func heads(_ part: String) -> MLXArray {
          dense(input, key + "self_attn." + part + "_proj").reshaped(1, length, 14, 64).transposed(0, 2, 1, 3)
        }
        let attention = MLXFast.scaledDotProductAttention(queries: heads("q"), keys: heads("k"),
          values: heads("v"), scale: 0.125, mask: .none)
        x = x + dense(attention.transposed(0, 2, 1, 3).reshaped(length, 896), key + "self_attn.out_proj")
        let hidden = dense(norm(x, key + "final_layer_norm"), key + "fc1")
        x = x + dense(gelu(hidden), key + "fc2")
      }
      x = gelu(dense(norm(x, "audio_tower.ln_post"), "audio_tower.proj1"))
      x = dense(x, "audio_tower.proj2")
      eval(x)
      windows.append(x)
    }
    return concatenated(windows)
  }

  private func linear(_ x: MLXArray, _ name: String) -> MLXArray {
    quantizedMM(x, w[name + ".weight"]!, scales: w[name + ".scales"]!,
      biases: w[name + ".biases"], groupSize: 64, bits: 4)
  }

  private func embed(_ ids: [Int]) -> MLXArray {
    let index = MLXArray(ids)
    return dequantized(w["model.embed_tokens.weight"]![index], scales: w["model.embed_tokens.scales"]![index],
      biases: w["model.embed_tokens.biases"]![index], groupSize: 64, bits: 4)
  }

  private func rms(_ x: MLXArray, _ name: String) -> MLXArray {
    MLXFast.rmsNorm(x, weight: w[name + ".weight"]!, eps: 1e-6)
  }

  func decode(_ audio: MLXArray) throws -> String {
    // Empty system message, user audio bounded by audio_start/end, assistant.
    let prefix = embed([151644, 8948, 198, 151645, 198, 151644, 872, 198, 151669])
    let suffix = embed([151670, 151645, 198, 151644, 77091, 198])
    var x = concatenated([prefix, audio, suffix])
    let cache = (0..<28).map { _ in KVCacheSimple() }
    var ids = [Int]()
    for _ in 0..<1024 {
      try Task.checkCancellation()
      let length = x.dim(0)
      for (layer, kv) in cache.enumerated() {
        let key = "model.layers.\(layer)."
        let attn = key + "self_attn."
        let input = rms(x, key + "input_layernorm")
        func heads(_ part: String) -> MLXArray {
          let projection = linear(input, attn + part + "_proj").reshaped(1, length, -1, 128)
          return projection.transposed(0, 2, 1, 3)
        }
        func rotated(_ part: String) -> MLXArray {
          MLXFast.RoPE(rms(heads(part), attn + part + "_norm"), dimensions: 128,
            traditional: false, base: 1_000_000, scale: 1, offset: kv.offset)
        }
        let q = rotated("q")
        let (k, v) = kv.update(keys: rotated("k"), values: heads("v"))
        let attention = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v,
          scale: 1 / Float(128).squareRoot(), mask: length > 1 ? .causal : .none)
        x = x + linear(attention.transposed(0, 2, 1, 3).reshaped(length, 2048), attn + "o_proj")
        let hidden = rms(x, key + "post_attention_layernorm")
        let gate = linear(hidden, key + "mlp.gate_proj")
        x = x + linear(gate * sigmoid(gate) * linear(hidden, key + "mlp.up_proj"), key + "mlp.down_proj")
      }
      let logits = linear(rms(x[(-1)...], "model.norm"), "model.embed_tokens")
      let id = argMax(logits).item(Int.self)
      if id == 151645 || id == 151643 { break }
      ids.append(id)
      x = embed([id])
    }
    return vocab.text(ids)
  }
}
