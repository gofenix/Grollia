import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor struct NewBotDefaultsTests {
  @Test func selectedBotOverridesRecencyAndOnlyCopiesActiveModelSettings() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "source", runtime: .codex, workdir: "/tmp"))
    let selected = try #require(bot.threads.first)
    selected.cliSessionID = "source-session"
    selected.binaryPath = "/bin/sh"
    bot.instructions = "source only"
    bot.permissionMode = "custom"
    bot.model = "astra"
    bot.effort = "medium"
    let other = ChatThread(title: "newer", agent: Agent(name: "other", runtime: .claude))
    let value = NewBotDefaults.resolve(selected: selected, recent: [other, selected]) { _ in "/bin/sh" }
    let copy = try #require(store.createBot(name: "new", runtime: value.runtime,
      workdir: "/new", selection: value.selection))
    let disk = try #require(try ModelContext(container).fetch(FetchDescriptor<Agent>()).first { $0.id == copy.id })
    #expect(disk.runtime == .codex)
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
    let bot = Agent(name: "A", runtime: .claude)
    let custom = ChatThread(title: "custom", agent: bot)
    custom.binaryPath = "/custom/claude"
    let archived = ChatThread(title: "archived", agent: bot)
    archived.archived = true
    let room = ChatThread(title: "group", agent: bot, kind: .group)
    let missing = ChatThread(title: "missing", agent: Agent(name: "B", runtime: .pi))
    let recent = ChatThread(title: "C", agent: Agent(name: "C", runtime: .codex))
    recent.agent?.model = "chosen"
    let older = ChatThread(title: "older", agent: bot)
    for selected in [custom, missing, room, archived] {
      let value = NewBotDefaults.resolve(selected: selected,
        recent: [room, custom, archived, missing, recent, older]) { $0 == .pi ? nil : "/bin/sh" }
      #expect(value.runtime == .codex)
      #expect(value.selection.model == "chosen")
    }
  }

  @Test func installedRuntimeFallbackHasNoOverrides() {
    let opencode = NewBotDefaults.resolve(selected: nil, recent: []) { $0 == .opencode ? "/bin/sh" : nil }
    #expect(opencode.runtime == .opencode)
    let value = NewBotDefaults.resolve(selected: nil, recent: []) { $0 == .agy ? "/bin/sh" : nil }
    #expect(value.runtime == .agy)
    #expect(value.selection == HarnessModelSelection())
    #expect(NewBotDefaults.resolve(selected: nil, recent: []) { _ in nil }.runtime == .claude)
  }
}
