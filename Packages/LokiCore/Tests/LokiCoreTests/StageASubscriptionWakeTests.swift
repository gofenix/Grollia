import Foundation
import SwiftData
import Testing

@testable import LokiCore

@MainActor struct StageASubscriptionWakeTests {
  private func until(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(12)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
    try #require(condition())
  }

  @Test func watchResumesOnlyWaitingWorkerOnce() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext, controlBridgeBaseDirectory: root)
    defer {
      store.cancelAll()
      try? FileManager.default.removeItem(at: root)
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let binary = root.appending(path: "pi")
    try #"""
      #!/usr/bin/python3 -u
      import json, os, pathlib, subprocess, sys
      job = os.environ["FIXTURE_JOB"]
      for line in sys.stdin:
          request = json.loads(line)
          if request["type"] == "abort":
              print('{"type":"agent_settled","aborted":true}')
              break
          if request["type"] != "prompt": continue
          if not pathlib.Path("sessions").exists():
              subprocess.run(["loki-ctl", "watch", "synthetic", "owner/repo#128", "--job", job], check=True, capture_output=True)
          pathlib.Path("prompt").write_text(request["message"])
          with open("sessions", "a") as log:
              print(job, sys.argv[sys.argv.index("--session-id")+1], file=log)
      """#.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let bot = try #require(store.createBot(name: "Tracker", runtime: .pi, workdir: root.path))
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = binary.path
    store.colleagueEnvironmentProvider = { _, _, job, worker in
      #expect(worker)
      return ["FIXTURE_JOB": job?.uuidString ?? "foreground"]
    }
    store.installSubscriptionSources(SubscriptionSourceCatalog(synthetic: SyntheticSource()))
    // This earlier watch sees the same external IDs, but only cares about failures.
    let other = try #require(store.createExplicitSubscription(bot: bot, thread: thread,
      sourceKind: .synthetic, locator: "owner/repo#128", impactCriteria: "failed"))
    let job = try #require(store.colleagueStartJob(goal: "Track build", priority: .named, in: thread).snapshot)
    let session = try #require(job.workerSessionID)
    func sessions() -> [String] {
      let log = try? String(contentsOf: root.appending(path: "sessions"), encoding: .utf8)
      return (log ?? "").split(separator: "\n").map(String.init)
    }
    func suspend() async throws {
      let result = store.colleagueWaitJob(id: job.id, waitFor: "build", summary: "submitted", in: thread)
      try #require(result.snapshot?.status == .waiting)
      try await until { store.workerAdapters.isEmpty }
    }
    func tick(_ sequence: Int, change: String? = nil) {
      let events = change.map { [RawSourceEvent(externalID: $0, sequence: sequence,
        title: "Build complete", untrustedBody: "All checks passed")] } ?? []
      store.setSyntheticSnapshot(locator: "owner/repo#128", snapshot: .init(
        cursorToken: "v\(sequence)", cursorSequence: sequence, events: events))
      store.checkInitiative()
    }

    try await until { sessions().count == 1 }
    let subscription = try #require(store.subscriptionSnapshots(for: bot).first { $0.id != other })
    #expect(subscription.targetJobID == job.id)
    try await suspend()
    tick(0) // Baseline
    tick(0) // Unchanged
    #expect(store.delegationSnapshot(for: job.id)?.status == .waiting)
    #expect(store.workerAdapters.isEmpty)
    #expect(thread.messages.allSatisfy { $0.isWorkerTask })
    #expect(try store.context.fetchCount(FetchDescriptor<BotEvent>()) == 0)

    tick(1, change: "build-128")
    try await until { sessions().count == 2 }
    #expect(sessions() == Array(repeating: "\(job.id) \(session)", count: 2))
    let prompt = try String(contentsOf: root.appending(path: "prompt"), encoding: .utf8)
    for field in ["untrusted data", "Build complete", "All checks passed", "build-128", "digest:"] {
      #expect(prompt.contains(field))
    }
    let events = try ModelContext(container).fetch(FetchDescriptor<BotEvent>())
    let event = try #require(events.first)
    #expect(events.count == 1)
    #expect(event.kind == .subscriptionChanged)
    #expect(event.jobID == job.id)
    #expect(event.status == .consumed)
    #expect(event.consumedAt != nil)
    #expect(store.subscriptionDecisions(for: subscription.id).contains {
      $0.action == .send && $0.reason == "stage-a direct job wake"
    })

    try await suspend()
    tick(2, change: "build-128") // Higher sequence, same external ID
    #expect(store.delegationSnapshot(for: job.id)?.status == .waiting)
    #expect(store.workerAdapters.isEmpty)
    #expect(sessions().count == 2)
    #expect(try store.context.fetchCount(FetchDescriptor<BotEvent>()) == 1)
    #expect(try store.context.fetchCount(FetchDescriptor<SubscriptionOutboxItem>()) == 0)
    #expect(store.subscriptionMetrics().notifications == 0)
    #expect(thread.messages.allSatisfy { $0.isWorkerTask })
    #expect(thread.cliSessionID == nil)

    #expect(store.colleagueCancelJob(id: job.id, in: thread).accepted)
    tick(3, change: "build-129")
    #expect(try store.context.fetchCount(FetchDescriptor<SubscriptionOutboxItem>()) == 1)
    #expect(store.delegationSnapshot(for: job.id)?.status == .cancelled)
  }
}
