import Foundation
import SwiftData
import Testing

@testable import LokiCore

@MainActor struct TimelineTests {
  private func makeRun() throws -> (ModelContainer, Run, Message, ChatThread) {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "A", runtime: .codex)
    container.mainContext.insert(agent)
    let thread = try #require(store.createThread(agent: agent))
    let reply = Message(role: .assistant, text: "", sequence: 0)
    reply.run = Run(status: .running)
    thread.messages.append(reply)
    return (container, try #require(reply.run), reply, thread)
  }

  @Test func consecutiveThinkingDeltasMergeIntoOneSegment() throws {
    let (container, run, reply, thread) = try makeRun()
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    for delta in ["Let me ", "check ", "the file."] {
      store.apply(.thinking(delta), reply: reply, thread: thread)
    }
    #expect(run.segments.count == 1)
    #expect(run.orderedSegments[0].kind == .thinking)
    #expect(run.orderedSegments[0].text == "Let me check the file.")
    #expect(reply.traceRows.count == 1)
  }

  @Test func thinkingAndToolsInterleaveInObservedOrder() throws {
    let (container, run, reply, thread) = try makeRun()
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.apply(.thinking("Read the file"), reply: reply, thread: thread)
    store.apply(.toolUse(callID: "c1", name: "Read", summary: "sample.txt"), reply: reply, thread: thread)
    store.apply(.toolResult(callID: "c1", summary: "ok", outcome: .success), reply: reply, thread: thread)
    store.apply(.thinking("Now summarize"), reply: reply, thread: thread)

    #expect(run.segments.count == 3)
    #expect(run.orderedSegments.map(\.kind) == [.thinking, .tool, .thinking])
    #expect(run.orderedSegments.map(\.sequence) == [0, 1, 2])
    let rows = reply.traceRows
    #expect(rows.count == 3)
    #expect(rows[0].isRunning == false)
    #expect(rows[1].isRunning == false)
    #expect(rows[2].isRunning == false)
  }

  @Test func runningToolRowIsActiveUntilResultArrives() throws {
    let (container, _, reply, thread) = try makeRun()
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.apply(.toolUse(callID: "c1", name: "Bash", summary: "pwd"), reply: reply, thread: thread)
    #expect(reply.traceRows.count == 1)
    #expect(reply.traceRows[0].isRunning)
    store.apply(.toolResult(callID: "c1", summary: "/tmp", outcome: .success), reply: reply, thread: thread)
    #expect(reply.traceRows.count == 1)
    #expect(!reply.traceRows[0].isRunning)
  }

  @Test func orphanResultStillProducesOneToolRow() throws {
    let (container, run, reply, thread) = try makeRun()
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.apply(.toolResult(callID: "c1", summary: "out", outcome: .failure), reply: reply, thread: thread)
    #expect(run.segments.count == 1)
    #expect(run.orderedSegments[0].kind == .tool)
    #expect(reply.traceRows.count == 1)
    if case .tool(_, _, let name, _, let outcome, _, _, _, _) = reply.traceRows[0] {
      #expect(name == "工具")
      #expect(outcome == .failure)
    } else {
      Issue.record("Expected a tool row")
    }
  }

  @Test func lateToolStartEnrichesWithoutAddingASecondRow() throws {
    let (container, run, reply, thread) = try makeRun()
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.apply(.toolResult(callID: "c1", summary: "out", outcome: .success), reply: reply, thread: thread)
    store.apply(.toolUse(callID: "c1", name: "Read", summary: "sample.txt"), reply: reply, thread: thread)
    #expect(run.segments.count == 1)
    #expect(reply.traceRows.count == 1)
    if case .tool(_, _, let name, let summary, _, _, _, _, _) = reply.traceRows[0] {
      #expect(name == "Read")
      #expect(summary == "sample.txt")
    } else {
      Issue.record("Expected a tool row")
    }
  }

  @Test func oneTurnSplitsIntoBubblesAtEachToolCall() throws {
    let (container, _, reply, thread) = try makeRun()
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    // The shape the real CLI produced: narrate, act, report.
    store.apply(.text("我先统计该文件的行数。"), reply: reply, thread: thread)
    store.apply(.toolUse(callID: "c1", name: "Bash", summary: "wc -l a.txt"), reply: reply, thread: thread)
    store.apply(.toolResult(callID: "c1", summary: "3", outcome: .success), reply: reply, thread: thread)
    store.apply(.text("这个文件共有 3 行。"), reply: reply, thread: thread)

    let bubbles = reply.bubbles
    #expect(bubbles.count == 2)
    #expect(bubbles[0].text == "我先统计该文件的行数。")
    #expect(bubbles[1].text == "这个文件共有 3 行。")
    // Rows lead to the words they produced and render above them, so the command
    // that answered the question sits on the bubble that reports its result.
    #expect(bubbles[0].rows.isEmpty)
    #expect(bubbles[1].rows.count == 1)
  }

  @Test func thinkingDoesNotSplitABubble() throws {
    let (container, _, reply, thread) = try makeRun()
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.apply(.text("First half. "), reply: reply, thread: thread)
    store.apply(.thinking("Pausing to reconsider."), reply: reply, thread: thread)
    store.apply(.text("Second half."), reply: reply, thread: thread)

    // Pausing to think is not a new message to the reader.
    let bubbles = reply.bubbles
    #expect(bubbles.count == 1)
    #expect(bubbles[0].text == "First half. Second half.")
    #expect(bubbles[0].rows.count == 1)
  }

  @Test func aSingleSpokenStretchStaysOneBubble() throws {
    let (container, _, reply, thread) = try makeRun()
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.apply(.thinking("Considering."), reply: reply, thread: thread)
    store.apply(.text("Just one answer."), reply: reply, thread: thread)

    let bubbles = reply.bubbles
    #expect(bubbles.count == 1)
    #expect(bubbles[0].text == "Just one answer.")
    // The reasoning that led to the only bubble stays attached to it.
    #expect(bubbles[0].rows.count == 1)
  }

  @Test func proactiveSilenceHidesBothThePromptAndTheReply() throws {
    let (container, _, reply, thread) = try makeRun()
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let prompt = Message(role: .user, text: "check in", sequence: -1)
    prompt.isProactive = true
    prompt.hidden = true
    reply.sourceMessageIDs = [prompt.id]
    thread.messages.append(prompt)
    #expect(store.colleagueMarkSilent(replyID: reply.id, in: thread))
    store.apply(.done, reply: reply, thread: thread)
    // A check-in with nothing to say must not appear at all.
    #expect(reply.hidden)
    #expect(prompt.hidden)
    #expect(thread.orderedMessages.filter { !$0.hidden }.isEmpty)
  }

  @Test func legacyRunsWithoutSegmentsFallBackToSingleThinkingBlock() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let agent = Agent(name: "A", runtime: .codex)
    container.mainContext.insert(agent)
    let reply = Message(role: .assistant, text: "Done", sequence: 0)
    let run = Run(status: .completed)
    reply.run = run
    reply.thinking = "Legacy reasoning"
    run.steps.append(
      ToolStep(callID: "c1", name: "Read", summary: "a.txt", duration: 1, sequence: 0))
    #expect(run.segments.isEmpty)

    let rows = reply.traceRows
    #expect(rows.count == 2)
    if case .thinking(_, let text, let isLegacy) = rows[0] {
      #expect(text == "Legacy reasoning")
      #expect(isLegacy)
    } else {
      Issue.record("Expected legacy thinking first")
    }
    #expect(rows[1].isRunning == false)
  }

  @Test func emptyThinkingSegmentsAreHidden() throws {
    let (container, run, reply, thread) = try makeRun()
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.apply(.thinking("   "), reply: reply, thread: thread)
    store.apply(.toolUse(callID: "c1", name: "Read", summary: "a.txt"), reply: reply, thread: thread)
    #expect(run.segments.count == 2)
    #expect(reply.traceRows.count == 1)
  }

  @Test func segmentsSurviveStoreReopen() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "timeline.store")
    do {
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext)
      let agent = Agent(name: "A", runtime: .codex)
      container.mainContext.insert(agent)
      let thread = try #require(store.createThread(agent: agent))
      let reply = Message(role: .assistant, text: "", sequence: 0)
      reply.run = Run(status: .running)
      thread.messages.append(reply)
      store.apply(.thinking("reason"), reply: reply, thread: thread)
      store.apply(.toolUse(callID: "c1", name: "Read", summary: "a.txt"), reply: reply, thread: thread)
      store.apply(.toolResult(callID: "c1", summary: "ok", outcome: .success), reply: reply, thread: thread)
      store.apply(.done, reply: reply, thread: thread)
      #expect(store.save())
    }
    let reopened = try Persistence.makeContainer(at: url)
    let thread = try #require(reopened.mainContext.fetch(FetchDescriptor<ChatThread>()).first)
    let reply = try #require(thread.orderedMessages.first)
    let rows = reply.traceRows
    #expect(rows.count == 2)
    if case .thinking(_, let text, let isLegacy) = rows[0] {
      #expect(text == "reason")
      #expect(!isLegacy)
    } else {
      Issue.record("Expected a stored thinking row")
    }
  }

  @Test func streamUICoalescesManyTokensIntoOneModelWrite() async throws {
    let (container, run, reply, thread) = try makeRun()
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.coalescesStreamUI = true
    for _ in 0..<40 {
      store.apply(.text("a"), reply: reply, thread: thread)
    }
    // First apply may flush for the crash-bound save; the rest stay buffered
    // until the UI cadence — so this is far fewer than 40 SwiftData writes.
    #expect(reply.text.count < 40)
    #expect((run.segments.first?.text.utf16.count ?? 0) < 40)
    try await Task.sleep(for: .milliseconds(120))
    #expect(reply.text == String(repeating: "a", count: 40))
    #expect(run.segments.count == 1)
    #expect(run.orderedSegments[0].text == reply.text)
  }

  /// Verifiable throughput evidence for stream coalescing: same 800 tokens with
  /// coalesce on must finish the apply loop faster than writing every token.
  @Test func streamUICoalesceApplyLoopIsFasterThanImmediateWrites() async throws {
    func applySeconds(coalesce: Bool) async throws -> Double {
      let (container, _, reply, thread) = try makeRun()
      let store = SessionStore(context: container.mainContext)
      store.coalescesStreamUI = coalesce
      let start = ContinuousClock.now
      for i in 0..<800 {
        store.apply(.text("\(i % 10)"), reply: reply, thread: thread)
      }
      let elapsed = ContinuousClock.now - start
      if coalesce {
        try await Task.sleep(for: .milliseconds(120))
        #expect(reply.text.count == 800)
      }
      withExtendedLifetime(container) {}
      return Double(elapsed.components.seconds)
        + Double(elapsed.components.attoseconds) / 1e18
    }
    // Warm once so SwiftData / toolchain cost does not dominate the first sample.
    _ = try await applySeconds(coalesce: false)
    let immediate = try await applySeconds(coalesce: false)
    let coalesced = try await applySeconds(coalesce: true)
    #expect(coalesced < immediate)
    #expect(immediate > 0)
  }
}
