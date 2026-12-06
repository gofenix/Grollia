import Foundation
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
  func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
  ) throws {
    recorded.append(prompt)
    session(UUID().uuidString)
    emit(.text(output))
    emit(.done)
  }
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    throw RuntimeFailure("MentionProbe does not steer")
  }
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() {}
}
