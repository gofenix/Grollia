import Foundation

public protocol HomeLabSocket: Sendable {
  func sendText(_ text: String) async throws
  func receiveText() async throws -> String
  func close()
}

public protocol HomeLabTransport: Sendable {
  func request(_ request: URLRequest) async throws -> Data
  func open(_ url: URL) -> any HomeLabSocket
}

public struct HomeLabURLTransport: HomeLabTransport {
  public init() {}
  public func request(_ request: URLRequest) async throws -> Data {
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw HomeLabError.invalidResponse }
    guard http.statusCode == 200 else { throw HomeLabError.rejected(http.statusCode) }
    return data
  }
  public func open(_ url: URL) -> any HomeLabSocket {
    let task = URLSession.shared.webSocketTask(with: url)
    task.resume()
    return Socket(task: task)
  }

  private struct Socket: HomeLabSocket {
    let task: URLSessionWebSocketTask
    func sendText(_ text: String) async throws { try await task.send(.string(text)) }
    func receiveText() async throws -> String {
      guard case .string(let text) = try await task.receive() else {
        throw HomeLabError.invalidResponse
      }
      return text
    }
    func close() { task.cancel(with: .goingAway, reason: nil) }
  }
}

public actor HomeLabClient {
  private let baseURL: URL
  private let transport: any HomeLabTransport
  private let voiceRelay: HomeLabVoiceRelay?
  private let onSync: @Sendable () async -> Void
  private let onMobileChat: @Sendable (HomeLabChatRequest) async -> Void
  private let onMobileJobControl: @Sendable (HomeLabJobControl) async -> Void
  private let deviceHello: @Sendable () -> Data?
  private let onConnectionLost: @Sendable () async -> Void
  private let onDeviceEvent: @Sendable (String, Data) async -> Void
  private var socket: (any HomeLabSocket)?
  private var reader: Task<Void, Never>?
  private var heartbeat: Task<Void, Never>?
  private var pendingBeat: String?
  private var generation = UUID()
  private var deviceTopic = ""
  private var last: [String: Data] = [:]
  private var snapshot: [HomeLabJobSummary]?
  public private(set) var isConnected = false

  public init(
    baseURL: URL = URL(string: "http://127.0.0.1:4780")!,
    transport: any HomeLabTransport = HomeLabURLTransport(),
    voiceRelay: HomeLabVoiceRelay? = nil,
    onSync: @escaping @Sendable () async -> Void = {},
    onMobileChat: @escaping @Sendable (HomeLabChatRequest) async -> Void = { _ in },
    onMobileJobControl: @escaping @Sendable (HomeLabJobControl) async -> Void = { _ in },
    deviceHello: @escaping @Sendable () -> Data? = { nil },
    onConnectionLost: @escaping @Sendable () async -> Void = {},
    onDeviceEvent: @escaping @Sendable (String, Data) async -> Void = { _, _ in }
  ) {
    self.baseURL = baseURL
    self.transport = transport
    self.voiceRelay = voiceRelay
    self.onSync = onSync
    self.onMobileChat = onMobileChat
    self.onMobileJobControl = onMobileJobControl
    self.deviceHello = deviceHello
    self.onConnectionLost = onConnectionLost
    self.onDeviceEvent = onDeviceEvent
  }

  private func api(_ path: String, token: String? = nil, body: [String: String]? = nil) async throws
    -> Data
  {
    var request = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: 10)
    if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
    if let body {
      request.httpMethod = "POST"
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONEncoder().encode(body)
    }
    return try await transport.request(request)
  }

  public func info() async throws -> HomeLabStatus {
    try JSONDecoder().decode(HomeLabStatus.self, from: await api("api/homelab/info"))
  }

  public func devices(token: String) async throws -> [HomeLabPeerDevice] {
    struct Response: Decodable { let devices: [HomeLabPeerDevice] }
    return try JSONDecoder().decode(Response.self, from: await api("api/devices", token: token))
      .devices
  }

  public func revoke(deviceID: String, token: String) async throws {
    _ = try await api("api/pair/revoke", token: token, body: ["device_id": deviceID])
  }

  /// Register the desktop without opening a mobile pairing window.
  public func registerHost(id: String, name: String) async throws -> HomeLabCredential {
    let data = try await api("api/pair/start", body: [
      "host_device_id": id, "host_device_name": name,
      "device_kind": "mac_desktop", "host_only": "true",
    ])
    return try JSONDecoder().decode(HomeLabCredential.self, from: data)
  }

  public func startPairing(hostID: String, name: String, token: String? = nil) async throws
    -> HomeLabPairInfo
  {
    struct Response: Decodable {
      let pairCode: String
      let expiresAt: String
      enum CodingKeys: String, CodingKey {
        case pairCode = "pair_code"
        case expiresAt = "expires_at"
      }
    }
    let urls = try await info().reachableURLs
    let data = try await api(
      "api/pair/start", token: token,
      body: [
        "host_device_id": hostID, "host_device_name": name, "device_kind": "mac_desktop",
      ])
    let pair = try JSONDecoder().decode(Response.self, from: data)
    let expires = try Date(
      pair.expiresAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    return HomeLabPairInfo(
      pairCode: pair.pairCode,
      qrPayload: urls.first.flatMap {
        HomeLabPairInfo.payload($0, pair.pairCode)
      }, expiresAt: expires, reachableURLs: urls,
      credential: try JSONDecoder().decode(HomeLabCredential.self, from: data))
  }

  public func connect(_ credential: HomeLabCredential) async throws {
    await disconnect()
    deviceTopic = "device:session:" + credential.sessionID
    let id = generation
    do { try await join(credential, id: id) } catch {
      if generation == id { await disconnect() }
      throw error
    }
  }

  private func join(_ credential: HomeLabCredential, id: UUID) async throws {
    guard generation == id else { throw CancellationError() }
    guard var parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
      throw HomeLabError.invalidResponse
    }
    parts.scheme = parts.scheme == "https" ? "wss" : "ws"
    parts.path = "/socket/websocket"
    parts.queryItems = [
      .init(name: "vsn", value: "2.0.0"), .init(name: "token", value: credential.deviceToken),
    ]
    guard let url = parts.url else { throw HomeLabError.invalidResponse }
    let ws = transport.open(url)
    socket = ws
    let timeout = Task {
      do {
        try await Task.sleep(for: .seconds(10))
        ws.close()
      } catch {}
    }
    defer { timeout.cancel() }
    for topic in [deviceTopic, "homelab:main"] {
      let ref = topic == deviceTopic ? "1" : "2"
      try await send("phx_join", topic: topic, ref: ref)
      let frame = try Frame(await ws.receiveText())
      guard generation == id, frame.topic == topic, frame.ref == ref, frame.event == "phx_reply",
        frame.success
      else { throw HomeLabError.invalidResponse }
    }
    if let hello = deviceHello() {
      try await send("device.hello", topic: deviceTopic, data: hello)
      guard generation == id else { throw HomeLabError.disconnected }
    }
    isConnected = true
    pendingBeat = nil
    last.removeAll()
    heartbeat = Task { [weak self] in
      do {
        while !Task.isCancelled {
          try await Task.sleep(for: .seconds(20))
          try await self?.beat(id)
        }
      } catch { if !Task.isCancelled { ws.close() } }
    }
    reader = Task { [weak self] in
      do {
        while !Task.isCancelled {
          let frame = try Frame(await ws.receiveText())
          try await self?.handle(frame, id: id)
        }
      } catch {
        if !Task.isCancelled {
          await self?.onConnectionLost()
          await self?.scheduleReconnect(credential, id: id, delay: 1)
        }
      }
    }
    if let snapshot { try await publishJobsSnapshot(snapshot) }
    await onSync()
  }

  private func beat(_ id: UUID) async throws {
    guard id == generation, pendingBeat == nil else { throw HomeLabError.disconnected }
    let ref = UUID().uuidString
    pendingBeat = ref
    try await send("heartbeat", topic: "phoenix", ref: ref)
  }

  private func scheduleReconnect(_ credential: HomeLabCredential, id: UUID, delay: Int) async {
    guard generation == id else { return }
    isConnected = false
    heartbeat?.cancel()
    socket?.close()
    await voiceRelay?.disconnect()
    guard generation == id else { return }
    reader = Task { [weak self] in
      do {
        try await Task.sleep(for: .seconds(delay))
        try await self?.join(credential, id: id)
      } catch {
        if !Task.isCancelled {
          await self?.scheduleReconnect(credential, id: id, delay: min(30, delay * 2))
        }
      }
    }
  }

  public func disconnect() async {
    generation = UUID()
    reader?.cancel()
    heartbeat?.cancel()
    socket?.close()
    socket = nil
    snapshot = nil
    isConnected = false
    await voiceRelay?.disconnect()
  }

  deinit {
    if let voiceRelay { Task { await voiceRelay.disconnect() } }
    reader?.cancel()
    heartbeat?.cancel()
    socket?.close()
  }

  private struct Frame: Sendable {
    let topic: String
    let event: String
    let ref: String?
    let join: String?
    let payload: Data
    let success: Bool
    init(_ text: String) throws {
      guard let f = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any], f.count == 5,
        let topic = f[2] as? String, let event = f[3] as? String, let body = f[4] as? [String: Any]
      else {
        throw HomeLabError.invalidResponse
      }
      self.topic = topic
      self.event = event
      ref = f[1] as? String
      join = f[0] as? String
      payload = try JSONSerialization.data(withJSONObject: body)
      success = body["status"] as? String == "ok"
    }
  }

  private func handle(_ frame: Frame, id: UUID) async throws {
    guard id == generation else { return }
    if frame.topic == "phoenix" {
      if frame.ref == pendingBeat && frame.success { pendingBeat = nil }
      return
    }
    guard frame.topic == deviceTopic || frame.topic == "homelab:main",
      frame.join == (frame.topic == deviceTopic ? "1" : "2")
    else { return }
    if ["phx_error", "phx_close"].contains(frame.event) { throw HomeLabError.disconnected }
    if frame.topic == deviceTopic {
      await onDeviceEvent(frame.event, frame.payload)
    } else if frame.event.hasPrefix("voice.") {
      if let voiceRelay {
        await voiceRelay.receive(frame.event, data: frame.payload) { [weak self] event, data in
          try await self?.sendVoice(event, data: data, id: id)
        }
      } else if let body = try? JSONSerialization.jsonObject(with: frame.payload) as? JSONMap {
        if frame.event == "voice.start", let session = body["voice_session_id"] as? String {
          try? await publishSync("voice.state", payload: ["voice_session_id": session, "phase": "error"])
        } else if frame.event == "voice.transcribe_commit", let request = body["request_id"] as? String {
          try? await publishSync("voice.transcript", payload: [
            "request_id": request, "text": "", "error": "Transcription unavailable"
          ])
        }
      }
    } else if frame.event == "sync.request" {
      await onSync()
    } else if frame.event == "chat.send" {
      // A malformed optional field on one mobile request must not tear down
      // the host connection for every other paired device.
      guard let chat = try? JSONDecoder().decode(HomeLabChatRequest.self, from: frame.payload)
      else { return }
      Task { await onMobileChat(chat) }
    } else if frame.event == "jobs.control" {
      let control = try JSONDecoder().decode(HomeLabJobControl.self, from: frame.payload)
      Task { await onMobileJobControl(control) }
    }
  }

  private func sendVoice(_ event: String, data: Data, id: UUID) async throws {
    guard generation == id, isConnected else { throw HomeLabError.disconnected }
    try await send(event, topic: "homelab:main", data: data)
  }

  private func send(
    _ event: String, topic: String, ref: String = UUID().uuidString, data: Data = Data("{}".utf8)
  ) async throws {
    guard let socket else { throw HomeLabError.disconnected }
    let join: Any = topic == "phoenix" ? NSNull() as Any : (topic == deviceTopic ? "1" : "2")
    let frame: [Any] = [join, ref, topic, event, try JSONSerialization.jsonObject(with: data)]
    let text = String(decoding: try JSONSerialization.data(withJSONObject: frame), as: UTF8.self)
    try await socket.sendText(text)
  }

  public func sendDeviceEvent(_ event: String, envelope: Data) async throws {
    guard isConnected else { throw HomeLabError.disconnected }
    try await send(event, topic: deviceTopic, data: envelope)
  }

  private func publish(_ event: String, _ value: some Encodable & Sendable) async throws {
    guard isConnected else { throw HomeLabError.disconnected }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(value)
    guard last[event] != data else { return }
    last[event] = data
    let id = generation
    do { try await send(event, topic: "homelab:main", data: data) } catch {
      if generation == id, last[event] == data { last[event] = nil }
      throw error
    }
  }

  public func publishSync(_ event: String, payload: some Encodable & Sendable) async throws {
    guard isConnected else { throw HomeLabError.disconnected }
    try await send(event, topic: "homelab:main", data: JSONEncoder().encode(payload))
  }

  public func publishJobsSnapshot(_ jobs: [HomeLabJobSummary]) async throws {
    snapshot = jobs
    try await publish("jobs.snapshot", ["jobs": jobs])
  }
  public func publishJobEvent(_ job: HomeLabJobSummary) async throws {
    try await publish("jobs.event", job)
  }
  /// Send cumulative text so repeated tokens are preserved while unchanged renders are suppressed.
  public func publishChatDelta(_ chat: HomeLabChatRequest) async throws {
    try await publish("chat.delta", chat)
  }
  public func publishChatFinal(_ chat: HomeLabChatRequest) async throws {
    let final = HomeLabChatRequest(requestID: chat.requestID, text: chat.text,
      threadID: chat.threadID, local: chat.local, botName: chat.botName,
      preview: chat.preview ?? String(chat.text.prefix(100)))
    try await publish("chat.final", final)
  }
}
