import Foundation
import SwiftData
import Testing

@testable import LokiCore

/// A connection that records prompts and finishes immediately.
@MainActor private final class Probe: RuntimeConnection {
  var permissions: [PermissionRequest] = []
  var acceptsSteering = false
  var prompts: [String] = []
  var output = "Noted."
  func start(
    binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
  ) throws {
    prompts.append(prompt)
    session(UUID().uuidString)
    emit(.text(output))
    emit(.done)
  }
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    throw RuntimeFailure("Probe does not steer")
  }
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() {}
}

@MainActor struct InitiativeTests {
  private func setup(minutes: Int) throws -> (ModelContainer, SessionStore, Probe, ChatThread) {
    let container = try Persistence.makeContainer(inMemory: true)
    let probe = Probe()
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in probe })
    let bot = Agent(name: "Colleague", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    bot.proactiveMinutes = minutes
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
    thread.messages.append(Message(role: .user, text: "Please watch the build.", sequence: 0))
    let reply = Message(role: .assistant, text: "Watching.", sequence: 1)
    reply.run = Run(status: .completed)
    thread.messages.append(reply)
    return (container, store, probe, thread)
  }

  @Test func initiativeIsOffUntilTheOwnerAsksForIt() throws {
    let (container, store, _, thread) = try setup(minutes: 0)
    defer { withExtendedLifetime(container) {} }
    #expect(!store.shouldSpeakUp(thread))
    #expect(!store.speakUp(thread))
  }

  @Test func aQuietBotSpeaksOnlyAfterItsQuietPeriod() throws {
    let (container, store, _, thread) = try setup(minutes: 5)
    defer { withExtendedLifetime(container) {} }
    let now = Date.now
    thread.updatedAt = now
    #expect(!store.shouldSpeakUp(thread, now: now))
    #expect(store.shouldSpeakUp(thread, now: now.addingTimeInterval(5 * 60 + 1)))
  }

  @Test func oneCheckInCannotFeedItself() throws {
    let (container, store, _, thread) = try setup(minutes: 5)
    defer { withExtendedLifetime(container) {} }
    let now = Date.now
    thread.updatedAt = now.addingTimeInterval(-10 * 60)
    thread.agent?.lastProactiveAt = now.addingTimeInterval(-60)
    // Only a minute after the last unprompted turn, it stays quiet.
    #expect(!store.shouldSpeakUp(thread, now: now))
    #expect(store.shouldSpeakUp(thread, now: now.addingTimeInterval(5 * 60)))
  }

  @Test func aFreshConversationNeverSpeaksFirst() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = Agent(name: "New", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    bot.proactiveMinutes = 1
    container.mainContext.insert(bot)
    let thread = try #require(store.homeThread(for: bot))
    thread.updatedAt = Date.now.addingTimeInterval(-600)
    #expect(!store.shouldSpeakUp(thread))
  }

  @Test func speakingUpMarksThePromptAndSends() throws {
    let (container, store, probe, thread) = try setup(minutes: 5)
    defer { withExtendedLifetime(container) {} }
    let now = Date.now
    thread.updatedAt = now.addingTimeInterval(-10 * 60)
    #expect(store.speakUp(thread, now: now))
    #expect(probe.prompts.count == 1)
    #expect(probe.prompts[0].contains("主动开口") || probe.prompts[0].contains("GROLLIA_SILENT"))
    // The trigger prompt stays hidden; the visible reply carries the proactive mark.
    let hiddenPrompt = try #require(thread.messages.first { $0.isProactive && $0.role == .user })
    #expect(hiddenPrompt.hidden)
    let spoken = try #require(thread.orderedMessages.first { $0.isProactive && $0.role == .assistant })
    #expect(!spoken.hidden)
    #expect(thread.agent?.lastProactiveAt == now)
  }
}
