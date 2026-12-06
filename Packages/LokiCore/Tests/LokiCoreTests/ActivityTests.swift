import Foundation
import SwiftData
import Testing

@testable import LokiCore

/// A connection that never emits: the run stays live so activity can be inspected.
@MainActor private final class HoldingConnection: RuntimeConnection {
  var permissions: [PermissionRequest] = []
  var acceptsSteering = false
  func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
  ) throws {}
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    throw RuntimeFailure("Holding connection does not steer")
  }
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() {}
}

@MainActor struct ActivityTests {
  private func setup() throws -> (ModelContainer, SessionStore, HoldingConnection, ChatThread) {
    let container = try Persistence.makeContainer(inMemory: true)
    let connection = HoldingConnection()
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in connection })
    let bot = Agent(name: "Bot", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"  // The holding connection replaces process execution.
    return (container, store, connection, thread)
  }

  @Test func elapsedTextSwitchesFromSecondsToMinutes() {
    #expect(formatElapsed(0) == "0s")
    #expect(formatElapsed(12.4) == "12s")
    #expect(formatElapsed(59) == "59s")
    #expect(formatElapsed(60) == "1m")
    #expect(formatElapsed(75) == "1m 15s")
    #expect(formatElapsed(3660) == "61m")
    #expect(formatElapsed(-3) == "0s")
  }

  @Test func toolNamesMapToOneActionEach() {
    #expect(ToolActivity.classify(name: "commandExecution") == .runningCommand)
    #expect(ToolActivity.classify(name: "Bash") == .runningCommand)
    #expect(ToolActivity.classify(name: "Read") == .readingFiles)
    #expect(ToolActivity.classify(name: "Glob") == .readingFiles)
    #expect(ToolActivity.classify(name: "Grep") == .searchingCode)
    #expect(ToolActivity.classify(name: "fileChange") == .makingEdits)
    #expect(ToolActivity.classify(name: "Write") == .makingEdits)
    #expect(ToolActivity.classify(name: "webSearch") == .searchingWeb)
    #expect(ToolActivity.classify(name: "mcpToolCall") == .usingTool)
    #expect(ToolActivity.classify(name: "Task") == .working)
    // The summary never relabels a step whose own name is clear.
    #expect(ToolActivity.classify(name: "Read", summary: "run.sh") == .readingFiles)
    // A nameless step falls back to its summary.
    #expect(ToolActivity.classify(name: "Tool", summary: "grep TODO") == .searchingCode)
  }

  @Test func everyStageHasALabel() {
    let stages: [RunStage] = [.starting, .thinking, .writing, .waitingForApproval]
      + ToolActivity.allCases.map { .tool($0) }
    for stage in stages { #expect(!stage.label.isEmpty) }
    for activity in ToolActivity.allCases { #expect(!activity.label.isEmpty) }
  }

  @Test func stageFollowsTheRunEventByEvent() throws {
    let (container, store, _, thread) = try setup()
    defer {
      store.cancel(thread)
      withExtendedLifetime(container) {}
    }
    #expect(store.send("hi", in: thread))
    let reply = try #require(thread.orderedMessages.last)
    let startedAt = reply.createdAt
    let activity = try #require(store.activity(for: thread))
    #expect(activity.stage == .thinking)
    #expect(activity.startedAt == startedAt)
    #expect(activity.sender == "Bot")
    #expect(reply.run?.segments.isEmpty == true)

    store.apply(.thinkingStarted, reply: reply, thread: thread)
    #expect(store.activity(for: thread)?.stage == .thinking)
    #expect(reply.run?.segments.first?.kind == .thinking)
    store.apply(.toolUse(callID: "c1", name: "Bash", summary: "pwd"), reply: reply, thread: thread)
    #expect(store.activity(for: thread)?.stage == .tool(.runningCommand))
    store.apply(.toolResult(callID: "c1", summary: "/tmp", outcome: .success), reply: reply, thread: thread)
    #expect(store.activity(for: thread)?.stage == .thinking)
    store.apply(.text("done"), reply: reply, thread: thread)
    #expect(store.activity(for: thread)?.stage == .writing)
    store.apply(.done, reply: reply, thread: thread)
    #expect(store.activity(for: thread) == nil)
    #expect(store.activity(for: reply) == nil)
  }

  @Test func pendingPermissionOverridesTheStoredStage() throws {
    let (container, store, connection, thread) = try setup()
    defer {
      store.cancel(thread)
      withExtendedLifetime(container) {}
    }
    #expect(store.send("hi", in: thread))
    #expect(store.activity(for: thread)?.stage == .thinking)
    connection.permissions = [
      PermissionRequest(id: 1, method: "item/commandExecution/requestApproval", detail: "ls")
    ]
    #expect(store.activity(for: thread)?.stage == .waitingForApproval)
    connection.permissions = []
    #expect(store.activity(for: thread)?.stage == .thinking)
  }

  @Test func emptyReasoningRowIsVisibleOnlyWhileRunning() throws {
    let (container, store, _, thread) = try setup()
    defer {
      store.cancel(thread)
      withExtendedLifetime(container) {}
    }
    #expect(store.send("hi", in: thread))
    let reply = try #require(thread.orderedMessages.last)
    store.apply(.thinkingStarted, reply: reply, thread: thread)
    let rows = reply.traceRows
    #expect(rows.count == 1)
    if case .thinking(_, let text, let isLegacy) = rows[0] {
      #expect(text.isEmpty)
      #expect(!isLegacy)
    } else {
      Issue.record("Expected a live thinking row")
    }
    store.apply(.done, reply: reply, thread: thread)
    #expect(reply.traceRows.isEmpty)
  }

  @Test func summaryFillsTheRowOpenedByTheStartEvent() throws {
    let (container, store, _, thread) = try setup()
    defer {
      store.cancel(thread)
      withExtendedLifetime(container) {}
    }
    #expect(store.send("hi", in: thread))
    let reply = try #require(thread.orderedMessages.last)
    let run = try #require(reply.run)
    store.apply(.thinkingStarted, reply: reply, thread: thread)
    store.apply(.thinking("**Checking the file**"), reply: reply, thread: thread)
    #expect(run.segments.count == 1)
    let rows = reply.traceRows
    #expect(rows.count == 1)
    if case .thinking(_, let text, _) = rows[0] {
      #expect(text == "**Checking the file**")
    } else {
      Issue.record("Expected one merged thinking row")
    }
    #expect(reply.thinking == "**Checking the file**")
  }

  @Test func aSecondStartEventAfterAToolOpensANewRow() throws {
    let (container, store, _, thread) = try setup()
    defer {
      store.cancel(thread)
      withExtendedLifetime(container) {}
    }
    #expect(store.send("hi", in: thread))
    let reply = try #require(thread.orderedMessages.last)
    store.apply(.thinking("first"), reply: reply, thread: thread)
    store.apply(.toolUse(callID: "c1", name: "Read", summary: "a.txt"), reply: reply, thread: thread)
    store.apply(.toolResult(callID: "c1", summary: "ok", outcome: .success), reply: reply, thread: thread)
    store.apply(.thinkingStarted, reply: reply, thread: thread)
    let rows = reply.traceRows
    #expect(rows.count == 3)
    if case .thinking(_, let text, _) = rows[2] {
      #expect(text.isEmpty)
    } else {
      Issue.record("Expected a new live thinking row after the tool step")
    }
  }
  @Test func emptyLiveRowIsDroppedOnceTheRunStops() throws {
    let (container, store, _, thread) = try setup()
    defer {
      store.cancel(thread)
      withExtendedLifetime(container) {}
    }
    #expect(store.send("hi", in: thread))
    let reply = try #require(thread.orderedMessages.last)
    let run = try #require(reply.run)
    store.apply(.thinkingStarted, reply: reply, thread: thread)
    #expect(run.segments.count == 1)
    #expect(reply.traceRows.count == 1)
    // Codex can finish a reasoning item without a summary; nothing should persist.
    store.apply(.done, reply: reply, thread: thread)
    #expect(run.segments.isEmpty)
    #expect(reply.traceRows.isEmpty)
    #expect(run.status == .completed)
  }

  @Test func deliveredSummarySurvivesTheStop() throws {
    let (container, store, _, thread) = try setup()
    defer {
      store.cancel(thread)
      withExtendedLifetime(container) {}
    }
    #expect(store.send("hi", in: thread))
    let reply = try #require(thread.orderedMessages.last)
    let run = try #require(reply.run)
    store.apply(.thinkingStarted, reply: reply, thread: thread)
    store.apply(.thinking("**Checked the file**"), reply: reply, thread: thread)
    store.apply(.done, reply: reply, thread: thread)
    #expect(run.segments.count == 1)
    let rows = reply.traceRows
    #expect(rows.count == 1)
    if case .thinking(_, let text, _) = rows[0] {
      #expect(text == "**Checked the file**")
    } else {
      Issue.record("Expected the delivered summary to survive")
    }
  }
}
