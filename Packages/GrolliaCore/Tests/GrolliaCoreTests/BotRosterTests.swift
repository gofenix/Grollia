import Foundation
import SwiftData
import Testing

@testable import GrolliaCore

@MainActor struct BotRosterTests {
  @Test func createBotRejectsBlankName() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    #expect(store.createBot(name: "   ", runtime: .codex, workdir: "") == nil)
    #expect(store.errorMessage?.isEmpty == false)
    #expect(try container.mainContext.fetchCount(FetchDescriptor<Agent>()) == 0)
    #expect(try container.mainContext.fetchCount(FetchDescriptor<ChatThread>()) == 0)
  }

  @Test func createBotOwnsOneConversation() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Reviewer", runtime: .codex, workdir: "/tmp"))
    #expect(bot.name == "Reviewer")
    #expect(bot.defaultWorkdir == "/tmp")
    let thread = try #require(store.homeThread(for: bot))
    #expect(thread.id == bot.botThreadID)
    #expect(thread.title == "Reviewer")
    #expect(thread.workingDirectory == "/tmp")
    #expect(thread.agent?.id == bot.id)
    #expect(thread.kind == .direct)
    #expect(thread.messages.isEmpty)
  }

  @Test func blankWorkdirFallsBackToHome() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Home", runtime: .claude, workdir: "  "))
    #expect(bot.defaultWorkdir == FileManager.default.homeDirectoryForCurrentUser.path)
  }

  @Test func createBotKeepsTheChosenAvatar() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(
      store.createBot(
        name: "Reviewer", runtime: .claude, workdir: "", shape: .hexagon, color: .orchid))
    #expect(bot.avatarShape == "hexagon")
    #expect(bot.avatarColor == "orchid")
    #expect(bot.avatarStyle.shape == .hexagon)
    #expect(bot.avatarStyle.color == .orchid)
  }

  @Test func botWithoutAChosenAvatarDerivesAStableOne() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Reviewer", runtime: .codex, workdir: ""))
    #expect(bot.avatarShape.isEmpty)
    let first = bot.avatarStyle
    #expect(bot.avatarStyle == first)
  }

  @Test func archivingHomeThreadRepairsANewOne() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "A", runtime: .codex, workdir: "/tmp"))
    let first = try #require(store.homeThread(for: bot))
    store.archive(first, archived: true)
    let second = try #require(store.homeThread(for: bot))
    #expect(second.id != first.id)
    #expect(second.id == bot.botThreadID)
    #expect(!second.archived)
  }

  @Test func seedingClaimsNewestConversationAndKeepsTheRestVisible() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    try store.seedIfNeeded()
    let agent = try #require(
      container.mainContext.fetch(FetchDescriptor<Agent>()).first { $0.runtime == .codex })
    let seeded = try #require(store.homeThread(for: agent))
    seeded.updatedAt = Date(timeIntervalSince1970: 0)
    let older = try #require(store.createThread(agent: agent))
    older.updatedAt = Date(timeIntervalSince1970: 100)
    let newer = try #require(store.createThread(agent: agent))
    newer.updatedAt = Date(timeIntervalSince1970: 200)
    agent.botThreadID = nil
    try store.seedIfNeeded()

    #expect(agent.botThreadID == newer.id)
    let threads = try container.mainContext.fetch(FetchDescriptor<ChatThread>())
    let bots = try container.mainContext.fetch(FetchDescriptor<Agent>())
    let older_ = store.olderConversations(threads, bots: bots)
    #expect(older_.contains { $0.id == older.id })
    #expect(!older_.contains { $0.id == newer.id })
  }

  @Test func seedingIsIdempotentForBotThreads() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    try store.seedIfNeeded()
    let firstCount = try container.mainContext.fetchCount(FetchDescriptor<ChatThread>())
    let agents = try container.mainContext.fetch(FetchDescriptor<Agent>())
    #expect(firstCount == agents.count)
    #expect(agents.allSatisfy { $0.botThreadID != nil })

    try store.seedIfNeeded()
    #expect(try container.mainContext.fetchCount(FetchDescriptor<ChatThread>()) == firstCount)
  }

  @Test func botsAreSearchableByNameDomainAndInstructions() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let reviewer = try #require(store.createBot(name: "Reviewer", runtime: .codex, workdir: "/tmp"))
    reviewer.domain = "code review"
    let writer = try #require(store.createBot(name: "Writer", runtime: .claude, workdir: "/tmp"))
    writer.instructions = "Draft release notes"
    let all = [reviewer, writer]
    #expect(store.bots(all, query: "").count == 2)
    #expect(store.bots(all, query: "review").map(\.name) == ["Reviewer"])
    #expect(store.bots(all, query: "release").map(\.name) == ["Writer"])
    #expect(store.bots(all, query: "nothing").isEmpty)
  }

  @Test func homeThreadsSurviveReopen() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "bots.store")
    var botID = UUID()
    var threadID = UUID()
    do {
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext)
      let bot = try #require(store.createBot(name: "Persisted", runtime: .codex, workdir: "/tmp"))
      botID = bot.id
      threadID = try #require(store.homeThread(for: bot)).id
    }
    let reopened = try Persistence.makeContainer(at: url)
    let bot = try #require(
      reopened.mainContext.fetch(FetchDescriptor<Agent>()).first { $0.id == botID })
    #expect(bot.botThreadID == threadID)
    let store = SessionStore(context: reopened.mainContext)
    #expect(store.homeThread(for: bot)?.id == threadID)
  }
}
