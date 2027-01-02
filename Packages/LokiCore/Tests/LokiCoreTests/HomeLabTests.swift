import Foundation
import Synchronization
import Testing

@testable import LokiCore

private final class FakeHub: HomeLabTransport, HomeLabSocket {
  let calls = Mutex<[String]>([])
  let frames = AsyncStream<String>.makeStream()
  func request(_ request: URLRequest) async throws -> Data {
    let path = request.url!.path
    calls.withLock { $0.append(path) }
    switch path {
    case "/api/homelab/info":
      return Data(
        #"{"ok":true,"port":4780,"host_name":"Mac","paired_device_count":0,"online_devices":[],"reachable_urls":["http://10.0.0.2:4780"]}"#
          .utf8)
    case "/api/pair/start":
      return Data(
        #"{"pair_code":"001234","session_id":"s","device_token":"secret","expires_at":"2027-01-01T00:00:00.123Z"}"#
          .utf8)
    default:
      #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
      return Data(#"{"devices":[],"revoked":true}"#.utf8)
    }
  }
  func open(_ url: URL) -> any HomeLabSocket {
    #expect(url.scheme == "ws")
    return self
  }
  func sendText(_ text: String) async throws {
    let f = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [Any]
    let event = f[3] as! String
    calls.withLock { $0.append(event) }
    if event == "phx_join" {
      let reply: [Any] = [f[0], f[1], f[2], "phx_reply", ["status": "ok"]]
      frames.continuation.yield(
        String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self))
    }
  }
  func receiveText() async throws -> String {
    for await text in frames.stream { return text }
    throw HomeLabError.disconnected
  }
  func close() { frames.continuation.finish() }
}

@Test func homeLabIdlePairAndDiff() async throws {
  let fake = FakeHub()
  let client = HomeLabClient(transport: fake)
  let controller = HomeLabProcessController(directory: URL(fileURLWithPath: "/invalid"))
  #expect(await !controller.isRunning)
  #expect(fake.calls.withLock { $0.isEmpty })
  let pair = try await client.startPairing(hostID: "mac", name: "Mac")
  let qr = try #require(pair.qrPayload)
  #expect(qr.scheme == "loki")
  #expect(qr.host == "pair")
  #expect(!qr.absoluteString.contains("secret"))
  #expect(
    URLComponents(url: qr, resolvingAgainstBaseURL: false)?.queryItems?.last?.value == "001234")
  try await client.connect(pair.credential)
  for _ in 0..<2 {
    try await client.publishJobsSnapshot([])
    try await client.publishChatDelta(.init(requestID: "r", text: "hi"))
    try await client.publishChatFinal(.init(requestID: "r", text: "hi"))
  }
  try await client.publishJobsSnapshot([.init(jobID: "1", title: "Build", status: "done")])
  _ = try await client.devices(token: "secret")
  try await client.revoke(deviceID: "phone", token: "secret")
  await client.disconnect()
  let calls = fake.calls.withLock { $0 }
  #expect(
    calls == [
      "/api/homelab/info", "/api/pair/start", "phx_join", "phx_join", "jobs.snapshot", "chat.delta",
      "chat.final", "jobs.snapshot", "/api/devices", "/api/pair/revoke",
    ])
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["LOKI_TEST_HUB_PROCESS"] != nil))
func homeLabProcessRestart() async throws {
  let root = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in
    url.deletingLastPathComponent()
  }
  let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: temp) }
  let port = UInt16.random(in: 49000...59000)
  let process = HomeLabProcessController(
    directory: root.appendingPathComponent("loki-hub"), port: port,
    statePath: temp.appendingPathComponent("state.json"))
  let client = HomeLabClient(baseURL: URL(string: "http://127.0.0.1:\(port)")!)
  do {
    try await process.start()
    let pair = try await client.startPairing(hostID: "mac", name: "Mac")
    try await client.connect(pair.credential)
    await process.stop()
    #expect(await !process.isRunning)
    try await process.start()
    let devices = try await client.devices(token: pair.credential.deviceToken)
    #expect(devices.map(\.deviceID) == ["mac"])
    for _ in 0..<100 {
      if await client.isConnected { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    #expect(await client.isConnected)
  } catch {
    await client.disconnect()
    await process.stop()
    throw error
  }
  await client.disconnect()
  await process.stop()
  #expect(await !process.isRunning)
}
