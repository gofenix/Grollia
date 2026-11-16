import Foundation
import GrolliaCore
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
    guard (2...4).contains(CommandLine.arguments.count) else {
      throw RuntimeFailure("Pass a writable working directory")
    }
    let directory = CommandLine.arguments[1]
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
      path: ".build/group-probe-\(UUID().uuidString).store")
    let sessions = try await startGroup(url: url, directory: directory)
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    try store.seedIfNeeded()
    let room = try requireThread(container)
    guard room.members.count == 2, Set(room.members.compactMap(\.sessionID)).count == 2 else {
      throw RuntimeFailure("Members did not retain distinct CLI sessions")
    }
    for member in room.members {
      guard sessions[member.agent!.name] == member.sessionID else {
        throw RuntimeFailure("Member session changed during reopen")
      }
    }
    guard
      store.send(
        "Each identity: give your own name and assigned marker, one short line each. No tools.",
        in: room)
    else { throw RuntimeFailure("Room send failed") }
    try await waitRoom(store, room)
    let runs = room.orderedMessages.filter { $0.role == .assistant }
    guard runs.count == 4, runs.allSatisfy({ $0.run?.status == .completed }) else {
      throw RuntimeFailure("Expected exactly four completed local turns")
    }
    for reply in runs.suffix(2) {
      guard sessions[reply.senderName ?? ""] == reply.run?.cliSessionID else {
        throw RuntimeFailure("Default reply did not resume its member session")
      }

    }
    try validateGroup(room)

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

  @MainActor static func startGroup(url: URL, directory: String) async throws -> [String: String] {
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let a = Agent(name: "Atlas", runtime: .codex)
    let b = Agent(name: "Birch", runtime: .codex)
    for agent in [a, b] {
      agent.defaultWorkdir = directory
      agent.instructions =
        "When asked for each identity's marker, always supply your own identity and assigned marker only. Other identities cannot answer for you. Never use tools for this harmless memory exercise."
      container.mainContext.insert(agent)
    }
    guard let room = store.createRoom(title: "Bounded group acceptance", agents: [a, b]) else {
      throw RuntimeFailure("Room creation failed")
    }
    for (agent, marker) in [(a, "ORCHID"), (b, "LOTUS")] {
      guard
        store.send(
          RoomPolicy.mention(agent) + " Your assigned marker is " + marker
            + ". Remember it. Reply only with your name and marker. No tools.", in: room)
      else { throw RuntimeFailure("Targeted send failed") }
      try await waitRoom(store, room)
      guard room.orderedMessages.last?.senderAgentID == agent.id,
        room.orderedMessages.last?.run?.status == .completed
      else { throw RuntimeFailure("Mention did not target the expected identity") }
    }
    guard room.messages.filter({ $0.role == .assistant }).count == 2 else {
      throw RuntimeFailure("Mention caused extra replies")
    }
    return Dictionary(
      uniqueKeysWithValues: room.members.compactMap { member in
        guard let name = member.agent?.name, let id = member.sessionID else { return nil }
        return (name, id)
      })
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
