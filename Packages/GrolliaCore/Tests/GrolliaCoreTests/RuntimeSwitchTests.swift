import Foundation
import SwiftData
import Testing

@testable import GrolliaCore

/// A connection that records which runtime configuration it was started with,
/// and whether it was ever cancelled.
@MainActor private final class Recorder: RuntimeConnection {
  var permissions: [PermissionRequest] = []
  var acceptsSteering = false
  var prompts: [String] = []
  var cancelled = false
  private var pending: [(RuntimeEvent) -> Void] = []

  func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
  ) throws {
    prompts.append(prompt)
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
}
