import Foundation
import SwiftData
import Testing

@testable import GrolliaCore

@MainActor private final class Recorder {
  var prompts: [String] = []
  var resumes: [String?] = []
  var simultaneous = 0
  var peak = 0
  var outputs = ["Alpha contribution", "Beta contribution"]
  func connection(_ instructions: String) -> any RuntimeConnection { Fixture(recorder: self) }
}

@MainActor private final class Fixture: RuntimeConnection {
  var permissions: [PermissionRequest] = []
  let recorder: Recorder
  var task: Task<Void, Never>?
  init(recorder: Recorder) { self.recorder = recorder }
  func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
  ) throws {
    recorder.prompts.append(prompt)
    recorder.resumes.append(sessionID)
    recorder.simultaneous += 1
    recorder.peak = max(recorder.peak, recorder.simultaneous)
    let output = recorder.outputs.isEmpty ? "GROLLIA_SILENT" : recorder.outputs.removeFirst()
    session(sessionID ?? UUID().uuidString)
    task = Task {
      try? await Task.sleep(for: .milliseconds(30))
      guard !Task.isCancelled else { return }
      recorder.simultaneous -= 1
      emit(.text(output))
      emit(.done)
    }
  }
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() { task?.cancel() }
}

@MainActor struct RoomTests {
  private func setup() throws -> (ModelContainer, SessionStore, Recorder, ChatThread, Agent, Agent)
  {
    let container = try Persistence.makeContainer(inMemory: true)
    let recorder = Recorder()
    let store = SessionStore(context: container.mainContext, makeCodex: recorder.connection)
    let alpha = Agent(name: "Alpha", runtime: .codex)
    let beta = Agent(name: "Beta", runtime: .codex)
    alpha.defaultWorkdir = "/tmp"
    container.mainContext.insert(alpha)
    container.mainContext.insert(beta)
    let room = try #require(store.createRoom(title: "Room", agents: [alpha, beta]))
    room.binaryPath = "/bin/echo"  // Fixture replaces process execution.
    return (container, store, recorder, room, alpha, beta)
  }
  func wait(_ store: SessionStore, _ room: ChatThread) async throws {
    for _ in 0..<100 where store.isBusy(room) { try await Task.sleep(for: .milliseconds(20)) }
    #expect(!store.isBusy(room))
  }
  @Test func mentionsAreExactAndAmbiguityDoesNotBroadcast() throws {
    let (container, _, _, room, alpha, beta) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(RoomPolicy.select("@Alpha hi", members: room.members).map(\.agent?.id) == [alpha.id])
    #expect(RoomPolicy.select("@Al hi", members: room.members).isEmpty)
    beta.name = "Alpha"
    #expect(RoomPolicy.select("@Alpha hi", members: room.members).isEmpty)
    #expect(
      RoomPolicy.select(RoomPolicy.mention(beta), members: room.members).map(\.agent?.id) == [
        beta.id
      ])
    alpha.domain = "storage"
    beta.domain = "design"
    #expect(RoomPolicy.select("unrelated weather", members: room.members).isEmpty)
    #expect(RoomPolicy.select("storage", members: room.members).map(\.agent?.id) == [alpha.id])
  }
  @Test func serialBoundedRepliesSeparateSessionsAndSendOnlyNewContext() async throws {
    let (container, store, recorder, room, alpha, beta) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("first", in: room))
    try await wait(store, room)
    #expect(recorder.prompts.count == 2)
    #expect(recorder.peak == 1)
    let firstIDs = room.members.map(\.sessionID)
    #expect(Set(firstIDs.compactMap { $0 }).count == 2)
    recorder.outputs = ["Alpha second", "Beta second"]
    #expect(store.send("second", in: room))
    try await wait(store, room)
    #expect(
      recorder.resumes.suffix(2).map { $0 }
        == room.members.sorted { $0.position < $1.position }.map(\.sessionID))
    #expect(!recorder.prompts[2].contains("] first"))
    #expect(room.messages.filter { $0.role == .assistant }.map(\.senderAgentID).contains(alpha.id))
    #expect(room.messages.filter { $0.role == .assistant }.map(\.senderAgentID).contains(beta.id))
    try await Task.sleep(for: .milliseconds(60))
    #expect(recorder.prompts.count == 4)  // Replies never schedule more replies.
  }
  @Test func silenceDuplicatesAndCancellationDoNotLoop() async throws {
    let (container, store, recorder, room, _, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    recorder.outputs = ["Same answer", "Same answer"]
    #expect(store.send("first", in: room))
    try await wait(store, room)
    #expect(room.messages.filter { $0.role == .assistant && !$0.hidden }.count == 1)
    recorder.outputs = ["GROLLIA_SILENT", "GROLLIA_SILENT"]
    #expect(store.send("second", in: room))
    try await wait(store, room)
    #expect(room.messages.filter { $0.role == .assistant && !$0.hidden }.count == 1)
    #expect(store.send("third", in: room))
    for _ in 0..<100 where store.active[room.id] == nil {
      try await Task.sleep(for: .milliseconds(1))
    }
    #expect(store.active[room.id] != nil)
    store.cancel(room)
    try await wait(store, room)
    #expect(room.members.contains { $0.sessionID == nil && $0.cursor == -1 })
    let count = recorder.prompts.count
    try await Task.sleep(for: .milliseconds(60))
    #expect(recorder.prompts.count == count)
  }
  @Test func archiveRenameSearchAndMembershipSurviveReopen() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "rooms.store")
    try persistRoom(url)
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let rooms = try container.mainContext.fetch(FetchDescriptor<ChatThread>())
    let room = try #require(rooms.first)
    #expect(room.members.count == 2)
    #expect(room.members.allSatisfy { $0.cursor == 3 && $0.sessionID != nil })
    #expect(store.search(rooms, query: "renamed", archived: true).count == 1)
    #expect(store.search(rooms, query: "", archived: false).isEmpty)
    store.archive(room, archived: false)
    #expect(!room.archived)
  }
  func persistRoom(_ url: URL) throws {
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let a = Agent(name: "A", runtime: .codex)
    let b = Agent(name: "B", runtime: .codex)
    container.mainContext.insert(a)
    container.mainContext.insert(b)
    let room = try #require(store.createRoom(title: "Old", agents: [a, b]))
    for member in room.members {
      member.sessionID = UUID().uuidString
      member.cursor = 3
    }
    store.rename(room, to: "Renamed room")
    store.archive(room, archived: true)
  }
  @Test func sameIdentityInDifferentRoomsHasIndependentContinuation() throws {
    let (container, store, _, room, a, b) = try setup()
    defer { withExtendedLifetime(container) {} }
    room.members[0].sessionID = "room-one-session"
    room.members[0].cursor = 12
    let other = try #require(store.createRoom(title: "Other", agents: [a, b]))
    #expect(other.members.allSatisfy { $0.sessionID == nil && $0.cursor == -1 })
    let direct = try #require(store.createThread(agent: a))
    direct.cliSessionID = "codex-thread"
    a.runtime = .claude
    #expect(!store.send("Do not resume another runtime", in: direct))
  }

  @Test func codexOverridesUsePublicFields() {
    let params = CodexProtocol.turnRequest(
      sessionID: "t", prompt: "new", model: "model-id", effort: "high")
    #expect(params["model"] as? String == "model-id")
    #expect(params["effort"] as? String == "high")
    #expect(CodexProtocol.turnRequest(sessionID: "t", prompt: "new")["model"] == nil)
  }

  @Test func syntheticSecretsAreRedactedFromStoredTracesAndErrors() throws {
    let examples = [
      "Authorization: Bearer pretend-token", "api_key=synthetic-value", "password: synthetic-pass",
      "sk-abcdefghijklmnopqrstuvwxyz", "password=\"synthetic pass phrase\"",
      "Cookie: a=synthetic-value; b=synthetic-other",
    ]
    for example in examples {
      let result = TracePrivacy.redact(example)
      #expect(result.contains("[REDACTED]"))
      #expect(!result.contains("synthetic-"))
    }
    let (container, store, _, room, _, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    let message = Message(role: .assistant, text: "", sequence: 0)
    message.run = Run(status: .running)
    room.messages.append(message)
    store.apply(
      .toolUse(callID: "call", name: "Read", summary: "api_key=synthetic-value"), reply: message,
      thread: room)
    store.apply(
      .toolResult(callID: "call", summary: "password=synthetic-pass"), reply: message, thread: room)
    store.apply(.error("Authorization: Bearer pretend-token"), reply: message, thread: room)
    #expect(!message.run!.steps[0].summary.contains("synthetic-value"))
    #expect(!message.text.contains("pretend-token"))
  }
}
