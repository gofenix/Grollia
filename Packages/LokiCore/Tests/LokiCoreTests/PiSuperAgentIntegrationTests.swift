import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor struct PiSuperAgentIntegrationTests {
  @MainActor private final class Fixture {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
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
        import json, os, pathlib, subprocess, sys
        def ctl(*args, code=0):
            p = subprocess.run(['loki-ctl', *args], capture_output=True, text=True)
            assert p.returncode == code, (args, p.returncode, p.stderr)
            if code: assert p.stderr.strip()
            return p.stdout.strip()
        def answer(text):
            print(json.dumps(dict(type='message_update',assistantMessageEvent=dict(type='text_delta',delta=text))))
        assert sys.argv[sys.argv.index('--skill')+1].endswith('/loki-colleague/SKILL.md')
        assert os.environ['PATH'].split(':')[1] == '/fixture'
        for line in sys.stdin:
            cmd = json.loads(line)
            msg = cmd.get('message','')
            if cmd['type'] == 'abort':
                print('{"type":"agent_settled","aborted":true}')
                continue
            if os.environ['ROLE'] == 'worker':
                if 'waiting-task' in msg:
                    ctl('job','wait','--for','build','--summary','submitted')
                    continue
                if 'parent-task' in msg:
                    ctl('job','start','child-task')
                    ctl('job','escalate','check child')
                elif 'child-task' not in msg:
                    continue
                answer('finished')
            elif '--no-session' in sys.argv:
                assert msg.index('hold-open') < msg.index('Current user message') < msg.rindex('side')
                answer(ctl('job','list'))
            elif 'Background job updates:' in msg or 'Reminder: wake-check' in msg:
                ctl('silent')
            elif 'run-controls' in msg:
                job = ctl('job','start','hold-task').split()[0]
                assert job in ctl('job','list')
                assert 'hold-task' in ctl('job','show',job)
                assert 'rev=2' in ctl('job','steer',job,'change','--revision','1')
                ctl('job','cancel',job,'--revision','1',code=1)
                assert 'paused' in ctl('job','pause',job)
                ctl('job','resume',job)
                assert 'cancelled' in ctl('job','cancel',job)
                ctl('job','wait','--for','build','--summary','sent',code=1)
                assert 'subscription=' in ctl('watch','GiT',os.getcwd(),'--criteria','merged')
                ctl('remind','1','wake-check')
                answer('controls-ok')
            elif 'spawn-parent' in msg:
                ctl('job','start','parent-task')
                answer('started')
            elif 'second-turn' in msg:
                ctl('silent')
                answer('second')
            elif 'hold-open' in msg:
                continue
            elif 'long-reminder' in msg:
                ctl('remind','600','later')
                answer('scheduled')
            else:
                answer(ctl('job','list'))
            print('{"type":"agent_settled"}')
        """#.write(to: binary, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
      let bot = try #require(store.createBot(name: "Pi", runtime: .pi, workdir: root.path))
      thread = try #require(store.homeThread(for: bot))
      thread.binaryPath = binary.path
      store.colleagueEnvironmentProvider = { _, _, _, worker in
        ["ROLE": worker ? "worker" : "host", "PATH": "/fixture:/usr/bin:/bin"]
      }
    }

    func close() {
      store.cancelAll()
      try? FileManager.default.removeItem(at: root)
    }

    func wait(_ condition: () -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(12)
      while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
      try #require(condition())
    }

    func send(_ text: String) async throws -> Message {
      try #require(store.send(text, in: thread))
      let reply = try #require(thread.orderedMessages.last)
      try await wait { reply.run?.status != .running }
      try #require(reply.run?.status == .completed, "\(reply.run?.errorMessage ?? "")")
      return reply
    }

    var events: [BotEvent] { (try? container.mainContext.fetch(FetchDescriptor<BotEvent>())) ?? [] }
  }

  @concurrent private func probe(_ executable: URL, environment: [String: String],
    arguments: [String] = ["job", "list"]) async throws -> Int32 {
    let process = Process()
    process.executableURL = executable
    process.environment = environment
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
  }

  @Test func warmTokenTracksCurrentRunAndDiesOnDiscard() async throws {
    let f = try Fixture()
    defer { f.close() }
    let first = try await f.send("first-turn")
    let stream = try #require(f.store.resident[f.thread.id])
    let env = stream.extraEnvironment
    let bridge = try #require(f.store.controlBridge)
    f.store.markRepliesRead(in: f.thread, through: first.sequence)
    let second = try await f.send("second-turn")
    #expect(f.store.resident[f.thread.id] === stream)
    #expect(stream.controlToken == env["LOKI_CTL_TOKEN"])
    #expect(!first.hidden && second.hidden)
    #expect(f.thread.firstUnreadReplySequence == nil)
    #expect(try await probe(bridge.executableURL, environment: env) == 0)
    f.store.discardResident(f.thread)
    #expect(try await probe(bridge.executableURL, environment: env) == 1)
    f.store.cancelAll()
    #expect(!FileManager.default.fileExists(atPath: bridge.socketPath))
  }

  @Test func realCommandsWatchAndReminder() async throws {
    let f = try Fixture()
    defer { f.close() }
    let reply = try await f.send("run-controls")
    #expect(reply.text == "controls-ok")
    #expect(f.store.colleagueListJobs(in: f.thread).first?.status == .cancelled)
    let subscription = try #require(f.container.mainContext.fetch(FetchDescriptor<Subscription>()).first)
    #expect(subscription.sourceKind == .localGit && subscription.impactCriteria == "merged")
    try await f.wait { f.events.contains { $0.kind == .timerFired && $0.status == .consumed } }
    #expect(f.thread.messages.contains { $0.hidden && $0.text == "Reminder: wake-check" && $0.delivery == .handled })
    #expect(f.store.reminderTimers.isEmpty)
  }

  @Test func workerCanLaunchAnotherWorkerAndEscalate() async throws {
    let f = try Fixture()
    defer { f.close() }
    _ = try await f.send("spawn-parent")
    try await f.wait { f.events.filter { $0.kind == .workerFinished && $0.status == .consumed }.count == 2 }
    #expect(f.events.contains { $0.kind == .workerEscalated && $0.status == .consumed })
    #expect(Set(f.store.colleagueListJobs(in: f.thread).map(\.prompt)) == ["parent-task", "child-task"])
    #expect(f.thread.messages.contains { $0.text == "check child" && !$0.hidden })
  }

  @Test func concurrentTokenEndsIndependently() async throws {
    let f = try Fixture()
    defer { f.close() }
    try #require(f.store.send("hold-open", in: f.thread))
    let resident = try #require(f.store.resident[f.thread.id])
    try #require(f.store.send("side", in: f.thread))
    let side = try #require(f.store.concurrentTurns.values.first as? StreamAdapter)
    let env = side.extraEnvironment
    let bridge = try #require(f.store.controlBridge)
    try await f.wait { f.store.concurrentTurns.isEmpty }
    #expect(f.thread.orderedMessages.last?.text == "No jobs")
    #expect(try await probe(bridge.executableURL, environment: env) == 1)
    #expect(try await probe(bridge.executableURL, environment: resident.extraEnvironment) == 0)
  }

  @Test func workerWaitDefaultsToItsOwnJobAndRevokesOnExit() async throws {
    let f = try Fixture()
    defer { f.close() }
    let job = try #require(f.store.colleagueStartJob(goal: "waiting-task", in: f.thread).snapshot)
    let stream = try #require(f.store.workerAdapters.values.first as? StreamAdapter)
    let env = stream.extraEnvironment
    let bridge = try #require(f.store.controlBridge)
    try await f.wait { f.store.workerAdapters.isEmpty }
    #expect(f.store.delegationSnapshot(for: job.id)?.status == .waiting)
    #expect(try await probe(bridge.executableURL, environment: env) == 1)
  }

  @Test(arguments: [false, true])
  func shutdownPreservesTimersAndArchiveDiscardsThem(archive: Bool) async throws {
    let f = try Fixture()
    defer { f.close() }
    _ = try await f.send("long-reminder")
    let timer = try #require(f.events.first)
    #expect(timer.status == .pending)
    if archive { f.store.archive(f.thread, archived: true) } else { f.store.cancelAll() }
    #expect(f.store.reminderTimers.isEmpty)
    if archive {
      #expect(timer.status == .discarded)
    } else {
      #expect(timer.status == .pending)
      timer.createdAt = Date.now.addingTimeInterval(-601)
      try f.store.context.save()
      let next = SessionStore(context: ModelContext(f.container), controlBridgeBaseDirectory: f.root)
      defer { next.cancelAll() }
      next.colleagueEnvironmentProvider = f.store.colleagueEnvironmentProvider
      next.resumePendingWork()
      next.resumePendingWork()
      let restored = try #require(next.fetchThread(f.thread.id))
      try await f.wait { restored.messages.contains { $0.text == "Reminder: later" && $0.delivery == .handled } }
      #expect(restored.messages.filter { $0.text == "Reminder: later" }.count == 1)
      let saved = try next.context.fetch(FetchDescriptor<BotEvent>())
      #expect(saved.first?.status == .consumed)
      #expect(next.reminderTimers.isEmpty)
    }
  }

  @Test func controlPausePublishesWorkerWithoutAnotherChatTurn() async throws {
    let f = try Fixture()
    defer { f.close() }
    try #require(f.store.send("hold-open", in: f.thread))
    let host = try #require(f.store.resident[f.thread.id])
    let bridge = try #require(f.store.controlBridge)
    let job = try #require(f.store.colleagueStartJob(goal: "hold-task", in: f.thread).snapshot)
    let client = WorkspaceClient(store: f.store)
    let before = try #require(client.conversation(f.thread.id))
    let tick = f.store.workspaceLiveTick
    try #require(try await probe(bridge.executableURL, environment: host.extraEnvironment,
      arguments: ["job", "pause", job.id.uuidString]) == 0)
    #expect(f.store.workspaceLiveTick > tick)
    try await f.wait {
      client.messages(in: f.thread.id).first { $0.id == job.workerMessageID }?.delegationStatus == .paused
    }
    let after = try #require(client.conversation(f.thread.id))
    #expect(after.messages.count == before.messages.count)
    #expect(after.cursor > before.cursor)
  }

  @Test(arguments: [true, false])
  func workspaceControlsPausedWorker(resume: Bool) async throws {
    let f = try Fixture()
    defer { f.close() }
    let job = try #require(f.store.colleagueStartJob(goal: "hold-task", in: f.thread).snapshot)
    let id = try #require(job.workerMessageID)
    func command(_ body: WorkspaceCommandBody) throws {
      try #require(f.store.applyWorkspaceCommand(.init(body: body)).succeeded)
    }
    func conversation() throws -> WorkspaceConversation {
      try #require(f.store.workspaceConversation(f.thread.id))
    }
    _ = try conversation()
    try command(.pauseWorker(messageID: id))
    let paused = try #require(try conversation().messages.first { $0.id == id })
    #expect(paused.delegationStatus == .paused)
    #expect(paused.isActiveBackgroundJob)
    try await f.wait { f.store.workerAdapters.isEmpty }
    if resume {
      try command(.resumeWorker(messageID: id))
      try await f.wait { f.store.delegationTask(id: job.id)?.status == .running }
      let currentID = try #require(f.store.delegationTask(id: job.id)?.workerMessageID)
      let active = try conversation().messages.filter(\.isActiveBackgroundJob)
      #expect(active.map(\.id) == [currentID])
      let resumed = try #require(active.first)
      #expect(resumed.delegationStatus == .running)
      #expect(resumed.run?.status == .running)
    } else {
      try command(.stopWorker(messageID: id))
      #expect(f.store.delegationTask(id: job.id)?.status == .cancelled)
      #expect(try conversation().messages.allSatisfy { !$0.isActiveBackgroundJob })
    }
  }
}
