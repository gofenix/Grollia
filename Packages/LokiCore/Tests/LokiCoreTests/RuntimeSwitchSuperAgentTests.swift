import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor struct RuntimeSwitchSuperAgentTests {
  @MainActor private final class CodexProbe: RuntimeConnection {
    let permissions: [PermissionRequest] = []
    let acceptsSteering = false
    var prompts: [String] = []
    var sessions: [String?] = []
    var output: ((RuntimeEvent) -> Void)?

    func start(binary: String, directory: String, sessionID: String?, prompt: String,
      images: [AttachmentStore.Image], session: @escaping (String) -> Void,
      emit: @escaping (RuntimeEvent) -> Void) throws {
      prompts.append(prompt)
      sessions.append(sessionID)
      output = emit
      session("codex-native")
    }
    func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {}
    func answer(_ request: PermissionRequest, approve: Bool) {}
    func cancel() { output = nil }
  }

  @MainActor private final class Fixture {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let container: ModelContainer
    let store: SessionStore
    let thread: ChatThread
    let codex = CodexProbe()

    init() throws {
      container = try Persistence.makeContainer(inMemory: true)
      store = SessionStore(context: container.mainContext, controlBridgeBaseDirectory: root,
        makeCodex: { [codex] _ in codex })
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let binary = root.appending(path: "pi")
      try #"""
        #!/usr/bin/python3 -u
        import sys, os, json
        job=os.environ['FIXTURE_JOB']
        def log(text):
            with open('events', 'a') as f: f.write(job+' '+text+'\n')
        log('start '+json.dumps(sys.argv[1:]))
        for line in sys.stdin:
            obj=json.loads(line)
            cmd=obj['type']
            log(cmd+' '+json.dumps(obj.get('message','')))
            if cmd=='abort':
                print('{"type":"agent_settled","aborted":true}')
            elif job=='host':
                print('{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"pi-answer"}}')
                print('{"type":"agent_settled"}')
            elif cmd=='prompt':
                print('{"type":"tool_execution_start","toolCallId":"t","toolName":"bash","args":{"command":"hold"}}')
        """#.write(to: binary, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
      let bot = try #require(store.createBot(name: "Switcher", runtime: .pi, workdir: root.path))
      thread = try #require(store.homeThread(for: bot))
      thread.binaryPath = binary.path
      store.colleagueEnvironmentProvider = { _, _, job, _ in ["FIXTURE_JOB": job?.uuidString ?? "host"] }
    }

    func close() {
      store.cancelAll()
      try? FileManager.default.removeItem(at: root)
    }

    var events: [String] {
      let text = (try? String(contentsOf: root.appending(path: "events"), encoding: .utf8)) ?? ""
      return text.split(separator: "\n").map(String.init)
    }

    func until(_ ready: () -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(10)
      while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
      try #require(ready())
    }

    func start() async throws -> DelegationTask {
      let job = try #require(store.colleagueStartJob(goal: "Job A", priority: .named, in: thread).snapshot)
      try await until { self.events.contains { $0.hasPrefix("\(job.id) prompt ") } }
      return try #require(store.delegationTask(id: job.id))
    }

    func switchToCodex() throws {
      try #require(store.selectHarness(.codex, model: .init(model: "new-model", effort: "high"), in: thread))
      thread.binaryPath = "/bin/echo"
    }
  }

  @Test func roundTripSteersOriginalWorkerAndRestoresOnlyUnseenConversation() async throws {
    let f = try Fixture()
    defer { f.close() }
    let store = f.store, thread = f.thread
    try #require(store.send("seen-before-switch", in: thread))
    try await f.until { !store.isBusy(thread) }
    let native = try #require(thread.cliSessionID)
    let cursor = thread.contextCursor
    let host = try #require(store.resident[thread.id])
    let job = try await f.start()
    let worker = try #require(store.workerAdapters[job.id] as? StreamAdapter)
    let token = try #require(worker.controlToken)
    let binary = job.launchBinary, model = job.launchModel, effort = job.launchEffort
    job.resultSummary = "checkpoint-one"
    try f.switchToCodex()
    #expect(host.controlToken == nil)
    #expect(store.resident[thread.id] == nil)
    #expect(thread.runtimeSession(for: "pi")?.sessionID == native)
    #expect(thread.runtimeSession(for: "pi")?.cursor == cursor)
    let steer = store.colleagueSteerJob(id: job.id, note: "updated-plan", expectedRevision: 1, in: thread)
    #expect(steer.snapshot?.revision == 2)
    try await f.until { f.events.contains { $0.hasPrefix("\(job.id) steer ") && $0.contains("updated-plan") } }
    try #require(store.send("while-away", in: thread))
    let away = try #require(f.codex.prompts.first)
    f.codex.output?(.text("codex-answer"))
    f.codex.output?(.done)
    try await f.until { !store.isBusy(thread) }
    try #require(store.selectHarness(.pi, model: .init(), in: thread))
    #expect(thread.cliSessionID == native)
    #expect(thread.contextCursor == cursor)
    try #require(store.send("progress-now", in: thread))
    try await f.until { !store.isBusy(thread) }
    let back = try #require(f.events.last { $0.hasPrefix("host prompt ") })
    for prompt in [away, back] {
      for item in [job.id.uuidString, "revision=2", "status=running", "Job A", "updated-plan", "checkpoint-one"] {
        #expect(prompt.contains(item))
      }
    }
    #expect(back.contains("Active jobs:"))
    #expect(back.contains("while-away") && back.contains("codex-answer"))
    #expect(!back.contains("seen-before-switch") && !back.contains("pi-answer"))
    #expect(f.events.last { $0.hasPrefix("host start ") }?.contains(native) == true)
    #expect(f.events.filter { $0.hasPrefix("\(job.id) start ") }.count == 1)
    #expect(store.workerAdapters[job.id] === worker)
    #expect(worker.controlToken == token)
    #expect(job.launchRuntime == "pi" && job.launchBinary == binary)
    #expect(job.launchModel == model && job.launchEffort == effort)
  }

  @Test(arguments: [false, true])
  func resumeUsesCurrentHarnessAndOnlyCompatibleSession(switchRuntime: Bool) async throws {
    let f = try Fixture()
    defer { f.close() }
    let store = f.store, thread = f.thread
    let job = try await f.start()
    let native = try #require(job.workerSessionID)
    try #require(store.colleagueWaitJob(id: job.id, waitFor: "CI", summary: "submitted-once", in: thread).accepted)
    if switchRuntime { try f.switchToCodex() }
    try #require(store.colleagueResumeJob(id: job.id, note: "verify", in: thread).accepted)
    let prompt: String
    if switchRuntime {
      try await f.until { !f.codex.prompts.isEmpty }
      #expect(job.launchRuntime == "codex" && job.launchBinary == "/bin/echo")
      #expect(job.launchModel == "new-model" && job.launchEffort == "high")
      #expect(job.workerSessionID == nil)
      #expect(f.codex.sessions == [nil])
      prompt = try #require(f.codex.prompts.first)
    } else {
      try await f.until { f.events.filter { $0.hasPrefix("\(job.id) prompt ") }.count == 2 }
      #expect(job.workerSessionID == native)
      #expect(f.events.filter { $0.hasPrefix("\(job.id) start ") && $0.contains(native) }.count == 2)
      prompt = try #require(f.events.last { $0.hasPrefix("\(job.id) prompt ") })
    }
    #expect(prompt.contains("Continue this job from its saved progress. Check prior effects before repeating work."))
    #expect(prompt.contains("submitted-once") && prompt.contains("verify"))
    #expect(job.previousWorkerMessageIDs == [job.id])
  }
}
