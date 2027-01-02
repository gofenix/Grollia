import CryptoKit
import Darwin
import Foundation

/// No work is scheduled until start(). The caller owns the enable/disable preference.
public actor HomeLabProcessController {
  public let port: UInt16
  private let directory: URL
  private let statePath: URL?
  private var process: Process?
  private var lifecycle = 0

  public init(directory: URL, port: UInt16 = 4780, statePath: URL? = nil) {
    self.directory = directory
    self.port = port
    self.statePath = statePath
  }

  public var isRunning: Bool { process?.isRunning == true }

  public func start() async throws {
    guard !isRunning else { return }
    let attempt = lifecycle
    if await healthy() { throw HomeLabError.portInUse }
    try Task.checkCancellation()
    guard lifecycle == attempt else { throw CancellationError() }
    guard !isRunning else { return }
    let child = Process()
    child.currentDirectoryURL = directory
    let release = directory.appendingPathComponent("bin/loki_hub")
    if FileManager.default.isExecutableFile(atPath: release.path) {
      child.executableURL = release
      child.arguments = ["start"]
    } else {
      child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
      child.arguments = ["mix", "phx.server"]
    }
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
    env["RELEASE_DISTRIBUTION"] = "none"
    env["ERL_FLAGS"] = "+S 2:2 +sbwt none +sbwtdcpu none +sbwtdio none"
    env["PORT"] = String(port)
    env["MIX_ENV"] = "dev"
    if let statePath { env["LOKI_HUB_STATE_PATH"] = statePath.path }
    child.environment = env
    child.standardInput = FileHandle.nullDevice
    try child.run()
    process = child
    do {
      for _ in 0..<120 {
        try Task.checkCancellation()
        guard child.isRunning else { break }
        let attempt = lifecycle
        if await healthy(), lifecycle == attempt, child.isRunning, process === child { return }
        try await Task.sleep(for: .milliseconds(200))
      }
      throw HomeLabError.unavailable
    } catch {
      if process === child { await stop() }
      throw error
    }
  }

  private func healthy() async -> Bool {
    let url = URL(string: "http://127.0.0.1:\(port)/healthz")!
    guard
      let (data, response) = try? await URLSession.shared.data(
        for: URLRequest(url: url, timeoutInterval: 0.5)),
      (response as? HTTPURLResponse)?.statusCode == 200
    else { return false }
    struct Health: Decodable { let ok: Bool }
    return (try? JSONDecoder().decode(Health.self, from: data).ok) == true
  }

  public func stop() async {
    lifecycle += 1
    guard let child = process else { return }
    await Task.detached {
      if child.isRunning { child.terminate() }
      for _ in 0..<50 where child.isRunning {
        try? await Task.sleep(for: .milliseconds(100))
      }
      if child.isRunning { kill(child.processIdentifier, SIGKILL) }
      child.waitUntilExit()
    }.value
    if process === child { process = nil }
  }

  deinit {
    if let process, process.isRunning { process.terminate() }
  }
}

public actor HomeLabArchiveCache {
  private static let shared = HomeLabArchiveCache()

  public nonisolated(nonsending) static func extractedDirectory(for archive: URL,
    root: URL = HomeLabConfig.root) async throws -> URL {
    let base = root.appending(path: "runtime")
    let stamp = try identity(archive)
    if let cached = cachedDirectory(base, stamp: stamp) { return cached }
    return try await shared.extract(archive, under: base)
  }

  // The bundled archive is immutable. A replacement or in-place update changes
  // its file identity or ctime, so a new process can reuse the previous digest.
  private static func identity(_ archive: URL) throws -> Data {
    var info = stat()
    guard stat(archive.path, &info) == 0 else { throw HomeLabError.unavailable }
    let change = info.st_ctimespec
    return Data("\(info.st_dev):\(info.st_ino):\(info.st_size):\(change.tv_sec):\(change.tv_nsec)".utf8)
  }

  private static func cachedDirectory(_ root: URL, stamp: Data) -> URL? {
    guard let index = try? Data(contentsOf: root.appending(path: ".current")),
      index.count == stamp.count + 16, index.starts(with: stamp) else { return nil }
    let hash = String(decoding: index.suffix(16), as: UTF8.self)
    guard hash.allSatisfy(\.isHexDigit) else { return nil }
    let directory = root.appending(path: hash)
    return access(directory.appending(path: ".ready").path, F_OK) == 0 ? directory : nil
  }

  private func extract(_ archive: URL, under root: URL) throws -> URL {
    let fm = FileManager.default
    let stamp = try Self.identity(archive)
    let data = try Data(contentsOf: archive, options: .mappedIfSafe)
    let hash = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    let destination = root.appending(path: hash)
    let marker = destination.appending(path: ".ready")

    let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
    try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: permissions)
    // The login item and desktop app can both observe a miss during handover.
    let lock = open(root.appending(path: ".lock").path, O_CREAT | O_RDWR, 0o600)
    guard lock >= 0 else { throw HomeLabError.unavailable }
    defer { close(lock) }
    guard flock(lock, LOCK_EX) == 0 else { throw HomeLabError.unavailable }
    if let cached = Self.cachedDirectory(root, stamp: stamp) { return cached }
    let index = stamp + Data(hash.utf8)
    let current = root.appending(path: ".current")
    if fm.fileExists(atPath: marker.path) {
      try index.write(to: current, options: .atomic)
      return destination
    }
    let staging = root.appending(path: "." + UUID().uuidString)
    try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: permissions)
    defer { try? fm.removeItem(at: staging) }
    let tar = Process()
    tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    tar.arguments = ["-xzf", archive.path, "-C", staging.path]
    try tar.run()
    tar.waitUntilExit()
    guard tar.terminationStatus == 0 else { throw HomeLabError.unavailable }
    guard try Self.identity(archive) == stamp else { throw HomeLabError.unavailable }
    try Data().write(to: staging.appending(path: ".ready"))
    if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
    try fm.moveItem(at: staging, to: destination)
    try index.write(to: current, options: .atomic)
    for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
      where name != hash && name.count == 16 && name.allSatisfy(\.isHexDigit) {
      let old = root.appending(path: name)
      if fm.fileExists(atPath: old.appending(path: ".ready").path) { try? fm.removeItem(at: old) }
    }
    return destination
  }
}
