import Foundation
import Testing

@testable import IoriCore

/// The pieces a message carries beyond its words: the quote it answers, the files
/// it brings, and the line that hands work to another bot.
@MainActor struct MessagePartsTests {
  @Test func aQuoteGoesInFrontOfTheSentenceThatAnswersIt() {
    let quoted = Message(role: .assistant, text: "The deploy is on Thursday.", sequence: 1)
    let composed = SessionContext.composed("Move it to Friday.", quoting: quoted, files: [])
    #expect(composed == "> The deploy is on Thursday.\n\nMove it to Friday.")
  }

  @Test func aQuoteWithNoWordsStillReadsAsAQuestion() {
    let quoted = Message(role: .user, text: "first line\nsecond line", sequence: 1)
    let composed = SessionContext.composed("", quoting: quoted, files: [])
    #expect(composed == "> first line\n> second line")
  }

  @Test func filesAreNamedWhereTheBotCanOpenThem() {
    let composed = SessionContext.composed(
      "Summarize this.", quoting: nil, files: ["/tmp/a/report.pdf", "/tmp/a/data.csv"])
    #expect(composed.contains("Attached files (read them yourself if needed):"))
    #expect(composed.contains("/tmp/a/report.pdf, /tmp/a/data.csv"))
    #expect(composed.hasSuffix("Summarize this."))
  }

  @Test func aTurnWithNeitherQuoteNorFilesIsJustTheWords() {
    #expect(SessionContext.composed("Hello.", quoting: nil, files: []) == "Hello.")
  }

  @Test func aHandoffIsCutOutOfTheReplyAndReturned() {
    var text = "I drafted the copy.\nGROLLIA_HANDOFF: @Reviewer check the tone"
    let handoff = RoomPolicy.takeHandoff(from: &text)
    #expect(text == "I drafted the copy.")
    #expect(handoff?.name == "Reviewer")
    #expect(handoff?.task == "check the tone")
    #expect(handoff?.agentID == nil)
  }

  @Test func aCanonicalMentionCarriesTheAgentID() throws {
    let agent = Agent(name: "Reviewer", runtime: .claude)
    var text = "Done.\nGROLLIA_HANDOFF: \(RoomPolicy.mention(agent)) read it"
    let handoff = RoomPolicy.takeHandoff(from: &text)
    #expect(handoff?.agentID == agent.id)
    #expect(handoff?.task == "read it")
  }

  @Test func onlyTheLastHandoffCounts() {
    var text = """
      GROLLIA_HANDOFF: @Alpha first idea
      Actually, better:
      GROLLIA_HANDOFF: @Beta second idea
      """
    let handoff = RoomPolicy.takeHandoff(from: &text)
    #expect(handoff?.name == "Beta")
    #expect(!text.contains("GROLLIA_HANDOFF"))
  }

  @Test func anOrdinaryReplyKeepsItsText() {
    var text = "Nothing to hand off here."
    #expect(RoomPolicy.takeHandoff(from: &text) == nil)
    #expect(text == "Nothing to hand off here.")
  }

  @Test func aReplyThatOnlyHandsOffLeavesNoWords() {
    var text = "GROLLIA_HANDOFF: @Reviewer take it from here"
    let handoff = RoomPolicy.takeHandoff(from: &text)
    #expect(handoff != nil)
    #expect(text.isEmpty)
  }

  @Test func onlyVerifiedRuntimesMayJoinARoom() {
    #expect(RuntimeCapabilities.isVerified(.claude))
    #expect(RuntimeCapabilities.isVerified(.codex))
    // Pi runs through RPC mode: resident turns, steering, images and thinking
    // levels were each exercised against the real CLI.
    #expect(RuntimeCapabilities.isVerified(.pi))
    #expect(!RuntimeCapabilities.isVerified(.agy))
  }

  @Test func aHandoffToANameWithASpaceKeepsTheWholeName() {
    let container = try! Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let code = Agent(name: "Claude Code", runtime: .claude)
    let scout = Agent(name: "Scout", runtime: .claude)
    container.mainContext.insert(code)
    container.mainContext.insert(scout)
    let room = ChatThread(title: "Room", agent: code, kind: .group)
    container.mainContext.insert(room)
    room.members = [RoomMember(agent: code, position: 0), RoomMember(agent: scout, position: 1)]

    var text = "Drafted.\nGROLLIA_HANDOFF: @Claude Code read the draft"
    let handoff = RoomPolicy.takeHandoff(from: &text, members: room.members)
    #expect(handoff?.name == "Claude Code")
    #expect(handoff?.task == "read the draft")
    #expect(handoff?.agentID == nil)
    #expect(text == "Drafted.")
  }

  @Test func aMentionInADraftReadsAsTheNameNotTheID() {
    let agent = Agent(name: "Claude Code", runtime: .claude)
    let other = Agent(name: "Scout", runtime: .claude)
    let members = [RoomMember(agent: agent, position: 0), RoomMember(agent: other, position: 1)]
    #expect(RoomPolicy.readableMention(agent, in: members) == "@Claude Code")
    #expect(RoomPolicy.readableMention(other, in: members) == "@Scout")
  }

  @Test func aNameTwoMembersShareFallsBackToTheID() {
    let first = Agent(name: "Scout", runtime: .claude)
    let second = Agent(name: "Scout", runtime: .codex)
    let members = [RoomMember(agent: first, position: 0), RoomMember(agent: second, position: 1)]
    #expect(RoomPolicy.readableMention(first, in: members) == RoomPolicy.mention(first))
    #expect(RoomPolicy.readableMention(second, in: members) == RoomPolicy.mention(second))
  }

  @Test func typedNamesBecomeExactIdentitiesForSelection() {
    let code = Agent(name: "Claude Code", runtime: .claude)
    let short = Agent(name: "Claude", runtime: .claude)
    let members = [RoomMember(agent: code, position: 0), RoomMember(agent: short, position: 1)]
    // The longer name is matched first, so "@Claude Code" never picks "Claude".
    let canonical = RoomPolicy.canonicalized("@Claude Code look", members: members)
    #expect(canonical.hasPrefix(RoomPolicy.mention(code)))
    #expect(RoomPolicy.select(canonical, members: members).map(\.agent?.id) == [code.id])
    #expect(
      RoomPolicy.select(RoomPolicy.canonicalized("@Claude look", members: members), members: members)
        .map(\.agent?.id) == [short.id])
    // A word that only looks like a mention stays prose.
    #expect(RoomPolicy.canonicalized("email me at a@Scout.com", members: members).contains("@Scout.com"))
  }

  @Test func storedIdentitiesReadBackAsNames() {
    let agent = Agent(name: "Claude Code", runtime: .claude)
    let names = RoomPolicy.unambiguousNames([agent])
    #expect(
      RoomPolicy.readable("\(RoomPolicy.mention(agent)) 年后", names: names) == "@Claude Code 年后")
    #expect(RoomPolicy.readable("no mention here", names: names) == "no mention here")
  }

  @Test func aSharedNameIsNotRewrittenIntoTheTranscript() {
    let first = Agent(name: "Scout", runtime: .claude)
    let second = Agent(name: "Scout", runtime: .codex)
    let names = RoomPolicy.unambiguousNames([first, second])
    #expect(names.isEmpty)
    #expect(RoomPolicy.readable(RoomPolicy.mention(first), names: names) == RoomPolicy.mention(first))
  }
}

/// What each runtime can carry, which the send path consults before it records
/// a message whose contents could not arrive.
@MainActor struct RuntimeCapabilityTests {
  @Test func onlyResidentRuntimesKeepOneProcessAcrossTurns() {
    #expect(RuntimeCapabilities.keepsProcessAlive(.claude))
    #expect(RuntimeCapabilities.keepsProcessAlive(.pi))
    // One process per turn: keeping a connection for these would only leak it.
    #expect(!RuntimeCapabilities.keepsProcessAlive(.codex))
    #expect(!RuntimeCapabilities.keepsProcessAlive(.agy))
  }

  @Test func onlyRuntimesThatCarryAPictureAcceptOne() {
    #expect(RuntimeCapabilities.acceptsImages(.claude))
    #expect(RuntimeCapabilities.acceptsImages(.pi))
    #expect(RuntimeCapabilities.acceptsImages(.codex))
    #expect(!RuntimeCapabilities.acceptsImages(.agy))
  }

  /// Pi is launched in RPC mode, given the session to create, and handed the
  /// model and thinking level the bot was configured with.
  @Test func piIsLaunchedAsAResidentRpcProcess() {
    let args = StreamProtocol.arguments(
      runtime: .pi, sessionID: "sess-1", prompt: "ignored", model: "m", effort: "high",
      instructions: "Be terse.")
    #expect(args.first == "--mode")
    #expect(args.contains("rpc"))
    #expect(args.contains("--session-id"))
    #expect(args.contains("sess-1"))
    #expect(args.contains("--thinking"))
    #expect(args.contains("high"))
    #expect(args.contains("--append-system-prompt"))
    // The prompt travels as an RPC command, never in argv.
    #expect(!args.contains("ignored"))
  }

  /// A thinking delta and a text delta are different events; a tool result
  /// carries the tool's own verdict rather than assuming success.
  @Test func piEventsMapDeltasAndToolOutcomes() {
    let thinking = StreamProtocol.events(
      [
        "type": "message_update",
        "assistantMessageEvent": ["type": "thinking_delta", "delta": "hmm"],
      ], runtime: .pi)
    if case .thinking("hmm") = thinking.first {} else { Issue.record("thinking lost") }

    let text = StreamProtocol.events(
      [
        "type": "message_update",
        "assistantMessageEvent": ["type": "text_delta", "delta": "hi"],
      ], runtime: .pi)
    if case .text("hi") = text.first {} else { Issue.record("text lost") }

    let failed = StreamProtocol.events(
      ["type": "tool_execution_end", "toolCallId": "c1", "result": [:], "isError": true],
      runtime: .pi)
    if case .toolResult(_, _, let outcome, _) = failed.first {
      #expect(outcome == .failure)
    } else {
      Issue.record("tool result lost")
    }

    // An ordinary finish is not an error; the settle is what ends the turn.
    let stopped = StreamProtocol.events(
      ["type": "turn_end", "message": ["stopReason": "stop"]], runtime: .pi)
    #expect(stopped.isEmpty)
  }
}

/// The settings sheet offers only what the CLI advertises, so reading that
/// table has to be exact.
@MainActor struct PiCatalogTests {
  private let sample = [
    "provider   model                                                             context  max-out  thinking  images",
    "anthropic  claude-sonnet-5                                                   1M       128K     yes       yes",
    "anthropic  claude-haiku-5-5                                                  200K     64K      no        yes",
    "magpie     traex/Seed-2.1-Pro-0915                                           1M       16.4K    no        yes",
  ].joined(separator: "\n")

  private let realSample = [
    "provider   model                                                             context  max-out  thinking  images",
    "anthropic  claude-fable-5                                                    1M       128K     yes       yes   ",
    "anthropic  claude-fable-5-1                                                  1M       128K     yes       yes   ",
    "anthropic  claude-fable-5-2                                                  1M       128K     yes       yes   ",
    "anthropic  claude-haiku-4-5                                                  200K     64K      yes       yes   ",
    "anthropic  claude-haiku-4-5-20251001                                         200K     64K      yes       yes   ",
  ].joined(separator: "\n")

  @Test func modelIdsAreReadFromTheirColumn() {
    let models = PiCatalogProbe.parse(sample)
    #expect(models.map(\.id) == [
      "claude-sonnet-5", "claude-haiku-5-5", "traex/Seed-2.1-Pro-0915",
    ])
  }

  @Test func modelsAdvertisedByMultipleProvidersHaveDistinctCLISelections() {
    let catalog = [
      "provider   model        context  max-out  thinking  images",
      "first      shared/id    1M       128K     yes       yes",
      "second     shared/id    1M       128K     no        yes",
    ].joined(separator: "\n")
    let models = PiCatalogProbe.parse(catalog)
    #expect(models.map(\.id) == ["first/shared/id", "second/shared/id"])
    #expect(models.first?.efforts.isEmpty == false)
    #expect(models.last?.efforts.isEmpty == true)
  }

  /// A model that reasons gets the levels the CLI accepts; one that does not
  /// gets none, so the sheet offers no choice the CLI would reject.
  @Test func thinkingSupportDecidesWhetherLevelsAreOffered() {
    let models = PiCatalogProbe.parse(sample)
    #expect(models.first { $0.id == "claude-sonnet-5" }?.efforts.contains("max") == true)
    #expect(models.first { $0.id == "claude-haiku-5-5" }?.efforts.isEmpty == true)
  }

  /// The header is where the columns are measured from, so a table without one
  /// yields nothing rather than guessing positions.
  @Test func aTableWithoutAHeaderYieldsNothing() {
    #expect(PiCatalogProbe.parse("just some text").isEmpty)
    #expect(PiCatalogProbe.parse("").isEmpty)
  }

  /// The captured output of a real `pi --list-models`, so the parser is checked
  /// against the CLI rather than against a table this test wrote itself.
  @Test func theRealCatalogParsesIntoModelIds() {
    let models = PiCatalogProbe.parse(realSample)
    #expect(!models.isEmpty)
    #expect(models.allSatisfy { !$0.id.contains("  ") })
    #expect(models.allSatisfy { !$0.id.contains("context") })
    #expect(models.contains { $0.id == "claude-fable-5" })
    #expect(models.first { $0.id == "claude-fable-5" }?.efforts.contains("max") == true)
  }

  /// Duplicate ids would show twice in the picker.
  @Test func repeatedIdsAppearOnce() {
    let doubled = sample + "\n" + "anthropic  claude-sonnet-5  1M  128K  yes  yes"
    let models = PiCatalogProbe.parse(doubled)
    #expect(models.filter { $0.id == "claude-sonnet-5" }.count == 1)
  }
}
