import Foundation
import Observation
import SwiftData
import Synchronization
import Testing

@testable import LokiCore

@MainActor struct HotPathRegressionTests {
  private func thread(_ name: String, in context: ModelContext) -> ChatThread {
    let agent = Agent(name: name, runtime: .claude)
    let thread = ChatThread(title: name, agent: agent)
    agent.botThreadID = thread.id
    context.insert(thread)
    return thread
  }

  @Test func previewTracksInPlaceTextAndNewMessages() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let context = container.mainContext
    let thread = thread("Bot", in: context)
    let first = Message(role: .user, text: "alpha", sequence: 0)
    thread.messages.append(first)
    try context.save()
    #expect(thread.preview == "alpha")
    first.text = "bravo"
    #expect(thread.preview == "bravo")
    first.hidden = true
    #expect(thread.preview == "开始聊天")
    let second = Message(role: .user, text: "newest", sequence: 1)
    thread.messages.append(second)
    try context.save()
    #expect(thread.preview == "newest")
    context.delete(second)
    try context.save()
    #expect(thread.preview == "开始聊天")
  }

  @Test func redactionPreservesOrderingAndUnicodeFallback() {
    #expect(TracePrivacy.redact("password=Bearer fixture-secret") == "[REDACTED]")
    #expect(TracePrivacy.redact("a\nAUTHORIZATION: Bearer fixture-secret\nb") == "a\n[REDACTED]\nb")
    #expect(TracePrivacy.redact("说明：paſſword=fixture-secret") == "说明：[REDACTED]")
    #expect(TracePrivacy.redact("before\0password=fixture-secret") == "before\0[REDACTED]")
  }

  @Test func previewStillFindsProsePastLongOpeningFence() {
    let text = "```\n" + String(repeating: "large code sample\n", count: 400) + "```\n\nActual summary."
    #expect(ReplyMarkdown.preview(text) == "Actual summary.")
  }

  @Test func activityChangesStayWithinTheStreamingThread() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let context = container.mainContext
    let store = SessionStore(context: context)
    let a = thread("A", in: context)
    let b = thread("B", in: context)
    let reply = Message(role: .assistant, text: "", sequence: 0)
    reply.run = Run(status: .running)
    a.messages.append(reply)
    let other = Message(role: .assistant, text: "", sequence: 0)
    other.run = Run(status: .running)
    b.messages.append(other)
    try context.save()
    let invalidations = Mutex(0)
    withObservationTracking {
      #expect(store.activity(for: b)?.stage == .starting)
    } onChange: {
      invalidations.withLock { $0 += 1 }
    }
    store.apply(.text("hello"), reply: reply, thread: a)
    #expect(store.activity(for: a)?.stage == .writing)
    #expect(invalidations.withLock { $0 } == 0)
  }

  @Test func routerNeverDisplaysProtocolDuringCoalescingOrTailReplacement() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let context = container.mainContext
    let store = SessionStore(context: context)
    store.coalescesStreamUI = true
    store.routerEvidenceOverride = .init(runtime: .claude, versionText: "2.1.0",
      helpText: "--tools", protocolZeroTools: true)
    let thread = thread("Router", in: context)
    let source = Message(role: .user, text: "Please reply", sequence: 0)
    let reply = Message(role: .assistant, text: "", sequence: 1)
    reply.run = Run(status: .running)
    reply.senderRuntime = RuntimeKind.claude.rawValue
    reply.sourceMessageIDs = [source.id]
    thread.messages = [source, reply]
    try context.save()
    store.apply(.text("Hel"), reply: reply, thread: thread)
    store.apply(.text("lo ⟦"), reply: reply, thread: thread)
    store.apply(.text("route⟧{}"), reply: reply, thread: thread)
    #expect(reply.text.isEmpty)
    store.flushStreamUI()
    #expect(reply.text == "Hello ")
    store.apply(.replaceTextTail(partial: "lo ⟦route⟧{}", final: "lo! ⟦route⟧{}⟦/route⟧"), reply: reply, thread: thread)
    #expect(reply.text == "Hello! ")
    store.apply(.done, reply: reply, thread: thread)
    #expect(reply.text == "Hello!")
    #expect(reply.run?.status == .completed)
  }

  @Test func mentionsObserveRenameCreationArchiveAndDeletion() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let context = container.mainContext
    let store = SessionStore(context: context)
    let a = try #require(store.createBot(name: "Alpha", runtime: .claude, workdir: "/tmp"))
    let b = try #require(store.createBot(name: "Beta", runtime: .pi, workdir: "/tmp"))
    #expect(store.mentionCandidates(excluding: nil).agents.map(\.name) == ["Alpha", "Beta"])
    a.name = "Zulu"
    #expect(store.save())
    #expect(store.mentionCandidates(excluding: nil).agents.map(\.name) == ["Beta", "Zulu"])
    let group = try #require(store.createRoom(title: "Room", agents: [a, b]))
    #expect(store.mentionCandidates(excluding: nil).groups.map(\.id) == [group.id])
    store.archive(group, archived: true)
    #expect(store.mentionCandidates(excluding: nil).groups.isEmpty)
    context.delete(b)
    #expect(store.save())
    #expect(store.mentionCandidates(excluding: nil).agents.map(\.name) == ["Zulu"])
  }

  @Test func migrationStampDoesNotSkipCrashRecoveryOrApplyToAReplacementStore() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "LokiMigration-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "store")
    let replacementURL = root.appending(path: "replacement")
    func populate(_ url: URL, name: String) throws {
      let container = try Persistence.makeContainer(at: url)
      let context = container.mainContext
      let thread = thread(name, in: context)
      let reply = Message(role: .assistant, text: "partial", sequence: 0)
      let run = Run(status: .running)
      let step = ToolStep(callID: "one", name: "Bash", summary: "password=fixture-secret",
        duration: 0, sequence: 0)
      step.outcome = .running
      run.steps.append(step)
      reply.run = run
      thread.messages.append(reply)
      try context.save()
    }

    try populate(url, name: "First")
    do {
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext)
      try store.seedIfNeeded()
      #expect(FileManager.default.fileExists(atPath: url.appendingPathExtension("iori-migration").path))
      let context = container.mainContext
      let run = try #require(context.fetch(FetchDescriptor<Run>()).first)
      #expect(run.status == .cancelled)
      #expect(run.steps.first?.summary == "[REDACTED]")
      run.status = .running
      run.steps.first?.outcome = .running
      let thread = try #require(context.fetch(FetchDescriptor<ChatThread>()).first)
      let pending = Message(role: .assistant, text: "legacy task", sequence: 1)
      pending.requiresWorkerConfirmation = true
      thread.messages.append(pending)
      try context.save()
    }
    do {
      let container = try Persistence.makeContainer(at: url)
      try SessionStore(context: container.mainContext).seedIfNeeded()
      let context = container.mainContext
      #expect(try context.fetch(FetchDescriptor<Run>()).allSatisfy { $0.status == .cancelled })
      let pending = try #require(context.fetch(FetchDescriptor<Message>()).first { $0.sequence == 1 })
      #expect(pending.hidden && pending.requiresWorkerConfirmation == nil)
    }

    try populate(replacementURL, name: "Replacement")
    for name in ["store", "store-shm", "store-wal"] {
      let old = root.appending(path: name)
      if FileManager.default.fileExists(atPath: old.path) { try FileManager.default.removeItem(at: old) }
    }
    for suffix in ["", "-shm", "-wal"] {
      let source = URL(filePath: replacementURL.path + suffix)
      if FileManager.default.fileExists(atPath: source.path) {
        try FileManager.default.moveItem(at: source, to: URL(filePath: url.path + suffix))
      }
    }
    let replacement = try Persistence.makeContainer(at: url)
    try SessionStore(context: replacement.mainContext).seedIfNeeded()
    let context = replacement.mainContext
    #expect(try context.fetch(FetchDescriptor<Agent>()).map(\.name) == ["Replacement"])
    #expect(try context.fetch(FetchDescriptor<ToolStep>()).first?.summary == "[REDACTED]")
  }

  @Test func claudeHelpReusesResultsUntilBinaryReplacementAndHonorsRefresh() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "LokiHelp-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "probe")
    let log = root.appending(path: "calls")
    func write(model: String) throws {
      try """
        #!/bin/sh
        echo hit >> calls
        printf "  --model <name> Use '%s'\\n" '\(model)'
        """.write(to: binary, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    }
    func read(refresh: Bool = false) async throws -> [String] {
      let probe = ClaudeHelpProbe()
      defer { withExtendedLifetime(probe) {} }
      let capabilities: ClaudeCapabilities = try await withCheckedThrowingContinuation { continuation in
        do {
          try probe.start(binary: binary.path, directory: root.path, refresh: refresh) {
            continuation.resume(with: $0)
          }
        } catch { continuation.resume(throwing: error) }
      }
      return capabilities.models
    }
    try write(model: "first")
    #expect(try await read() == ["first"])
    #expect(try await read() == ["first"])
    #expect(try String(contentsOf: log, encoding: .utf8) == "hit\n")
    try write(model: "other")
    #expect(try await read() == ["other"])
    #expect(try await read(refresh: true) == ["other"])
    #expect(try String(contentsOf: log, encoding: .utf8) == "hit\nhit\nhit\n")
  }
}
