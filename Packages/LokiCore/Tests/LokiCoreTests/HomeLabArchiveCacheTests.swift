import CryptoKit
import Foundation
import SwiftData
import Testing
@testable import LokiCore

struct HomeLabArchiveCacheTests {
  @Test func reusesPublishedDirectoryAndPrunesOnlyOldReleases() async throws {
    let fm = FileManager.default
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let archive = root.appending(path: "loki-hub.tar.gz")
    func pack(_ content: String) throws {
      try content.write(to: root.appending(path: "payload"), atomically: true, encoding: .utf8)
      let tar = Process()
      tar.executableURL = URL(filePath: "/usr/bin/tar")
      tar.arguments = ["-czf", archive.path, "-C", root.path, "payload"]
      try tar.run()
      tar.waitUntilExit()
      try #require(tar.terminationStatus == 0)
    }
    try pack("one")
    let first = try await HomeLabArchiveCache.extractedDirectory(for: archive, root: root)
    let hash = SHA256.hash(data: try Data(contentsOf: archive)).prefix(8).map { String(format: "%02x", $0) }.joined()
    #expect(first.path == root.appending(path: "runtime/" + hash).path)
    #expect(fm.fileExists(atPath: first.appending(path: ".ready").path))
    let file = first.appending(path: "payload")
    #expect(try String(contentsOf: file, encoding: .utf8) == "one")
    try "preserved".write(to: file, atomically: true, encoding: .utf8)
    let start = ContinuousClock.now
    let hit = try await HomeLabArchiveCache.extractedDirectory(for: archive, root: root)
    let elapsed = start.duration(to: .now)
    print("Home Lab archive cache hit: \(elapsed)")
    #expect(elapsed < .milliseconds(5))
    #expect(first.path == hit.path)
    #expect(try String(contentsOf: file, encoding: .utf8) == "preserved")
    let other = root.appending(path: "runtime/unrelated")
    try Data().write(to: other)
    try pack("second release")
    let second = try await HomeLabArchiveCache.extractedDirectory(for: archive, root: root)
    #expect(try String(contentsOf: second.appending(path: "payload"), encoding: .utf8) == "second release")
    #expect(!fm.fileExists(atPath: first.path))
    #expect(fm.fileExists(atPath: other.path))
    try Data("broken".utf8).write(to: archive)
    await #expect(throws: HomeLabError.self) {
      try await HomeLabArchiveCache.extractedDirectory(for: archive, root: root)
    }
    #expect(try Set(fm.contentsOfDirectory(atPath: root.appending(path: "runtime").path))
      == [".lock", ".current", "unrelated", second.lastPathComponent])
  }

  @MainActor @Test func sharingKeepsOnlyExplicitlySharedHiddenRuntimes() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    var ids: [RuntimeKind: UUID] = [:]
    for runtime in [RuntimeKind.claude, .codex, .pi, .agy, .opencode, .local] {
      let bot = Agent(name: runtime.rawValue, runtime: runtime)
      container.mainContext.insert(bot)
      ids[runtime] = try #require(store.homeThread(for: bot)).id
    }
    let visible = Set([RuntimeKind.pi, .agy, .opencode, .local].compactMap { ids[$0] })
    #expect(Set(store.homeLabBots(sharedThreads: [:]).map(\.id)) == visible)
    let shared = try #require(ids[.codex])
    #expect(Set(store.homeLabBots(sharedThreads: [shared.uuidString: false]).map(\.id)) == visible.union([shared]))
  }
}
