import Foundation
import SwiftData
import Testing

@testable import IoriCore

@MainActor struct BotSettingsTests {
  @Test func memoryStaysOutOfTheSoulAndOutOfAnEmptySessionKey() throws {
    let soul = "Be brief."
    #expect(BotPrompt.instructions(soul: soul, memory: "  ") == soul)
    #expect(BotPrompt.instructions(soul: soul, memory: "Owns the build.")
      == "Be brief.\n\nMemory:\nOwns the build.")
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let bot = Agent(name: "Atlas", runtime: .codex)
    bot.instructions = soul
    let before = SessionContext.key(bot, directory: "/tmp", binary: "/bin/echo")
    bot.memory = "Owns the build."
    #expect(bot.instructions == soul)
    #expect(SessionContext.key(bot, directory: "/tmp", binary: "/bin/echo") != before)
    #expect(SessionContext.continuityKey(bot, directory: "/tmp", binary: "/bin/echo")
      != SessionContext.continuityKey(
        { let copy = Agent(name: "Atlas", runtime: .codex); copy.instructions = soul; return copy }(),
        directory: "/tmp", binary: "/bin/echo"))
  }

  @Test func tidyDropsDuplicatesAndMarksAChangedFact() throws {
    let draft = try #require(BotTidy.parse("""
      BEGIN MEMORY
      名字：A
      名字：B
      只出现一次
      END MEMORY
      BEGIN REPLACED
      名字：A
      END REPLACED
      """))
    let applied = BotTidy.apply(
      memory: "名字：A\n名字：A\n名字：B\n\n只出现一次", topics: [:], archive: "",
      draft: draft, today: "2026-03-02")
    #expect(applied.memory == "名字：A\n名字：B\n只出现一次")
    #expect(applied.archive.contains("2026-03-02 名字：A"))
    #expect(applied.changes > 0)
    #expect(BotTidy.parse("no memory block") == nil)
  }

  @Test func lookAroundDueUsesDaytimeSlots() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    func at(_ day: Int, _ hour: Int) -> Date {
      calendar.date(from: DateComponents(year: 2026, month: 3, day: day, hour: hour))!
    }
    #expect(BotSchedule.lookAroundDue(last: at(3, 10), cadence: "4h", now: at(3, 13),
      calendar: calendar))
    #expect(!BotSchedule.lookAroundDue(last: at(3, 12), cadence: "4h", now: at(3, 15),
      calendar: calendar))
    #expect(BotSchedule.lookAroundDue(last: at(6, 12), cadence: "4h", now: at(7, 10),
      calendar: calendar))
    #expect(!BotSchedule.lookAroundDue(last: at(6, 20), cadence: "4h", now: at(7, 10),
      calendar: calendar))
    #expect(!BotSchedule.lookAroundDue(last: at(2, 20), cadence: "4h", now: at(3, 2),
      calendar: calendar))
    #expect(BotSchedule.lookAroundDue(last: at(2, 16), cadence: "4h", now: at(3, 2),
      calendar: calendar))
  }

  @Test func tidyWaitsUntilAfterThreeAndANewConversation() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let start = calendar.date(from: DateComponents(year: 2026, month: 3, day: 2))!
    let beforeThree = calendar.date(byAdding: .hour, value: 2, to: start)!
    let afterThree = calendar.date(byAdding: .hour, value: 4, to: start)!
    let message = calendar.date(byAdding: .hour, value: 1, to: start)!
    #expect(!BotSchedule.tidyDue(last: nil, every: "night", now: beforeThree,
      newestMessage: message, calendar: calendar))
    #expect(BotSchedule.tidyDue(last: nil, every: "night", now: afterThree,
      newestMessage: message, calendar: calendar))
    #expect(!BotSchedule.tidyDue(last: afterThree, every: "night", now: afterThree,
      newestMessage: message, calendar: calendar))
    let weekLater = calendar.date(byAdding: .day, value: 8, to: afterThree)!
    #expect(BotSchedule.tidyDue(last: afterThree, every: "week", now: weekLater,
      newestMessage: weekLater, calendar: calendar))
  }

  @Test func tenTidyFailuresTurnItOff() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    defer { withExtendedLifetime(container) {} }
    let bot = try #require(store.createBot(name: "Tidy", runtime: .codex, workdir: "/tmp"))
    bot.tidyOn = true
    for _ in 0..<9 { store.noteTidyFailure(bot, "disk") }
    #expect(bot.tidyOn)
    store.noteTidyFailure(bot, "disk")
    #expect(!bot.tidyOn)
    #expect(bot.tidyError.contains("已自动关闭"))
  }

  @Test func aDisabledBotLeavesTheDefaultRosterButSearchFindsIt() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    defer { withExtendedLifetime(container) {} }
    let bot = try #require(store.createBot(name: "Hidden", runtime: .codex, workdir: "/tmp"))
    let thread = try #require(store.homeThread(for: bot))
    bot.enabled = false
    let threads = try container.mainContext.fetch(FetchDescriptor<ChatThread>())
    #expect(store.roster(threads, bots: [bot], query: "", archived: false).isEmpty)
    #expect(store.roster(threads, bots: [bot], query: "Hidden", archived: false)
      .contains { $0.thread.id == thread.id })
  }

  @Test func lookAroundFiresOnceWhenThePreviousSlotIsBehind() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let probe = SettingsProbe()
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in probe })
    defer { withExtendedLifetime(container) {} }
    let bot = Agent(name: "Scout", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    bot.lookAroundOn = true
    bot.lookAroundEvery = "4h"
    bot.lookAroundLastAt = Date.now.addingTimeInterval(-3 * 24 * 3600)
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    thread.messages.append(Message(role: .user, text: "Watch the build.", sequence: 0))
    let now = Date.now
    #expect(store.lookAround(thread, now: now))
    #expect(probe.recorded.count == 1)
    #expect(probe.recorded[0].contains("Look around:"))
    #expect(probe.recorded[0].contains("Do not edit files"))
    #expect(thread.orderedMessages.filter(\.isProactive).count == 1)
    #expect(thread.cliSessionID == nil)
    #expect(!store.shouldLookAround(thread, now: now))
    #expect(!store.lookAround(thread, now: now))
    #expect(probe.recorded.count == 1)
  }

  @Test func suggestionParsedIntoTheListAndNotTheCodingSession() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let probe = SettingsProbe()
    probe.output = """
      BEGIN SUGGESTION
      title: Check the build
      why: It has been quiet.
      ask: Check the build
      link:
      END SUGGESTION
      """
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in probe })
    defer { withExtendedLifetime(container) {} }
    let bot = Agent(name: "Scout", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    bot.lookAroundOn = true
    bot.lookAroundLastAt = Date.now.addingTimeInterval(-3 * 24 * 3600)
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    thread.messages.append(Message(role: .user, text: "Watch the build.", sequence: 0))
    #expect(store.lookAround(thread))
    #expect(thread.cliSessionID == nil)
    #expect(!store.isBusy(thread))
    #expect(bot.lookSuggestions.map(\.title) == ["Check the build"])
    #expect(thread.messages.contains { $0.isProactive && $0.hidden && $0.scheduleRaw == "look" })
    #expect(thread.orderedMessages.contains { !$0.hidden && $0.text == "巡视 · 1 条建议" })
  }

  @Test func tidyRewritesMemoryFromTheModelReply() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let probe = SettingsProbe()
    probe.output = """
      BEGIN MEMORY
      - 2026-11-29 The owner ships on Fridays.
      END MEMORY
      """
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in probe })
    defer { withExtendedLifetime(container) {} }
    let bot = try #require(store.createBot(name: "Tidy", runtime: .codex, workdir: "/tmp"))
    bot.tidyOn = true
    bot.memory = ""
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    let calendar = Calendar.current
    let start = calendar.startOfDay(for: Date())
    let morning = try #require(calendar.date(byAdding: .hour, value: 9, to: start))
    let afternoon = try #require(calendar.date(byAdding: .hour, value: 15, to: start))
    thread.messages.append(Message(role: .user, text: "Ship on Fridays.", sequence: 0, at: morning))
    #expect(store.tidyMemory(bot, now: afternoon))
    #expect(bot.memory.contains("ships on Fridays"))
    #expect(thread.cliSessionID == nil)
    #expect(thread.orderedMessages.contains { !$0.hidden && $0.text.contains("整理了") })
    #expect(thread.messages.contains { $0.scheduleRaw == "tidy" && $0.role == .user && $0.hidden })
    #expect(bot.tidyUndo != nil)
    #expect(store.undoTidy(bot))
    #expect(bot.memory.isEmpty)
    #expect(!thread.orderedMessages.contains { !$0.hidden && $0.text.contains("整理了") })
  }

  @Test func tidyUnreadableReplyCountsAFailure() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let probe = SettingsProbe()
    probe.output = "no blocks here"
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in probe })
    defer { withExtendedLifetime(container) {} }
    let bot = try #require(store.createBot(name: "Tidy", runtime: .codex, workdir: "/tmp"))
    bot.tidyOn = true
    bot.memory = "old fact"
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    let calendar = Calendar.current
    let start = calendar.startOfDay(for: Date())
    let morning = try #require(calendar.date(byAdding: .hour, value: 9, to: start))
    let afternoon = try #require(calendar.date(byAdding: .hour, value: 15, to: start))
    thread.messages.append(Message(role: .user, text: "Remember this.", sequence: 0, at: morning))
    #expect(store.tidyMemory(bot, now: afternoon))
    #expect(bot.memory == "old fact")
    #expect(bot.tidyFailures == 1)
    #expect(bot.tidyOn)
    #expect(!thread.orderedMessages.contains { !$0.hidden && $0.text.contains("整理了") })
  }

  @Test func lookAroundStaysQuietWhenOffOrDisabled() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let probe = SettingsProbe()
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in probe })
    defer { withExtendedLifetime(container) {} }
    let bot = Agent(name: "Quiet", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    bot.lookAroundOn = false
    bot.lookAroundLastAt = Date.now.addingTimeInterval(-9 * 3600)
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    thread.messages.append(Message(role: .user, text: "Hello.", sequence: 0))
    store.checkInitiative()
    #expect(probe.recorded.isEmpty)
    bot.lookAroundOn = true
    bot.enabled = false
    store.checkInitiative()
    #expect(probe.recorded.isEmpty)
  }

  @Test func muteSwallowsAFinishedTask() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    defer { withExtendedLifetime(container) {} }
    let bot = try #require(store.createBot(name: "Notifier", runtime: .codex, workdir: "/tmp"))
    let thread = try #require(store.homeThread(for: bot))
    bot.notifyMute = true
    var notices: [BotNotice] = []
    store.onNotice = { notices.append($0) }
    let reply = Message(role: .assistant, text: "done", sequence: 1)
    reply.dispatchedTask = "tidy the notes"
    reply.run = Run(status: .running)
    thread.messages.append(reply)
    store.apply(.done, reply: reply, thread: thread)
    #expect(notices.isEmpty)
    #expect(thread.hasUnreadTaskUpdate == true)
    bot.notifyMute = false
    let failed = Message(role: .assistant, text: "", sequence: 2)
    failed.dispatchedTask = "again"
    failed.run = Run(status: .running)
    thread.messages.append(failed)
    store.apply(.error("nope"), reply: failed, thread: thread)
    #expect(notices.count == 1)
    #expect(notices[0].kind == .taskFailed)
    #expect(notices[0].destination == BotNoticeDestination(threadID: thread.id, messageID: failed.id))
  }
}

/// A connection that records prompts and finishes immediately.
@MainActor private final class SettingsProbe: RuntimeConnection {
  var permissions: [PermissionRequest] = []
  var acceptsSteering = false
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
  var recorded: [String] = []
  var output = "Noted."
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    throw RuntimeFailure("SettingsProbe does not steer")
  }
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() {}
}
