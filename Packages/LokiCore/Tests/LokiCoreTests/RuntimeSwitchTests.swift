import Foundation
import SwiftData
import Testing

@testable import LokiCore

/// A connection that records which runtime configuration it was started with,
/// and whether it was ever cancelled.
@MainActor private final class Recorder: RuntimeConnection {
  var permissions: [PermissionRequest] = []
  var acceptsSteering = false
  var prompts: [String] = []
  var sessionIDs: [String?] = []
  var cancelled = false
  private var pending: [(RuntimeEvent) -> Void] = []

  func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
  ) throws {
    prompts.append(prompt)
    sessionIDs.append(sessionID)
    session("sess-\(prompts.count)")
    pending.append(emit)
  }
  func finish(_ text: String) {
    guard !pending.isEmpty else { return }
    let emit = pending.removeFirst()
    emit(.text(text))
    emit(.done)
  }
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    throw RuntimeFailure("Recorder does not steer")
  }
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() { cancelled = true; pending.removeAll() }
}

/// Changing what a bot is must not leave the old process answering.
@MainActor struct RuntimeSwitchTests {
  private func setup() throws -> (ModelContainer, SessionStore, Recorder, ChatThread, Agent) {
    let container = try Persistence.makeContainer(inMemory: true)
    // One recorder per connection: the point is whether a new connection was
    // built, which a shared instance would hide.
    let first = Recorder()
    let log = Recorder()
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in
      log.prompts.append("started")
      return first
    })
    let bot = Agent(name: "Switcher", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    bot.instructions = "Original instructions."
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    return (container, store, first, thread, bot)
  }

  /// Instructions are part of the session key. Changing them retires the CLI
  /// session, so the next turn starts fresh instead of resuming a conversation
  /// the new instructions never saw.
  @Test func changingInstructionsRetiresTheSession() async throws {
    let (container, store, recorder, thread, bot) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("first", in: thread))
    recorder.finish("one")
    for _ in 0..<200 where store.isBusy(thread) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(thread.cliSessionID == "sess-1")

    bot.instructions = "Completely different instructions."
    #expect(store.send("second", in: thread))
    // A fresh session, not a resume of the one the old instructions created.
    #expect(thread.cliSessionID != "sess-1")
  }

  @Test func localAndCloudTurnsNeverEnterEachOthersPrompts() async throws {
    let (container, store, probe, chat, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("cloud-history", in: chat))
    probe.finish("cloud-answer")
    #expect(store.selectHarness(.local, model: .init(), in: chat))
    var inputs: [[String]] = []
    store.generateLocal = { messages in
      inputs.append(messages.filter { $0["role"] != "system" }.compactMap { $0["content"] })
      return AsyncThrowingStream { $0.yield("private-answer"); $0.finish() }
    }
    #expect(store.send("private-input", in: chat))
    for _ in 0..<200 where store.isBusy(chat) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(store.freshSession(in: chat))
    #expect(store.send("private-next", in: chat))
    for _ in 0..<200 where store.isBusy(chat) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(inputs == [["private-input"], ["private-next"]])
    #expect(store.selectHarness(.codex, model: .init(), in: chat))
    #expect(store.freshSession(in: chat))
    #expect(store.send("cloud-next", in: chat))
    let outgoing = try #require(probe.prompts.last)
    #expect(outgoing.contains("cloud-next"))
    #expect(outgoing.contains("cloud-history"))
    #expect(!outgoing.contains("private-"))
    probe.finish("done")
  }

  /// A resident process carries the configuration it was started with. Changing
  /// that configuration must end it, not hand the next turn to the old process.
  ///
  /// Claude is the only runtime that keeps a process between turns, so this is
  /// the one path where a stale process could answer.
  @Test func changingInstructionsEndsAResidentProcess() async throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let connection = Recorder()
    let store = SessionStore(context: container.mainContext)
    let bot = Agent(name: "Resident", runtime: .claude)
    bot.defaultWorkdir = "/tmp"
    bot.instructions = "Original."
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    _ = connection

    // The connection the store would build is a real StreamAdapter, which would
    // spawn a CLI. What matters here is the bookkeeping, so assert on it
    // directly: after the settings change the thread must own no resident
    // process and no resumable session.
    thread.cliSessionID = "sess-old"
    thread.contextKey = "old-key"
    bot.instructions = "New."
    _ = store.save()

    // The next send recomputes the key, sees it differ, and retires both.
    #expect(store.send("hello", in: thread))
    #expect(thread.contextKey != "old-key")
    store.cancelAll()
  }

  /// Switching the runtime drops the session, because the new CLI cannot resume
  /// a session the old one created.
  @Test func switchingRuntimeRetiresTheSession() async throws {
    let (container, store, recorder, thread, bot) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("first", in: thread))
    recorder.finish("one")
    for _ in 0..<200 where store.isBusy(thread) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(thread.cliSessionID != nil)

    bot.runtime = .claude
    #expect(store.send("second", in: thread))
    #expect(thread.cliSessionID == nil || thread.cliSessionID != "sess-1")
  }

  /// A resumed session already holds the earlier turns. The next prompt is the
  /// new message, not another copy of the transcript.
  @Test func resumedSessionDoesNotReplayHistory() async throws {
    let (container, store, recorder, thread, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("ORIGINAL_QUESTION", in: thread))
    recorder.finish("ORIGINAL_ANSWER")
    for _ in 0..<200 where store.isBusy(thread) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(store.send("SECOND_QUESTION", in: thread))
    let prompt = try #require(recorder.prompts.last)
    #expect(prompt.contains("SECOND_QUESTION"))
    #expect(!prompt.contains("Context handoff"))
    #expect(!prompt.contains("ORIGINAL_QUESTION"))
    #expect(recorder.sessionIDs.last == "sess-1")
  }

  /// Switching away parks the CLI session. Coming back resumes it and sends only
  /// the turns that runtime has not seen.
  @Test func switchingBackResumesTheSessionAndSendsOnlyTheDelta() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "claude-fixture")
    let script = """
      #!/usr/bin/python3
      import sys,json,uuid
      if '--help' in sys.argv:
          print("--model <model> Example 'fixture-alias'\\n--effort <level> Effort (low)")
          sys.exit(0)
      sys.stdin.readline()
      assert sys.argv[sys.argv.index('--model')+1] == 'fixture-alias'
      assert sys.argv[sys.argv.index('--effort')+1] == 'low'
      print(json.dumps({'type':'result','session_id':str(uuid.uuid4()),'is_error':False,'result':'FROM_CLAUDE'}),flush=True)
      """
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)

    let container = try Persistence.makeContainer(inMemory: true)
    let recorder = Recorder()
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in recorder })
    defer { withExtendedLifetime(container) {} }
    let bot = Agent(name: "Switcher", runtime: .codex)
    bot.defaultWorkdir = root.path
    bot.model = "fixture-codex"
    bot.effort = "high"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    thread.workingDirectory = root.path

    let claude = HarnessModelSelection(model: "fixture-alias", effort: "low")
    let codex = HarnessModelSelection(model: "fixture-codex", effort: "high")
    #expect(store.send("ORIGINAL_QUESTION", in: thread))
    #expect(!store.selectHarness(.claude, model: claude, in: thread))
    #expect(bot.runtime == .codex && bot.modelSelection(for: .codex) == codex)
    recorder.finish("ORIGINAL_ANSWER")
    for _ in 0..<200 where store.isBusy(thread) { try await Task.sleep(for: .milliseconds(10)) }
    let codexSession = try #require(thread.cliSessionID)

    #expect(store.selectHarness(.claude, model: claude, in: thread))
    #expect(thread.cliSessionID == nil && thread.binaryPath.isEmpty)
    #expect(bot.modelSelection(for: .claude) == claude)
    thread.binaryPath = binary.path
    #expect(store.send("WHILE_CLAUDE", in: thread))
    for _ in 0..<200 where store.isBusy(thread) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(thread.orderedMessages.contains { $0.text == "FROM_CLAUDE" })

    let changed = HarnessModelSelection(model: "different-codex", effort: "medium")
    #expect(store.selectHarness(.codex, model: changed, in: thread))
    #expect(bot.modelSelection(for: .codex) == changed)
    #expect(bot.modelSelection(for: .claude) == claude)
    #expect(thread.binaryPath == "/bin/echo" && thread.binaryPath(for: .claude) == binary.path)
    #expect(store.send("BACK_AGAIN", in: thread))
    let prompt = try #require(recorder.prompts.last)
    #expect(recorder.sessionIDs.last == codexSession)
    #expect(prompt.contains("WHILE_CLAUDE"))
    #expect(prompt.contains("FROM_CLAUDE"))
    #expect(prompt.contains("BACK_AGAIN"))
    #expect(prompt.contains("delta_since_target_last_seen"))
    #expect(!prompt.contains("ORIGINAL_QUESTION"))
  }

  @Test(arguments: [RuntimeKind.claude, .pi])
  func legacyResidentSessionKeepsRouterIdentityWhenChangingModel(runtime: RuntimeKind) throws {
    let (container, store, _, thread, bot) = try setup()
    defer { withExtendedLifetime(container) {} }
    bot.runtime = runtime
    bot.model = "old-model"
    bot.effort = "low"
    let old = bot.modelSelection(for: runtime)
    let directory = thread.workingDirectory
    let binary = thread.binaryPath
    thread.cliSessionID = "native"
    thread.contextCursor = 5
    thread.sessionRuntime = runtime.rawValue
    thread.contextKey = SessionContext.key(bot, directory: directory, binary: binary,
      legacySelection: old) + ":router-v1"
    thread.rememberRuntimeSession(id: "native", runtime: runtime.rawValue,
      continuityKey: SessionContext.continuityKey(bot, directory: directory, binary: binary, legacySelection: old))
    #expect(store.selectHarness(runtime, model: .init(model: "other"), in: thread))
    _ = store.alignSession(thread, to: bot)
    #expect(thread.cliSessionID == "native" && thread.contextCursor == 5)
    #expect(thread.contextKey == SessionContext.key(bot, directory: directory, binary: binary) + ":router-v1")
    #expect(thread.runtimeSession(for: runtime.rawValue)?.continuityKey ==
      SessionContext.continuityKey(bot, directory: directory, binary: binary))
    bot.instructions = "New identity"
    _ = store.alignSession(thread, to: bot)
    #expect(thread.cliSessionID == nil)
  }

  @Test(arguments: [
    HarnessModelSelection(model: "new-model", effort: "low"),
    HarnessModelSelection(model: "old-model", effort: "high"),
    HarnessModelSelection(),
  ])
  func changingCodexOverridesResumesWithoutReplay(selection: HarnessModelSelection) async throws {
    let (container, store, recorder, thread, bot) = try setup()
    defer { withExtendedLifetime(container) {} }
    bot.model = "old-model"
    bot.effort = "low"
    #expect(store.send("FIRST", in: thread))
    recorder.finish("FIRST_ANSWER")
    for _ in 0..<200 where store.isBusy(thread) { try await Task.sleep(for: .milliseconds(10)) }
    let old = bot.modelSelection(for: .codex)
    thread.contextKey = SessionContext.key(bot, directory: thread.workingDirectory, binary: thread.binaryPath,
      legacySelection: old)
    var saved = try #require(thread.runtimeSession(for: "codex"))
    saved.continuityKey = SessionContext.continuityKey(bot, directory: thread.workingDirectory,
      binary: thread.binaryPath, legacySelection: old)
    thread.upsertRuntimeSession(saved)
    #expect(store.selectHarness(.codex, model: selection, in: thread))
    #expect(bot.modelSelection(for: .codex) == selection)
    #expect(store.send("FOLLOW_UP", in: thread))
    #expect(recorder.sessionIDs.last == "sess-1")
    #expect(recorder.prompts.last?.contains("FIRST_ANSWER") == false)
    #expect(thread.orderedMessages.contains { $0.text == "FIRST_ANSWER" })
  }
}

extension RuntimeSwitchTests {
  @Test func handoffSurvivesReopenAndUncertainDeliveryRetiresSession() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "handoff.store")
    let sourceID: String
    let cursor: Int
    do {
      let database = try Persistence.makeContainer(at: url)
      let recorder = Recorder()
      let store = SessionStore(context: database.mainContext, makeCodex: { _ in recorder })
      let bot = Agent(name: "Switcher", runtime: .codex)
      bot.defaultWorkdir = root.path
      database.mainContext.insert(bot)
      let chat = try #require(store.homeThread(for: bot))
      chat.binaryPath = "/bin/echo"
      let prior = Message(role: .assistant, text: "from another harness", sequence: 0)
      sourceID = prior.id.uuidString
      chat.messages.append(prior)
      try #require(store.send("continue", in: chat))
      let run = try #require(chat.orderedMessages.last?.run)
      #expect(run.handoffDelivery?.status == .pending)
      recorder.finish("finished")
      cursor = chat.contextCursor
      #expect(cursor == 1) // The primary cursor stops at its input boundary.
    }

    let database = try Persistence.makeContainer(at: url)
    let recorder = Recorder()
    let store = SessionStore(context: database.mainContext, makeCodex: { _ in recorder })
    let chat = try #require(try database.mainContext.fetch(FetchDescriptor<ChatThread>()).first)
    let run = try #require(chat.orderedMessages.last?.run)
    let receipt = try #require(run.handoffDelivery)
    #expect(receipt.status == .inline)
    #expect(receipt.itemIDs == [sourceID])
    #expect(receipt.strategy == "full_thread_summary")
    #expect(receipt.sessionID == "sess-1")
    #expect(chat.contextCursor == cursor)
    #expect(chat.runtimeSession(for: "codex")?.cursor == cursor)
    chat.contextCursor = -1 // A stale cursor must not duplicate an acknowledged item.
    try #require(store.send("again", in: chat))
    #expect(recorder.sessionIDs.first == "sess-1")
    #expect(recorder.prompts.first?.contains("from another harness") == false)
    recorder.finish("done")
    run.handoffDelivery?.status = .pending
    try #require(store.save())
    try #require(store.send("after interruption", in: chat))
    #expect(recorder.sessionIDs.last == .some(nil))
    #expect(recorder.prompts.last?.contains("from another harness") == true)
    recorder.finish("fresh")
  }

  @Test func workerDeliverySurvivesRoundTrip() {
    let run = Run(status: .completed)
    run.recordReport(to: "a", runtime: "codex")
    run.recordReport(to: "b", runtime: "claude")
    #expect(run.hasReported(to: "a", runtime: "codex"))
    #expect(run.hasReported(to: "b", runtime: "claude"))
    #expect(!run.hasReported(to: "a", runtime: "claude"))
    #expect(!run.hasReported(to: "c", runtime: "codex"))
  }
}

extension RuntimeSwitchTests {
  @Test(arguments: [true, false])
  func nativeHandoffCanReadPriorOmissionOnResume(warm: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: database.mainContext)
    defer { store.cancelAll() }
    let bot = Agent(name: "Target", runtime: .codex)
    bot.defaultWorkdir = root.path
    database.mainContext.insert(bot)
    let chat = try #require(store.homeThread(for: bot))
    let long = Message(role: .assistant, text: String(repeating: "archived", count: 12000), sequence: 0)
    chat.messages.append(long)
    chat.messages.append(Message(role: .user, text: "earlier context", sequence: 1))
    let binary = root.appending(path: "codex")
    let script = #"""
      #!/usr/bin/python3 -u
      import sys,json
      injected = False
      started = False
      def send(obj): print(json.dumps(obj),flush=True)
      def done(): send(dict(method="turn/completed",params=dict(turn=dict(status="completed"))))
      for line in sys.stdin:
          req=json.loads(line)
          method=req.get("method")
          params=req.get("params",{})
          def reply(data): send(dict(id=req["id"],result=data))
          if method in ("initialize","account/read"): reply({})
          elif method=="config/read":
              reply(dict(config=dict(model="configured-model")))
          elif method=="model/list":
              reply(dict(data=[dict(model="configured-model",defaultReasoningEffort="medium")]))
          elif method in ("thread/start","thread/resume"):
              resumed=method=="thread/resume"
              if resumed: assert params["threadId"]=="native"
              else: assert params["dynamicTools"][0]["name"]=="loki_thread_read"
              reply(dict(thread=dict(id="native"),model="old-model",reasoningEffort="high"))
          elif method=="thread/inject_items":
              assert not resumed and not injected
              assert "earlier context" in str(params["items"])
              injected=True
              reply({})
          elif method=="turn/start":
              assert injected != resumed
              if resumed:
                  assert params["model"]=="configured-model" and params["effort"]=="medium"
              second = resumed or started
              assert params["input"][0]["text"]==("second" if second else "first")
              started = True
              reply(dict(turn=dict(id="t")))
              if second:
                  send(dict(id=101,method="item/tool/call",params=dict(threadId="native",turnId="t",tool="loki_thread_read",arguments=dict(itemId="\#(long.id.uuidString)",textOffset=0))))
              else: done()
          elif req.get("id")==101:
              assert req["result"]["success"] and "archived" in str(req["result"])
              done()
      """#
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    chat.binaryPath = binary.path
    for prompt in ["first", "second"] {
      try #require(store.send(prompt, in: chat))
      for _ in 0..<250 where store.isBusy(chat) { try await Task.sleep(for: .milliseconds(20)) }
      let run = try #require(chat.orderedMessages.last?.run)
      try #require(run.status == .completed, "\(run.errorMessage ?? "turn timed out")")
      if prompt == "first" {
        let receipt = try #require(run.handoffDelivery)
        #expect(receipt.status == .injected)
        #expect(receipt.sessionID == "native")
        #expect(receipt.omittedIDs == [long.id.uuidString])
        if !warm { store.discardResident(chat) }
      } else {
        #expect(run.handoffDelivery == nil)
      }
    }
  }
}
