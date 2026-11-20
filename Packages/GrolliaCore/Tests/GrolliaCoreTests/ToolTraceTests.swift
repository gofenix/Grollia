import Foundation
import SwiftData
import Testing
@testable import GrolliaCore

@MainActor struct ToolTraceTests {
  func codex(_ item: [String: Any]) throws -> RuntimeEvent {
    try #require(CodexProtocol.events(method: "item/completed", params: ["item": item]).first)
  }
  @Test func publicProtocolOutcomesAreExplicit() throws {
    for (type, status, code, expected) in [
      ("commandExecution", "completed", 0, ToolOutcome.success),
      ("commandExecution", "completed", 2, .failure),
      ("commandExecution", "failed", 0, .failure),
      ("fileChange", "declined", 0, .cancelled),
      ("fileChange", "completed", 0, .success),
      ("mcpToolCall", "failed", 0, .failure),
      ("futureTool", "completed", 0, .unknown),
      ("commandExecution", "futureStatus", 0, .unknown),
    ] {
      var item: [String: Any] = ["id": "c", "type": type, "status": status]
      if type == "commandExecution" {
        item["command"] = "pwd"
        item["exitCode"] = code
        item["aggregatedOutput"] = "detail"
      }
      if type == "fileChange" { item["changes"] = [["path": "file.txt"]] }
      let hasDuration = ["commandExecution", "mcpToolCall"].contains(type)
      if hasDuration { item["durationMs"] = 1250 }
      let event = try codex(item)
      guard case .toolResult("c", _, let outcome, let duration) = event else {
        Issue.record("Missing result"); continue
      }
      #expect(outcome == expected)
      #expect(duration == (hasDuration ? 1.25 : nil))
    }
    if case .toolResult(_, _, .failure, _) = try codex([
      "id": "m", "type": "mcpToolCall", "status": "completed", "error": ["message": "failed"]
    ]) {} else { Issue.record("MCP error lost") }
    for flag in [true, false] {
      let events = StreamProtocol.events(["type": "user", "message": ["content": [[
        "type": "tool_result", "tool_use_id": "c", "is_error": flag, "content": "detail"
      ]]]], runtime: .claude)
      guard case .toolResult("c", "detail", let outcome, nil) = events.first else {
        Issue.record("Claude pairing lost"); continue
      }
      #expect(outcome == (flag ? .failure : .success))
    }
    let events = StreamProtocol.events(["type": "user", "message": ["content": [[
      "type": "tool_result", "tool_use_id": "c", "content": "No explicit status"
    ]]]], runtime: .claude)
    if case .toolResult(_, _, .unknown, nil) = events.first {} else { Issue.record("Guessed success") }
  }

  @Test func pairedOutcomesPersistAndToolFailureCanRecover() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "tools.store")
    try writeTrace(url)
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    try store.seedIfNeeded()
    let threads = try container.mainContext.fetch(FetchDescriptor<ChatThread>())
    #expect(threads.count == 2)
    for thread in threads {
      let reply = try #require(thread.orderedMessages.last)
      let run = try #require(reply.run)
      #expect(run.status == .completed)
      #expect(run.orderedSteps.map(\.callID) == ["orphan", "command", "unfinished", "legacy"])
      #expect(run.orderedSteps.map(\.outcome) == [.failure, .success, .unknown, .unknown])
      #expect(run.steps[0].name == "Read")
      #expect(run.steps[0].durationSource == nil)
      #expect(run.steps[1].duration == 0.25 && run.steps[1].durationSource == "Runtime")
      #expect(!run.steps[0].result!.contains("synthetic-secret"))
      #expect(run.steps[0].result!.count <= 8192)
    }
  }
  private func writeTrace(_ url: URL) throws {
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "A", runtime: .codex)
    container.mainContext.insert(agent)
    for kind in [ThreadKind.direct, .group] {
      let thread = ChatThread(title: kind.rawValue, agent: agent, kind: kind)
      container.mainContext.insert(thread)
      let reply = Message(role: .assistant, text: "Recovered", sequence: 0)
      reply.run = Run(status: .running)
      thread.messages.append(reply)
      let events: [RuntimeEvent] = [
        .toolResult(callID: "orphan", summary: "password=synthetic-secret\n" + String(repeating: "x", count: 9000), outcome: .failure),
        .toolUse(callID: "orphan", name: "Read", summary: "file.txt"),
        .toolResult(callID: "orphan", summary: "duplicate success", outcome: .success),
        .toolUse(callID: "command", name: "commandExecution", summary: "pwd"),
        .toolUse(callID: "command", name: "duplicate", summary: "duplicate"),
        .toolResult(callID: "command", summary: "/work", outcome: .success, duration: 0.25),
        .toolUse(callID: "unfinished", name: "Tool", summary: "No result"),
      ]
      for event in events { store.apply(event, reply: reply, thread: thread) }
      // Simulate an existing legacy step, whose stored result does not prove success.
      reply.run!.steps.append(ToolStep(callID: "legacy", name: "Old", summary: "Old",
        result: "Completed", duration: 2, sequence: 3))
      store.apply(.done, reply: reply, thread: thread)
      store.apply(.toolResult(callID: "unfinished", summary: "late", outcome: .success), reply: reply, thread: thread)
    }
    #expect(store.save())
  }

  @Test func stopErrorAndRestartNeverInventSuccess() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "A", runtime: .codex)
    container.mainContext.insert(agent)
    for action in ["cancel", "error", "restart"] {
      let thread = try #require(store.createThread(agent: agent))
      let reply = Message(role: .assistant, text: "", sequence: 0)
      reply.run = Run(status: .running)
      thread.messages.append(reply)
      store.apply(.toolUse(callID: "c", name: "Tool", summary: "pending"), reply: reply, thread: thread)
      if action == "cancel" { store.cancel(thread) }
      if action == "error" { store.apply(.error("run failed"), reply: reply, thread: thread) }
      if action == "restart" { try store.seedIfNeeded() }
      let step = try #require(reply.run?.steps.first)
      // A restart interrupts the turn, so its pending tool is cancelled, not
      // left unknown: the process is gone and will not answer.
      #expect(step.outcome == (action == "error" ? .unknown : .cancelled))
      if action == "restart" { #expect(step.durationSource == nil) }
      store.apply(.toolResult(callID: "c", summary: "late", outcome: .success), reply: reply, thread: thread)
      #expect(step.outcome != .success)
    }
  }
}
