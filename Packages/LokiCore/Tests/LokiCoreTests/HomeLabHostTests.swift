import Foundation
import Synchronization
import Testing
@testable import LokiCore

struct HomeLabHostTests {
  @Test func endpointsAreOptionalForOlderHubs() throws {
    let legacy = Data(#"{"ok":true,"host_name":"Mac","port":4780,"reachable_urls":["http://100.64.0.1:4780"],"online_devices":[],"paired_device_count":0}"#.utf8)
    var status = try JSONDecoder().decode(HomeLabStatus.self, from: legacy)
    #expect(status.endpoints == nil)
    status.endpoints = [.init(url: try #require(status.reachableURLs.first), kind: "tailscale")]
    #expect(try JSONDecoder().decode(HomeLabStatus.self, from: JSONEncoder().encode(status)) == status)
  }

  @Test func sharedConfigurationRoundTrip() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(try HomeLabConfig.load(root: root) == HomeLabConfig())
    var config = HomeLabConfig(enabled: true, preventSleep: true, sharedThreads: [UUID().uuidString: false])
    try config.save(root: root)
    #expect(try HomeLabConfig.load(root: root) == config)
    config.enabled = false
    try config.save(root: root)
    let file = root.appending(path: "config.json")
    let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect(attrs[.posixPermissions] as? Int == 0o600)
    #expect(try JSONDecoder().decode(HomeLabConfig.self, from: Data(contentsOf: file)) == config)
  }

  @Test func assertionIsIdempotentAndReleasedAtDeinit() {
    let events = Mutex<[UInt32]>([])
    var power: HomeLabPowerAssertion? = .init(acquire: {
      events.withLock { $0.append(0) }
      return 7
    }, release: { id in events.withLock { $0.append(id) } })
    #expect(power?.enable() == true)
    #expect(power?.enable() == true)
    power?.disable()
    power?.disable()
    #expect(power?.enable() == true)
    power = nil
    #expect(events.withLock { $0 } == [0, 7, 0, 7])
  }

  @Test func mobileFilesAreBoundedAndTemporary() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let data = Data(#"{"request_id":"r","text":"","attachments":[{"name":"shot.png","mime":"image/png","data_base64":"iVBORw=="}]}"#.utf8)
    let chat = try JSONDecoder().decode(HomeLabChatRequest.self, from: data)
    let items = try #require(chat.attachments)
    let files = try HomeLabAttachment.stage(items, root: root)
    #expect(files.first?.filename == "shot.png")
    #expect(files.first?.isImage == true)
    #expect(files.first?.data == Data([137, 80, 78, 71]))
    for name in ["../shot.png", "..\\shot.png", ".", "..", "/shot.png", "a\0b"] {
      #expect(throws: HomeLabError.self) {
        try HomeLabAttachment.stage([.init(name: name, mime: "image/png", dataBase64: "YQ==")], root: root)
      }
    }
    let big = HomeLabAttachment(name: "a", mime: "audio/wav", dataBase64: String(repeating: "A", count: 1_250_004))
    #expect(throws: HomeLabError.self) { try HomeLabAttachment.stage([big, big], root: root) }
    #expect(throws: HomeLabError.self) { try HomeLabAttachment.stage(Array(repeating: items[0], count: 5), root: root) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "incoming").path).isEmpty)
  }
}

extension HomeLabHostTests {
  @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["LOKI_TEST_HUB_ARCHIVE"] != nil))
  func independentHubStopsAndReopensSamePort() async throws {
    let archive = try #require(ProcessInfo.processInfo.environment["LOKI_TEST_HUB_ARCHIVE"])
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: db.mainContext, controlBridgeBaseDirectory: root)
    defer { store.cancelAll() }
    let port = UInt16.random(in: 49000...59000)
    let config = HomeLabConfig(enabled: true)
    try config.save(root: root)
    var credential: Data?
    for _ in 0..<2 {
      let host = HomeLabHostController(store: store, config: try HomeLabConfig.load(root: root),
        root: root, archive: URL(filePath: archive), port: port)
      host.start()
      for _ in 0..<150 {
        if await host.connected { break }
        try? await Task.sleep(for: .milliseconds(100))
      }
      #expect(await host.connected)
      await host.stop()
      #expect(store.onHomeLabCommit == nil)
      let saved = try Data(contentsOf: root.appending(path: "host.json"))
      if let credential { #expect(saved == credential) }
      credential = saved
    }
  }
}
