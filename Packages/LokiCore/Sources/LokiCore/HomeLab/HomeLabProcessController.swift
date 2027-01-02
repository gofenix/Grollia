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
