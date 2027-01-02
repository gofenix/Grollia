import Foundation
import Observation
import SwiftData
import Synchronization
import Testing

@testable import LokiCore

private let environment = ProcessInfo.processInfo.environment

/// A FIFO barrier after all sends scheduled on this MainActor turn.
@MainActor private func afterScheduledSends() async {
  await withCheckedContinuation { continuation in
    DispatchQueue.main.async { continuation.resume() }
  }
}

@MainActor private final class OptimisticConnection: RuntimeConnection {
  let permissions: [PermissionRequest] = []
  let acceptsSteering = false
  func start(binary: String, directory: String, sessionID: String?, prompt: String,
    images: [AttachmentStore.Image], session: @escaping (String) -> Void,
    emit: @escaping (RuntimeEvent) -> Void) throws {}
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {}
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() {}
}

// Run correctness checks in the ordinary suite, independently of the timing gate.
@MainActor struct OptimisticSendTests {
  @Test func sendRetainsLegacyWireFormatAndRoundTripsIDs() throws {
    let id = UUID()
    let legacy = Data("""
      {"send":{"threadID":"\(id)","prompt":"test","attachments":[],"preservingDraft":false}}
      """.utf8)
    let body = WorkspaceCommandBody.send(threadID: id, prompt: "test", attachments: [],
      replyTo: nil, preservingDraft: false)
    let decoder = JSONDecoder()
    #expect(try decoder.decode(WorkspaceCommandBody.self, from: legacy) == body)
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? [String: [String: Any]]
    #expect(json?["send"]?["preservingDraft"] as? Bool == false)
    let identified = WorkspaceCommandBody.send(threadID: id, prompt: "test", attachments: [],
      replyTo: nil, preservingDraft: true, userMessageID: UUID(), assistantMessageID: UUID())
    #expect(try decoder.decode(WorkspaceCommandBody.self, from: JSONEncoder().encode(identified)) == identified)
  }

  @Test func cliReconcilesAfterPullAndKeepsFirstStreamSubscription() async throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext, makeCodex: { _ in OptimisticConnection() })
    defer { store.cancelAll() }
    let bot = try #require(store.createBot(name: "Agent", runtime: .codex, workdir: "/tmp"))
    let thread = try #require(store.homeThread(for: bot))
    let id = thread.id
    thread.binaryPath = "/bin/echo"
    let prior = Message(role: .assistant, text: "Earlier", sequence: 9)
    thread.messages.append(prior)
    try container.mainContext.save()
    let client = WorkspaceClient(store: store)
    _ = client.conversation(id)
    let scheduled = client.sendOptimistic(threadID: id, prompt: "  Next ", replyTo: prior.id)
    #expect(scheduled)
    let staged = try #require(client.conversation(id)?.messages)
    try #require(staged.count == 3)
    #expect(staged.map(\.sequence) == [9, 10, 11])
    #expect(staged[1].text == "Next")
    #expect(staged[1].quotedMessage?.quotePreviewText == "Earlier")
    #expect(staged[2].senderAgentID == bot.id)
    #expect(staged[2].sourceMessageIDs == [staged[1].id])
    #expect(staged[2].run?.status == .running)
    let replyID = staged[2].id
    let changes = Mutex(0)
    withObservationTracking { _ = client.liveStreamingText(for: replyID, fallback: "") }
      onChange: { changes.withLock { $0 += 1 } }
    #expect(client.apply(.setReaction(messageID: prior.id, reaction: "👍")).succeeded)
    #expect(client.conversation(id)?.messages.map(\.id) == staged.map(\.id))
    await afterScheduledSends()
    let sent = try #require(client.conversation(id)?.messages)
    #expect(sent.map(\.id) == staged.map(\.id))
    #expect(sent.first?.reaction == "👍")
    #expect(sent.map(\.sequence) == staged.map(\.sequence))
    let reply = try #require(store.activeReplyByID[replyID])
    store.apply(.text("First"), reply: reply, thread: thread)
    store.flushStreamUI()
    #expect(changes.withLock { $0 } == 1)
    #expect(client.liveStreamingText(for: replyID, fallback: "") == "First")
  }

  @Test func rejectionRemovesPreviewBeforeCallbackAndRapidRetryQueuesInOrder() async throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    defer { store.cancelAll() }
    store.generateLocal = { _ in AsyncThrowingStream { _ in } }
    let bot = try #require(store.createBot(name: "Local", runtime: .local, workdir: "/tmp"))
    let thread = try #require(store.homeThread(for: bot))
    let id = thread.id
    let client = WorkspaceClient(store: store)
    let before = try #require(client.conversation(id))
    let file = PendingAttachment(filename: "test.txt", mimeType: "text/plain", data: Data([1]))
    var errors: [String] = []
    client.sendOptimistic(threadID: id, prompt: "", attachments: [file]) { error in
      errors.append(error)
      #expect(client.conversation(id)?.messages == before.messages)
    }
    #expect(errors.isEmpty)
    #expect(client.conversation(id)?.messages.first?.attachments.first?.previewData == file.data)
    await afterScheduledSends()
    #expect(errors.count == 1)
    #expect(errors.first?.contains("附件") == true)
    #expect(thread.messages.isEmpty)
    client.sendOptimistic(threadID: id, prompt: "one")
    let pair = try #require(client.conversation(id)?.messages)
    try #require(pair.count == 2)
    client.sendOptimistic(threadID: id, prompt: "two")
    #expect(client.conversation(id)?.messages == pair)
    #expect(thread.messages.isEmpty)
    await afterScheduledSends()
    let messages = thread.orderedMessages
    #expect(messages.map(\.text) == ["one", "", "two"])
    #expect(messages.prefix(2).map(\.id) == pair.map(\.id))
    #expect(store.queuedMessageIDs(in: thread) == Set(messages.suffix(1).map(\.id)))
    #expect(client.conversation(id)?.messages.map(\.id) == messages.map(\.id))
  }
}

/// Run with `LOKI_RUN_PERF=1 swift test --package-path Packages/LokiCore --filter PerfBenchmarksTests`.
/// Timings are informational except for the opt-in warm Enter and live stream budgets.
@Suite(.serialized, .enabled(if: (environment["LOKI_RUN_PERF"] ?? environment["IORI_RUN_PERF"]) == "1",
  "Run separately so benchmark work on MainActor cannot delay runtime deadline tests."))
@MainActor struct PerfBenchmarksTests {
  private static let markdown = """
    ## Deployment review

    The **staging rollout** is healthy. See the [runbook](https://example.test/runbook)
    for the rollback procedure. The canary is accepting traffic, but keep the
    current connection pool limit until the next load test.

    - Check the p95 latency for the **read** path.
    - Re-run the migration with `--dry-run` before widening the rollout.

    > The packet capture only contains synthetic traffic.

    ```sh
    curl --fail https://example.test/health
    ```

    | Check | Result |
    | --- | --- |
    | Canary | Passed |
    | Queue | Nominal |
    """

  private static func report(_ name: String, _ elapsed: Duration, detail: Bool = false) {
    let (seconds, attoseconds) = elapsed.components
    let ms = Double(seconds) * 1_000 + Double(attoseconds) / 1e15
    let value = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), ms)
    print("[\(detail ? "DETAIL" : "PERF")] \(name): \(value) ms")
  }

  private func addThread(_ index: Int, messages: Int, in context: ModelContext,
    runtime: RuntimeKind = .claude) -> ChatThread {
    let bot = Agent(name: "Benchmark Bot \(index)", runtime: runtime)
    let thread = ChatThread(title: bot.name, agent: bot)
    bot.botThreadID = thread.id
    thread.messages = (0..<messages).map { sequence in
      let assistant = sequence.isMultiple(of: 2) == false
      return Message(
        role: assistant ? .assistant : .user,
        text: assistant ? Self.markdown : "Check the canary and summarize the rollout.",
        sequence: sequence)
    }
    context.insert(bot)
    context.insert(thread)
    return thread
  }

  @Test func seedOnReopen() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "LokiPerf-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "benchmark.store")
    do {
      let original = try Persistence.makeContainer(at: url)
      for index in 0..<20 {
        let thread = addThread(index, messages: 50, in: original.mainContext)
        for message in thread.messages where message.role == .assistant {
          let run = Run(status: .completed)
          run.steps = (0..<4).map { sequence in
            let step = ToolStep(callID: "check-\(sequence)", name: "Bash",
              summary: "curl --fail https://example.test/health",
              result: #"{"status":"ok","region":"staging","latency_ms":31}"#,
              duration: 0.031, sequence: sequence)
            step.outcome = .success
            return step
          }
          message.run = run
        }
      }
      try original.mainContext.save()
    }

    let start = ContinuousClock.now
    let reopened = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: reopened.mainContext)
    try store.seedIfNeeded()
    Self.report("seed_reopen_ms", ContinuousClock.now - start)

    #expect(try reopened.mainContext.fetchCount(FetchDescriptor<ChatThread>()) == 20)
    #expect(try reopened.mainContext.fetchCount(FetchDescriptor<Message>()) == 1_000)
    #expect(try reopened.mainContext.fetchCount(FetchDescriptor<ToolStep>()) == 2_000)

    // The original timed case above has never been seeded. Measure the
    // version-stamped launch separately without changing the benchmark baseline.
    let cleanStart = ContinuousClock.now
    let clean = try Persistence.makeContainer(at: url)
    try SessionStore(context: clean.mainContext).seedIfNeeded()
    Self.report("seed_migrated_reopen_ms", ContinuousClock.now - cleanStart, detail: true)
  }

  @Test func streamRouter() throws {
    try stream(router: true)
    // Observe a separate pass, so installing observers does not inflate apply timing.
    try stream(router: true, countInvalidations: true)
  }

  @Test func streamNonRouter() throws {
    try stream(router: false)
  }

  private final class InvalidationCounter: Sendable {
    let count = Mutex(0)
  }

  private func stream(router: Bool, countInvalidations: Bool = false) throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    store.coalescesStreamUI = true
    let runtime: RuntimeKind = router ? .claude : .codex
    let thread = addThread(0, messages: 499, in: container.mainContext, runtime: runtime)
    let source = try #require(thread.orderedMessages.last)
    let reply = Message(role: .assistant, text: "", sequence: 499)
    reply.run = Run(status: .running)
    reply.senderRuntime = runtime.rawValue
    reply.sourceMessageIDs = [source.id]
    thread.messages.append(reply)
    try container.mainContext.save()

    let invalidations = InvalidationCounter()
    var lastArmedAt = -1
    let start = ContinuousClock.now
    for _ in 0..<2_000 {
      if countInvalidations {
        let count = invalidations.count.withLock { $0 }
        if count != lastArmedAt {
          lastArmedAt = count
          withObservationTracking {
            _ = reply.text
          } onChange: {
            invalidations.count.withLock { $0 += 1 }
          }
        }
      }
      store.apply(.text("word "), reply: reply, thread: thread)
    }
    let elapsed = ContinuousClock.now - start
    store.flushStreamUI()
    #expect(reply.text == String(repeating: "word ", count: 2_000))
    if countInvalidations {
      print("[PERF] stream_router_2000tok_invalidations: \(invalidations.count.withLock { $0 })")
    } else {
      Self.report(router ? "stream_router_2000tok_ms" : "stream_nonrouter_2000tok_ms", elapsed)
    }
  }

  @Test func sidebarTicks() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let threads = (0..<20).map { addThread($0, messages: 500, in: container.mainContext) }
    for (index, thread) in threads.enumerated() {
      let last = try #require(thread.orderedMessages.last)
      last.run = Run(status: index.isMultiple(of: 2) ? .running : .completed)
    }
    try container.mainContext.save()

    var active = 0
    var previews = 0
    let start = ContinuousClock.now
    var warmedAt = start
    for index in 0..<20 {
      if index == 1 { warmedAt = .now }
      for thread in threads {
        if store.activity(for: thread) != nil { active += 1 }
        if !thread.preview.isEmpty { previews += 1 }
      }
    }
    let end = ContinuousClock.now
    Self.report("sidebar_20threads_20ticks_ms", end - start)
    Self.report("sidebar_20threads_19_cached_ticks_ms", end - warmedAt, detail: true)
    #expect(active == 200)
    #expect(previews == 400)
  }

  @Test func markdownPreview() {
    let markdown = Array(repeating: Self.markdown, count: 20_480 / Self.markdown.utf8.count)
      .joined(separator: "\n\n")
    var preview = ""
    let start = ContinuousClock.now
    for _ in 0..<200 { preview = ReplyMarkdown.preview(markdown) }
    Self.report("markdown_preview_20kb_ms", ContinuousClock.now - start)
    #expect(preview.hasPrefix("Deployment review"))
  }

  @Test func tracePrivacyRedact() {
    let payloads = [
      #"{"command":"curl --fail https://example.test/api","api_key":"synthetic-test-key","timeout":5}"#,
      "HTTP/1.1 401 Unauthorized\nAuthorization: Bearer synthetic-test-token\nRetry-After: 30",
      "Connection refused to staging after 3 attempts (password=synthetic-test-password)",
    ]
    var redacted = ""
    let start = ContinuousClock.now
    for index in 0..<2_000 { redacted = TracePrivacy.redact(payloads[index % payloads.count]) }
    Self.report("trace_privacy_redact_ms", ContinuousClock.now - start)
    #expect(redacted.contains("[REDACTED]"))
    #expect(!redacted.contains("synthetic-test-"))
  }

  @Test func activeWorkersOnKeystroke() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let thread = addThread(0, messages: 1_000, in: container.mainContext)
    for message in thread.orderedMessages.suffix(12) {
      message.role = .assistant
      message.kind = .workerTask
      message.dispatchedTask = "Check canary \(message.sequence)"
      switch message.sequence % 3 {
      case 0: message.run = Run(status: .running)
      case 1: message.run = Run(status: .completed)
      default: break
      }
    }
    try container.mainContext.save()

    var workers = 0
    let start = ContinuousClock.now
    for _ in 0..<500 { workers += store.activeWorkers(in: thread).count }
    Self.report("active_workers_keystroke_ms", ContinuousClock.now - start)
    #expect(workers == 4_000)
  }

  @Test func mentionCandidatesOnKeystroke() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let threads = (0..<20).map { addThread($0, messages: 0, in: container.mainContext) }
    let botID = try #require(threads[0].agent?.id)
    try container.mainContext.save()

    var candidates = 0
    let start = ContinuousClock.now
    for _ in 0..<200 { candidates += store.mentionCandidates(excluding: botID).agents.count }
    Self.report("mention_candidates_keystroke_ms", ContinuousClock.now - start)
    #expect(candidates == 3_800)
  }

  @Test func claudeHelpProbe() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "LokiPerf-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let script = root.appending(path: "claude-help")
    try """
      #!/bin/sh
      [ "$1" = "--help" ] || exit 1
      cat <<'HELP'
        --model <model> Use 'sonnet' or 'opus'
        --effort <level> Set effort (low, medium, high)
        --append-system-prompt <prompt> Append to the system prompt
      HELP
      """.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

    var results: [ClaudeCapabilities] = []
    let start = ContinuousClock.now
    var warmedAt = start
    for index in 0..<10 {
      if index == 1 { warmedAt = .now }
      let probe = ClaudeHelpProbe()
      defer { withExtendedLifetime(probe) {} }
      let result: ClaudeCapabilities = try await withCheckedThrowingContinuation { continuation in
        do {
          try probe.start(binary: script.path, directory: root.path) { continuation.resume(with: $0) }
        } catch {
          continuation.resume(throwing: error)
        }
      }
      results.append(result)
    }
    let elapsed = ContinuousClock.now
    Self.report("claude_help_probe_10x_ms", elapsed - start)
    Self.report("claude_help_probe_9_cached_ms", elapsed - warmedAt, detail: true)
    #expect(results.allSatisfy {
      $0.models == ["sonnet", "opus"] && $0.efforts == ["low", "medium", "high"]
        && $0.supportsAppendSystemPrompt
    })
  }

  @Test func workspaceOptimisticSend200Messages() async throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let context = container.mainContext
    let store = SessionStore(context: context)
    defer { store.cancelAll() }
    store.generateLocal = { _ in AsyncThrowingStream { _ in } }
    let thread = addThread(0, messages: 200, in: context, runtime: .local)
    let id = thread.id
    try context.save()
    let client = WorkspaceClient(store: store)
    let before = try #require(client.conversation(id))
    let cursor = store.workspaceCursor
    #if DEBUG
    let runtime = store.workspaceRuntime
    let saves = runtime.contextSaveCount, snapshots = runtime.messageSnapshotCount
    #endif
    let start = ContinuousClock.now
    let scheduled = client.sendOptimistic(threadID: id, prompt: "Test Enter")
    let elapsed = ContinuousClock.now - start
    Self.report("workspace_optimistic_send_200msgs_ms", elapsed)
    #expect(elapsed < .milliseconds(1))
    #expect(scheduled)
    #expect(!context.hasChanges)
    #expect(!store.hasPendingDeferredSave)
    #expect(store.workspaceCursor == cursor)
    #if DEBUG
    #expect(runtime.contextSaveCount == saves)
    #expect(runtime.messageSnapshotCount == snapshots)
    #endif
    let staged = try #require(client.conversation(id))
    #expect(before.messages.count == 200)
    #expect(staged.messages.count == 202)
    #expect(staged.messages.suffix(2).map(\.sequence) == [200, 201])
    #expect(staged.messages.last?.run?.status == .running)
    await afterScheduledSends()
    let sent = try #require(client.conversation(id))
    #expect(sent.cursor == client.cursor && sent.cursor > cursor)
    #expect(sent.messages.map(\.id) == staged.messages.map(\.id))
    #expect(Set(sent.messages.map(\.id)).count == 202)
    try #require(store.flushPendingSave())
    let reader = SessionStore(context: ModelContext(container))
    let persisted = try #require(reader.fetchThread(id))
    #expect(persisted.orderedMessages.map(\.id) == staged.messages.map(\.id))
    #expect(persisted.orderedMessages.suffix(2).map(\.sequence) == [200, 201])
  }

  @Test func workspaceSendIncremental200Messages() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "LokiSendPerf-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let container = try Persistence.makeContainer(at: root.appending(path: "benchmark.store"))
    let context = container.mainContext
    let store = SessionStore(context: context)
    // No inference or runtime callbacks are included in the synchronous Enter measurement.
    store.generateLocal = { _ in AsyncThrowingStream { $0.finish() } }
    let thread = addThread(0, messages: 200, in: context, runtime: .local)
    let id = thread.id
    let seed = thread.orderedMessages
    for message in seed {
      message.senderRuntime = RuntimeKind.local.rawValue
      if message.role == .assistant {
        message.run = Run(status: .completed)
        message.sourceMessageIDs = [seed[message.sequence - 1].id]
      } else { message.delivery = .handled }
    }
    let other = addThread(1, messages: 2, in: context)
    try context.save()

    let client = WorkspaceClient(store: store)
    let runtime = store.workspaceRuntime
    defer { runtime.flushPendingJournalIfNeeded(blocking: true) }
    let initial = try #require(client.conversation(id))
    _ = client.conversation(other.id)
    _ = store.workspaceContextUsage(for: id)
    _ = store.workspaceIsBusy(id)
    let otherChanges = Mutex(0)
    withObservationTracking { _ = client.conversation(other.id) }
      onChange: { otherChanges.withLock { $0 += 1 } }
    var expected = seed.map(\.text)
    var samples: [Duration] = []
    var quarters = try #require(runtime.estimatedUsageCache[id]?.quarters)
    for index in 0..<24 {
      let prompt = "send-\(index)"
      let command = WorkspaceCommandBody.send(threadID: id, prompt: prompt, attachments: [],
        replyTo: nil, preservingDraft: false)
      #if DEBUG
      let saves = runtime.contextSaveCount
      let snapshots = runtime.messageSnapshotCount
      let builds = runtime.catalogBuildCount
      #endif
      let start = ContinuousClock.now
      let result = client.apply(command)
      samples.append(ContinuousClock.now - start)
      try #require(result.succeeded)
      #if DEBUG
      #expect(runtime.contextSaveCount == saves)
      #expect(runtime.messageSnapshotCount == snapshots + 2)
      #expect(runtime.catalogBuildCount == builds)
      #endif
      let sent = try #require(client.conversation(id))
      #expect(sent.messages.count == expected.count + 2)
      #expect(sent.messages[expected.count].text == prompt)
      #expect(sent.messages.last?.run?.status == .running)
      #expect(sent.thread.preview == prompt)
      #expect(sent.thread.messageCount == sent.messages.count)
      #expect(client.catalog.threads.first == sent.thread)
      #expect(sent.cursor == client.cursor)
      quarters += prompt.utf8.count
      #expect(runtime.estimatedUsageCache[id]?.quarters == quarters)

      // Check the actual SQLite boundary before completion can save the run itself.
      try #require(store.flushPendingSave())
      #if DEBUG
      #expect(runtime.contextSaveCount == saves + 1)
      #expect(runtime.catalogBuildCount == builds)
      #endif
      let reader = SessionStore(context: ModelContext(container))
      let savedUser = try #require(reader.fetchMessage(sent.messages[expected.count].id))
      #expect(savedUser.text == prompt)
      let savedReply = try #require(reader.fetchMessage(sent.messages[expected.count + 1].id))
      #expect(savedReply.run?.status == .running)

      // Drive completion explicitly outside the timing window, then repeat on a warm thread.
      store.active[id]?.cancel()
      let replyID = try #require(sent.messages.last?.id)
      let reply = try #require(store.activeReplyByID[replyID])
      let answer = "reply-\(index)"
      store.apply(.text(answer), reply: reply, thread: thread)
      store.apply(.done, reply: reply, thread: thread)
      store.publishWorkspaceSnapshotIfDirty()
      #expect(client.pull())
      expected += [prompt, answer]
      quarters += answer.utf8.count
      #expect(runtime.estimatedUsageCache[id]?.quarters == quarters)
      #expect(client.messages(in: id).last?.run?.status == .completed)
      #expect(sent.messages.last?.run?.status == .running)
    }
    samples.sort()
    let median = samples[samples.count / 2]
    Self.report("workspace_send_incremental_200msgs_ms", median)
    Self.report("workspace_send_incremental_200msgs_p95_ms", samples[samples.count * 95 / 100], detail: true)
    #expect(median < Duration.milliseconds(2))
    #expect(otherChanges.withLock { $0 } == 0)
    #expect(initial.messages.count == 200)
    #expect(client.messages(in: id).map(\.text) == expected)
    let reopened = SessionStore(context: ModelContext(container))
    let persisted = try #require(reopened.fetchThread(id))
    #expect(persisted.orderedMessages.map(\.text) == expected)
    #expect(persisted.messages.allSatisfy { $0.role != .user || $0.delivery == .handled })
  }

  @Test func workspaceLiveStreamWithoutThreadInvalidations() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    store.coalescesStreamUI = true
    let thread = addThread(0, messages: 200, in: container.mainContext)
    let reply = Message(role: .assistant, text: "", sequence: 200)
    reply.run = Run(status: .running)
    thread.messages.append(reply)
    try container.mainContext.save()
    let client = WorkspaceClient(store: store)
    let id = thread.id, messageID = reply.id, otherID = UUID()
    let initial = try #require(client.conversation(id))
    let cursor = client.cursor
    let threadChanges = Mutex(0), otherChanges = Mutex(0), leafChanges = Mutex(0)
    withObservationTracking { _ = client.conversation(id) }
      onChange: { threadChanges.withLock { $0 += 1 } }
    withObservationTracking {
      _ = client.liveStreamingText(for: otherID, fallback: "")
      _ = client.catalog
      _ = client.cursor
    } onChange: { otherChanges.withLock { $0 += 1 } }
    var elapsed = Duration.zero
    for _ in 0..<50 {
      withObservationTracking { _ = client.liveStreamingText(for: messageID, fallback: "") }
        onChange: { leafChanges.withLock { $0 += 1 } }
      store.apply(.text("字"), reply: reply, thread: thread)
      let start = ContinuousClock.now
      store.flushStreamUI()
      elapsed += ContinuousClock.now - start
    }
    Self.report("workspace_live_stream_50flushes_ms", elapsed)
    #expect(elapsed < .milliseconds(1))
    #expect(leafChanges.withLock { $0 } == 50)
    #expect(threadChanges.withLock { $0 } == 0)
    #expect(otherChanges.withLock { $0 } == 0)
    #expect(store.workspaceDeltas(since: cursor).deltas.isEmpty)
    #expect(store.workspaceCursor == cursor)
    let expected = String(repeating: "字", count: 50)
    #expect(client.liveStreamingText(for: messageID, fallback: "") == expected)
    #expect(client.messages(in: id).last?.text == expected)
    #expect(store.workspaceConversation(id)?.messages.last?.text == expected)
    #expect(initial.messages.last?.text == "")
    try #require(store.save(streamingCheckpoint: (id, messageID)))
    store.publishWorkspaceSnapshotIfDirty(includeLiveText: false)
    #expect(client.pull())
    #expect(threadChanges.withLock { $0 } == 0)
    store.apply(.toolUse(callID: "read", name: "Read", summary: "file"), reply: reply, thread: thread)
    store.publishWorkspaceSnapshotIfDirty(includeLiveText: false)
    #expect(client.pull())
    #expect(threadChanges.withLock { $0 } == 1)
    #expect(client.liveStreamingText(for: messageID, fallback: "settled") == "settled")
    #expect(client.conversation(id)?.messages.last?.text == expected)
    store.apply(.text("!"), reply: reply, thread: thread)
    store.apply(.done, reply: reply, thread: thread)
    store.publishWorkspaceSnapshotIfDirty(includeLiveText: false)
    #expect(client.pull())
    #expect(client.liveStreamingText(for: messageID, fallback: "done") == "done")
    #expect(client.conversation(id)?.messages.last?.text == expected + "!")
    #expect(client.conversation(id)?.messages.last?.run?.status == .completed)
  }

  @Test func workspaceCreateBotWithoutCatalogRebuild() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    for index in 0..<20 { _ = addThread(index, messages: 50, in: container.mainContext) }
    try container.mainContext.save()
    let client = WorkspaceClient(store: store)
    let before = client.catalog
    #if DEBUG
    let builds = store.workspaceRuntime.catalogBuildCount
    let saves = store.workspaceRuntime.contextSaveCount
    #endif
    let start = ContinuousClock.now
    let result = client.apply(.createBot(name: "New", runtime: .local, workdir: "/tmp",
      shape: nil, color: nil, model: "", effort: ""))
    Self.report("workspace_create_bot_20threads_ms", ContinuousClock.now - start)
    let agentID = try #require(result.createdID)
    let homeID = try #require(client.agent(agentID)?.botThreadID)
    #expect(client.catalog.threads.first?.id == homeID)
    #expect(Array(client.catalog.threads.dropFirst()) == before.threads)
    #expect(client.catalog.agents.last?.id == agentID)
    #expect(client.catalog.cursor == client.cursor)
    #if DEBUG
    #expect(store.workspaceRuntime.contextSaveCount == saves)
    #endif
    try #require(store.flushPendingSave())
    #if DEBUG
    #expect(store.workspaceRuntime.catalogBuildCount == builds)
    #expect(store.workspaceRuntime.contextSaveCount == saves + 1)
    #endif
    let reader = SessionStore(context: ModelContext(container))
    #expect(reader.fetchThread(homeID)?.agent?.id == agentID)
  }

  @Test func workspaceDeferredSaveCoalescesAndCommitsAutomatically() async throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let client = WorkspaceClient(store: store)
    let before = client.cursor
    #if DEBUG
    let saves = store.workspaceRuntime.contextSaveCount
    #endif
    for name in ["One", "Two"] {
      let command = WorkspaceCommandBody.createBot(name: name, runtime: .local, workdir: "/tmp",
        shape: nil, color: nil, model: "", effort: "")
      let id = UUID()
      try #require(client.apply(command, id: id).succeeded)
      #expect(client.apply(command, id: id).duplicate)
    }
    #expect(client.cursor.revision == before.revision + 2)
    #expect(client.catalog.agents.count == 2)
    #expect(store.hasPendingDeferredSave)
    #expect(store.workspaceRuntime.pendingCommands.count == 2)
    #expect(try ModelContext(container).fetchCount(FetchDescriptor<Agent>()) == 0)
    let deadline = ContinuousClock.now + .seconds(2)
    while store.hasPendingDeferredSave && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(!store.hasPendingDeferredSave)
    #expect(store.workspaceRuntime.pendingCommands.isEmpty)
    #expect(try ModelContext(container).fetchCount(FetchDescriptor<Agent>()) == 2)
    #expect(store.workspaceCursor == client.cursor)
    #if DEBUG
    #expect(store.workspaceRuntime.contextSaveCount == saves + 1)
    #endif
  }

  @Test func workspaceSnapshotDuringStreaming() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    store.coalescesStreamUI = true
    let threads = (0..<8).map { addThread($0, messages: 200, in: container.mainContext) }
    let activeThread = threads[0]
    let reply = Message(role: .assistant, text: "", sequence: 200)
    reply.run = Run(status: .running)
    activeThread.messages.append(reply)
    try container.mainContext.save()

    let client = store.workspaceClient
    _ = client.conversation(activeThread.id)
    store.refreshWorkspaceAfterExternalChange()
    _ = client.pull()

    let start = ContinuousClock.now
    for index in 0..<50 {
      store.apply(.text("token-\(index) "), reply: reply, thread: activeThread)
      store.flushStreamUI()
      store.publishWorkspaceSnapshotIfDirty()
      _ = client.pull()
    }
    Self.report("workspace_stream_50flushes_8x200_ms", ContinuousClock.now - start)
    #expect(client.messages(in: activeThread.id).last?.text.contains("token-49") == true)
  }

  @Test func composerKeystrokeHotPath() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let thread = addThread(0, messages: 200, in: container.mainContext)
    try container.mainContext.save()

    let client = store.workspaceClient
    let messages = client.messages(in: thread.id)
    let draft = client.composerDraft(in: thread.id)
    var busyCount = 0
    var activeCount = 0
    var steerCount = 0
    var usageTotal = 0
    var activityCount = 0
    let start = ContinuousClock.now
    for index in 0..<200 {
      draft.text = "hello \(index)"
      client.persistDraft(in: thread.id, debounced: true)
      if store.workspaceIsBusy(thread.id) { busyCount += 1 }
      activeCount += store.workspaceActiveWorkerIDs(in: thread.id).count
      if store.workspaceCanSteer(thread.id) { steerCount += 1 }
      usageTotal += store.workspaceContextUsage(for: thread.id)?.usedTokens ?? 0
      for message in messages.prefix(100) {
        if store.workspaceActivity(forMessage: message.id) != nil { activityCount += 1 }
      }
    }
    Self.report("composer_200keystrokes_ms", ContinuousClock.now - start)
    #expect(busyCount == 0 && activeCount == 0 && steerCount == 0 && activityCount == 0)
    #expect(usageTotal > 0)
  }

  @Test func composerSkillCatalogCached() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "LokiSkillPerf-\(UUID())")
    let skillDir = root.appending(path: ".claude/skills/perf-skill")
    try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
    defer {
      ComposerSkillCatalog.invalidateCache()
      try? FileManager.default.removeItem(at: root)
    }
    try "---\nname: perf-skill\ndescription: benchmark skill\n---\nBody".write(
      to: skillDir.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
    ComposerSkillCatalog.invalidateCache()

    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "SkillBot", runtime: .claude, workdir: root.path))

    // Warm once so the loop measures the cached keystroke path separately from initial FS scan.
    let coldStart = ContinuousClock.now
    var count = store.workspaceComposerSkills(agentID: bot.id, workingDirectory: root.path).count
    Self.report("composer_skills_cold_ms", ContinuousClock.now - coldStart, detail: true)
    let start = ContinuousClock.now
    for _ in 0..<50 {
      count += store.workspaceComposerSkills(agentID: bot.id, workingDirectory: root.path).count
    }
    Self.report("composer_skills_50x_ms", ContinuousClock.now - start)
    #expect(count >= 51)
  }
}

extension PerfBenchmarksTests {
  @Test func streamingCatalogIsolationAndCheckpoint() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let threads = (0..<8).map { addThread($0, messages: 200, in: container.mainContext) }
    let thread = threads[0]
    let reply = try #require(thread.orderedMessages.last)
    reply.run = Run(status: .running)
    try container.mainContext.save()
    store.coalescesStreamUI = true
    store.activeReplyByID[reply.id] = reply
    let client = store.workspaceClient
    _ = client.conversation(thread.id)
    let catalog = Mutex(0), other = Mutex(0)
    withObservationTracking {
      _ = client.catalog
    } onChange: { catalog.withLock { $0 += 1 } }
    withObservationTracking {
      for thread in threads.dropFirst() { _ = client.conversation(thread.id) }
    } onChange: { other.withLock { $0 += 1 } }
    let start = ContinuousClock.now
    for tick in 1...200 {
      store.apply(.text("x"), reply: reply, thread: thread)
      store.flushStreamUI()
      // Simulate 10 flushes per second without sleeping in the timed loop.
      if tick.isMultiple(of: 20) {
        try #require(store.save(streamingCheckpoint: (thread.id, reply.id)))
        #expect(store.workspaceRuntime.fullRebuildThreads.isEmpty)
      }
      store.publishWorkspaceSnapshotIfDirty()
      _ = client.pull()
    }
    Self.report("streaming_catalog_checkpoint_200_ms", ContinuousClock.now - start)
    #expect(catalog.withLock { $0 } == 0)
    #expect(other.withLock { $0 } == 0)
    #expect(client.messages(in: thread.id).last?.text == Self.markdown + String(repeating: "x", count: 200))
  }

  @Test func incrementalContextUsage200Messages() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let thread = addThread(0, messages: 200, in: container.mainContext)
    for message in thread.messages { message.text = String(repeating: "x", count: 2048) }
    let reply = try #require(thread.orderedMessages.last)
    reply.run = Run(status: .running)
    try container.mainContext.save()
    store.coalescesStreamUI = true
    store.activeReplyByID[reply.id] = reply
    store.refreshWorkspaceAfterExternalChange()
    _ = store.workspaceContextUsage(for: thread.id)
    var results: [Int] = []
    let start = ContinuousClock.now
    for _ in 1...200 {
      store.apply(.text("中x"), reply: reply, thread: thread)
      store.flushStreamUI()
      store.publishWorkspaceSnapshotIfDirty()
      results.append(store.workspaceContextUsage(for: thread.id)?.usedTokens ?? -1)
    }
    Self.report("incremental_usage_200_ms", ContinuousClock.now - start)
    #expect(results == (1...200).map { (200 * 2048 + $0 * 5 + 3) / 4 })
  }

  @Test func composerDraftZeroSQLiteLoop() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let id = addThread(0, messages: 200, in: container.mainContext).id
    try container.mainContext.save()
    let draft = store.workspaceComposerDraft(in: id)
    var hits = 0
    let start = ContinuousClock.now
    for _ in 0..<500 where store.workspaceComposerDraft(in: id) === draft { hits += 1 }
    Self.report("composer_draft_500_ms", ContinuousClock.now - start)
    #expect(hits == 500)
  }

  @Test func warmResidentCodexAndAntigravityFixture() async throws {
    for runtime in [RuntimeKind.codex, .agy] {
      let fixture = try ResidentFixture(runtime)
      defer { fixture.close() }
      for cold in [true, false] {
        let start = ContinuousClock.now
        for _ in 0..<10 {
          if cold { fixture.store.discardResident(fixture.thread) }
          try await fixture.turn()
        }
        Self.report("\(runtime.rawValue)_\(cold ? "cold" : "warm")_10_ms", ContinuousClock.now - start)
      }
      let log = try String(contentsOf: fixture.root.appending(path: "turns"), encoding: .utf8)
      let pids = log.split(separator: "\n").map { $0.split(separator: " ").first }
      #expect(pids.count == 20)
      #expect(Set(pids.prefix(10)).count == 10)
      #expect(Set(pids.suffix(11)).count == 1)
    }
  }
}
