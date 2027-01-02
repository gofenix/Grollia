import Foundation

/// Only the weights and byte vocabulary are read at runtime. The config pins the
/// architecture, quantization and prompt constants compiled into the worker.
package struct LocalMLXASRFiles: Sendable {
  static let revision = "313d850181767edf09f00a9c289becca70e58cd0"
  package static let model = "mlx-community/Qwen3-ASR-0.6B-4bit"
  static let assets: [LocalMLXFiles.Asset] = [
    .init(name: "config.json", bytes: 7187, digest: "923618cf5ca452fda0253a6be5c1a17f94a2e4851d3b98beb45848565587bd72"),
    .init(name: "vocab.json", bytes: 2776833, digest: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
    .init(name: "model.safetensors", bytes: 708236945, digest: "70c7e67e588062adce4f10796e47ad42ead51c6671eda61a0987eae38ca95ddf"),
  ]
  package let directory: URL
  package init(directory: URL = URL.applicationSupportDirectory.appending(path: "Grollia/Models/Qwen3-ASR-0.6B")) {
    self.directory = directory
  }

  var installed: Bool {
    Self.assets.allSatisfy { asset in
      let info = try? directory.appending(path: asset.name).resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
      return info?.isRegularFile == true && info?.isSymbolicLink == false && info?.fileSize == Int(asset.bytes)
    }
  }

  package func verify() throws {
    guard installed else { throw LocalMLXError.worker("请先下载 Qwen3-ASR-0.6B 语音模型。") }
    for asset in Self.assets { try asset.verify(directory.appending(path: asset.name)) }
  }

  func remove() throws {
    if FileManager.default.fileExists(atPath: directory.path) {
      try FileManager.default.removeItem(at: directory)
    }
  }

  func install(progress: @escaping @Sendable (Double) -> Void) async throws {
    let manager = FileManager.default
    let stage = directory.deletingLastPathComponent().appending(path: ".asr-" + UUID().uuidString)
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
      let url = URL(string: "https://huggingface.co/\(Self.model)/resolve/\(Self.revision)/\(asset.name)")!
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
    progress(1)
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
