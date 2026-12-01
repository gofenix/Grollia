import Foundation
import SwiftData
import Testing

@testable import IoriCore

@MainActor private final class Recorder {
  var prompts: [String] = []
  var resumes: [String?] = []
  var hold = false
  var callbacks: [(RuntimeEvent) -> Void] = []
  var simultaneous = 0
  var peak = 0
  var outputs = ["Alpha contribution", "Beta contribution"]
  func connection(_ instructions: String) -> any RuntimeConnection { Fixture(recorder: self) }
}

@MainActor private final class Fixture: RuntimeConnection {
  var permissions: [PermissionRequest] = []
  var acceptsSteering = false
  let recorder: Recorder
  var task: Task<Void, Never>?
  init(recorder: Recorder) { self.recorder = recorder }
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    throw RuntimeFailure("Fixture does not steer")
  }
  func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
  ) throws {
    recorder.callbacks.append(emit)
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
      if !recorder.hold { emit(.done) }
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

  @Test func roomSendsAnAttachmentAndQuoteWithoutAnAdditionalBody() async throws {
    let (container, store, recorder, room, _, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    room.workingDirectory = directory.path
    let prior = Message(role: .assistant, text: "Use this as context.", sequence: 0)
    room.messages.append(prior)
    let file = AttachmentStore.Pending(
      filename: "notes.txt", mimeType: "text/plain", data: Data("room attachment".utf8))
    #expect(store.send("", in: room, attachments: [file], replyingTo: prior.id))
    let input = try #require(room.orderedMessages.first { $0.role == .user })
    defer { input.attachments.forEach(AttachmentStore.remove) }
    let attachment = try #require(input.attachments.first)
    #expect(input.replyToID == prior.id)
    #expect(try Data(contentsOf: attachment.url) == file.data)
    try await wait(store, room)
    #expect(recorder.prompts.count == 2)
    #expect(recorder.prompts.allSatisfy { $0.contains("> Use this as context.") && $0.contains("notes.txt") })
  }

  @Test func roomRejectsImagesForAnIncompatibleRecipientBeforeSaving() throws {
    let (container, store, recorder, room, alpha, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    // A room can outlive its Bot's configuration. Codex is no longer the
    // incompatible recipient, but an existing member can still switch to agy.
    alpha.runtime = .agy
    room.draft = "Keep this draft."
    let image = AttachmentStore.Pending(
      filename: "photo.png", mimeType: "image/png", data: Data([137, 80]))
    #expect(!store.send(room.draft, in: room, attachments: [image]))
    #expect(room.messages.isEmpty)
    #expect(room.draft == "Keep this draft.")
    #expect(recorder.prompts.isEmpty)
    #expect(store.errorMessage?.contains("暂不支持接收图片") == true)
  }

  @Test func aPiRoomMemberReceivesItsSettingsAndTheSelectedImage() async throws {
    let (container, store, recorder, room, alpha, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appending(path: "pi-fixture")
    try #"""
    #!/bin/sh
    printf '%s\n' "$@" > arguments.txt
    IFS= read -r request
    printf '%s\n' "$request" > prompt.json
    printf '%s\n' '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"Image received."}}' '{"type":"agent_settled"}'
    """#.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    room.workingDirectory = directory.path
    room.binaryPath = executable.path
    alpha.runtime = .pi
    alpha.model = "fixture-model"
    alpha.effort = "high"
    alpha.instructions = "Describe only the image."
    let image = AttachmentStore.Pending(
      filename: "photo.png", mimeType: "image/png", data: Data([137, 80]))
    #expect(store.send(RoomPolicy.mention(alpha), in: room, attachments: [image]))
    defer { room.messages.flatMap(\.attachments).forEach(AttachmentStore.remove) }
    try await wait(store, room)
    let arguments = try String(contentsOf: directory.appending(path: "arguments.txt"), encoding: .utf8)
    #expect(arguments.contains("--model\nfixture-model\n"))
    #expect(arguments.contains("--thinking\nhigh\n"))
    #expect(arguments.contains("Describe only the image."))
    let request = try JSONSerialization.jsonObject(
      with: Data(contentsOf: directory.appending(path: "prompt.json")))
    let command = try #require(request as? [String: Any])
    let images = try #require(command["images"] as? [[String: String]])
    #expect(images.first?["data"] == image.data.base64EncodedString())
    #expect(recorder.prompts.isEmpty)
    #expect(room.orderedMessages.last?.run?.status == .completed)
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
    // Without a mention the whole room is asked: a member whose domain does not
    // match is still a candidate and declines for itself.
    #expect(
      RoomPolicy.select("unrelated weather", members: room.members).map(\.agent?.id)
        == [alpha.id, beta.id])
    #expect(RoomPolicy.select("storage", members: room.members).first?.agent?.id == alpha.id)
  }

  /// A room is a group chat, not a queue: one message reaches everyone, and the
  /// member whose domain words appear in it answers first.
  @Test func everyoneIsAskedWithTheBestMatchFirst() throws {
    let (container, _, _, room, alpha, beta) = try setup()
    defer { withExtendedLifetime(container) {} }
    alpha.domain = "storage"
    beta.domain = "general"
    #expect(
      RoomPolicy.select("how is storage doing", members: room.members).map(\.agent?.id)
        == [alpha.id, beta.id])
    // `general` is a candidate for every topic, never a fallback that is dropped.
    #expect(
      RoomPolicy.select("how is the weather", members: room.members).map(\.agent?.id)
        == [alpha.id, beta.id])
    // Scheduling order breaks a tie, so the room keeps a predictable first voice.
    beta.domain = "storage"
    #expect(
      RoomPolicy.select("storage", members: room.members).map(\.agent?.id)
        == [alpha.id, beta.id])
  }
  @Test func serialBoundedRepliesSeparateSessionsAndSendOnlyNewContext() async throws {
    let (container, store, recorder, room, alpha, beta) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("@Alpha @Beta first", in: room))
    try await wait(store, room)
    #expect(recorder.prompts.count == 2)
    #expect(recorder.peak == 1)
    let firstIDs = room.members.map(\.sessionID)
    #expect(Set(firstIDs.compactMap { $0 }).count == 2)
    recorder.outputs = ["Alpha second", "Beta second"]
    #expect(store.send("@Alpha @Beta second", in: room))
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

  @Test func roomQueueKeepsEachRoundOnItsInputAndDeliversOvertakenContext() async throws {
    let (container, store, recorder, room, alpha, beta) = try setup()
    defer { withExtendedLifetime(container) {} }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    room.workingDirectory = directory.path
    recorder.hold = true
    recorder.outputs = ["First Alpha reply", "First Beta reply", "Queued Alpha reply", "Queued Beta reply"]
    #expect(store.send("@Alpha @Beta original-round", in: room))
    for _ in 0..<100 where recorder.simultaneous != 0 || recorder.prompts.isEmpty {
      try await Task.sleep(for: .milliseconds(5))
    }
    let one = try #require(room.orderedMessages.first { $0.role == .user })
    let file = AttachmentStore.Pending(
      filename: "queued-only.txt", mimeType: "text/plain", data: Data("room queued attachment".utf8))
    #expect(store.send("@Alpha queue-second", in: room, attachments: [file], replyingTo: one.id))
    #expect(store.send("@Beta queue-third", in: room))
    let two = try #require(room.messages.first { $0.text.contains("queue-second") })
    let three = try #require(room.messages.first { $0.text.contains("queue-third") })
    defer { two.attachments.forEach(AttachmentStore.remove) }
    let enqueueSequence = two.sequence
    #expect(two.delivery == .pending && three.delivery == .pending)
    #expect(store.queuedMessageIDs(in: room) == Set([two.id, three.id]))
    #expect(recorder.prompts.count == 1)
    recorder.hold = false
    recorder.callbacks[0](.done)
    try await wait(store, room)

    #expect(recorder.prompts.count == 4 && recorder.peak == 1)
    let prompts = recorder.prompts
    guard prompts.count == 4 else { return }
    #expect(prompts[1].hasSuffix("User message:\n@Alpha @Beta original-round"))
    #expect(!prompts[1].contains("queue-second") && !prompts[1].contains("queue-third"))
    #expect(!prompts[1].contains("queued-only.txt"))
    #expect(prompts[2].contains("@Alpha queue-second") && prompts[2].contains("queued-only.txt"))
    #expect(prompts[2].contains("> @Alpha @Beta original-round") && !prompts[2].contains("queue-third"))
    #expect(prompts[3].hasSuffix("User message:\n@Beta queue-third"))
    #expect(prompts[3].contains("queue-second"))
    #expect(recorder.resumes[2] == room.members.first { $0.agent?.id == alpha.id }?.sessionID)
    #expect(recorder.resumes[3] == room.members.first { $0.agent?.id == beta.id }?.sessionID)
    #expect(two.sequence > enqueueSequence)
    #expect(two.delivery == .handled && three.delivery == .handled)
    #expect(store.queuedMessageIDs(in: room).isEmpty)
  }

  @Test func stoppingRoomRoundAdvancesOnlyItsPendingSuccessor() async throws {
    let (container, store, recorder, room, _, beta) = try setup()
    defer { withExtendedLifetime(container) {} }
    recorder.hold = true
    recorder.outputs = ["Partial first reply", "That was the queued answer"]
    #expect(store.send("@Alpha @Beta original-to-stop", in: room))
    for _ in 0..<100 where !room.messages.contains(where: { $0.text == "Partial first reply" }) {
      try await Task.sleep(for: .milliseconds(5))
    }
    let original = try #require(room.orderedMessages.first { $0.role == .user })
    #expect(store.send("@Beta next-after-stop", in: room))
    let queued = try #require(room.messages.first { $0.text.contains("next-after-stop") })
    recorder.hold = false
    store.cancelReply(in: room)
    recorder.callbacks.first?(.text("late ignored"))
    try await wait(store, room)
    #expect(recorder.prompts.count == 2)
    #expect(recorder.prompts.last?.hasSuffix("User message:\n@Beta next-after-stop") == true)
    #expect(original.delivery == .failed && queued.delivery == .handled)
    let stopped = try #require(room.messages.first { $0.run?.status == .cancelled })
    #expect(stopped.text == "Partial first reply")
    #expect(room.messages.contains { $0.senderAgentID == beta.id && $0.run?.status == .completed })
  }

  @Test func retryAGroupBubbleContactsOnlyItsSenderWithOriginalInput() async throws {
    let (container, store, recorder, room, alpha, beta) = try setup()
    defer { withExtendedLifetime(container) {} }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    room.workingDirectory = directory.path
    let quoted = Message(role: .assistant, text: "Quote to preserve", sequence: 0)
    room.messages.append(quoted)
    let file = AttachmentStore.Pending(
      filename: "retry-note.txt", mimeType: "text/plain", data: Data("note".utf8))
    recorder.hold = true
    recorder.outputs = ["Alpha partial", "Beta successful",
      "Alpha retry successful\nGROLLIA_HANDOFF: @Beta duplicate work"]
    let submitted = store.send("Original group request", in: room, attachments: [file], replyingTo: quoted.id)
    try #require(submitted)
    defer { room.messages.flatMap(\.attachments).forEach(AttachmentStore.remove) }
    for _ in 0..<100 where !room.messages.contains(where: { $0.text == "Alpha partial" }) {
      try await Task.sleep(for: .milliseconds(5))
    }
    recorder.hold = false
    recorder.callbacks.first?(.error("Scripted first member failure"))
    try await wait(store, room)
    let failed = try #require(room.messages.first { $0.senderAgentID == alpha.id && $0.run?.status == .failed })
    #expect(room.messages.contains { $0.senderAgentID == beta.id && $0.run?.status == .completed })
    room.draft = "Keep this draft"
    store.retryReply(failed, in: room)
    try await wait(store, room)
    #expect(recorder.prompts.count == 3)
    #expect(recorder.prompts.last?.contains("> Quote to preserve") == true)
    #expect(recorder.prompts.last?.contains("retry-note.txt") == true)
    #expect(room.orderedMessages.last?.senderAgentID == alpha.id)
    #expect(room.draft == "Keep this draft")
    #expect(failed.run?.status == .failed)
  }

  @Test(arguments: [false, true])
  func reopeningAGroupResumesOnlyThePersistedUnstartedRound(betweenMembers: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "group-queue.store")
    let ids = try await persistStoppedGroupQueue(at: url, workingDirectory: directory.path,
      betweenMembers: betweenMembers)

    let container = try Persistence.makeContainer(at: url)
    let recorder = Recorder()
    recorder.outputs = ["Restarted queued answer"]
    let store = SessionStore(context: container.mainContext, makeCodex: recorder.connection)
    try store.seedIfNeeded()
    let room = try #require(try container.mainContext.fetch(FetchDescriptor<ChatThread>())
      .first { $0.id == ids.room })
    let queued = try #require(room.messages.first { $0.id == ids.queued })
    #expect(queued.delivery == .pending)
    let attempted = try #require(room.messages.first { $0.text == "Persisted partial" })
    #expect(attempted.run?.status == (betweenMembers ? .completed : .cancelled))
    store.resumePendingWork()
    try await wait(store, room)
    #expect(recorder.prompts.count == 1)
    #expect(recorder.prompts.last?.hasSuffix("User message:\n@Beta persist-queued") == true)
    #expect(room.orderedMessages.last?.senderAgentID == ids.beta)
    #expect(queued.delivery == .handled)
  }

  private func persistStoppedGroupQueue(at url: URL, workingDirectory: String,
    betweenMembers: Bool) async throws
    -> (room: UUID, queued: UUID, beta: UUID)
  {
    let container = try Persistence.makeContainer(at: url)
    let recorder = Recorder()
    recorder.hold = true
    recorder.outputs = ["Persisted partial"]
    let store = SessionStore(context: container.mainContext, makeCodex: recorder.connection)
    let alpha = Agent(name: "Alpha", runtime: .codex)
    let beta = Agent(name: "Beta", runtime: .codex)
    container.mainContext.insert(alpha)
    container.mainContext.insert(beta)
    let room = try #require(store.createRoom(title: "Stored room", agents: [alpha, beta]))
    room.workingDirectory = workingDirectory
    room.binaryPath = "/bin/echo"
    let submitted = store.send("@Alpha persist-current", in: room)
    try #require(submitted)
    for _ in 0..<100 where !room.messages.contains(where: { $0.text == "Persisted partial" }) {
      try await Task.sleep(for: .milliseconds(5))
    }
    let queued = store.send("@Beta persist-queued", in: room)
    #expect(queued)
    store.cancelAll()
    try await wait(store, room)
    let pending = try #require(room.messages.first { $0.text.contains("persist-queued") })
    #expect(pending.delivery == .pending)
    if betweenMembers {
      // Model a process exit after one member finished but before the next
      // member starts. The active input had already overtaken the queued line.
      let original = try #require(room.messages.first { $0.text.contains("persist-current") })
      let reply = try #require(room.messages.first { $0.text == "Persisted partial" })
      original.delivery = .pending
      original.sequence = pending.sequence + 1
      reply.sequence = original.sequence + 1
      reply.run?.status = .completed
      try container.mainContext.save()
    }
    return (room.id, pending.id, beta.id)
  }

  @Test func silenceDuplicatesAndCancellationDoNotLoop() async throws {
    let (container, store, recorder, room, _, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    recorder.outputs = ["Same answer", "Same answer"]
    #expect(store.send("@Alpha @Beta first", in: room))
    try await wait(store, room)
    #expect(room.messages.filter { $0.role == .assistant && !$0.hidden }.count == 1)
    recorder.outputs = ["GROLLIA_SILENT", "GROLLIA_SILENT"]
    #expect(store.send("@Alpha @Beta second", in: room))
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
  @Test func aHandoffQueuesTheOtherMemberAndTheTranscriptSaysSo() async throws {
    let (container, store, recorder, room, _, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    recorder.outputs = ["Drafted it.\nGROLLIA_HANDOFF: @Beta check it", "Looks fine."]
    #expect(store.send("@Alpha draft", in: room))
    try await wait(store, room)
    #expect(recorder.prompts.count == 2)  // Alpha, then the member it named.
    let bubbles = room.messages.filter { $0.role == .assistant && $0.run != nil }
    // The marker is protocol: it must never survive into a bubble.
    #expect(!bubbles.contains { $0.text.contains("GROLLIA_HANDOFF") })
    #expect(bubbles.contains { $0.text.hasPrefix("Drafted it.") })
    // The transcript records the handoff, and only where one happened.
    let lines = room.messages.filter { $0.role == .assistant && $0.run == nil }
    #expect(lines.count == 1)
    #expect(lines.first?.text.contains("将此步骤转交给 Beta") == true)
  }

  /// Everyone is already queued, so handing off to a peer announces a pass that
  /// changes nothing and pulls the target out of its turn order.
  @Test func aBroadcastHandoffToAQueuedMemberIsDropped() async throws {
    let (container, store, recorder, room, _, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    recorder.outputs = ["Drafted it.\nGROLLIA_HANDOFF: @Beta check it", "Looks fine."]
    #expect(store.send("draft", in: room))
    try await wait(store, room)
    #expect(recorder.prompts.count == 2)  // Alpha, then Beta in room order.
    #expect(room.messages.filter { $0.role == .assistant && $0.run == nil }.isEmpty)
    // Both members spoke, and neither bubble carries the marker. The order is
    // the recorder's, not the transcript's: two turns can land in the same
    // millisecond and the store sorts by sequence, which the fixture assigns on
    // completion rather than on start.
    let bubbles = room.messages.filter { $0.role == .assistant && !$0.hidden }
    #expect(Set(bubbles.map(\.text)) == ["Drafted it.", "Looks fine."])
    #expect(!bubbles.contains { $0.text.contains("GROLLIA_HANDOFF") })
  }

  @Test func aSecondHopIsRecordedButNotActedOn() async throws {
    let (container, store, recorder, room, _, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    recorder.outputs = [
      "Drafted it.\nGROLLIA_HANDOFF: @Beta check it",
      "Checked.\nGROLLIA_HANDOFF: @Alpha rewrite it",
    ]
    #expect(store.send("@Alpha draft", in: room))
    try await wait(store, room)
    // Alpha, Beta, and nothing after: a bot that can hand back would otherwise
    // trade the same task forever.
    #expect(recorder.prompts.count == 2)
    let lines = room.messages.filter { $0.role == .assistant && $0.run == nil }
    // Only the hop that was actually taken is announced.
    #expect(lines.count == 1)
    #expect(lines.first?.text.contains("将此步骤转交给 Beta") == true)
  }

  @Test func aSilentReplyHandsNothingOn() async throws {
    let (container, store, recorder, room, _, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    recorder.outputs = ["GROLLIA_SILENT\nGROLLIA_HANDOFF: @Beta check it"]
    #expect(store.send("@Alpha draft", in: room))
    try await wait(store, room)
    #expect(recorder.prompts.count == 1)
    #expect(room.messages.filter { $0.role == .assistant && $0.run == nil }.isEmpty)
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

  @Test func editingRosterPreservesContinuationAndRejoinStartsFreshAcrossReopen() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "membership.store")
    let receipt = try await persistEditedRoster(url)
    let container = try Persistence.makeContainer(at: url)
    let recorder = Recorder()
    let store = SessionStore(context: container.mainContext, makeCodex: recorder.connection)
    let rooms = try container.mainContext.fetch(FetchDescriptor<ChatThread>())
    let room = try #require(rooms.first { $0.title == "Edited" })
    let other = try #require(rooms.first { $0.title == "Other" })
    let agents = try container.mainContext.fetch(FetchDescriptor<Agent>())
    let alpha = try #require(agents.first { $0.name == "Alpha" })
    let beta = try #require(agents.first { $0.name == "Beta" })
    let members = room.members.sorted { $0.position < $1.position }
    #expect(members.map(\.agent?.name) == ["Beta", "Gamma"])
    #expect(members[0].id == receipt.betaMembership)
    #expect(members[0].sessionID == receipt.betaSession)
    #expect(members[0].cursor == receipt.betaCursor)
    #expect(members[1].sessionID == receipt.gammaSession)
    #expect(room.workingDirectory == "/tmp")
    #expect(room.agent?.id == beta.id)
    #expect(room.messages.contains { $0.senderAgentID == alpha.id && $0.senderName == "Alpha" })
    #expect(other.members.first { $0.agent?.id == alpha.id }?.sessionID == "other-alpha-session")
    #expect(try container.mainContext.fetchCount(FetchDescriptor<RoomMember>()) == 4)

    // A removed identity's exact mention cannot invoke it, including a saved draft.
    #expect(RoomPolicy.select(RoomPolicy.mention(alpha), members: room.members).isEmpty)
    #expect(store.updateRoomMembers(room, agents: [beta, alpha], expectedMemberIDs: members.map(\.id)))
    let rejoined = try #require(room.members.first { $0.agent?.id == alpha.id })
    #expect(rejoined.id != receipt.alphaMembership)
    #expect(rejoined.sessionID == nil && rejoined.cursor == -1)
    #expect(store.send(RoomPolicy.mention(alpha) + " rejoin", in: room))
    try await wait(store, room)
    #expect(recorder.resumes.count == 1 && recorder.resumes[0] == nil)
    #expect(recorder.prompts[0].contains("initial marker"))
    #expect(other.members.first { $0.agent?.id == alpha.id }?.sessionID == "other-alpha-session")
  }

  private func persistEditedRoster(_ url: URL) async throws -> (
    alphaMembership: UUID, betaMembership: UUID, betaSession: String,
    betaCursor: Int, gammaSession: String
  ) {
    let container = try Persistence.makeContainer(at: url)
    let recorder = Recorder()
    let store = SessionStore(context: container.mainContext, makeCodex: recorder.connection)
    let alpha = Agent(name: "Alpha", runtime: .codex)
    let beta = Agent(name: "Beta", runtime: .codex)
    let gamma = Agent(name: "Gamma", runtime: .codex)
    for agent in [alpha, beta, gamma] { container.mainContext.insert(agent) }
    alpha.defaultWorkdir = "/tmp"
    let room = try #require(store.createRoom(title: "Edited", agents: [alpha, beta]))
    room.binaryPath = "/bin/echo"
    let other = try #require(store.createRoom(title: "Other", agents: [alpha, beta]))
    other.members.first { $0.agent?.id == alpha.id }?.sessionID = "other-alpha-session"
    #expect(store.send("@Alpha @Beta initial marker", in: room))
    try await wait(store, room)
    let initial = room.members.sorted { $0.position < $1.position }
    let alphaMembership = initial[0].id
    let betaSession = try #require(initial[1].sessionID)
    let betaCursor = initial[1].cursor
    let alphaSession = initial[0].sessionID
    let alphaCursor = initial[0].cursor
    #expect(store.updateRoomMembers(room, agents: [beta, alpha], expectedMemberIDs: initial.map(\.id)))
    #expect(room.members.first { $0.agent?.id == alpha.id }?.sessionID == alphaSession)
    #expect(room.members.first { $0.agent?.id == alpha.id }?.cursor == alphaCursor)
    let reorderedIDs = room.members.sorted { $0.position < $1.position }.map(\.id)
    #expect(reorderedIDs == [initial[1].id, alphaMembership])
    #expect(store.updateRoomMembers(room, agents: [beta, gamma], expectedMemberIDs: reorderedIDs))
    #expect(room.members.first { $0.agent?.id == beta.id }?.cursor == betaCursor)
    #expect(RoomPolicy.select("default", members: room.members).first?.agent?.id == beta.id)
    recorder.outputs = ["Beta after edit", "Gamma joins"]
    #expect(store.send("@Beta @Gamma next marker", in: room))
    try await wait(store, room)
    #expect(recorder.resumes[2] == betaSession && recorder.resumes[3] == nil)
    #expect(!recorder.prompts[2].contains("initial marker"))
    #expect(recorder.prompts[3].contains("initial marker"))
    #expect(recorder.prompts[2].hasPrefix(RoomPolicy.rosterContext(room.members)))
    #expect(recorder.peak == 1)
    let retained = try #require(room.members.first { $0.agent?.id == beta.id })
    return (
      alphaMembership, retained.id, betaSession, retained.cursor,
      try #require(room.members.first { $0.agent?.id == gamma.id }?.sessionID)
    )
  }

  @Test func rosterEditsRejectInvalidStaleArchivedAndBusyChanges() async throws {
    let (container, store, recorder, room, alpha, beta) = try setup()
    defer { withExtendedLifetime(container) {} }
    let original = room.members.sorted { $0.position < $1.position }.map(\.id)
    // Claude and Pi are welcome in a room now; agy is still unverified.
    let unverified = Agent(name: "Agy", runtime: .agy)
    container.mainContext.insert(unverified)
    for invalid in [[alpha], [alpha, alpha], [alpha, unverified]] {
      #expect(!store.updateRoomMembers(room, agents: invalid, expectedMemberIDs: original))
      #expect(room.members.sorted { $0.position < $1.position }.map(\.id) == original)
    }
    room.archived = true
    #expect(!store.updateRoomMembers(room, agents: [beta, alpha], expectedMemberIDs: original))
    room.archived = false
    recorder.hold = true
    #expect(store.send("@Alpha @Beta queued", in: room))
    // Even before a runtime has started, the queued task protects the roster.
    #expect(!store.updateRoomMembers(room, agents: [beta, alpha], expectedMemberIDs: original))
    for _ in 0..<100 where store.active[room.id] == nil {
      try await Task.sleep(for: .milliseconds(2))
    }
    #expect(store.active[room.id] != nil)
    #expect(!store.updateRoomMembers(room, agents: [beta, alpha], expectedMemberIDs: original))
    store.cancel(room)
    try await wait(store, room)
    #expect(store.updateRoomMembers(room, agents: [beta, alpha], expectedMemberIDs: original))
    #expect(!store.updateRoomMembers(room, agents: [alpha, beta], expectedMemberIDs: original))
    #expect(store.errorMessage?.contains("成员变了") == true)
    let direct = try #require(store.createThread(agent: alpha))
    #expect(!store.updateRoomMembers(direct, agents: [alpha, beta], expectedMemberIDs: []))
    #expect(direct.kind == .direct && direct.members.isEmpty)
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
    // Point at a missing CLI so the send stops before launching: this test only
    // asserts the stale session is retired, not that a turn runs.
    direct.binaryPath = "/nonexistent/claude"
    a.runtime = .claude
    #expect(!store.send("Do not resume another runtime", in: direct))
    #expect(store.errorMessage?.contains("different runtime") != true)
    #expect(direct.cliSessionID == nil)
  }

  @Test func aRoomAsksEveryMemberAndQueuedEditsStop() async throws {
    let (container, store, recorder, room, _, beta) = try setup()
    defer { withExtendedLifetime(container) {} }
    // No mention: the whole room is asked, one member at a time.
    #expect(store.send("first", in: room))
    try await wait(store, room)
    #expect(recorder.prompts.count == 2)
    #expect(recorder.peak == 1)
    recorder.hold = true
    #expect(store.send("@Alpha @Beta second", in: room))
    for _ in 0..<100 where recorder.callbacks.count < 3 {
      try await Task.sleep(for: .milliseconds(2))
    }
    beta.instructions = "Changed while queued"
    recorder.callbacks[2](.done)
    #expect(
      room.members.first(where: { $0.position == 0 })?.cursor == room.orderedMessages.last?.sequence
    )
    try await wait(store, room)
    #expect(recorder.prompts.count == 3)
    #expect(store.errorMessage?.contains("排队中的成员配置已变更") == true)
  }

  @Test func directCancellationRebuildsContextAndRejectsLateEvents() async throws {
    let (container, store, recorder, _, alpha, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    let thread = try #require(store.createThread(agent: alpha))
    thread.binaryPath = "/bin/echo"
    recorder.hold = true
    #expect(store.send("remember first", in: thread))
    for _ in 0..<100 where thread.orderedMessages.last?.text.isEmpty == true {
      try await Task.sleep(for: .milliseconds(5))
    }
    let partial = try #require(thread.orderedMessages.last)
    #expect(!partial.text.isEmpty)
    let partialText = partial.text
    store.cancel(thread)
    #expect(thread.cliSessionID == nil)
    recorder.hold = false
    #expect(store.send("second request", in: thread))
    #expect(recorder.resumes.last! == nil)
    #expect(recorder.prompts.last?.contains("remember first") == true)
    #expect(recorder.prompts.last?.contains(partialText) == true)
    recorder.callbacks[0](.text("late corruption"))
    recorder.callbacks[0](.done)
    #expect(partial.run?.status == .cancelled)
    #expect(!partial.text.contains("late corruption"))
    #expect(store.isBusy(thread))
    try await wait(store, thread)
    alpha.instructions = "New identity instructions"
    #expect(store.send("third", in: thread))
    #expect(recorder.resumes.last! == nil)
    try await wait(store, thread)
  }

  @Test func roomConfigurationChangesResetOnlyThatMember() async throws {
    let (container, store, recorder, room, alpha, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    #expect(store.send("@Alpha @Beta initial", in: room))
    try await wait(store, room)
    let betaID = room.members.first { $0.position == 1 }?.sessionID
    alpha.instructions = "Changed instructions"
    #expect(store.send("@Alpha updated", in: room))
    try await wait(store, room)
    #expect(recorder.resumes.last! == nil)
    #expect(recorder.prompts.last?.contains("initial") == true)
    #expect(room.members.first { $0.position == 1 }?.sessionID == betaID)
    room.workingDirectory = "/"
    #expect(store.send("@Alpha moved", in: room))
    try await wait(store, room)
    #expect(recorder.resumes.last! == nil)
  }

  @Test func legacyCancelledMemberIsInvalidatedWithoutClearingOtherMembers() throws {
    let (container, store, _, room, alpha, beta) = try setup()
    defer { withExtendedLifetime(container) {} }
    let a = try #require(room.members.first { $0.agent?.id == alpha.id })
    let b = try #require(room.members.first { $0.agent?.id == beta.id })
    a.sessionID = "ambiguous"
    a.cursor = 5
    b.sessionID = "completed-session"
    b.cursor = 2
    let partial = Message(role: .assistant, text: "Partial remains visible", sequence: 6)
    partial.senderAgentID = alpha.id
    partial.run = Run(status: .cancelled)
    room.messages.append(partial)
    try store.seedIfNeeded()
    #expect(a.sessionID == nil && a.cursor == -1)
    #expect(b.sessionID == "completed-session" && b.cursor == 2)
    #expect(partial.text == "Partial remains visible")
  }

  @Test func failureAndRestartDoNotTruncateLongPartialOutput() throws {
    let (container, store, _, room, alpha, _) = try setup()
    defer { withExtendedLifetime(container) {} }
    let message = Message(
      role: .assistant, text: String(repeating: "partial ", count: 2000), sequence: 0)
    message.senderAgentID = alpha.id
    message.run = Run(status: .running)
    room.messages.append(message)
    store.apply(.error("password=synthetic-secret"), reply: message, thread: room)
    let length = message.text.count
    #expect(length > 8192)
    try store.seedIfNeeded()
    #expect(message.text.count == length)
    #expect(message.run?.errorMessage == "[REDACTED]")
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
    #expect(message.run?.errorMessage?.contains("[REDACTED]") == true)
  }
}
