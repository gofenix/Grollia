import Foundation
import Testing
@testable import LokiCore

@MainActor struct RuntimeCatalogCacheTests {
  private struct Fixture {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var file: URL { root.appending(path: "cache/catalog.json") }
    var binary: URL { root.appending(path: "fixture-pi") }
    var key: CacheKey { CacheKey(runtime: .pi, binary: binary.path, directory: root.path) }
    var calls: String { (try? String(contentsOf: root.appending(path: "calls"), encoding: .utf8)) ?? "" }

    init() throws {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try install()
    }

    func install() throws {
      try """
        #!/bin/sh
        [ "$1" = --list-models ] || exit 2
        echo run >> calls
        /bin/sleep 0.1
        [ ! -f fail ] || exit 1
        echo 'provider   model        context  max-out  thinking  images'
        echo 'fixture    updated      1M       128K     yes       yes'
        """.write(to: binary, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    }

    func clean() {
      RuntimeCatalogCache(fileURL: file).load() // Drain outstanding disk writes before removal.
      try? FileManager.default.removeItem(at: root)
    }

    @MainActor func refresh(_ inspector: RuntimeInspector, force: Bool = false) {
      inspector.refresh(runtime: .pi, override: binary.path, directory: root.path, force: force)
    }
  }

  private let old = [RuntimeModel(id: "old", name: "Old", efforts: ["high"], isDefault: true,
    piSelection: PiSelection(defaultProvider: "fixture", defaultModel: "old"))]

  private func waitUntil(_ ready: () -> Bool) async throws {
    for _ in 0..<300 {
      if ready() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Fixture probe timed out")
  }

  @Test func emptyFirstSaveDoesNotCreateEntryOrFile() throws {
    let f = try Fixture()
    defer { f.clean() }
    let cache = RuntimeCatalogCache(fileURL: f.file)
    cache.save(f.key, models: [], status: "empty")
    #expect(cache.lookup(f.key) == nil)
    RuntimeCatalogCache(fileURL: f.file).load()
    #expect(!FileManager.default.fileExists(atPath: f.file.path))
  }

  @Test func loadSkipsLegacyEmptyCatalog() throws {
    struct Snapshot: Encodable {
      let version = 1
      let entries: [CacheKey: RuntimeCatalogCache.Entry]
    }
    let f = try Fixture()
    defer { f.clean() }
    let identity = try #require(RuntimeCatalogCache.Fingerprint(f.binary.path))
    let valid = CacheKey(runtime: .agy, binary: f.binary.path, directory: "")
    let snapshot = Snapshot(entries: [
      f.key: .init(identity: identity, models: [], status: "empty", savedAt: Date()),
      valid: .init(identity: identity, models: old, status: "ok", savedAt: Date())
    ])
    try FileManager.default.createDirectory(at: f.file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(snapshot).write(to: f.file)
    let cache = RuntimeCatalogCache(fileURL: f.file)
    #expect(cache.lookup(f.key) == nil)
    #expect(cache.lookup(valid)?.entry.models == old)
  }

  @Test func restartAndLegacyDecoding() throws {
    let f = try Fixture()
    defer { f.clean() }
    let legacy = try JSONDecoder().decode(RuntimeModel.self,
      from: Data(#"{"id":"legacy","name":"Legacy","efforts":[]}"#.utf8))
    #expect(!legacy.isDefault)
    let cache = RuntimeCatalogCache(fileURL: f.file)
    cache.save(f.key, models: old, status: "ok")
    cache.save(f.key, models: [], status: "empty")
    let hit = try #require(RuntimeCatalogCache(fileURL: f.file).lookup(f.key))
    #expect(hit.fresh && hit.entry.models == old && hit.entry.status == "ok")
    let expired = RuntimeCatalogCache(fileURL: f.file, now: { Date().addingTimeInterval(8 * 86400) })
    #expect(expired.lookup(f.key) == nil)
  }

  @Test func replacementInvalidatesDiskAndMemory() throws {
    let f = try Fixture()
    defer { f.clean() }
    let cache = RuntimeCatalogCache(fileURL: f.file)
    cache.save(f.key, models: old, status: "ok")
    try f.install()
    #expect(RuntimeCatalogCache(fileURL: f.file).lookup(f.key) == nil)
    #expect(cache.lookup(f.key) == nil)
  }

  @Test func onlyCodexIsDirectorySpecific() throws {
    let f = try Fixture()
    defer { f.clean() }
    let cache = RuntimeCatalogCache(fileURL: f.file)
    for runtime in RuntimeKind.allCases {
      let a = CacheKey(runtime: runtime, binary: f.binary.path, directory: "/a")
      let b = CacheKey(runtime: runtime, binary: f.binary.path, directory: "/b")
      cache.save(a, models: old, status: "ok")
      #expect((a == b) == (runtime != .codex))
      #expect((cache.lookup(a) != nil) == (runtime != .claude))
      #expect((cache.lookup(b) != nil) == (runtime != .codex && runtime != .claude))
    }
  }

  @Test func staleHydrationRevalidationAndFailure() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let past = RuntimeCatalogCache(fileURL: f.file, now: { Date().addingTimeInterval(-601) })
    past.save(f.key, models: old, status: "cached")
    let cache = RuntimeCatalogCache(fileURL: f.file)
    let inspector = RuntimeInspector(coordinator: CatalogProbeCoordinator(cache: cache))
    f.refresh(inspector)
    #expect(inspector.checking && inspector.models == old && inspector.status == "cached")
    try await waitUntil { !inspector.checking }
    #expect(inspector.models.first?.id == "updated")
    f.refresh(inspector)
    #expect(!inspector.checking && f.calls == "run\n")
    try Data().write(to: f.root.appending(path: "fail"))
    f.refresh(inspector, force: true)
    #expect(inspector.checking && inspector.models.first?.id == "updated")
    try await waitUntil { !inspector.checking }
    #expect(inspector.status.contains("无法读取 Pi"))
    let stale = RuntimeCatalogCache(fileURL: f.file, now: { Date().addingTimeInterval(601) })
    let other = RuntimeInspector(coordinator: CatalogProbeCoordinator(cache: stale))
    f.refresh(other)
    #expect(other.checking && other.models == inspector.models)
    try await waitUntil { !other.checking }
    #expect(other.status.contains("无法读取 Pi") && other.models.first?.id == "updated")
    #expect(RuntimeCatalogCache(fileURL: f.file).lookup(f.key)?.entry.models == other.models)
  }

  @Test func detachedProbeFinishesWithoutSubscribers() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let cache = RuntimeCatalogCache(fileURL: f.file)
    let inspector = RuntimeInspector(coordinator: CatalogProbeCoordinator(cache: cache))
    f.refresh(inspector)
    inspector.detach()
    #expect(!inspector.checking)
    try await waitUntil { cache.lookup(f.key) != nil }
    #expect(inspector.models.isEmpty)
    #expect(RuntimeCatalogCache(fileURL: f.file).lookup(f.key)?.entry.models.first?.id == "updated")
    f.refresh(inspector)
    #expect(!inspector.checking && inspector.models.first?.id == "updated" && f.calls == "run\n")
  }

  @Test func sharedProbeSurvivesOneCancellation() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let coordinator = CatalogProbeCoordinator(cache: RuntimeCatalogCache(fileURL: f.file))
    let first = RuntimeInspector(coordinator: coordinator)
    let second = RuntimeInspector(coordinator: coordinator)
    f.refresh(first)
    f.refresh(second, force: true)
    first.cancel()
    try await waitUntil { !second.checking }
    #expect(first.models.isEmpty && first.status.contains("已取消"))
    #expect(second.models.first?.id == "updated" && f.calls == "run\n")
  }

  @Test func warmupRetainsProbeAfterCancellation() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let coordinator = CatalogProbeCoordinator(cache: RuntimeCatalogCache(fileURL: f.file))
    let inspector = RuntimeInspector(coordinator: coordinator)
    coordinator.warm(f.key, directory: f.root.path)
    f.refresh(inspector)
    inspector.cancel()
    try await waitUntil { coordinator.cache.lookup(f.key) != nil }
    #expect(inspector.models.isEmpty && f.calls == "run\n")
  }

  @Test func explicitCancellationDoesNotPopulateCache() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let cache = RuntimeCatalogCache(fileURL: f.file)
    let inspector = RuntimeInspector(coordinator: CatalogProbeCoordinator(cache: cache))
    f.refresh(inspector)
    try await waitUntil { !f.calls.isEmpty }
    inspector.cancel()
    try await Task.sleep(for: .milliseconds(250))
    #expect(!inspector.checking && inspector.models.isEmpty && inspector.status.contains("已取消"))
    #expect(cache.lookup(f.key) == nil)
  }
}
