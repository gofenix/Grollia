import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor struct NewBotDefaultsTests {
  @Test func selectedBotOverridesRecencyAndOnlyCopiesActiveModelSettings() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "source", runtime: .opencode, workdir: "/tmp"))
    let selected = try #require(bot.threads.first)
    selected.cliSessionID = "source-session"
    selected.binaryPath = "/bin/sh"
    bot.instructions = "source only"
    bot.permissionMode = "custom"
    bot.model = "astra"
    bot.effort = "medium"
    let other = ChatThread(title: "newer", agent: Agent(name: "other", runtime: .agy))
    let value = NewBotDefaults.resolve(selected: selected, recent: [other, selected]) { _ in "/bin/sh" }
    let copy = try #require(store.createBot(name: "new", runtime: value.runtime,
      workdir: "/new", selection: value.selection))
    let disk = try #require(try ModelContext(container).fetch(FetchDescriptor<Agent>()).first { $0.id == copy.id })
    #expect(disk.runtime == .opencode)
    #expect(disk.model == "astra")
    #expect(disk.effort == "medium")
    #expect(disk.instructions.isEmpty)
    #expect(disk.permissionMode == BotPermissionMode.storedDefault)
    let home = try #require(disk.threads.first)
    #expect(home.workingDirectory == "/new")
    #expect(home.binaryPath.isEmpty)
    #expect(home.cliSessionID == nil)
  }

  @Test func unavailableOrCustomSelectionFallsThroughToMostRecentUsableBot() {
    let bot = Agent(name: "A", runtime: .agy)
    let custom = ChatThread(title: "custom", agent: bot)
    custom.binaryPath = "/custom/agy"
    let archived = ChatThread(title: "archived", agent: bot)
    archived.archived = true
    let room = ChatThread(title: "group", agent: bot, kind: .group)
    let missing = ChatThread(title: "missing", agent: Agent(name: "B", runtime: .pi))
    let recent = ChatThread(title: "C", agent: Agent(name: "C", runtime: .opencode))
    recent.agent?.model = "chosen"
    let older = ChatThread(title: "older", agent: bot)
    for selected in [custom, missing, room, archived] {
      let value = NewBotDefaults.resolve(selected: selected,
        recent: [room, custom, archived, missing, recent, older]) { $0 == .pi ? nil : "/bin/sh" }
      #expect(value.runtime == .opencode)
      #expect(value.selection.model == "chosen")
    }
  }

  @Test(arguments: [RuntimeKind.claude, .codex])
  func hiddenRuntimesAreSkippedInSelectedAndRecentThreads(hidden: RuntimeKind) {
    let selected = ChatThread(title: "selected", agent: Agent(name: "A", runtime: hidden))
    let recent = ChatThread(title: "recent", agent: Agent(name: "B", runtime: hidden))
    let older = ChatThread(title: "older", agent: Agent(name: "C", runtime: .agy))
    older.agent?.model = "chosen"
    let value = NewBotDefaults.resolve(selected: selected, recent: [recent, older]) { _ in "/bin/sh" }
    #expect(value.runtime == .agy)
    #expect(value.selection.model == "chosen")
  }

  @Test func installedRuntimeFallbackHasNoOverrides() {
    func resolve(_ installed: [RuntimeKind]) -> RuntimeKind {
      let value = NewBotDefaults.resolve(selected: nil, recent: []) { installed.contains($0) ? "/bin/sh" : nil }
      #expect(value.selection == HarnessModelSelection())
      return value.runtime
    }
    #expect(resolve([.claude, .codex, .opencode, .agy, .pi]) == .pi)
    #expect(resolve([.claude, .codex, .agy, .opencode]) == .opencode)
    #expect(resolve([.claude, .codex, .agy]) == .agy)
    #expect(resolve([.claude, .codex]) == .pi)
    #expect(resolve([]) == .pi)
  }
}
