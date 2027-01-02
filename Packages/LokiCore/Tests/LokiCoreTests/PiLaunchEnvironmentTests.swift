import Foundation
import Testing

@testable import LokiCore

@Test func piFinderLaunchPreservesControlBridgeAndFindsInterpreters() {
  let env = ["PATH": "/tmp/loki-ctl:/usr/bin:/bin", "LANG": "en_US.UTF-8"]
  let binary = "/Users/example/.local/bin/pi"
  let result = RuntimeDiscovery.launchEnvironment(.pi, binary: binary, base: env)
  #expect(result["PATH"] == "/tmp/loki-ctl:/usr/bin:/bin:/Users/example/.local/bin:/opt/homebrew/bin:/usr/local/bin")
  #expect(result["LANG"] == env["LANG"])
  #expect(RuntimeDiscovery.launchEnvironment(.pi, binary: binary, base: result) == result)
  #expect(RuntimeDiscovery.launchEnvironment(.claude, binary: binary, base: env) == env)
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["LOKI_LIVE_PI_MODEL"] != nil))
func livePiFinderLaunch() async throws {
  let binary = try #require(RuntimeDiscovery.find(.pi))
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  let stream = StreamAdapter(runtime: .pi)
  defer {
    stream.cancel()
    try? FileManager.default.removeItem(at: root)
  }
  stream.model = try #require(ProcessInfo.processInfo.environment["LOKI_LIVE_PI_MODEL"])
  stream.piDirectory = root
  stream.environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
  stream.extraEnvironment["PATH"] = root.path + ":/usr/bin:/bin:/usr/sbin:/sbin"
  var response = ""
  var done = false
  try stream.start(binary: binary, directory: root.path, sessionID: nil,
    prompt: "Without using tools, what is 238 plus 517? Answer only with the number.",
    images: [], session: { _ in }, emit: { event in
      switch event {
      case .text(let value): response += value
      case .error(let message): Issue.record(Comment(rawValue: message)); done = true
      case .done: done = true
      default: break
      }
    })
  for _ in 0..<900 where !done { try await Task.sleep(for: .milliseconds(100)) }
  #expect(done)
  #expect(response.trimmingCharacters(in: .whitespacesAndNewlines) == "755")
}
