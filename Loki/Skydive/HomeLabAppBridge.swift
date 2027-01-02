import AppKit
import LokiCore

@MainActor final class HomeLabAppBridge {
  let model = HomeLabViewModel()
  private weak var store: SessionStore?
  private var threadID: UUID?
  private var process: HomeLabProcessController?
  private var runtime: URL?
  private var desktop: HomeLabDesktop?
  private var client: HomeLabClient?
  private var credential: HomeLabCredential?
  private var lifecycle: Task<Void, Never>?
  private var monitor: Task<Void, Never>?
  private var generation = UUID()
  private let preference = "homeLab.enabled"
  private nonisolated static let hostID = "loki-mac"

  var needsShutdown: Bool { lifecycle != nil || process != nil }

  init() {
    model.onToggleEnabled = { [weak self] in self?.setEnabled($0) }
    model.onStartPairing = { [weak self] in self?.perform { try await $0.pair() } }
    model.onRefresh = { [weak self] in self?.perform { try await $0.refresh() } }
    model.onRevokePeer = { [weak self] id in self?.perform { try await $0.revoke(id) } }
    model.onEmergencyStopPeer = { [weak self] id in self?.perform { try await $0.preempt(id) } }
    if UserDefaults.standard.bool(forKey: preference) { setEnabled(true) }
  }

  func bind(_ store: SessionStore?, threadID: UUID?) {
    self.store = store
    self.threadID = threadID
  }

  private func setEnabled(_ enabled: Bool) {
    model.enabled = enabled
    UserDefaults.standard.set(enabled, forKey: preference)
    generation = UUID()
    let id = generation
    let prior = lifecycle
    prior?.cancel()
    monitor?.cancel()
    model.state = enabled ? .starting : .stopped
    model.errorMessage = nil
    clearPair()
    model.peers = []
    lifecycle = Task {
      await prior?.value
      await stop()
      guard generation == id else { return }
      defer { if generation == id { lifecycle = nil } }
      guard enabled else { return }
      do {
        try await start(id)
      } catch {
        await stop()
        guard generation == id else { return }
        model.enabled = false
        UserDefaults.standard.set(false, forKey: preference)
        model.state = .error("无法启动本机中枢，请检查端口 4780。\(error.localizedDescription)")
      }
    }
  }

  func shutdown() async {
    generation = UUID()
    lifecycle?.cancel()
    await lifecycle?.value
    await stop()
  }

  private func stop() async {
    monitor?.cancel()
    monitor = nil
    desktop?.stop()
    desktop = nil
    await client?.disconnect()
    client = nil
    credential = nil
    await process?.stop()
    process = nil
    if let runtime { try? FileManager.default.removeItem(at: runtime) }
    runtime = nil
  }

  private nonisolated static func unpack(_ archive: URL, to directory: URL) async throws {
    try await Task.detached {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      let tar = Process()
      tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
      tar.arguments = ["-xzf", archive.path, "-C", directory.path]
      try tar.run()
      tar.waitUntilExit()
      guard tar.terminationStatus == 0 else { throw HomeLabError.unavailable }
    }.value
  }

  private func start(_ id: UUID) async throws {
    guard let archive = Bundle.main.url(forResource: "loki-hub", withExtension: "tar.gz")
    else { throw HomeLabError.unavailable }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    runtime = directory
    try await Self.unpack(archive, to: directory)
    try Task.checkCancellation()
    let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      ".loki/homelab")
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let controller = HomeLabProcessController(
      directory: directory, statePath: root.appendingPathComponent("state.json"))
    process = controller
    try await controller.start()
    let bootstrap = HomeLabClient()
    let info = try await bootstrap.info()
    let file = root.appendingPathComponent("host.json")
    let host: HomeLabCredential
    if FileManager.default.fileExists(atPath: file.path) {
      host = try JSONDecoder().decode(HomeLabCredential.self, from: Data(contentsOf: file))
    } else {
      host = try await bootstrap.registerHost(id: Self.hostID, name: info.hostName)
      guard
        FileManager.default.createFile(
          atPath: file.path, contents: try JSONEncoder().encode(host),
          attributes: [.posixPermissions: 0o600])
      else { throw HomeLabError.unavailable }
    }
    try Task.checkCancellation()
    credential = host
    let desktop = HomeLabDesktop(
      host: Self.hostID, session: host.sessionID,
      authorize: { [weak self] peer in
        guard let self, self.generation == id else { return nil }
        return await self.approveDesktop(peer)
      },
      send: { [weak self] event, data in
        guard let self, self.generation == id else { return }
        try? await self.client?.sendDeviceEvent(event, envelope: data)
      })
    self.desktop = desktop
    let socket = HomeLabClient(
      onMobileChat: { [weak self] request in
        await self?.chat(request, id: id)
      },
      onMobileJobControl: { [weak self] command in
        await self?.control(command, id: id)
      },
      deviceHello: {
        try? Self.envelope(host, target: Self.hostID, hello: true)
      },
      onConnectionLost: { await desktop.stop() },
      onDeviceEvent: { event, data in
        // A user's touch on Android stops control of the phone, not its control of the Mac.
        if event == "device.preempt",
          let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          message["device_id"] as? String != Self.hostID,
          let reason = message["reason"] as? String,
          !["connection_lost", "permission_revoked", "explicit_stop"].contains(reason) { return }
        await desktop.receive(event, data: data)
      })
    client = socket
    try await socket.connect(host)
    try await refresh()
    try Task.checkCancellation()
    monitor = Task { [weak self] in
      var ticks = 0
      while !Task.isCancelled {
        await self?.publishJobs()
        ticks += 1
        if ticks.isMultiple(of: 5) { try? await self?.refresh() }
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }

  private func perform(_ action: @escaping @MainActor (HomeLabAppBridge) async throws -> Void) {
    guard model.enabled, case .running = model.state else { return }
    let id = generation
    Task {
      guard id == generation else { return }
      model.errorMessage = nil
      do { try await action(self) } catch {
        if id == generation { model.errorMessage = error.localizedDescription }
      }
    }
  }

  private func approveDesktop(_ peer: String) async -> NSRunningApplication? {
    guard let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
      window.attachedSheet == nil, !Task.isCancelled else { return nil }
    let apps = NSWorkspace.shared.runningApplications.filter {
      $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
    }.sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    guard !apps.isEmpty else { return nil }
    let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 28), pullsDown: false)
    for app in apps {
      menu.addItem(withTitle: "\(app.localizedName ?? "App") · \(app.processIdentifier)")
    }
    let alert = NSAlert()
    let name = model.peers.first { $0.id == peer }?.name ?? "Android"
    alert.messageText = "允许“\(name)”控制一个应用？"
    alert.informativeText = "设备 \(peer.prefix(8)) 可读取所选应用的控件、点击和输入文字。授权最长 30 秒，移动鼠标或按键即可停止。"
    alert.accessoryView = menu
    alert.addButton(withTitle: "取消")
    alert.addButton(withTitle: "允许")
    let sheet = alert.window
    let response = await withTaskCancellationHandler {
      await alert.beginSheetModal(for: window)
    } onCancel: {
      Task { @MainActor in sheet.sheetParent?.endSheet(sheet, returnCode: .cancel) }
    }
    guard !Task.isCancelled, response == .alertSecondButtonReturn,
      apps.indices.contains(menu.indexOfSelectedItem) else { return nil }
    return apps[menu.indexOfSelectedItem]
  }

  private func refresh() async throws {
    guard let client, let credential else { return }
    let info = try await client.info()
    let devices = try await client.devices(token: credential.deviceToken)
    guard client === self.client, model.enabled, !Task.isCancelled else { return }
    let state = HomeLabState.running(urls: info.reachableURLs.map(\.absoluteString))
    if state != model.state { model.state = state }
    let peers = devices.filter { $0.deviceKind == "android_phone" }.map {
      HomeLabPeerItem(
        id: $0.deviceID, name: $0.deviceName, kind: $0.deviceKind,
        online: $0.online == true, capabilities: [])
    }
    if peers != model.peers { model.peers = peers }
    if let expiry = model.pairExpiresAt, expiry <= Date() { clearPair() }
  }

  private func clearPair() {
    model.pairCode = nil
    model.pairQRPayload = nil
    model.pairExpiresAt = nil
  }

  private func pair() async throws {
    guard let client, let credential else { return }
    let invite = try await client.startPairing(
      hostID: Self.hostID, name: "Loki", token: credential.deviceToken)
    guard client === self.client, model.enabled else { return }
    model.pairCode = invite.pairCode
    model.pairQRPayload = invite.qrPayload?.absoluteString
    model.pairExpiresAt = invite.expiresAt
  }

  private func revoke(_ peer: String) async throws {
    guard let client, let credential else { return }
    desktop?.stop(peer: peer)
    try await client.revoke(deviceID: peer, token: credential.deviceToken)
    try await refresh()
  }

  private nonisolated static func envelope(_ host: HomeLabCredential, target: String, hello: Bool)
    throws -> Data
  {
    var message: [String: Any] = [
      "v": 1, "type": hello ? "device.hello" : "device.preempt",
      "session_id": host.sessionID, "message_id": UUID().uuidString,
      "source_device_id": hostID, "device_id": target, "generation": 0,
    ]
    if hello {
      message["device_kind"] = "mac_desktop"
      message["connection_epoch"] = Int(Date().timeIntervalSince1970 * 1000)
      message["capabilities"] =
        ["actions": ["ax.click", "ax.set_text"], "frames": false, "accessibility": AXIsProcessTrusted()] as [String: Any]
      message["name"] = Host.current().localizedName ?? "Mac"
      let display = CGMainDisplayID()
      message["display"] = [
        "display_epoch": 0, "width": max(1, CGDisplayPixelsWide(display)),
        "height": max(1, CGDisplayPixelsHigh(display)), "scale": 1,
      ]
    } else {
      message["reason"] = "explicit_stop"
      message["released_inputs"] = [String]()
    }
    return try JSONSerialization.data(withJSONObject: message)
  }

  private func preempt(_ peer: String) async throws {
    guard let client, let credential else { return }
    desktop?.stop(peer: peer)
    try await client.sendDeviceEvent(
      "device.preempt", envelope: Self.envelope(credential, target: peer, hello: false))
  }

  private var currentThread: ChatThread? {
    guard let threadID else { return nil }
    return store?.homeLabThread(threadID)
  }

  private func chat(_ request: HomeLabChatRequest, id: UUID) async {
    guard generation == id, let client else { return }
    guard let thread = currentThread, let reply = await store?.homeLabSend(request.text, in: thread, whileConnected: { self.generation == id })
    else {
      try? await client.publishChatFinal(
        .init(requestID: request.requestID, text: "请在 Mac 上打开可用的单聊后重试。"))
      return
    }
    var previous = ""
    while generation == id {
      let text = reply.text.isEmpty ? (reply.run?.errorMessage ?? "") : reply.text
      let frame = HomeLabChatRequest(
        requestID: request.requestID, text: text, threadID: thread.id.uuidString)
      if reply.run?.status != .running {
        try? await client.publishChatFinal(frame)
        return
      }
      if text != previous {
        try? await client.publishChatDelta(frame)
        previous = text
      }
      try? await Task.sleep(for: .milliseconds(100))
    }
  }

  private func control(_ command: HomeLabJobControl, id: UUID) async {
    guard generation == id, let thread = currentThread else { return }
    store?.homeLabControl(command, in: thread)
    await publishJobs()
  }

  private func publishJobs() async {
    guard let client else { return }
    let jobs = currentThread.flatMap { store?.colleagueListJobs(in: $0) } ?? []
    try? await client.publishJobsSnapshot(
      jobs.map {
        .init(
          jobID: $0.id.uuidString, title: String($0.prompt.prefix(80)), status: $0.status.rawValue,
          message: $0.resultSummary)
      })
  }
}
