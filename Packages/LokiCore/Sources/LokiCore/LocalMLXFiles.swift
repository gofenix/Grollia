import CryptoKit
import Foundation

/// Immutable snapshot. All network access is confined to install().
struct LocalMLXFiles: Sendable {
  struct Asset: Sendable {
    let name: String
    let bytes: Int64
    let digest: String

    func verify(_ url: URL) throws {
      let handle = try FileHandle(forReadingFrom: url)
      defer { try? handle.close() }
      var sha = SHA256()
      while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
        try Task.checkCancellation()
        sha.update(data: chunk)
      }
      guard sha.finalize().map({ String(format: "%02x", $0) }).joined() == digest else {
        throw LocalMLXError.invalid(name)
      }
    }
  }

  static let revision = "4dcb3d101c2a062e5c1d4bb173588c54ea6c4d25"
  static let assets = [
    Asset(name: "config.json", bytes: 937, digest: "b5efdcf3b0035a3638e7228dad4d85f5c4a23f156eb7cdb0b44c8366a5d34d9b"),
    Asset(name: "tokenizer_config.json", bytes: 9706, digest: "253153d0738ceb4c668d2eff957714dd2bea0b56de772a9fdccd96cbf517e6a0"),
    Asset(name: "tokenizer.json", bytes: 11422654, digest: "aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4"),
    Asset(name: "model.safetensors", bytes: 2263022529, digest: "e240c0bdc0ebb0681bf0da0f98d9719fd6ebe269a3633f81542c13e81345651d"),
  ]

  let directory: URL
  init(directory: URL = URL.applicationSupportDirectory.appending(path: "Grollia/Models/Qwen3-4B-4bit")) {
    self.directory = directory
  }

  var installed: Bool {
    Self.assets.allSatisfy { asset in
      let info = try? directory.appending(path: asset.name).resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
      return info?.isRegularFile == true && info?.fileSize == Int(asset.bytes)
    }
  }

  func verify() throws {
    guard installed else { throw LocalMLXError.missing }
    for asset in Self.assets { try asset.verify(directory.appending(path: asset.name)) }
  }

  func remove() throws {
    if FileManager.default.fileExists(atPath: directory.path) {
      try FileManager.default.removeItem(at: directory)
    }
  }

  func install(progress: @escaping @Sendable (Double) -> Void) async throws {
    let manager = FileManager.default
    let stage = directory.deletingLastPathComponent().appending(path: ".qwen-" + UUID().uuidString)
    try manager.createDirectory(at: stage, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: stage) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForResource = 6 * 3600
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let total = Self.assets.reduce(Int64(0)) { $0 + $1.bytes }
    var received: Int64 = 0
    for asset in Self.assets {
      try Task.checkCancellation()
      let url = URL(string: "https://huggingface.co/mlx-community/Qwen3-4B-4bit/resolve/\(Self.revision)/\(asset.name)")!
      let target = stage.appending(path: asset.name)
      try await transfer(url, to: target, session: session) { [received] bytes in
        progress(min(0.999, Double(received + bytes) / Double(total)))
      }
      try asset.verify(target)
      received += asset.bytes
    }
    try Task.checkCancellation()
    if manager.fileExists(atPath: directory.path) {
      _ = try manager.replaceItemAt(directory, withItemAt: stage)
    } else {
      try manager.moveItem(at: stage, to: directory)
    }
  }

  // URLSession.download(for:delegate:) does not consistently send download progress
  // to its per-task delegate. Observe the actual transfer until the staged file exists.
  private func transfer(_ url: URL, to target: URL, session: URLSession,
    report: @escaping @Sendable (Int64) -> Void) async throws {
    let (events, completion) = AsyncThrowingStream<Void, Error>.makeStream()
    let task = session.downloadTask(with: url) { temp, response, error in
      do {
        if let error { throw error }
        guard let temp, (response as? HTTPURLResponse)?.statusCode == 200 else {
          throw URLError(.badServerResponse)
        }
        try FileManager.default.moveItem(at: temp, to: target)
        completion.finish()
      } catch { completion.finish(throwing: error) }
    }
    let monitor = Task {
      while !Task.isCancelled {
        report(task.countOfBytesReceived)
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
      }
    }
    defer { monitor.cancel(); task.cancel() }
    task.resume()
    for try await _ in events {}
    try Task.checkCancellation()
  }
}
