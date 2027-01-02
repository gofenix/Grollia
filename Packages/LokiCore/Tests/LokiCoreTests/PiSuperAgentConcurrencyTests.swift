import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor struct PiSuperAgentConcurrencyTests {
  @MainActor private final class Fixture {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let container: ModelContainer
    let store: SessionStore
    let thread: ChatThread

    init() throws {
      container = try Persistence.makeContainer(inMemory: true)
      store = SessionStore(context: container.mainContext, controlBridgeBaseDirectory: root)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let binary = root.appending(path: "pi")
      try #"""
        #!/usr/bin/python3 -u
        import sys, os, json, pathlib, time
        def log(name, text):
            with open(name, 'a') as f: f.write(text+'\n')
        def gate(name):
            while not pathlib.Path(name).exists(): time.sleep(.01)
        def text(value):
            print(json.dumps(dict(type='message_update',assistantMessageEvent=dict(type='text_delta',delta=value))))
        def tool():
            print('{"type":"tool_execution_start","toolCallId":"t","toolName":"bash","args":{"command":"long"}}')
        job=os.environ['FIXTURE_JOB']
        log('argv',job+' '+json.dumps(sys.argv[1:]))
        for line in sys.stdin:
            obj=json.loads(line)
            cmd=obj['type']
            msg=obj.get('message','')
            log('events',job+' '+cmd+' '+json.dumps(msg,ensure_ascii=False))
            if cmd=='abort':
                text('late after abort')
                print('{"type":"agent_settled","aborted":true}')
                continue
            if cmd=='steer':
                text('steered '+msg)
            elif job!='host':
                if 'hold' in msg and 'continue-now' not in msg:
                    tool()
                    continue
                gate('workers')
                text('finished '+job)
            elif '--no-session' in sys.argv:
                if 'block-side' in msg: gate('side')
                text('independent ⟦route⟧')
            elif 'Background job updates:' in msg:
                gate('wake')
            elif pathlib.Path('failure').exists():
                failure=pathlib.Path('failure')
                error=failure.read_text()
                failure.unlink()
                print(json.dumps(dict(type='response',command='prompt',success=False,error=error)))
                continue
            elif not pathlib.Path('primary').exists():
                tool()
                gate('primary')
                text('primary done')
            else:
                text('next done')
            print('{"type":"agent_settled"}')
        """#.write(to: binary, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
      let bot = try #require(store.createBot(name: "Fixture", runtime: .pi, workdir: root.path))
      thread = try #require(store.homeThread(for: bot))
      thread.binaryPath = binary.path
      store.colleagueSkillPaths = ["", "  ", "/tmp/fixture skill"]
      store.colleagueEnvironmentProvider = { _, _, job, _ in ["FIXTURE_JOB": job?.uuidString ?? "host"] }
    }

    func close() {
      store.cancelAll()
      try? FileManager.default.removeItem(at: root)
    }

    func signal(_ name: String, _ text: String = "") throws {
      try text.write(to: root.appending(path: name), atomically: true, encoding: .utf8)
    }

    func lines(_ name: String) -> [String] {
      let text = (try? String(contentsOf: root.appending(path: name), encoding: .utf8)) ?? ""
      return text.split(separator: "\n").map(String.init)
    }

    func until(_ predicate: () -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(12)
      while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
      try #require(predicate())
    }

    func start(_ goal: String) throws -> DelegationTaskSnapshot {
      let result = store.colleagueStartJob(goal: goal, priority: .named, in: thread)
      try #require(result.accepted)
      return try #require(result.snapshot)
    }

    func overlap() async throws {
      try #require(store.send("request-A", in: thread))
      try await until { self.thread.messages.contains { $0.run?.steps.first?.name == "bash" } }
      let primary = try #require(store.resident[thread.id])
      try #require(store.send("request-B", in: thread))
      try await until { self.thread.messages.contains { $0.text == "independent ⟦route⟧" && $0.run?.status == .completed } }
      #expect(primary.isRunningTurn)
      #expect(store.resident[thread.id] === primary)
      #expect(store.active[thread.id] === primary)
      #expect(thread.contextCursor == -1)
      #expect(!lines("events").contains { $0.contains(" steer ") || $0.contains("route_revision") })
    }
  }

  @Test func sideAnswersDuringToolAndCursorCommitsOnlyCapturedInputs() async throws {
    let f = try Fixture()
    defer { f.close() }
    try await f.overlap()
    let session = f.thread.cliSessionID
    try f.signal("primary")
    try await f.until { !f.store.isBusy(f.thread) }
    #expect(f.thread.contextCursor == f.thread.orderedMessages.first?.sequence)
    #expect(f.thread.runtimeSession(for: RuntimeKind.pi.rawValue)?.cursor == f.thread.contextCursor)
    #expect(f.store.send("request-C", in: f.thread))
    try await f.until { !f.store.isBusy(f.thread) }
    #expect(f.thread.cliSessionID == session)
    #expect(f.lines("events").last?.contains("request-B") == true)
    #expect(f.lines("events").last?.contains("independent") == true)
    #expect(f.lines("argv").count == 2)
  }

  @Test func lateSideResultRemainsVisibleToTheNextPrimaryTurn() async throws {
    let f = try Fixture()
    defer { f.close() }
    #expect(f.store.send("request-A", in: f.thread))
    let primary = try #require(f.store.resident[f.thread.id])
    #expect(f.store.send("block-side", in: f.thread))
    try f.signal("primary")
    try await f.until { !primary.isRunningTurn && !f.store.concurrentTurns.isEmpty }
    #expect(f.store.send("request-C", in: f.thread))
    try await f.until { !primary.isRunningTurn }
    #expect(f.store.resident[f.thread.id] === primary)
    let cursor = f.thread.contextCursor
    try f.signal("side")
    try await f.until { !f.store.isBusy(f.thread) }
    #expect(f.thread.contextCursor == cursor)
    #expect(f.store.send("request-D", in: f.thread))
    try await f.until { !f.store.isBusy(f.thread) }
    #expect(f.lines("events").last?.contains("independent") == true)
    #expect(f.lines("events").last?.contains("next done") == false)
    #expect(f.lines("argv").count == 2)
  }

  @Test func nativeArgumentsForHostSideAndWorker() async throws {
    let f = try Fixture()
    defer { f.close() }
    let worker = try f.start("hold")
    try await f.overlap()
    try await f.until { f.lines("argv").count == 3 }
    let args = f.lines("argv")
    for line in args {
      for flag in ["--no-tools", "--no-extensions", "--no-mcp", "--no-skills", "--no-context-files"] {
        #expect(!line.contains(flag))
      }
      #expect(line.contains(#""--skill", "/tmp/fixture skill""#))
      #expect(line.components(separatedBy: "--skill").count == 2)
    }
    #expect(args.filter { $0.contains("--no-session") && !$0.contains("--session-id") }.count == 1)
    #expect(args.filter { $0.contains("--session-id") }.count == 2)
    #expect(f.lines("events").contains { $0.contains("request-B") && $0.contains(worker.id.uuidString) })
    #expect(worker.workerSessionID != f.thread.cliSessionID)
  }

  @Test func steerUpdatesOnlyTheExistingJob() async throws {
    let f = try Fixture()
    defer { f.close() }
    let job = try f.start("hold")
    try await f.overlap()
    let result = f.store.colleagueSteerJob(id: job.id, note: "new plan", expectedRevision: 1, in: f.thread)
    #expect(result.accepted)
    #expect(result.snapshot?.revision == 2)
    #expect(!f.store.colleagueCancelJob(id: job.id, expectedRevision: 1, in: f.thread).accepted)
    try await f.until { f.store.delegationSnapshot(for: job.id)?.status == .succeeded }
    #expect(f.store.colleagueListJobs(in: f.thread).count == 1)
    #expect(f.lines("argv").filter { $0.hasPrefix(job.id.uuidString) }.count == 1)
    #expect(f.store.colleagueShowJob(id: job.id, in: f.thread)?.contains("steered new plan") == true)
  }

  @Test func unrelatedJobsUseIndependentSessions() async throws {
    let f = try Fixture()
    defer { f.close() }
    let a = try f.start("hold original")
    try await f.overlap()
    let b = try f.start("second task")
    try f.signal("workers")
    try await f.until { f.store.delegationSnapshot(for: b.id)?.status == .succeeded }
    #expect(a.workerSessionID != b.workerSessionID)
    #expect(f.store.delegationSnapshot(for: a.id)?.status == .running)
    #expect(f.store.delegationSnapshot(for: a.id)?.prompt == "hold original")
    #expect(!f.lines("events").contains { $0.hasPrefix(b.id.uuidString) && $0.contains("hold original") })
  }

  @Test func coalescedWakeCanFinishWithoutTextOrRepeatDelivery() async throws {
    let f = try Fixture()
    defer { f.close() }
    let a = try f.start("first")
    let b = try f.start("second")
    try await f.until { f.lines("events").count == 2 }
    try f.signal("workers")
    try await f.until { f.lines("events").contains { $0.contains("Background job updates:") } }
    let wake = try #require(f.thread.messages.first { $0.isProactive && $0.role == .assistant })
    #expect(f.lines("events").last?.contains(a.id.uuidString) == true)
    #expect(f.lines("events").last?.contains(b.id.uuidString) == true)
    #expect(f.store.colleagueMarkSilent(replyID: wake.id, in: f.thread))
    try f.signal("wake")
    try await f.until { !f.store.isBusy(f.thread) }
    #expect(wake.hidden && wake.run?.status == .completed)
    #expect(!f.thread.messages.contains { !$0.hidden || $0.scheduleRaw == "wrap" })
    let items = try f.container.mainContext.fetch(FetchDescriptor<DelegationOutbox>())
    #expect(items.count == 2 && items.allSatisfy { $0.status == .delivered })
    f.store.resumePendingWork()
    #expect(f.store.pendingColleagueCompletions.isEmpty)
    #expect(f.lines("events").count == 3)
  }

  @Test func backgroundCompletionWakesWhileForegroundIsStillBusy() async throws {
    let f = try Fixture()
    defer { f.close() }
    try #require(f.store.send("request-A", in: f.thread))
    let host = try #require(f.store.resident[f.thread.id])
    let job = try f.start("independent work")
    try f.signal("workers")
    try await f.until {
      f.thread.messages.contains { $0.isProactive && $0.run?.status == .completed }
    }
    #expect(host.isRunningTurn)
    #expect(f.lines("events").contains {
      $0.contains("Background job updates:") && $0.contains(job.id.uuidString) && $0.contains("request-A")
    })
    try f.signal("primary")
    try await f.until { !f.store.isBusy(f.thread) }
    #expect(f.lines("events").filter { $0.contains("Background job updates:") }.count == 1)
  }

  @Test func progressWakesOnceWithLatestValueAndNoCompletedReceipt() async throws {
    let f = try Fixture()
    defer { f.close() }
    let job = try f.start("hold")
    let run = try #require(f.thread.messages.first?.run)
    let owner = BotControlContext(botID: try #require(f.thread.agent?.id), threadID: f.thread.id,
      runID: run.id, jobID: job.id, isWorker: true)
    for value in ["first milestone", "last milestone", "last milestone"] {
      let ack = await f.store.handleControl(.jobProgress(value), owner: owner)
      #expect(ack.ok)
    }
    try await f.until { f.lines("events").contains { $0.contains("Background job updates:") } }
    let wakes = f.lines("events").filter { $0.contains("Background job updates:") }
    #expect(wakes.count == 1 && wakes[0].contains("last milestone") && !wakes[0].contains("first milestone"))
    #expect(try f.store.context.fetchCount(FetchDescriptor<DelegationOutbox>()) == 0)
    try f.signal("wake")
    #expect(f.store.colleagueCancelJob(id: job.id, in: f.thread).accepted)
    #expect(await !f.store.handleControl(.jobProgress("stale"), owner: owner).ok)
  }

  @Test func interruptedJobReportsBlockerOnlyOnce() async throws {
    let f = try Fixture()
    defer { f.close() }
    let job = try f.start("hold")
    let task = try #require(f.store.delegationTask(id: job.id))
    f.store.recoverInterruptedTask(task, processGone: false)
    f.store.recoverInterruptedTask(task, processGone: false)
    try #require(f.store.save())
    try await f.until { f.lines("events").contains { $0.contains("Background job updates:") } }
    let events = try f.store.context.fetch(FetchDescriptor<BotEvent>())
    #expect(events.filter { $0.kind == .workerProgress }.count == 1)
    let reason = try #require(task.freezeReason)
    #expect(f.lines("events").contains { $0.contains(reason) })
    try f.signal("wake")
  }

  @Test func concurrentHistoryKeepsEarlierDetailsWithoutPrivateMessages() async throws {
    let f = try Fixture()
    defer { f.close() }
    let detail = String(repeating: "x", count: 900) + "remember-orchid"
    for i in 0..<19 {
      let m = Message(role: .user, text: i == 0 ? detail : "older-\(i)-entry", sequence: i)
      if i == 1 { m.senderRuntime = RuntimeKind.local.rawValue }
      m.hidden = i == 2
      m.delivery = .handled
      f.thread.messages.append(m)
    }
    try #require(f.store.save())
    try await f.overlap()
    let side = try #require(f.lines("events").last(where: { $0.contains("request-B") }))
    #expect(side.contains("remember-orchid"))
    #expect(!side.contains("older-1-entry") && !side.contains("older-2-entry"))
    #expect(side.contains("activity=bash"))
    try f.signal("primary")
  }

  @Test func lateCancelledEventsCannotResurrectJob() throws {
    let f = try Fixture()
    defer { f.close() }
    let job = try f.start("hold")
    let worker = try #require(f.thread.messages.first)
    let callback = f.store.eventHandler(for: worker, in: f.thread)
    #expect(f.store.colleagueCancelJob(id: job.id, in: f.thread).accepted)
    callback(.text("late result"))
    callback(.done)
    #expect(f.store.delegationSnapshot(for: job.id)?.status == .cancelled)
    #expect(worker.run?.status == .cancelled)
    #expect(f.store.pendingColleagueCompletions.isEmpty)
  }

  @Test(arguments: [false, true])
  func suspendedJobReopensSameSession(waiting: Bool) async throws {
    let f = try Fixture()
    defer { f.close() }
    let job = try f.start("hold")
    let session = try #require(job.workerSessionID)
    #expect(session == session.lowercased())
    try await f.until { f.thread.messages.first?.run?.steps.isEmpty == false }
    let result = waiting
      ? f.store.colleagueWaitJob(id: job.id, waitFor: "build", summary: "submitted", nextStep: "verify", in: f.thread)
      : f.store.colleaguePauseJob(id: job.id, reason: "pause", in: f.thread)
    #expect(result.snapshot?.status == (waiting ? .waiting : .paused))
    try await f.until { f.lines("events").contains { $0.contains(" abort ") } }
    #expect(f.store.colleagueResumeJob(id: job.id, note: "continue-now", in: f.thread).accepted)
    try await f.until { f.lines("argv").count == 2 }
    #expect(f.lines("argv").allSatisfy { $0.contains("\"--session-id\", \"\(session)\"") })
    #expect(f.thread.cliSessionID == nil)
    try f.signal("workers")
    try await f.until { f.store.delegationSnapshot(for: job.id)?.status == .succeeded }
    #expect(f.store.delegationSnapshot(for: job.id)?.resultSummary == "finished \(job.id)")
  }

  @Test(arguments: ["Session not found", "Provider unavailable"])
  func onlyExplicitMissingSessionRecreatesPrimary(_ error: String) async throws {
    let f = try Fixture()
    defer { f.close() }
    try f.signal("primary")
    #expect(f.store.send("first", in: f.thread))
    try await f.until { !f.store.isBusy(f.thread) }
    let session = try #require(f.thread.cliSessionID)
    f.store.discardResident(f.thread)
    try f.signal("failure", error)
    #expect(f.store.send("second", in: f.thread))
    try await f.until { !f.store.isBusy(f.thread) }
    let missing = error == "Session not found"
    #expect((f.thread.cliSessionID != session) == missing)
    #expect(f.lines("argv").count == (missing ? 3 : 2))
    #expect(f.thread.orderedMessages.last?.run?.status == (missing ? .completed : .failed))
  }
}
