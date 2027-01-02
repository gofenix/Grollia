import AppKit
import LokiCore

@MainActor final class HomeLabAppBridge {
  let model = HomeLabViewModel()
  private weak var store: SessionStore?
  private let power = HomeLabPowerAssertion()
  private var invitation: HomeLabPairInfo?
  private var config = HomeLabConfig()
  private var histories = [UUID: HomeLabHistory]()
  private var lastBots: [HomeLabBot]?
  private var syncTask: Task<Void, Never>?
  private var changes = Pending()
  private struct Pending {
    var full = false
    var catalog = false
    var messages: [UUID: Set<UUID>] = [:]
    var jobs = Set<UUID>()
    var dirty = Set<UUID>()
    var hasWork: Bool { full || catalog || !dirty.isEmpty }
  }
  private var process: HomeLabProcessController?
  private var runtime: URL?
  private var desktop: HomeLabDesktop?
  private var client: HomeLabClient?
  private var credential: HomeLabCredential?
  private var lifecycle: Task<Void, Never>?
  private var monitor: Task<Void, Never>?
  private var generation = UUID()
  private nonisolated static let hostID = "loki-mac"

  var needsShutdown: Bool { lifecycle != nil || process != nil }

  init() {
    model.onToggleEnabled = { [weak self] in self?.setEnabled($0) }
    model.onTogglePreventSleep = { [weak self] enabled in
      guard let self else { return }
      self.model.preventSleep = enabled
      self.persistScope()
      self.updatePower()
    }
    model.onSelectEndpoint = { [weak self] in self?.selectEndpoint($0) }
    model.onStartPairing = { [weak self] in self?.perform { try await $0.pair() } }
    model.onRefresh = { [weak self] in self?.perform { try await $0.refresh() } }
    model.onRevokePeer = { [weak self] id in self?.perform { try await $0.revoke(id) } }
    model.onEmergencyStopPeer = { [weak self] id in self?.perform { try await $0.preempt(id) } }
    model.onShare = { [weak self] bot, enabled in
      guard let self, self.model.enabled else { return }
      self.model.shared[bot.id.uuidString] = enabled ? bot.local : nil
      self.persistScope()
      self.resync(self.generation)
    }
  }

  // The app lifecycle owns the store even after the last window closes.
  func attach(_ store: SessionStore) {
    self.store = store
    do {
      config = try HomeLabConfig.load()
      model.shared = config.sharedThreads
      model.preventSleep = config.preventSleep
      updateBackgroundStatus()
      if config.enabled { setEnabled(true) }
    } catch {
      model.state = .error(error.localizedDescription)
    }
  }

  func updateBackgroundStatus() {
    model.backgroundHostActive = config.enabled || UserDefaults.standard.bool(forKey: HostAppBootstrap.preference)
  }

  @discardableResult private func persistScope() -> Bool {
    let next = HomeLabConfig(enabled: model.enabled, preventSleep: model.preventSleep, sharedThreads: model.shared)
    do {
      if next != config { try next.save() }
      config = next
      updateBackgroundStatus()
      return true
    } catch {
      model.enabled = config.enabled
      model.shared = config.sharedThreads
      model.preventSleep = config.preventSleep
      model.errorMessage = error.localizedDescription
      return false
    }
  }

  private func updatePower() {
    guard model.enabled, model.preventSleep, case .running = model.state else {
      power.disable()
      return
    }
    if !power.enable() { model.errorMessage = "无法阻止 Mac 自动睡眠" }
  }

  private func selectEndpoint(_ value: String?) {
    model.selectedEndpointURL = value
    model.pairQRPayload = value.flatMap { URL(string: $0) }.flatMap {
      invitation?.qrPayload(for: $0)?.absoluteString
    }
  }

  private func updateCatalog() {
    guard let store else { return }
    let bots = store.homeLabBots()
    if model.bots != bots { model.bots = bots }
    let permitted = Dictionary(uniqueKeysWithValues: bots.map { ($0.id.uuidString, $0.local) })
    let valid = model.shared.filter { permitted[$0.key] == $0.value }
    if valid != model.shared {
      model.shared = valid
      persistScope()
    }
  }

  private func setEnabled(_ enabled: Bool) {
    model.enabled = enabled
    guard persistScope() else { return }
    power.disable()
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
        persistScope()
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
    power.disable()
    model.endpoints = []
    selectEndpoint(nil)
    monitor?.cancel()
    await monitor?.value
    monitor = nil
    store?.onHomeLabCommit = nil
    syncTask?.cancel()
    syncTask = nil
    changes = Pending()
    lastBots = nil
    histories.removeAll()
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
    updateCatalog()
    store?.onHomeLabCommit = { [weak self] change in
      self?.changed(change)
    }
    let socket = HomeLabClient(
      onSync: { [weak self] in await self?.resync(id) },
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
      // Peer presence and expiry only. Conversations and jobs are commit driven.
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(5)) } catch { break }
        guard self?.generation == id else { break }
        if !(await controller.isRunning) { try? await controller.start() }
        try? await self?.refresh()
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
    updatePower()
    let endpoints = info.endpoints?.map { HomeLabEndpointItem(url: $0.url.absoluteString, kind: $0.kind) } ?? []
    let items = endpoints.isEmpty ? info.reachableURLs.map { HomeLabEndpointItem.legacy($0.absoluteString) } : endpoints
    if items != model.endpoints {
      model.endpoints = items
      if !items.contains(where: { $0.url == model.selectedEndpointURL }) {
        selectEndpoint(items.first?.url)
      }
      if invitation != nil && model.pairQRPayload == nil { clearPair() }
    }
    let peers = devices.filter { $0.deviceKind == "android_phone" }.map {
      HomeLabPeerItem(
        id: $0.deviceID, name: $0.deviceName, kind: $0.deviceKind,
        online: $0.online == true, capabilities: [])
    }
    if peers != model.peers { model.peers = peers }
    if let expiry = model.pairExpiresAt, expiry <= Date() { clearPair() }
  }

  private func clearPair() {
    invitation = nil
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
    invitation = invite
    selectEndpoint(model.selectedEndpointURL ?? invite.reachableURLs.first?.absoluteString)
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

  private func changed(_ change: HomeLabChanges) {
    guard model.enabled else { return }
    if change.catalog { changes.catalog = true }
    if change.reset { changes.full = true }
    for id in change.dirty where model.shared[id.uuidString] != nil {
      changes.dirty.insert(id)
      changes.messages[id, default: []].formUnion(change.messages[id] ?? [])
      if change.jobs.contains(id) { changes.jobs.insert(id) }
    }
    scheduleSync()
  }

  private func resync(_ id: UUID) {
    guard generation == id, model.enabled else { return }
    changes.full = true
    scheduleSync()
  }

  private func scheduleSync() {
    guard changes.hasWork, syncTask == nil, let client else { return }
    let id = generation
    syncTask = Task { [weak self] in
      while let self, self.generation == id, self.changes.hasWork {
        do {
          try await Task.sleep(for: .milliseconds(self.changes.full ? 20 : 160))
          guard self.generation == id else { break }
          let batch = self.changes
          self.changes = Pending()
          try await self.publish(batch, client: client, generation: id)
        } catch {
          guard !Task.isCancelled, self.generation == id else { break }
          self.changes.full = true
          if await !client.isConnected { break } // join callback retries from the store.
          try? await Task.sleep(for: .seconds(1))
        }
      }
      if self?.generation == id { self?.syncTask = nil }
    }
  }

  // One writer preserves snapshot page order even while the socket reconnects.
  private func publish(_ batch: Pending, client: HomeLabClient, generation id: UUID) async throws {
    guard let store else { return }
    if batch.catalog || batch.full { updateCatalog() }
    let shared = model.bots.filter { model.shared[$0.id.uuidString] == $0.local }
    var next = histories.filter { key, _ in shared.contains { $0.id == key } }
    var frames = [(HomeLabBot, HomeLabHistory, HomeLabHistory?)]()
    for bot in shared where batch.full || batch.dirty.contains(bot.id) || histories[bot.id] == nil {
      let old = batch.full ? nil : histories[bot.id]
      guard let history = store.homeLabHistory(bot, previous: old, changed: batch.messages[bot.id] ?? [],
        jobsChanged: batch.jobs.contains(bot.id)) else {
        next.removeValue(forKey: bot.id)
        continue
      }
      next[bot.id] = history
      frames.append((bot, history, old))
    }
    let list = shared.compactMap { bot -> HomeLabBot? in
      guard let history = next[bot.id] else { return nil }
      var item = bot
      item.preview = history.preview
      return item
    }
    if batch.full || list != lastBots {
      try await client.publishSync("bots.snapshot", payload: ["bots": list])
    }
    for (bot, history, previous) in frames {
      let pages = await Task.detached { history.pages(since: previous) }.value
      for page in pages {
        guard generation == id, !Task.isCancelled, !changes.full,
          authorized(bot.id.uuidString, local: bot.local) != nil else { return }
        try await client.publishSync(previous == nil ? "history.snapshot" : "history.update", payload: page)
      }
    }
    guard generation == id else { return }
    histories = next
    lastBots = list
  }

  private func authorized(_ raw: String?, local: Bool?) -> ChatThread? {
    guard model.enabled, let store else { return nil }
    let target = raw ?? (model.shared.count == 1 ? model.shared.keys.first : nil)
    guard let target, let id = UUID(uuidString: target), let t = store.homeLabThread(id),
      let isLocal = model.shared[id.uuidString], (t.agent?.runtime == .local) == isLocal,
      local == nil || local == isLocal else { return nil }
    return t
  }

  private func chat(_ request: HomeLabChatRequest, id: UUID) async {
    guard generation == id, let client, let store else { return }
    guard let thread = authorized(request.threadID, local: request.local) else {
      await reject(request.requestID, thread: request.threadID, client: client)
      return
    }
    if request.threadID == nil {
      // Legacy phones may talk only to the sole shared conversation.
      guard let reply = await store.homeLabSend(request.text, in: thread, attachments: request.attachments, whileConnected: {
        self.generation == id && self.authorized(thread.id.uuidString, local: request.local) != nil
      }) else { return }
      while generation == id && authorized(thread.id.uuidString, local: request.local) != nil {
        let frame = HomeLabChatRequest(requestID: request.requestID,
          text: reply.text.isEmpty ? (reply.run?.errorMessage ?? "") : reply.text,
          threadID: thread.id.uuidString)
        if reply.run?.status != .running { try? await client.publishChatFinal(frame); return }
        try? await client.publishChatDelta(frame)
        try? await Task.sleep(for: .milliseconds(200))
      }
      return
    }
    if !store.homeLabAccept(request, in: thread) {
      await reject(request.requestID, thread: request.threadID, client: client)
    } else if histories[thread.id]?.lines[request.requestID.lowercased()] != nil {
      // An acknowledged request was replayed after loss of its response.
      resync(id)
    }
  }

  private func control(_ request: HomeLabJobControl, id: UUID) async {
    guard generation == id, let client, let store else { return }
    guard let thread = authorized(request.threadID, local: request.local) else {
      await reject(request.requestID, thread: request.threadID, client: client)
      return
    }
    let command = HomeLabJobControl(action: request.action, jobID: request.jobID,
      text: request.text, threadID: thread.id.uuidString, requestID: request.requestID ?? UUID().uuidString,
      local: request.local)
    if !store.homeLabControl(command, in: thread) {
      await reject(request.requestID, thread: request.threadID, client: client)
    }
  }

  private func reject(_ request: String?, thread: String?, client: HomeLabClient) async {
    guard let request else { return }
    try? await client.publishSync("chat.failed", payload: HomeLabChatRequest(requestID: request,
      text: "会话不可用，请检查 Mac 上的共享设置和所选运行环境。", threadID: thread))
  }
}
