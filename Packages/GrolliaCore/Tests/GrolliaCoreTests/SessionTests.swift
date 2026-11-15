import Foundation
import SwiftData
import Testing
@testable import GrolliaCore

@MainActor struct SessionTests {
    @Test func seedIsIdempotentAndPairsToolCalls() throws {
        let container = try Persistence.makeContainer(inMemory: true)
        let store = SessionStore(context: container.mainContext)
        try store.seedIfNeeded()
        try store.seedIfNeeded()
        #expect(try container.mainContext.fetchCount(FetchDescriptor<Agent>()) == 4)
        let threads = try container.mainContext.fetch(FetchDescriptor<ChatThread>())
        #expect(threads.count == 1)
        let thread = try #require(threads.first)
        #expect(thread.orderedMessages.count == 2)
        let run = try #require(thread.orderedMessages.last?.run)
        #expect(run.steps.count == 2)
        #expect(Set(run.steps.map(\.callID)).count == 2)
        #expect(run.steps.allSatisfy { $0.result != nil && $0.run === run })
    }

    @Test func followUpSendsPromptAndDoesNotCreateCompletedRun() throws {
        let container = try Persistence.makeContainer(inMemory: true)
        let store = SessionStore(context: container.mainContext)
        try store.seedIfNeeded()
        let thread = try #require(container.mainContext.fetch(FetchDescriptor<ChatThread>()).first)
        let chip = try #require(thread.orderedMessages.last?.followUps.first)
        #expect(chip.label != chip.prompt)
        #expect(store.send(chip.prompt, in: thread))
        #expect(thread.orderedMessages[2].text == chip.prompt)
        #expect(thread.orderedMessages[3].run?.status == .unavailable)
        #expect(thread.orderedMessages[3].run?.steps.isEmpty == true)
        #expect(!store.send(" \n ", in: thread))
        #expect(thread.messages.count == 4)
    }

    @Test func diskStoreSurvivesReopenAndCascadeDeletes() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "test.store")
        let id = try writeStore(at: url)
        let reopened = try Persistence.makeContainer(at: url)
        let context = reopened.mainContext
        let threads = try context.fetch(FetchDescriptor<ChatThread>())
        let thread = try #require(threads.first { $0.id == id })
        #expect(thread.agent?.runtime == .claude)
        #expect(thread.title == "A persistent question")
        #expect(thread.draft == "An unfinished thought")
        #expect(thread.messages.count == 2)
        context.delete(thread)
        // Also delete the demo to check the entire relationship graph cascades.
        for other in threads where other.id != id { context.delete(other) }
        try context.save()
        #expect(try context.fetchCount(FetchDescriptor<Message>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<Run>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<ToolStep>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<Agent>()) == 4)
    }

    private func writeStore(at url: URL) throws -> UUID {
        let container = try Persistence.makeContainer(at: url)
        let store = SessionStore(context: container.mainContext)
        try store.seedIfNeeded()
        let agent = try #require(container.mainContext.fetch(FetchDescriptor<Agent>()).first { $0.runtime == .claude })
        let thread = try #require(store.createThread(agent: agent))
        #expect(store.send("A persistent question", in: thread))
        thread.draft = "An unfinished thought"
        #expect(store.save())
        return thread.id
    }
}
