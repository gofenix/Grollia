import Foundation
import Testing
@testable import LokiCore
@testable import LokiMLXEngine

struct LocalMLXASRTests {
  private func fixture(_ root: URL) throws -> LocalMLXASRFiles {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for asset in LocalMLXASRFiles.assets {
      let path = root.appending(path: asset.name)
      try Data().write(to: path)
      let handle = try FileHandle(forWritingTo: path)
      try handle.truncate(atOffset: UInt64(asset.bytes))
      try handle.close()
    }
    return LocalMLXASRFiles(directory: root)
  }

  @Test func sameSizeCorruptionFailsVerification() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = try fixture(root)
    #expect(files.installed)
    #expect(LocalMLXASRFiles.assets.reduce(0) { $0 + $1.bytes } == 711020965)
    #expect(throws: LocalMLXError.self) { try files.verify() }
    let config = root.appending(path: "config.json")
    let link = root.appending(path: "replacement")
    try FileManager.default.moveItem(at: config, to: link)
    try FileManager.default.createSymbolicLink(at: config, withDestinationURL: link)
    #expect(!files.installed)
  }

  @Test func pcmRatesAndFiltering() throws {
    let raw = Data([0, 128, 0, 0, 0, 64])
    #expect(try ASRAudio.samples(raw, rate: 16000) == [-1, 0, 0.5])
    #expect(throws: LocalMLXError.self) { try ASRAudio.samples(Data([1]), rate: 16000) }
    #expect(throws: LocalMLXError.self) { try ASRAudio.samples(raw, rate: 8000) }
    for rate in [24000, 48000] {
      let signal = [Int16](repeating: 16384, count: rate / 10)
      let output = try ASRAudio.samples(signal.withUnsafeBytes { Data($0) }, rate: rate)
      #expect(output.count == 1600)
      #expect(output[100..<1500].allSatisfy { abs($0 - 0.5) < 0.001 })
    }
  }

  @Test func languagePrefixAndSplitUTF8() {
    let vocab = ASRVocabulary(["language": 1, "ĠChinese": 2, "ä": 3, "½ł": 4, "ĠLoki": 5])
    #expect(vocab.text([1, 2, 151704, 3, 4, 5, 151645]) == "你 Loki")
    #expect(vocab.text([5]) == "Loki")
    #expect(vocab.text([1, 2, 151704]) == "")
  }

  @Test func workerFramesReuseIdleExitAndRemoval() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = try fixture(root)
    let binary = root.appending(path: "worker")
    try #"""
    #!/bin/sh
    cd "$(dirname "$0")" || exit 2
    while IFS= read -r line; do
      id=${line#*'"id":"'}
      id=${id%%'"'*}
      case "$line" in
        *'"op":"asr_load"'*) echo load >> trace
          printf '{"id":"%s","event":"ready"}\n' "$id" ;;
        *'"op":"asr_transcribe"'*)
          case "$line" in *'"pcm16":"AQI="'*) ;; *) exit 3 ;; esac
          case "$line" in *'"sampleRate":24000'*) ;; *) exit 4 ;; esac
          printf '{"id":"%s","event":"done","text":"你好"}\n' "$id" ;;
        *'"op":"asr_unload"'*) echo unload >> trace
          printf '{"id":"%s","event":"done"}\n' "$id" ;;
      esac
    done
    echo exit >> trace
    """#.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let engine = LocalMLXASR(files: files, idleTimeout: .milliseconds(150), executable: { binary })
    for _ in 0..<2 {
      let result = try await engine.transcribe(pcm16: Data([1, 2]), sampleRate: 24000)
      #expect(result == "你好")
      #expect(await engine.status().loaded)
    }
    for _ in 0..<100 {
      let state = await engine.status()
      if !state.loaded && !state.busy { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    let trace = try String(contentsOf: root.appending(path: "trace"), encoding: .utf8)
    #expect(trace == "load\nunload\nexit\n")
    try await engine.remove()
    #expect(!files.installed)
  }
}
