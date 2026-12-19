import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor struct CrossMentionTests {
  @Test func readableMentionUsesNameUnlessShared() {
    let alpha = Agent(name: "Scout", runtime: .claude)
    let beta = Agent(name: "Writer", runtime: .claude)
    #expect(CrossMention.readableMention(alpha, among: [alpha, beta]) == "@Scout")

    let twin = Agent(name: "Scout", runtime: .codex)
    #expect(
      CrossMention.readableMention(alpha, among: [alpha, twin]) == RoomPolicy.mention(alpha))
  }

  @Test func readableGroupMentionUsesTitleUnlessShared() {
    let host = Agent(name: "Loki", runtime: .claude)
    let room = ChatThread(title: "产品周会", agent: host, kind: .group)
    let other = ChatThread(title: "工程群", agent: host, kind: .group)
    #expect(CrossMention.readableGroupMention(room, among: [room, other]) == "@产品周会")

    let twin = ChatThread(title: "产品周会", agent: host, kind: .group)
    #expect(
      CrossMention.readableGroupMention(room, among: [room, twin])
        == "@{\(room.id.uuidString.lowercased())}")
  }

  @Test func canonicalizedTurnsUniqueNamesIntoExactIds() {
    let host = Agent(name: "Loki", runtime: .claude)
    let other = Agent(name: "Scout", runtime: .claude)
    let room = ChatThread(title: "产品周会", agent: host, kind: .group)
    let text = CrossMention.canonicalized(
      "@Scout 帮我看下，再同步 @产品周会", agents: [host, other], groups: [room])
    #expect(text.contains(RoomPolicy.mention(other)))
    #expect(text.contains("@{\(room.id.uuidString.lowercased())}"))
    #expect(!text.contains("@Scout"))
    #expect(!text.contains("@产品周会"))
  }

  @Test func parseAgentsSkipsHostAndAmbiguousNames() {
    let host = Agent(name: "Loki", runtime: .claude)
    let scout = Agent(name: "Scout", runtime: .claude)
    let twin = Agent(name: "Scout", runtime: .codex)
    let writer = Agent(name: "Writer", runtime: .claude)
    let roster = [host, scout, twin, writer]

    #expect(
      CrossMention.parseAgents(
        in: "@Writer 看一下 \(RoomPolicy.mention(host))", agents: roster, excluding: host.id
      ).map(\.id) == [writer.id])

    // Ambiguous bare @Scout picks nobody; exact id still works.
    #expect(
      CrossMention.parseAgents(in: "@Scout 看一下", agents: roster, excluding: host.id).isEmpty)
    #expect(
      CrossMention.parseAgents(
        in: RoomPolicy.mention(scout) + " 看一下", agents: roster, excluding: host.id
      ).map(\.id) == [scout.id])
  }

  @Test func parseGroupsOnlyReturnsLiveRooms() {
    let host = Agent(name: "Loki", runtime: .claude)
    let live = ChatThread(title: "产品周会", agent: host, kind: .group)
    let archived = ChatThread(title: "旧群", agent: host, kind: .group)
    archived.archived = true
    let direct = ChatThread(title: "和 Loki", agent: host, kind: .direct)
    let rooms = [live, archived, direct]

    #expect(
      CrossMention.parseGroups(in: "@产品周会 同步一下", rooms: rooms).map(\.id) == [live.id])
    #expect(CrossMention.parseGroups(in: "@旧群 同步一下", rooms: rooms).isEmpty)
    #expect(CrossMention.parseGroups(in: "@和 Loki 同步一下", rooms: rooms).isEmpty)
  }

  @Test func taskBodyStripsAddressingTokens() {
    let agent = Agent(name: "Scout", runtime: .claude)
    let body = CrossMention.taskBody(
      from: "\(RoomPolicy.mention(agent)) 帮我看看这份稿，@产品周会 也同步")
    #expect(body == "帮我看看这份稿 也同步")
  }

  @Test func handoffPromptKeepsTaskAndAllowsRealWork() {
    let prompt = CrossMention.handoffPrompt(
      task: "润色这段开场",
      fromBot: "Loki",
      originTitle: "产品群",
      excerpt: "主人：帮我写开场\nLoki：好，我起一版\n主人：再短一点")
    #expect(prompt.contains("主人在「产品群」里和 Loki 聊天时 @ 了你"))
    #expect(prompt.contains("润色这段开场"))
    #expect(prompt.contains("该查就查、该改就改"))
    #expect(prompt.contains("会出现在这场对话里"))
    #expect(!prompt.contains("不要跑工具"))
    #expect(prompt.contains("旁白只是来处，不是另一份待办"))
    // Aside is clipped to the last couple of lines, not a full replay.
    #expect(prompt.contains("旁白："))
    #expect(!prompt.contains("帮我写开场"))
  }

  @Test func handoffPromptAvoidsDuplicatingHostNameAsTitle() {
    let prompt = CrossMention.handoffPrompt(
      task: "看一下", fromBot: "Claude", originTitle: "Claude")
    #expect(prompt.contains("主人和 Claude 聊天时 @ 了你"))
    #expect(!prompt.contains("「Claude」和「Claude」"))
    #expect(!prompt.contains("「Claude」里和 Claude"))
  }

  @Test func clippedExcerptKeepsOnlyTheTail() {
    let clipped = CrossMention.clippedExcerpt("aaa\nbbb\nccc\nddd", maxChars: 180)
    #expect(clipped == "ccc / ddd")
    #expect(CrossMention.clippedExcerpt("短").count <= 180)
  }

  @Test func collapseRepeatedSpeechKeepsOneCopy() {
    let line = "我是迭代，群里动手干活的那个：改代码、构建、跑测试。"
    let stacked = Array(repeating: line, count: 6).joined(separator: "\n")
    #expect(Message.collapseRepeatedSpeech(stacked) == line)
    #expect(Message.collapseRepeatedSpeech(line) == line)
    let tiled = String(repeating: line, count: 4)
    #expect(Message.collapseRepeatedSpeech(tiled) == line)
  }

  @Test func atOtherAnswersInTheOriginChatNotOnTheirHome() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let probe = MentionProbe()
    probe.output = "我觉得大体对。"
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in probe })
    defer { withExtendedLifetime(container) {} }

    let host = Agent(name: "Claude", runtime: .codex)
    host.defaultWorkdir = "/tmp"
    let guest = Agent(name: "Pi", runtime: .codex)
    guest.defaultWorkdir = "/tmp"
    container.mainContext.insert(host)
    container.mainContext.insert(guest)
    let claude = try #require(store.homeThread(for: host))
    let piHome = try #require(store.homeThread(for: guest))
    claude.binaryPath = "/bin/echo"
    piHome.binaryPath = "/bin/echo"
    let beforePi = piHome.orderedMessages.count

    #expect(store.send("@Pi 你觉得他说得对吗？", in: claude))

    let assistants = claude.orderedMessages.filter { $0.role == .assistant }
    let guestReply = try #require(assistants.last)
    #expect(guestReply.senderAgentID == guest.id)
    #expect(guestReply.crossOriginThreadID == claude.id)
    #expect(guestReply.text.contains("我觉得大体对"))
    #expect(piHome.orderedMessages.count == beforePi)
    #expect(probe.recorded.contains { $0.contains("会出现在这场对话里") })
    #expect(probe.recorded.contains { $0.contains("你觉得他说得对吗") })
  }
}

/// Records the guest prompt and finishes with one spoken line.
@MainActor private final class MentionProbe: RuntimeConnection {
  var permissions: [PermissionRequest] = []
  var acceptsSteering = false
  var recorded: [String] = []
  var output = "Noted."
  var deferred = false
  var cancelled = false
  var finish: ((RuntimeEvent) -> Void)?
  var receivedImages: [AttachmentStore.Image] = []
  func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
  ) throws {
    recorded.append(prompt)
    receivedImages = images
    session(UUID().uuidString)
    if deferred { finish = emit; return }
    emit(.text(output))
    emit(.done)
  }
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    throw RuntimeFailure("MentionProbe does not steer")
  }
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() { cancelled = true }
}

@MainActor struct MentionDeliveryTests {
  private let container: ModelContainer
  private let host = Agent(name: "Host", runtime: .codex)
  private let guest = Agent(name: "Guest", runtime: .codex)
  private let store: SessionStore
  private let chat: ChatThread
  private let workdir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  private let probes: Probes

  @MainActor private final class Probes {
    var launches: [MentionProbe] = []
    var deferred = false
    func make() -> MentionProbe {
      let probe = MentionProbe()
      probe.deferred = deferred
      launches.append(probe)
      return probe
    }
  }

  init() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    self.container = container
    let probes = Probes()
    self.probes = probes
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in probes.make() })
    self.store = store
    for agent in [host, guest] {
      agent.defaultWorkdir = "/tmp"
      container.mainContext.insert(agent)
      let thread = try #require(store.homeThread(for: agent))
      thread.binaryPath = "/bin/echo"
    }
    chat = try #require(store.homeThread(for: host))
  }

  @Test(arguments: [true, false])
  func guestEndingDoesNotAffectRunningHost(failure: Bool) throws {
    probes.deferred = true
    try #require(store.send("keep working", in: chat))
    let main = try #require(probes.launches.first)
    let session = try #require(chat.cliSessionID)
    let cursor = chat.contextCursor
    try #require(store.send("@Guest check", in: chat))
    let other = try #require(probes.launches.last)
    let reply = try #require(chat.orderedMessages.last)
    if failure { other.finish?(.error("failed")) }
    else {
      other.finish?(.text("guest result"))
      other.finish?(.done)
    }
    #expect(!main.cancelled)
    #expect(store.active[chat.id] === main)
    #expect(chat.cliSessionID == session)
    #expect(chat.contextCursor == cursor)
    #expect(store.workerAdapters[reply.id] == nil)
    main.finish?(.text("host result"))
    main.finish?(.done)
    #expect(!store.isBusy(chat))
    if !failure {
      probes.deferred = false
      try #require(store.send("apply that review", in: chat))
      #expect(probes.launches.last?.recorded.first?.contains("guest result") == true)
    }
  }

  @Test func cancellingAndRetryingGuestKeepsPreviousHostSession() throws {
    try #require(store.send("start", in: chat))
    let session = try #require(chat.cliSessionID)
    let cursor = chat.contextCursor
    probes.deferred = true
    try #require(store.send("@Guest review", in: chat))
    let reply = try #require(chat.orderedMessages.last)
    store.cancelReply(in: chat)
    #expect(reply.run?.status == .cancelled)
    #expect(chat.cliSessionID == session)
    #expect(chat.contextCursor == cursor)
    probes.deferred = false
    store.retryReply(reply, in: chat)
    #expect(chat.orderedMessages.last?.senderAgentID == guest.id)
    #expect(chat.orderedMessages.last?.run?.status == .completed)
    #expect(chat.cliSessionID == session)
  }

  @Test func retryTargetsOnlyFailedGuestEvenIfAnotherSucceededLast() throws {
    let second = Agent(name: "Second", runtime: .codex)
    second.defaultWorkdir = "/tmp"
    container.mainContext.insert(second)
    let home = try #require(store.homeThread(for: second))
    home.binaryPath = "/bin/echo"
    probes.deferred = true
    try #require(store.send("@Guest @Second review", in: chat))
    try #require(probes.launches.count == 2)
    let reply = try #require(chat.orderedMessages.first { $0.senderAgentID == guest.id })
    probes.launches[0].finish?(.error("failed"))
    probes.launches[1].finish?(.text("ok"))
    probes.launches[1].finish?(.done)
    probes.deferred = false
    store.retryReply(reply, in: chat)
    #expect(probes.launches.count == 3)
    #expect(chat.orderedMessages.last?.senderAgentID == guest.id)
    #expect(chat.orderedMessages.last?.crossOriginMessageID == reply.crossOriginMessageID)
    #expect(chat.orderedMessages.last?.run?.status == .completed)
  }

  @Test func groupSendClearsVisibleDraft() async throws {
    let room = try #require(store.createRoom(title: "Review", agents: [host, guest]))
    room.binaryPath = "/bin/echo"
    let draft = store.composerDraft(in: room)
    draft.text = "review this"
    store.syncComposerDraft(in: room)
    try #require(store.send(draft.text, in: room))
    await store.groupTasks[room.id]?.value
    #expect(draft.text.isEmpty)
    store.syncComposerDraft(in: room)
    #expect(room.draft.isEmpty)
  }

  @Test(arguments: ["@Guest @Review inspect", "@Review"])
  func forwardedAttachmentsReachRoomMembersWithoutReplacingDraft(message: String) async throws {
    chat.workingDirectory = workdir.path
    try FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)
    let home = try #require(store.homeThread(for: guest))
    home.workingDirectory = workdir.path
    let room = try #require(store.createRoom(title: "Review", agents: [host, guest]))
    room.workingDirectory = workdir.path
    room.binaryPath = "/bin/echo"
    let draft = store.composerDraft(in: room)
    draft.text = "unsent"
    store.syncComposerDraft(in: room)
    defer {
      for message in chat.messages + room.messages {
        for item in message.attachments { AttachmentStore.remove(item) }
      }
      try? FileManager.default.removeItem(at: workdir)
    }
    let image = AttachmentStore.Pending(filename: "picture.png", mimeType: "image/png", data: Data([1, 2]))
    let file = AttachmentStore.Pending(filename: "notes.txt", mimeType: "text/plain", data: Data([3, 4]))
    try #require(store.send(message, in: chat, attachments: [image, file]))
    await store.groupTasks[room.id]?.value
    #expect(room.draft == "unsent")
    #expect(draft.text == "unsent")
    let input = try #require(room.orderedMessages.first { $0.role == .user })
    #expect(input.attachments.count == 2)
    let roomLaunches = probes.launches.filter { $0.recorded.first?.contains("Current room members") == true }
    #expect(roomLaunches.count == 2)
    if message.contains("@Guest") {
      #expect(probes.launches.first?.recorded.first?.contains("会出现在这场对话里") == true)
    }
    for probe in probes.launches {
      let url = try #require(probe.receivedImages.first?.localFileURL)
      #expect(try Data(contentsOf: url) == image.data)
      let prompt = try #require(probe.recorded.first)
      let filePath = try #require(prompt.split(separator: "\n").first {
        $0.hasPrefix("Attached files") && $0.hasSuffix(file.filename)
      }?.components(separatedBy: ": ").last)
      #expect(filePath.hasPrefix(workdir.path))
      #expect(try Data(contentsOf: URL(filePath: filePath)) == file.data)
    }
  }
}
