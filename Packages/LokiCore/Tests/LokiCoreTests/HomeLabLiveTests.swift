import Foundation
import SwiftData
import Testing

@testable import LokiCore

private typealias Object = [String: Any]

private actor LiveMailbox {
  var messages: [(String, Data)] = []
  func put(_ event: String, _ body: Data) { messages.append((event, body)) }
  func next(_ event: String) async throws -> Data {
    for _ in 0..<1000 {
      if let i = messages.firstIndex(where: { $0.0 == event }) { return messages.remove(at: i).1 }
      try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Missing \(event), buffered \(messages.map { $0.0 })")
    throw HomeLabError.unavailable
  }
}

// Keep the wire path real while making recognition deterministic on Macs without MLX models.
private struct WireASR: LocalPCMTranscriber {
  let isAvailable = true
  func transcribe(pcm16: Data, sampleRate: Int) async -> String {
    #expect(sampleRate == 16000)
    #expect(pcm16 == Data(repeating: 1, count: 32000) + Data([2, 3]))
    return "你好"
  }
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["LOKI_E2E_DIR"] != nil))
func liveDuplex() async throws {
  let env = ProcessInfo.processInfo.environment
  let root = URL(fileURLWithPath: try #require(env["LOKI_E2E_DIR"]))
  let mailbox = LiveMailbox()
  let db = try Persistence.makeContainer(inMemory: true)
  let store = SessionStore(context: db.mainContext)
  defer { store.cancelAll() }
  let agent = Agent(name: "Wire", runtime: .pi)
  db.mainContext.insert(agent)
  let thread = try #require(store.homeThread(for: agent))
  let relay = HomeLabVoiceRelay(store: store, authorize: { $0 == thread.id },
    configuration: { .init(provider: .localSpeech) }, transcriber: { WireASR() },
    factory: { _ in LocalSpeechDuplexBackend(transcriber: WireASR()) })
  let client = HomeLabClient(
    baseURL: try #require(URL(string: env["LOKI_E2E_URL"] ?? "")),
    voiceRelay: relay,
    onMobileChat: { await mailbox.put("chat", try! JSONEncoder().encode($0)) },
    onMobileJobControl: { await mailbox.put("control", try! JSONEncoder().encode($0)) },
    onDeviceEvent: { await mailbox.put($0, $1) })
  let pair = try await client.startPairing(hostID: "mac", name: "Mac")
  try await client.connect(pair.credential)
  func fixture(_ name: String) throws -> Object {
    let repo = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in
      url.deletingLastPathComponent()
    }
    return try JSONSerialization.jsonObject(
      with: Data(contentsOf: repo.appendingPathComponent("protocol/fixtures/\(name).json")))
      as! Object
  }
  func send(_ event: String, _ data: Object = [:], to target: String = "android") async throws {
    var body = data
    body.merge([
      "v": 1, "type": event, "source_device_id": "mac", "session_id": pair.credential.sessionID,
      "device_id": target, "message_id": UUID().uuidString, "connection_epoch": 1,
    ]) { _, new in new }
    try await client.sendDeviceEvent(event, envelope: JSONSerialization.data(withJSONObject: body))
  }
  func next(_ event: String) async throws -> Object {
    let data = try await mailbox.next(event)
    return try JSONSerialization.jsonObject(with: data) as! Object
  }
  func wait(_ file: String) async throws {
    for _ in 0..<1000 {
      if FileManager.default.fileExists(atPath: root.appendingPathComponent(file).path) { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    throw HomeLabError.unavailable
  }
  try await send("device.hello", fixture("device_hello_mac"), to: "mac")
  try await client.publishJobsSnapshot([])
  try thread.id.uuidString.write(to: root.appendingPathComponent("thread"), atomically: true, encoding: .utf8)
  try pair.pairCode.write(
    to: root.appendingPathComponent("code"), atomically: true, encoding: .utf8)
  let chat = try await next("chat")
  #expect(chat["text"] as? String == "hello")
  try await client.publishChatDelta(.init(requestID: "r", text: "hi"))
  try await client.publishChatFinal(.init(requestID: "r", text: "hi!"))
  let control = try await next("control")
  #expect(control["action"] as? String == "pause")
  try await client.publishJobEvent(.init(jobID: "job", title: "test", status: "paused"))
  try await wait("ready")
  try await send("lease.acquire")
  let lease = try await next("lease.granted")
  for (index, label) in ["Input", "Next", "确认支付"].enumerated() {
    try await send("observation.request")
    let view = try await next("observation.snapshot")
    let nodes = view["nodes"] as! [Object]
    let node = try #require(nodes.first { ($0["label"] as? String)?.contains(label) == true })
    var action: Object = ["kind": index == 0 ? "ax.set_text" : "ax.click", "node_id": node["id"]!]
    if index == 0 { action["text"] = "你好世界🚀" }
    try await send(
      "device.command",
      [
        "action": action, "action_id": UUID().uuidString,
        "lease_id": lease["lease_id"]!, "generation": view["generation"]!,
        "observation_id": view["observation_id"]!,
      ])
    let receipt = try await next("action.receipt")
    #expect(receipt["status"] as? String == (index == 2 ? "confirmation_required" : "executed"))
  }
  let stale = try await next("action.receipt")
  #expect(stale["status"] as? String == "stale_observation")
  for label in ["OK", "发送"] {
    if label == "发送" {
      try await wait("clicked")
      try Data().write(to: root.appendingPathComponent("sensitive"))
    }
    _ = try await next("observation.request")
    var snapshot = try fixture("observation_snapshot")
    snapshot["nodes"] = [["id": "submit", "role": "button", "label": label, "enabled": true]]
    try await send("observation.snapshot", snapshot)
    let command = try await next("device.command")
    #expect((command["action"] as? Object)?["node_id"] as? String == "submit")
    for status in label == "OK" ? ["executed"] : ["confirmation_required", "cancelled"] {
      try await send(
        "action.receipt",
        [
          "action_id": command["action_id"]!, "generation": 7, "status": status,
          "effect": status == "executed" ? "dispatched" : "not_dispatched",
        ])
    }
  }
  try await wait("takeover")
  try await send("device.preempt", fixture("device_preempt_human_takeover"), to: "mac")
  let delayed = try await next("device.command")
  #expect(delayed["generation"] as? Int == 7)
  try await send(
    "action.receipt",
    [
      "action_id": delayed["action_id"]!, "generation": 8,
      "status": "stale_generation", "effect": "not_dispatched",
    ])
  try await wait("done")
  await client.disconnect()
}
