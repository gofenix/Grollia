import Foundation

/// Owned by the independent writer. Desktop authorization requires the GUI and
/// is intentionally unavailable while the login item owns the workspace.
@MainActor public final class HomeLabHostController {
  private weak var store: SessionStore?
  private var config: HomeLabConfig
  private let root: URL
  private let archiveURL: URL?
  private let port: UInt16
  private var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }
  var connected: Bool { get async { await client?.isConnected == true } }
  private var bots: [HomeLabBot] = []
  private let power = HomeLabPowerAssertion()
  private var client: HomeLabClient?
  private var generation = UUID()
  private var lifecycle: Task<Void, Never>?
  private static let hostID = "loki-mac"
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

  public convenience init(store: SessionStore, config: HomeLabConfig) {
    self.init(store: store, config: config, root: HomeLabConfig.root, archive: Self.archive, port: 4780)
  }

  init(store: SessionStore, config: HomeLabConfig, root: URL, archive: URL?, port: UInt16) {
    self.root = root
    self.archiveURL = archive
    self.port = port
    self.store = store
    self.config = config
  }

  public func start() {
    guard lifecycle == nil, config.enabled else { return }
    if config.preventSleep && !power.enable() { NSLog("LokiHost could not prevent idle sleep") }
    let id = generation
    lifecycle = Task {
      while !Task.isCancelled {
        do { try await run(id) }
        catch {
          guard !Task.isCancelled else { break }
          NSLog("LokiHost Home Lab startup failed: %@", error.localizedDescription)
          try? await Task.sleep(for: .seconds(5))
        }
      }
    }
  }

  public func stop() async {
    generation = UUID()
    lifecycle?.cancel()
    power.disable()
    store?.onHomeLabCommit = nil
    syncTask?.cancel()
    await client?.disconnect()
    await lifecycle?.value
    lifecycle = nil
    syncTask = nil
    histories.removeAll()
    lastBots = nil
    changes = Pending()
  }

  private static var archive: URL? {
    if let local = Bundle.main.url(forResource: "loki-hub", withExtension: "tar.gz") { return local }
    // Loki.app/Contents/Library/LoginItems/LokiHost.app
    let contents = Bundle.main.bundleURL.deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let url = contents.appending(path: "Resources/loki-hub.tar.gz")
    return FileManager.default.isReadableFile(atPath: url.path) ? url : nil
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

  private func run(_ id: UUID) async throws {
    guard let archive = archiveURL else { throw HomeLabError.unavailable }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await Self.unpack(archive, to: directory)
    try Task.checkCancellation()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let controller = HomeLabProcessController(
      directory: directory, port: port, statePath: root.appending(path: "state.json"))
    do {
      try await controller.start()
      try Task.checkCancellation()
      let file = root.appending(path: "host.json")
      let host: HomeLabCredential
      if FileManager.default.fileExists(atPath: file.path) {
        host = try JSONDecoder().decode(HomeLabCredential.self, from: Data(contentsOf: file))
      } else {
        let bootstrap = HomeLabClient(baseURL: baseURL)
        let info = try await bootstrap.info()
        host = try await bootstrap.registerHost(id: Self.hostID, name: info.hostName)
        guard FileManager.default.createFile(atPath: file.path, contents: try JSONEncoder().encode(host),
          attributes: [.posixPermissions: 0o600]) else { throw HomeLabError.unavailable }
      }
      try Task.checkCancellation()
      let socket = HomeLabClient(
        baseURL: baseURL,
        onSync: { [weak self] in await self?.resync(id) },
        onMobileChat: { [weak self] in await self?.chat($0, id: id) },
        onMobileJobControl: { [weak self] in await self?.control($0, id: id) })
      client = socket
      store?.onHomeLabCommit = { [weak self] in self?.changed($0) }
      try await socket.connect(host)
      while true {
        try await Task.sleep(for: .seconds(5))
        if !(await controller.isRunning) { try await controller.start() }
      }
    } catch {
      store?.onHomeLabCommit = nil
      syncTask?.cancel()
      await client?.disconnect()
      client = nil
      await controller.stop()
      throw error
    }
  }

  private func updateCatalog() {
    guard let store else { return }
    bots = store.homeLabBots()
    let permitted = Dictionary(uniqueKeysWithValues: bots.map { ($0.id.uuidString, $0.local) })
    let valid = config.sharedThreads.filter { permitted[$0.key] == $0.value }
    if valid != config.sharedThreads {
      config.sharedThreads = valid
      do { try config.save(root: root) }
      catch { NSLog("Failed to persist Home Lab scope: %@", error.localizedDescription) }
    }
  }

  private func changed(_ change: HomeLabChanges) {
    guard config.enabled else { return }
    if change.catalog { changes.catalog = true }
    if change.reset { changes.full = true }
    for id in change.dirty where config.sharedThreads[id.uuidString] != nil {
      changes.dirty.insert(id)
      changes.messages[id, default: []].formUnion(change.messages[id] ?? [])
      if change.jobs.contains(id) { changes.jobs.insert(id) }
    }
    scheduleSync()
  }

  private func resync(_ id: UUID) {
    guard generation == id, config.enabled else { return }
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
    let shared = bots.filter { config.sharedThreads[$0.id.uuidString] == $0.local }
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
    guard config.enabled, let store, !store.shuttingDown else { return nil }
    let target = raw ?? (config.sharedThreads.count == 1 ? config.sharedThreads.keys.first : nil)
    guard let target, let id = UUID(uuidString: target), let t = store.homeLabThread(id),
      let isLocal = config.sharedThreads[id.uuidString], (t.agent?.runtime == .local) == isLocal,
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
      }) else {
        await reject(request.requestID, thread: request.threadID, client: client)
        return
      }
      while generation == id && authorized(thread.id.uuidString, local: request.local) != nil {
        let frame = HomeLabChatRequest(requestID: request.requestID,
          text: reply.text.isEmpty ? (reply.run?.errorMessage ?? "") : reply.text,
          threadID: thread.id.uuidString, botName: thread.agent?.name)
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
