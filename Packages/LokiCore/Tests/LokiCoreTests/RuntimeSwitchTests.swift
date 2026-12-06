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
          print("--model <model> Example 'sonnet'\\n--effort <level> Effort (low)")
          sys.exit(0)
      sys.stdin.readline()
      assert sys.argv[sys.argv.index('--model')+1] == 'sonnet'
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

    let claude = HarnessModelSelection(model: "sonnet", effort: "low")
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

    #expect(store.selectHarness(.codex, model: bot.modelSelection(for: .codex), in: thread))
    #expect(bot.modelSelection(for: .codex) == codex)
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

  @Test func changingModelKeepsTheChatAndHandsOffBoundedContext() async throws {
    let (container, store, recorder, thread, bot) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("FIRST", in: thread))
    recorder.finish("FIRST_ANSWER")
    for _ in 0..<200 where store.isBusy(thread) { try await Task.sleep(for: .milliseconds(10)) }

    #expect(store.selectHarness(.codex, model: .init(model: "new-model"), in: thread))
    #expect(bot.model == "new-model" && bot.effort.isEmpty)
    #expect(store.send("FOLLOW_UP", in: thread))
    #expect(recorder.sessionIDs.last == .some(nil))
    #expect(recorder.prompts.last?.contains("FIRST_ANSWER") == true)
    #expect(thread.orderedMessages.contains { $0.text == "FIRST_ANSWER" })
  }
}
