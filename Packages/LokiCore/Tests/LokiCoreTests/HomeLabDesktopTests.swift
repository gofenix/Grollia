import Foundation
import Testing

@testable import LokiCore

@MainActor @Test func homeLabDesktopRejectsUnleasedAndStaleCommands() async throws {
  var statuses = [String]()
  let desktop = HomeLabDesktop(host: "mac", session: "session", authorize: { _ in
    Issue.record("A command must never implicitly grant access")
    return nil
  }, send: { event, body in
    #expect(event == "action.receipt")
    let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    #expect(payload?["device_id"] as? String == "phone")
    #expect(payload?["effect"] as? String == "not_dispatched")
    statuses.append(payload?["status"] as? String ?? "")
  })
  func receive(_ event: String, peer: String = "phone", lease: String = "lease", generation: Int = 1,
               ttl: Double = 180, target: String = "mac") throws {
    let payload: [String: Any] = [
      "session_id": "session", "device_id": target, "type": event, "source_device_id": peer,
      "lease_id": lease, "holder_device_id": peer, "expires_at_ms": Int64(Date().addingTimeInterval(ttl).timeIntervalSince1970 * 1000),
      "action_id": UUID().uuidString, "observation_id": "unseen", "generation": generation,
      "action": ["kind": "ax.click", "node_id": "n1"],
    ]
    desktop.receive(event, data: try JSONSerialization.data(withJSONObject: payload))
  }
  try receive("device.command")
  try receive("lease.granted", ttl: -1)
  try receive("device.command")
  try receive("lease.granted")
  try receive("device.command", peer: "other")
  try receive("device.command", lease: "other")
  try receive("device.command", target: "other")
  try receive("device.command", generation: 99)
  for _ in 0..<100 where statuses.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
  #expect(statuses == ["stale_generation"])
  try receive("device.command")
  for _ in 0..<100 where statuses.count == 1 { try await Task.sleep(for: .milliseconds(2)) }
  #expect(statuses == ["stale_generation", "stale_observation"])
  try receive("device.preempt", target: "phone")
  try receive("device.command")
  try receive("lease.granted")
  try receive("lease.release")
  try receive("device.command")
  try receive("lease.granted")
  desktop.stop(peer: "phone")
  try receive("device.command")
  try await Task.sleep(for: .milliseconds(20))
  #expect(statuses.count == 2)
}

@MainActor @Test func homeLabDesktopFiltersPrivateAndUnusableControls() {
  func action(_ secure: Bool, _ bounds: [Double], _ editable: Bool = true) -> Bool {
    HomeLabDesktop.actionable(.init(
      id: "n1", role: "AXTextField", title: "Field", value: "secret", bounds: bounds,
      clickable: false, editable: editable, focused: false, secureRedacted: secure))
  }
  #expect(action(false, [1, 2, 3, 4]))
  #expect(!action(true, [1, 2, 3, 4]))
  #expect(!action(false, [1, 2, 3, 4], false))
  #expect(!action(false, [1, 2, .infinity, 4]))
  #expect(!action(false, [1, 2, 1, 2]))
  #expect(!action(false, []))
}
