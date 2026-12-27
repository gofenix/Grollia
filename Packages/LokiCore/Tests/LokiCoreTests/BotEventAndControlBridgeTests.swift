import Foundation
import SwiftData
import Testing

@testable import LokiCore

@MainActor struct BotEventAndControlBridgeTests {
  @Test func eventsPersistAndDeduplicateAcrossContexts() throws {
    let container = try ModelContainer(for: BotEvent.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    let context = container.mainContext
    let bot = UUID(), thread = UUID(), job = UUID()
    func event(_ revision: Int) -> BotEvent {
      BotEvent(botID: bot, threadID: thread, kind: .workerFinished,
        dedupeKey: BotEvent.dedupeKey(kind: .workerFinished, sourceID: job, revision: revision),
        payloadJSON: #"{"result":"done"}"#, jobID: job, jobRevision: revision)
    }
    let first = event(1)
    #expect(first.status == .pending)
    #expect(try first.insertIfNew(in: context))
    #expect(try !event(1).insertIfNew(in: context))
    first.markInFlight()
    #expect(first.status == .inFlight)
    try context.save()
    let second = ModelContext(container)
    #expect(try !event(1).insertIfNew(in: second))
    let restored = try #require(second.fetch(FetchDescriptor<BotEvent>()).first)
    #expect(restored.id == first.id)
    #expect(restored.kind == .workerFinished)
    #expect(restored.payloadJSON == first.payloadJSON)
    #expect(restored.status == .inFlight)
    let date = Date.now
    restored.markConsumed(at: date)
    restored.markDiscarded()
    #expect(restored.status == .consumed)
    #expect(restored.updatedAt == date && restored.consumedAt == date)
    let stale = event(2)
    #expect(try stale.insertIfNew(in: second))
    stale.markDiscarded()
    stale.markInFlight()
    #expect(stale.status == .discarded && stale.consumedAt == nil)
    try second.save()
    let saved = try ModelContext(container).fetch(FetchDescriptor<BotEvent>())
    #expect(Set(saved.map(\.status)) == [.consumed, .discarded])
  }

  @concurrent private func run(_ url: URL, _ argv: [String], _ env: [String: String]) async throws -> (Int32, String) {
    let process = Process(), pipe = Pipe()
    process.executableURL = url
    process.arguments = argv
    process.environment = env.merging(["PATH": "/usr/bin:/bin"]) { value, _ in value }
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
  }

  @Test func allCommandsFromBothSessionKinds() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var calls: [(BotControlContext, BotControlAction)] = []
    let bridge = try LokiControlBridge(baseDirectory: root) { context, action in
      calls.append((context, action))
      return .init(output: "accepted")
    }
    defer { bridge.shutdown() }
    let bot = UUID(), thread = UUID(), job = UUID(), id = job.uuidString
    for worker in [false, true] {
      let context = BotControlContext(botID: bot, threadID: thread, runID: UUID(),
        jobID: worker ? UUID() : nil, isWorker: worker)
      let token = bridge.register(context)
      let commands: [([String], BotControlAction)] = [
        (["job", "start", "build it", "--priority", "high"], .jobStart(goal: "build it", priority: "high")),
        (["job", "list"], .jobList),
        (["job", "show", id], .jobShow(id: job)),
        (["job", "steer", id, "fix", "--revision", "1"], .jobSteer(id: job, note: "fix", expectedRevision: 1)),
        (["job", "pause", id, "hold", "--revision", "2"], .jobPause(id: job, reason: "hold", expectedRevision: 2)),
        (["job", "resume", id, "go", "--revision", "3"], .jobResume(id: job, note: "go", expectedRevision: 3)),
        (["job", "cancel", id, "--revision", "4"], .jobCancel(id: job, expectedRevision: 4)),
        (["job", "wait", "--for", "CI", "--summary", "sent"],
          .jobWait(id: context.jobID, waitFor: "CI", summary: "sent", nextStep: nil)),
        (["job", "wait", "--id", id, "--for", "CI", "--summary", "sent", "--next", "review"],
          .jobWait(id: job, waitFor: "CI", summary: "sent", nextStep: "review")),
        (["job", "escalate", "ok?"], .jobEscalate(id: context.jobID, question: "ok?")),
        (["job", "escalate", "--id", id, "ok?"], .jobEscalate(id: job, question: "ok?")),
        (["remind", "30", "check", "--job", id], .remind(afterSeconds: 30, note: "check", jobID: job)),
        (["watch", "git", "repo", "--job", id, "--criteria", "merged"],
          .watch(source: "git", locator: "repo", jobID: job, criteria: "merged")),
        (["silent", "seen"], .silent(note: "seen")),
      ]
      for (args, expected) in commands {
        let result = try await run(bridge.executableURL, args, bridge.environment(for: token))
        try #require(result.0 == 0, "\(args) \(result.1)")
        #expect(result.1 == "accepted\n")
        #expect(calls.count == 1)
        #expect(calls.last?.0 == context)
        #expect(calls.last?.1 == expected)
        calls.removeAll()
      }
    }
  }

  @Test func installationAuthenticationAndShutdown() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let manager = FileManager.default
    defer { try? manager.removeItem(at: root) }
    let bridge = try LokiControlBridge(baseDirectory: root) { _, _ in .init(exitCode: 7, error: "stale") }
    defer { bridge.shutdown() }
    let path = bridge.socketPath
    let directory = (path as NSString).deletingLastPathComponent
    func mode(_ path: String) throws -> Int? {
      try manager.attributesOfItem(atPath: path)[.posixPermissions] as? Int
    }
    #expect(try mode(path) == 0o600)
    #expect(try mode(directory) == 0o700)
    #expect(try mode(bridge.executableURL.path) == 0o755)
    let skill = try String(contentsOf: bridge.skillURL, encoding: .utf8)
    #expect(skill.hasPrefix("---\nname: loki-colleague\ndescription: Use "))
    #expect(skill.contains("\n---\n"))
    #expect(skill.components(separatedBy: "\n").count < 40)
    #expect(!skill.contains("⟦route⟧"))
    let hint = LokiColleaguePrompt.minimalHint
    #expect((3...4).contains(hint.split(separator: ".").count))
    #expect(hint.count < 300)
    let help = try await run(bridge.executableURL, ["--help"], [:])
    #expect(help.0 == 0 && help.1.contains("job wait"))
    let token = bridge.register(.init(botID: UUID(), threadID: UUID()))
    let env = bridge.environment(for: token)
    let failure = try await run(bridge.executableURL, ["job", "list"], env)
    #expect(failure.0 == 7 && failure.1.contains("stale"))
    for argv in [["job", "wait"], ["job", "show", "bad"], ["silent", "--job", "bad"], ["remind", "-1", "x"]] {
      let invalid = try await run(bridge.executableURL, argv, env)
      #expect(invalid.0 == 2 && invalid.1.contains("--help"))
    }
    bridge.revoke(token)
    for bad in [env, bridge.environment(for: "unknown"), ["LOKI_CTL_SOCKET": path]] {
      let rejected = try await run(bridge.executableURL, ["job", "list"], bad)
      #expect(rejected.0 != 0 && rejected.1.contains("LOKI_CTL_TOKEN"))
    }
    bridge.shutdown()
    #expect(!manager.fileExists(atPath: path))
    #expect(!manager.fileExists(atPath: directory))
  }
}
