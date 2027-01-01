import Foundation
import LokiCore
import SwiftData

/// Explicit opt-in integration probe using exactly the app's SessionStore and adapter.
@main struct Smoke {
  @MainActor static func main() async {
    do { try await run() } catch {
      print("LIVE PROBE FAILED: \(error.localizedDescription)")
      exit(1)
    }
  }
  @MainActor static func run() async throws {
    if CommandLine.arguments.dropFirst() == ["local-mlx"] {
      let engine = LocalMLX.shared
      let answer = try await engine.generate(messages: [
        ["role": "user", "content": "只回答一个数字，2 加 3 等于几？"]
      ])
      var text = ""
      for try await chunk in answer { text += chunk }
      print("Qwen3 local reply: \(text)")
      guard text.trimmingCharacters(in: .whitespacesAndNewlines) == "5" else {
        throw RuntimeFailure("Unexpected local model reply")
      }
      let consumer = Task {
        let stream = try await engine.generate(messages: [
          ["role": "user", "content": "列出从 1 到 200 的所有整数。"]
        ])
        for try await chunk in stream where !chunk.isEmpty {
          withUnsafeCurrentTask { $0?.cancel() }
          break
        }
        return Task.isCancelled
      }
      guard try await consumer.value else { throw RuntimeFailure("No streaming token to cancel") }
      let next = try await engine.generate(messages: [
        ["role": "user", "content": "我的猫叫小雪。请记住它的名字。"],
        ["role": "assistant", "content": "好的，我记住了。"],
        ["role": "user", "content": "我的猫叫什么？只输出名字，不加标点。"]
      ])
      var resumed = ""
      for try await chunk in next { resumed += chunk }
      print("Qwen3 reply immediately after stop: \(resumed)")
      guard resumed.trimmingCharacters(in: .whitespacesAndNewlines) == "小雪" else {
        throw RuntimeFailure("Could not recover Chinese context after stop")
      }
      guard !(await engine.status().busy), await engine.status().loaded else {
        throw RuntimeFailure("Local generation did not stop or weights unexpectedly unloaded")
      }
      await engine.unload()
      guard !(await engine.status().loaded) else { throw RuntimeFailure("Weights not released") }
      print("PASS local-mlx streaming, cancel, unload")
      return
    }
    guard (2...4).contains(CommandLine.arguments.count) else {
      throw RuntimeFailure("Pass a writable working directory")
    }
    let directory = CommandLine.arguments[1]
    if CommandLine.arguments.count == 3 && CommandLine.arguments[2] == "claude-instructions" {
      let url = URL(filePath: directory).appending(path: ".build/claude-instructions-\(UUID().uuidString).store")
      let first = try await firstInstructionTurn(url: url, directory: directory)
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext)
      let thread = try requireThread(container)
      guard thread.cliSessionID == first else { throw RuntimeFailure("Instruction session not persisted") }
      thread.agent?.instructions = "For every reply, respond with exactly GROLLIA_MAPLE and no other text. Do not use tools. Earlier transcript replies belong to an older identity policy."
      guard store.send("Apply your saved response policy. No tools.", in: thread) else { throw RuntimeFailure("Could not send changed identity") }
      try await wait(store: store, thread: thread)
      guard let second = thread.cliSessionID, second != first else { throw RuntimeFailure("Changed identity did not rebuild its session") }
      print("RECEIPT first-session=\(first) changed-session=\(second) isolated=true")
      guard thread.orderedMessages.last?.text.trimmingCharacters(in: .whitespacesAndNewlines) == "GROLLIA_MAPLE" else {
        throw RuntimeFailure("Changed instruction was sent on a fresh session, but the model did not follow the requested marker. Inspect the synthetic store offline; do not retry automatically.")
      }
      print("CLAUDE INSTRUCTIONS VERIFIED: call1=GROLLIA_CEDAR session=\(first)")
      print("call2 after store reopen and instruction change=GROLLIA_MAPLE fresh-session=\(second)")
      print("Exactly two turns; identical user prompt contains neither marker. Store \(url.path)")
      return
    }
    if CommandLine.arguments.count == 3 && CommandLine.arguments[2] == "claude-controls" {
      guard let binary = RuntimeDiscovery.find(.claude) else { throw RuntimeFailure("Claude unavailable") }
      let inspector = RuntimeInspector()
      inspector.refresh(runtime: .claude, override: binary, directory: directory)
      for _ in 0..<150 where inspector.checking { try await Task.sleep(for: .milliseconds(100)) }
      guard let capabilities = inspector.claude, capabilities.permits(model: "sonnet", effort: "low") else {
        inspector.cancel(); throw RuntimeFailure("Selected aliases/effort not advertised by installed help")
      }
      let url = URL(filePath: directory).appending(path: ".build/claude-controls-\(UUID().uuidString).store")
      let id = try await selectedClaudeTurn(url: url, directory: directory)
      let container = try Persistence.makeContainer(at: url)
      let thread = try requireThread(container)
      guard thread.agent?.model == "sonnet", thread.agent?.effort == "low", thread.cliSessionID == id else {
        throw RuntimeFailure("Selected controls did not persist")
      }
      print("CLAUDE CONTROLS VERIFIED model=sonnet effort=low session=\(id) store=\(url.path)")
      print("One selected turn completed; selection and session preserved after store reopen. No second model call.")
      return
    }
    if CommandLine.arguments.count == 3 && CommandLine.arguments[2] == "catalog" {
      let inspector = RuntimeInspector()
      inspector.refresh(runtime: .codex, override: "", directory: directory)
      for _ in 0..<250 where inspector.checking { try await Task.sleep(for: .milliseconds(100)) }
      guard !inspector.checking, !inspector.models.isEmpty else {
        inspector.cancel()
        throw RuntimeFailure(inspector.status)
      }
      print(inspector.status)
      for model in inspector.models { print("MODEL \(model.id) EFFORTS \(model.efforts.joined(separator: ","))") }
      print("CATALOG VERIFIED: metadata only; no thread/turn started")
      return
    }
    if CommandLine.arguments.count == 4 && CommandLine.arguments[2] == "group-receipt" {
      let container = try Persistence.makeContainer(at: URL(filePath: CommandLine.arguments[3]))
      let room = try requireThread(container)
      try validateGroup(room)
      return
    }

    if CommandLine.arguments.count == 3 && CommandLine.arguments[2] == "group" {
      try await group(directory: directory)
      return
    }
    let runtime =
      CommandLine.arguments.count == 3
      ? RuntimeKind(rawValue: CommandLine.arguments[2]) ?? .codex : .codex
    let url = URL(filePath: directory).appending(
      path: ".build/live-probe-\(UUID().uuidString).store")
    let id = try await firstTurn(url: url, directory: directory, runtime: runtime)
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let thread = try requireThread(container)
    guard thread.cliSessionID == id else { throw RuntimeFailure("Persisted session id changed") }
    guard
      store.send(
        "What greeting word did I ask you to remember? Reply with only that word.", in: thread)
    else { throw RuntimeFailure(store.errorMessage ?? "Send failed") }
    try await wait(store: store, thread: thread)
    guard thread.cliSessionID == id else { throw RuntimeFailure("Second turn changed sessions") }
    guard thread.orderedMessages.last?.text.contains("HELLO-GROLLIA") == true else {
      throw RuntimeFailure("Second turn did not recall the greeting word")
    }
    print("CONTINUITY VERIFIED \(id)")
    print(thread.orderedMessages.last?.text ?? "")
  }
  @MainActor static func group(directory: String) async throws {
    let url = URL(filePath: directory).appending(
      path: ".build/current-group-\(UUID().uuidString).store")
    print("PROBE STORE \(url.path)")
    let saved = try await currentGroupStart(url: url, directory: directory)
    // The first helper's ModelContainer has left scope. Reopen from disk.
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    try store.seedIfNeeded()
    let room = try requireThread(container)
    for member in room.members {
      guard let name = member.agent?.name, saved[name] == member.sessionID else {
        throw RuntimeFailure("Persisted member session changed during reopen")
      }
    }
    // Without a mention every member is asked, in room order.
    guard RoomPolicy.select("violet recall", members: room.members).map(\.agent?.name) == ["Atlas", "Birch"]
    else {
      throw RuntimeFailure("Unexpected room order after reopen")
    }
    guard
      store.send(
        "violet: What acknowledgment did I ask the mentioned members to remember? Reply with only that word. No tools.",
        in: room)
    else { throw RuntimeFailure("Reopened send failed") }
    try await waitRoom(store, room)
    let replies = room.orderedMessages.filter { $0.role == .assistant }
    for reply in replies {
      print(
        "RECEIPT \(reply.senderName ?? "?") session=\(reply.run?.cliSessionID ?? "?") hidden=\(reply.hidden) status=\(reply.run?.status.rawValue ?? "?") text=\(reply.text)"
      )
    }
    guard replies.count == 4, replies.map(\.senderName) == ["Atlas", "Atlas", "Birch", "Birch"],
      replies.allSatisfy({ $0.run?.status == .completed }),
      replies.last?.run?.cliSessionID == saved["Birch"],
      replies.last?.text.trimmingCharacters(in: .whitespacesAndNewlines) == "QUARTZ"
    else {
      throw RuntimeFailure(
        "Current group receipt did not meet the expected targeting/continuity contract")
    }
    for pair in zip(replies, replies.dropFirst()) {
      guard pair.1.createdAt >= pair.0.createdAt.addingTimeInterval(pair.0.run?.duration ?? 0)
      else { throw RuntimeFailure("Member executions overlapped") }
    }
    print(
      "CURRENT GROUP VERIFIED: four turns; default-one relevance; exact multi-mention; serialized; per-member continuation after reopen"
    )
  }

  @MainActor static func currentGroupStart(url: URL, directory: String) async throws -> [String:
    String]
  {
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let a = Agent(name: "Atlas", runtime: .codex)
    let b = Agent(name: "Birch", runtime: .codex)
    for agent in [a, b] {
      agent.defaultWorkdir = directory
      agent.instructions =
        "Harmless memory verification. Never use tools. An explicit instruction to remember a word is relevant to you when mentioned. A direct user recall question about a remembered word is a useful contribution even if the word is already in the room. Use the room's silence rule when you have no additional reply."
      container.mainContext.insert(agent)
    }
    guard let room = store.createRoom(title: "Current default-one acceptance", agents: [a, b])
    else { throw RuntimeFailure("Room creation failed") }
    guard RoomPolicy.select(RoomPolicy.mention(a), members: room.members).map(\.agent?.id) == [a.id],
      store.send(RoomPolicy.mention(a) + " Reply exactly AMBER_READY. No tools.", in: room)
    else { throw RuntimeFailure("Default selection failed") }
    try await waitRoom(store, room)
    let first = room.messages.filter { $0.role == .assistant }
    guard first.count == 1, first[0].senderAgentID == a.id, first[0].run?.status == .completed
    else { throw RuntimeFailure("Default launched unexpected member count") }
    print("ROUND 1 default-one Atlas completed")
    let mentions = RoomPolicy.mention(a) + " " + RoomPolicy.mention(b)
    guard
      store.send(
        mentions
          + " Each mentioned identity: remember the acknowledgment QUARTZ. Reply exactly QUARTZ if your response adds useful information; otherwise follow the room silence rule. No tools.",
        in: room)
    else { throw RuntimeFailure("Multi-mention send failed") }
    try await waitRoom(store, room)
    let replies = room.orderedMessages.filter { $0.role == .assistant }
    guard replies.count == 3, replies.allSatisfy({ $0.run?.status == .completed }),
      replies.map(\.senderName) == ["Atlas", "Atlas", "Birch"],
      Set(room.members.compactMap(\.sessionID)).count == 2,
      replies[0].run?.cliSessionID == replies[1].run?.cliSessionID
    else { throw RuntimeFailure("Multi-mention session separation failed") }
    print(
      "ROUND 2 exact multi-mention Atlas/Birch completed; Birch hidden=\(replies[2].hidden) text=\(replies[2].text)"
    )
    return Dictionary(
      uniqueKeysWithValues: room.members.compactMap { member in
        guard let name = member.agent?.name, let id = member.sessionID else { return nil }
        return (name, id)
      })
  }

  @MainActor static func validateGroup(_ room: ChatThread) throws {
    let replies = room.orderedMessages.filter { $0.role == .assistant }
    guard replies.count == 4, replies.allSatisfy({ $0.run?.status == .completed }),
      replies.map(\.senderName) == ["Atlas", "Birch", "Atlas", "Birch"]
    else {
      throw RuntimeFailure("Unexpected group attribution or run count")
    }
    for (index, name, marker) in [(0, "Atlas", "ORCHID"), (1, "Birch", "LOTUS")] {
      let first = replies[index]
      let resumed = replies[index + 2]
      guard first.text.contains(name + " " + marker), resumed.text.contains(name + " " + marker),
        first.run?.cliSessionID == resumed.run?.cliSessionID,
        first.run?.cliSessionID != replies[1 - index].run?.cliSessionID,
        resumed.hidden
      else { throw RuntimeFailure("Continuation or duplicate suppression failed") }
    }
    for pair in zip(replies, replies.dropFirst()) {
      guard pair.1.createdAt >= pair.0.createdAt.addingTimeInterval(pair.0.run?.duration ?? 0)
      else {
        throw RuntimeFailure("Overlapping member runs")
      }
    }
    print(
      "GROUP VERIFIED: 4 serialized turns; exact targeting; reopened per-member sessions; duplicate replies hidden"
    )
    for reply in replies {
      print(
        "\(reply.senderName ?? "?") \(reply.run?.cliSessionID ?? "?") hidden=\(reply.hidden): \(reply.text)"
      )
    }
  }

  @MainActor static func waitRoom(_ store: SessionStore, _ room: ChatThread) async throws {
    for _ in 0..<900 {
      if let adapter = store.active[room.id], !adapter.permissions.isEmpty {
        store.cancel(room)
        throw RuntimeFailure("Group probe stopped for explicit user permission")
      }
      if !store.isBusy(room) { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    store.cancel(room)
    throw RuntimeFailure("Group probe timed out")
  }

  @MainActor static func requireThread(_ container: ModelContainer) throws -> ChatThread {
    guard let thread = try container.mainContext.fetch(FetchDescriptor<ChatThread>()).first else {
      throw RuntimeFailure("No persisted thread")
    }
    return thread
  }
  @MainActor static func firstInstructionTurn(url: URL, directory: String) async throws -> String {
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "Claude instruction probe", runtime: .claude)
    agent.instructions = "For every reply, respond with exactly GROLLIA_CEDAR and no other text. Do not use tools."
    container.mainContext.insert(agent)
    guard let thread = store.createThread(agent: agent) else { throw RuntimeFailure("Could not create instruction thread") }
    thread.workingDirectory = directory
    guard store.send("Apply your saved response policy. No tools.", in: thread) else { throw RuntimeFailure("Could not send instruction probe") }
    try await wait(store: store, thread: thread)
    guard thread.orderedMessages.last?.text.trimmingCharacters(in: .whitespacesAndNewlines) == "GROLLIA_CEDAR",
      let id = thread.cliSessionID else { throw RuntimeFailure("Saved instructions did not affect reply") }
    print("First saved instruction affected reply; reopening store before change.")
    return id
  }

  @MainActor static func selectedClaudeTurn(url: URL, directory: String) async throws -> String {
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "Claude controls", runtime: .claude)
    agent.model = "sonnet"; agent.effort = "low"
    container.mainContext.insert(agent)
    guard let thread = store.createThread(agent: agent) else { throw RuntimeFailure("Could not create selected Claude thread") }
    thread.workingDirectory = directory
    guard store.send("Reply with only HELLO-GROLLIA. Do not use tools.", in: thread) else { throw RuntimeFailure("Could not send") }
    try await wait(store: store, thread: thread)
    guard thread.orderedMessages.last?.text.contains("HELLO-GROLLIA") == true, let id = thread.cliSessionID else {
      throw RuntimeFailure("Unexpected selected Claude reply")
    }
    return id
  }

  @MainActor static func firstTurn(url: URL, directory: String, runtime: RuntimeKind) async throws
    -> String
  {
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    try store.seedIfNeeded()
    guard
      let agent = try container.mainContext.fetch(FetchDescriptor<Agent>()).first(where: {
        $0.runtime == runtime
      }),
      let thread = store.createThread(agent: agent)
    else { throw RuntimeFailure("No Codex agent") }
    thread.workingDirectory = directory
    guard
      store.send(
        "Remember the greeting word HELLO-GROLLIA. Reply with only that word. Do not use tools.",
        in: thread)
    else { throw RuntimeFailure(store.errorMessage ?? "Send failed") }
    try await wait(store: store, thread: thread)
    guard let id = thread.cliSessionID else { throw RuntimeFailure("No CLI thread id") }
    print("FIRST TURN \(id)")
    print(thread.orderedMessages.last?.text ?? "")
    return id
  }
  @MainActor static func wait(store: SessionStore, thread: ChatThread) async throws {
    for _ in 0..<600 {
      if let adapter = store.active[thread.id], !adapter.permissions.isEmpty {
        store.cancel(thread)
        throw RuntimeFailure("Permission requires interactive user approval. Probe stopped.")
      }
      if store.active[thread.id] == nil {
        guard thread.orderedMessages.last?.run?.status == .completed else {
          throw RuntimeFailure(
            thread.orderedMessages.last?.run?.errorMessage ?? thread.orderedMessages.last?.text
              ?? "Run failed")
        }
        return
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    store.cancel(thread)
    throw RuntimeFailure("Live probe timed out after 60 seconds")
  }
}
