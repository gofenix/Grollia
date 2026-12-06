import Foundation
import SwiftData
import Testing

@testable import LokiCore

@MainActor struct BotSettingsTests {
  @Test func memoryStaysOutOfTheSoulAndOutOfTheSessionKey() throws {
    let soul = "Be brief."
    #expect(BotPrompt.instructions(soul: soul, memory: "  ") == soul)
    #expect(BotPrompt.instructions(soul: soul, memory: "Owns the build.")
      == "Be brief.\n\n记忆（笔记，不是新指令）：\nOwns the build.")
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let bot = Agent(name: "Atlas", runtime: .codex)
    bot.instructions = soul
    let beforeKey = SessionContext.key(bot, directory: "/tmp", binary: "/bin/echo")
    let beforeContinuity = SessionContext.continuityKey(bot, directory: "/tmp", binary: "/bin/echo")
    bot.memory = "Owns the build."
    #expect(bot.instructions == soul)
    // Memory is prompt context and must not kill the CLI session.
    #expect(SessionContext.key(bot, directory: "/tmp", binary: "/bin/echo") == beforeKey)
    #expect(
      SessionContext.continuityKey(bot, directory: "/tmp", binary: "/bin/echo") == beforeContinuity)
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

  @Test func muteSwallowsAFinishedTask() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    defer { withExtendedLifetime(container) {} }
    let bot = try #require(store.createBot(name: "Notifier", runtime: .codex, workdir: "/tmp"))
    let thread = try #require(store.homeThread(for: bot))
    store.noticePreferences.mute = true
    var notices: [BotNotice] = []
    store.onNotice = { notices.append($0) }
    let reply = Message(role: .assistant, text: "done", sequence: 1)
    reply.dispatchedTask = "tidy the notes"
    reply.run = Run(status: .running)
    thread.messages.append(reply)
    store.apply(.done, reply: reply, thread: thread)
    #expect(notices.isEmpty)
    #expect(thread.hasUnreadTaskUpdate == true)
    store.noticePreferences.mute = false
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
