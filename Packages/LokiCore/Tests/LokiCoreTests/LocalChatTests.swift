import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor struct LocalChatTests {
  private func wait(until condition: () -> Bool) async throws {
    for _ in 0..<250 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    throw RuntimeFailure("Timed out waiting for a local turn")
  }

  @Test func nativeCatalogNeedsNoCLI() {
    let inspector = RuntimeInspector()
    inspector.refresh(runtime: .local, override: "/bin/echo", directory: "/")
    #expect(inspector.binary == nil && !inspector.checking)
    #expect(inspector.modelChoices == [RuntimeCapabilities.localModel])
    #expect(inspector.configuredDefault?.id == "qwen3-4b-4bit")
    #expect(!RuntimeCapabilities.acceptsImages(.local))
    #expect(!RuntimeCapabilities.supportsWorker(.local))
    #expect(!RuntimeCapabilities.canDisableExecutionTools(.local))
  }

  @Test func queuesStreamsAndExcludesCancelledTurns() async throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Q", runtime: .local, workdir: "/absent"))
    let thread = try #require(store.homeThread(for: bot))
    let defaults = NewBotDefaults.resolve(selected: thread, recent: []) { _ in nil }
    #expect(defaults.runtime == .local && defaults.selection.model == RuntimeCapabilities.localModel.id)
    let catalog = store.workspaceCatalog()
    let workspaceDefaults = NewBotDefaults.resolve(selected: catalog.threads.first,
      recent: catalog.threads, agents: catalog.agents) { _ in nil }
    #expect(workspaceDefaults == defaults)
    bot.instructions = "Persona"
    bot.memory = "Not for local chat"
    var prompts = [[String]]()
    var streams = [AsyncThrowingStream<String, Error>.Continuation]()
    store.generateLocal = { messages in
      prompts.append(messages.compactMap { $0["content"] })
      return AsyncThrowingStream { streams.append($0) }
    }
    #expect(store.send("One", in: thread))
    #expect(store.send("Two", in: thread))
    #expect(store.send("Three", in: thread))
    #expect(!store.selectHarness(.pi, model: .init(), in: thread))
    #expect(store.queuedMessageIDs(in: thread).count == 2)
    try await wait { streams.count == 1 }
    streams[0].yield("A")
    streams[0].yield("B")
    streams[0].finish()
    try await wait { streams.count == 2 }
    #expect(prompts == [["Persona", "One"], ["Persona", "One", "AB", "Two"]])
    store.cancelReply(in: thread)
    streams[1].yield("late")
    streams[1].finish()
    try await wait { streams.count == 3 }
    #expect(prompts.last == ["Persona", "One", "AB", "Three"])
    streams[2].yield("OK")
    streams[2].finish()
    try await wait { !store.isBusy(thread) }
    #expect(thread.orderedMessages.compactMap { $0.run?.status } == [.completed, .cancelled, .completed])
    #expect(thread.messages.allSatisfy { $0.isLocalChat && !$0.text.contains("late") })
    #expect(thread.cliSessionID == nil)
  }

  @Test func localHistoryStaysLocalAfterReopeningAndSwitching() async throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Q", runtime: .local, workdir: "/tmp"))
    let thread = try #require(store.homeThread(for: bot))
    store.generateLocal = { _ in AsyncThrowingStream { $0.yield("Private answer"); $0.finish() } }
    #expect(store.send("Private input", in: thread))
    try await wait { !store.isBusy(thread) }
    let reopened = SessionStore(context: ModelContext(container))
    let chat = try #require(reopened.fetchThread(thread.id))
    #expect(chat.messages.count == 2)
    #expect(chat.messages.allSatisfy { $0.isLocalChat })
    #expect(ContextHandoff.items(from: chat.messages).isEmpty)
    #expect(reopened.selectHarness(.codex, model: .init(), in: chat))
    #expect(!reopened.send("Quote", in: chat, replyingTo: chat.messages.first?.id))
    #expect(reopened.selectHarness(.local, model: .init(), in: chat))
    #expect(chat.agent?.model == RuntimeCapabilities.localModel.id)
    reopened.generateLocal = { messages in
      #expect(messages.compactMap { $0["content"] } == ["Private input", "Private answer", "Next"])
      throw RuntimeFailure("Offline model missing")
    }
    #expect(reopened.send("Next", in: chat))
    try await wait { !reopened.isBusy(chat) }
    #expect(chat.orderedMessages.last?.run?.status == .failed)
    #expect(chat.orderedMessages.last?.run?.errorMessage == "Offline model missing")
    let failed = try #require(chat.orderedMessages.last)
    #expect(reopened.selectHarness(.codex, model: .init(), in: chat))
    reopened.retryReply(failed, in: chat)
    #expect(chat.messages.count == 4)
    #expect(!reopened.isBusy(chat))
  }

  @Test func rejectsToolsMentionsGroupsAndInitiative() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Localbot", runtime: .local, workdir: "/tmp"))
    let other = try #require(store.createBot(name: "Cloudbot", runtime: .pi, workdir: "/tmp"))
    let chat = try #require(store.homeThread(for: bot))
    bot.proactiveMinutes = 1
    #expect(!store.send("/loki list", in: chat))
    #expect(!store.colleagueStartJob(goal: "x", in: chat).accepted)
    #expect(!store.send("@Cloudbot hello", in: chat))
    #expect(store.createRoom(title: "Room", agents: [bot, other]) == nil)
    #expect(!store.teachTask(name: "x", prompt: "task", dailyMinute: 0, in: chat))
    #expect(!store.shouldSpeakUp(chat, now: .distantFuture))
    #expect(chat.messages.isEmpty)
  }
}
