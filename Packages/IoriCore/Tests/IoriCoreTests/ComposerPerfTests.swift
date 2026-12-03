import Foundation
import SwiftData
import Testing
@testable import IoriCore

@MainActor struct ComposerPerfTests {
  @Test func containerDisablesAutosave() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    #expect(container.mainContext.autosaveEnabled == false)
  }

  @Test func typingComposerDraftDoesNotPersistOrSave() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let bot = Agent(name: "Claude", runtime: .claude)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.draft = ""
    #expect(store.save())

    let draft = store.composerDraft(in: thread)
    let before = thread.draft
    // Simulate a burst of keystrokes without sync/save.
    for i in 0..<40 {
      draft.text += "字\(i)"
    }
    #expect(draft.text.count > 40)
    #expect(thread.draft == before)

    // Explicit flush is what send / leave-chat does.
    store.syncComposerDraft(in: thread)
    #expect(thread.draft == draft.text)
  }
}
