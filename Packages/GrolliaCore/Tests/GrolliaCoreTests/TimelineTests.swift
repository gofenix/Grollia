import Foundation
import SwiftData
import Testing

@testable import GrolliaCore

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
      #expect(name == "Tool")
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
}
