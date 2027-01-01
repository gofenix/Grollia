import Foundation
import Synchronization

struct CacheKey: Hashable, Codable, Sendable {
  let runtime: RuntimeKind
  let binary: String
  let directory: String

  init(runtime: RuntimeKind, binary: String, directory: String) {
    self.runtime = runtime
    self.binary = binary
    self.directory = runtime == .codex ? directory : ""
  }
}

final class RuntimeCatalogCache: Sendable {
  static let shared = RuntimeCatalogCache()
  static let freshTTL: TimeInterval = 600
  static let staleTTL: TimeInterval = 7 * 24 * 3600

  // ExecutableIdentity keeps its stat fields private in OwnedProcess.swift.
  struct Fingerprint: Codable, Equatable, Sendable {
    let path: String
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int

    init?(_ binary: String) {
      guard let identity = ExecutableIdentity(binary) else { return nil }
      var info = stat()
      guard lstat(identity.path, &info) == 0 else { return nil }
      path = identity.path
      device = info.st_dev
      inode = info.st_ino
      size = info.st_size
      modifiedSeconds = info.st_mtimespec.tv_sec
      modifiedNanoseconds = info.st_mtimespec.tv_nsec
    }
  }

  struct Entry: Codable, Sendable {
    let identity: Fingerprint
    let models: [RuntimeModel]
    let status: String
    let savedAt: Date
  }

  private struct Snapshot: Codable {
    let version: Int
    let entries: [CacheKey: Entry]
  }

  private let fileURL: URL
  private let now: @Sendable () -> Date
  private let entries = Mutex<[CacheKey: Entry]?>(nil)
  private static let disk = DispatchQueue(label: "Loki.RuntimeCatalogCache", qos: .utility)

  init(fileURL: URL? = nil, now: @escaping @Sendable () -> Date = Date.init) {
    self.fileURL = fileURL ?? Self.defaultURL()
    self.now = now
  }

  private static func defaultURL() -> URL {
    let environment = ProcessInfo.processInfo.environment
    if let path = environment["LOKI_CATALOG_CACHE_PATH"], !path.isEmpty {
      return URL(filePath: (path as NSString).expandingTildeInPath)
    }
    let info = ProcessInfo.processInfo
    let executable = info.arguments.first ?? ""
    if environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
      || environment["SWIFT_TESTING_ENABLED"] != nil || info.processName.hasSuffix("PackageTests")
      || executable.contains(".xctest") || executable.contains("swiftpm-testing-helper") {
      return FileManager.default.temporaryDirectory
        .appending(path: "loki-test-catalog-cache-\(info.processIdentifier).json")
    }
    #if DEBUG
    if let store = environment["LOKI_STORE_PATH"], !store.isEmpty {
      return URL(filePath: (store as NSString).expandingTildeInPath)
        .deletingLastPathComponent().appending(path: "runtime-catalog-cache.json")
    }
    #endif
    return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
      .appending(path: "Grollia/runtime-catalog-cache.json")
  }

  func load() {
    entries.withLock { state in
      guard state == nil else { return }
      // A new instance must see all previously queued writes, including on restart tests.
      state = Self.disk.sync {
        guard let data = try? Data(contentsOf: fileURL),
          let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
          snapshot.version == 1 else { return [:] }
        let cutoff = now().addingTimeInterval(-Self.staleTTL)
        return snapshot.entries.filter {
          $0.key.runtime != .claude && !$0.value.models.isEmpty && $0.value.savedAt >= cutoff
        }
      }
    }
  }

  func lookup(_ key: CacheKey) -> (entry: Entry, fresh: Bool)? {
    load()
    return entries.withLock { state in
      guard let entry = state?[key] else { return nil }
      let age = now().timeIntervalSince(entry.savedAt)
      guard age <= Self.staleTTL, entry.identity == Fingerprint(key.binary) else {
        state?.removeValue(forKey: key)
        persist(state ?? [:])
        return nil
      }
      return (entry, age <= Self.freshTTL)
    }
  }

  func save(_ key: CacheKey, models: [RuntimeModel], status: String) {
    guard !models.isEmpty else { return }
    guard key.runtime != .claude, let identity = Fingerprint(key.binary) else { return }
    load()
    entries.withLock { state in
      let date = now()
      state?[key] = Entry(identity: identity, models: models, status: status, savedAt: date)
      if let count = state?.count, count > 64,
        let oldest = state?.min(by: { $0.value.savedAt < $1.value.savedAt })?.key {
        state?.removeValue(forKey: oldest)
      }
      persist(state ?? [:])
    }
  }

  private func persist(_ entries: [CacheKey: Entry]) {
    Self.disk.async { [fileURL] in
      do {
        let data = try JSONEncoder().encode(Snapshot(version: 1, entries: entries))
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
          withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
      } catch {
        // Persistence is best effort. Keep the live catalog usable on read-only volumes.
      }
    }
  }
}

@MainActor final class CatalogProbeCoordinator {
  static let shared = CatalogProbeCoordinator(cache: .shared)
  typealias Outcome = Result<([RuntimeModel], String), Error>
  private final class Flight {
    let identity: ExecutableIdentity?
    var subscribers: [UUID: (Outcome) -> Void] = [:]
    var retainedForWarmup = false
    var cancel: () -> Void = {}
    init(_ key: CacheKey) { identity = ExecutableIdentity(key.binary) }
  }

  let cache: RuntimeCatalogCache
  private var flights: [CacheKey: Flight] = [:]
  init(cache: RuntimeCatalogCache) { self.cache = cache }

  func subscribe(_ key: CacheKey, directory: String, token: UUID, receive: @escaping (Outcome) -> Void) {
    join(key, directory: directory) { $0.subscribers[token] = receive }
  }

  func warm(_ key: CacheKey, directory: String) {
    guard cache.lookup(key)?.fresh != true else { return }
    join(key, directory: directory) { $0.retainedForWarmup = true }
  }

  func detach(token: UUID) { remove(token, cancel: false) }
  func cancel(token: UUID) { remove(token, cancel: true) }

  private func remove(_ token: UUID, cancel: Bool) {
    guard let (key, flight) = flights.first(where: { $0.value.subscribers[token] != nil }) else { return }
    flight.subscribers[token] = nil
    if cancel && flight.subscribers.isEmpty && !flight.retainedForWarmup {
      flights[key] = nil
      flight.cancel()
    }
  }

  private func join(_ key: CacheKey, directory: String, attach: (Flight) -> Void) {
    if let existing = flights[key] {
      attach(existing)
      return
    }
    let flight = Flight(key)
    attach(flight)
    flights[key] = flight
    let finish: (Outcome) -> Void = { [weak self, weak flight] result in
      guard let self, let flight, flights[key] === flight else { return }
      flights[key] = nil
      let outcome: Outcome
      if flight.identity != ExecutableIdentity(key.binary) {
        outcome = .failure(RuntimeFailure("CLI 已更改，请重新刷新目录。"))
      } else {
        outcome = result
        if case .success(let (models, status)) = result {
          cache.save(key, models: models, status: status)
        }
      }
      for receive in flight.subscribers.values { receive(outcome) }
    }
    do {
      switch key.runtime {
      case .codex:
        let probe = CodexCatalogProbe()
        flight.cancel = probe.cancel
        try probe.start(binary: key.binary, directory: directory, completion: finish)
      case .opencode:
        let probe = OpenCodeCatalogProbe()
        flight.cancel = probe.cancel
        try probe.start(binary: key.binary, directory: directory, completion: finish)
      case .agy:
        let probe = AntigravityCatalogProbe()
        flight.cancel = probe.cancel
        try probe.start(binary: key.binary, directory: directory, completion: finish)
      case .pi:
        let probe = PiCatalogProbe()
        flight.cancel = probe.cancel
        try probe.start(binary: key.binary, directory: directory) { result in
          finish(result.map { models in
            (models, models.isEmpty ? "No models advertised. Only Runtime default is supported."
              : "\(models.count) models advertised by the CLI. Login is CLI-owned and not checked.")
          })
        }
      case .local:
        finish(.success(([RuntimeCapabilities.localModel], RuntimeCapabilities.verification(.local))))
      case .claude:
        throw RuntimeFailure("Claude 使用独立的帮助探测。")
      }
    } catch {
      finish(.failure(error))
      flight.cancel()
    }
  }
}
