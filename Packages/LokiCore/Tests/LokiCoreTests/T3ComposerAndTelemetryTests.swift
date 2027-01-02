import AppKit
import Foundation
import Observation
import Synchronization
import SwiftData
import Testing

@_spi(Composer) @testable import LokiCore

private struct Scratch {
  let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

  init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
  func clean() { try? FileManager.default.removeItem(at: root) }

  func write(_ path: String, _ text: String = "") throws {
    let file = root.appending(path: path)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: file, atomically: true, encoding: .utf8)
  }

  func git(_ args: String...) throws {
    let result = try ManagedPublicationCommand.capture(binary: "/usr/bin/git",
      arguments: ["-c", "user.name=Loki", "-c", "user.email=loki@example.com",
        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + args,
      directory: root.path, environment: ["PATH": "/usr/bin:/bin", "HOME": root.path], timeout: 4)
    guard result.status == 0 else { throw RuntimeFailure(String(decoding: result.error, as: UTF8.self)) }
  }
}

struct T3ComposerAndTelemetryTests {
  @MainActor @Test func ordinaryTypingLeavesTokenAttributesUntouched() {
    let prefix = "@mention $skill\n"
    let storage = NSTextStorage(string: prefix + String(repeating: "x", count: 4095 - prefix.utf8.count) + "\n")
    let layout = NSLayoutManager()
    layout.addTextContainer(NSTextContainer(size: NSSize(width: 320, height: 10000)))
    storage.addLayoutManager(layout)
    let style = ComposerTokenStyle(ink: .labelColor, link: .linkColor, mention: .blue, skill: .gray)
    style.apply(to: storage)
    let edits = Mutex(0)
    let observer = NotificationCenter.default.addObserver(
      forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil
    ) { _ in edits.withLock { $0 += 1 } }
    defer { NotificationCenter.default.removeObserver(observer) }
    let original = storage.string
    var attributeEdits = 0
    let start = ContinuousClock.now
    for _ in 0..<200 {
      let edit = NSRange(location: storage.length, length: 1)
      storage.replaceCharacters(in: NSRange(location: edit.location, length: 0), with: "a")
      let before = edits.withLock { $0 }
      style.apply(to: storage, edit: edit)
      attributeEdits += edits.withLock { $0 } - before
    }
    let scoped = start.duration(to: .now)
    #expect(edits.withLock { $0 } >= 200)
    storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: original)
    style.apply(to: storage)
    let baseline = ContinuousClock.now
    for _ in 0..<200 {
      storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "a")
      style.apply(to: storage)
    }
    print("TextKit 200 edits / 4096 bytes: scoped \(scoped), full \(baseline.duration(to: .now)), attribute edits \(attributeEdits)")
    #expect(attributeEdits == 0)
    #expect(storage.attribute(.backgroundColor, at: 0, effectiveRange: nil) as? NSColor == .blue)
    #expect(storage.attribute(.backgroundColor, at: 9, effectiveRange: nil) as? NSColor == .gray)
    let edit = NSRange(location: 0, length: 1)
    storage.replaceCharacters(in: edit, with: "x")
    #expect(style.apply(to: storage, edit: edit))
    #expect(storage.attribute(.backgroundColor, at: 1, effectiveRange: nil) == nil)
    #expect(style.tokenEnding(at: 15, in: storage) == NSRange(location: 9, length: 6))
    storage.replaceCharacters(in: NSRange(location: 12, length: 0), with: "\n")
    style.apply(to: storage, edit: NSRange(location: 12, length: 1))
    #expect(storage.attribute(.backgroundColor, at: 13, effectiveRange: nil) == nil)
    #expect(style.tokenEnding(at: 12, in: storage) == NSRange(location: 9, length: 3))
  }

  @Test func mentionPathsAndExplicitSkills() throws {
    #expect(ComposerMentionFormatting.formatPath(" a/b ") == "@a/b")
    #expect(ComposerMentionFormatting.formatPath(" a b ") == "@\"a b\"")
    #expect(ComposerMentionFormatting.formatPath("a\"b") == "@\"ab\"")
    #expect(ComposerMentionFormatting.formatFolder("a/") == "@a/")
    #expect(ComposerMentionFormatting.formatFolder(" a \"b\" ") == "@\"a b/\"")
    #expect(ComposerMentionFormatting.formatFolder("") == "@")
    let text = "$Build-1 $100 $build-1 x$no\n$检查_2 $___ $missing"
    #expect(ComposerPromptResolver.invokedSkillNames(in: text) == ["Build-1", "检查_2", "missing"])
    let skills = [
      ComposerSkillItem(id: "a", name: "build-1", description: "unused", source: "workspace",
        instruction: "compile app", filePath: "/a b/SKILL.md"),
      ComposerSkillItem(id: "b", name: "检查_2", description: "check app", source: "knowledge"),
    ]
    let block = try #require(ComposerPromptResolver.resolveSkillsBlock(in: text, available: skills))
    #expect(block.contains("workspace") && block.contains("/a b/SKILL.md"))
    #expect(block.contains("compile app") && !block.contains("unused"))
    #expect(block.contains("knowledge") && block.contains("check app"))
    let short = try #require(ComposerPromptResolver.resolveSkillsBlock(in: text, available: skills, maxChars: 64))
    #expect(short.count <= 64 && short.hasSuffix("…\n</invoked_skills>"))
    #expect(ComposerPromptResolver.resolveSkillsBlock(in: "$other", available: skills) == nil)
    #expect(ComposerPromptResolver.resolveSkillsBlock(in: text, available: skills, maxChars: 1) == nil)
  }

  @Test func triggerBoundaries() throws {
    for (text, expected) in [
      ("@文件", ComposerTriggerKind.mention), ("🌸 你好\n$检查", .skill), (" /test", .slash),
      ("@", .mention), ("$", .skill), ("/", .slash), ("😀\t@path/文", .mention),
    ] {
      let match = try #require(ComposerTriggerParser.parse(text: text, cursorUTF16: Int.max))
      #expect(match.kind == expected)
      let token = try #require(text.split(whereSeparator: \.isWhitespace).last)
      #expect(match.query == String(token.dropFirst()))
      #expect(text[match.replacementRange] == token)
      #expect((text as NSString).substring(with: match.utf16Range) == String(token))
    }
    for text in ["", " ", "mail@example.com", "x$foo", "x/help", " /Users/fenix", "/a/", "@file "] {
      #expect(ComposerTriggerParser.parse(text: text, cursorUTF16: text.utf16.count) == nil)
    }
    let text = "🚀 @a👩🏽‍💻e\u{301}在后面"
    #expect(ComposerTriggerParser.parse(text: text, cursorUTF16: -1) == nil)
    for i in 0...text.utf16.count {
      guard let match = ComposerTriggerParser.parse(text: text, cursorUTF16: i) else { continue }
      #expect(NSMaxRange(match.utf16Range) <= i)
      #expect(Range(match.utf16Range, in: text) == match.replacementRange)
      #expect(text[match.replacementRange] == "@" + match.query)
    }
    #expect(ComposerTriggerParser.parse(text: text, cursorUTF16: 6)?.query == "a")
    #expect(ComposerTriggerParser.parse(text: "@e\u{301}x", cursorUTF16: 2)?.query == "")
  }

  @Test func indexOrdersFiltersCachesAndExpires() async throws {
    let scratch = try Scratch()
    defer { scratch.clean() }
    let directory = scratch.root.path
    for path in ["foo", "Foobar", "a-foo", "a.foo", "b_foo", "afoo", "fo_o", "src/foo", "src/z/10", "src/z/2"] {
      try scratch.write(path)
    }
    for path in [".git", ".build", "node_modules", "DerivedData", ".swiftpm", "Pods"] {
      try scratch.write(path + "/foo")
    }
    try scratch.write(".DS_Store")
    let index = WorkspaceFileIndex()
    let entries = await index.files(in: directory, query: "")
    #expect(entries.count == 12)
    #expect(entries.suffix(4).map(\.relativePath) == ["src/foo", "src/z", "src/z/2", "src/z/10"])
    #expect(entries.first { $0.id == "src/z" }?.isDirectory == true)
    #expect(entries.last?.parentPath == "src/z")
    let matches = await index.files(in: directory, query: "FOO")
    #expect(matches.prefix(3).map(\.id) == ["foo", "src/foo", "Foobar"])
    #expect(Set(matches.dropFirst(3).prefix(3).map(\.id)) == ["a-foo", "a.foo", "b_foo"])
    #expect(matches.suffix(2).map(\.id) == ["afoo", "fo_o"])
    #expect(await index.files(in: directory, query: "foo", limit: 1).count == 1)
    #expect(await index.files(in: directory, query: "", limit: -1).isEmpty)
    try scratch.write("new")
    #expect(await index.files(in: directory + "/src/..", query: "new").isEmpty)
    await index.invalidate(directory: directory + "/.")
    #expect(await index.files(in: directory, query: "new").count == 1)
    let expires = WorkspaceFileIndex(ttl: .zero)
    #expect(await expires.files(in: directory, query: "later").isEmpty)
    try scratch.write("later")
    #expect(await expires.files(in: directory, query: "later").count == 1)
    #expect(await WorkspaceFileIndex(maxEntries: 3).files(in: directory, query: "").count == 3)
    #expect(await index.files(in: directory + "/foo", query: "").isEmpty)
    #expect(await index.files(in: directory + "/missing", query: "").isEmpty)
  }

  @Test func skillPrecedenceMetadataAndFallbacks() throws {
    let scratch = try Scratch()
    defer { scratch.clean() }
    try scratch.write("project/.claude/skills/one/SKILL.md", """
      ---
      name: "Review"
      description: >-
        Check code
        before release
      ---
      Inspect this diff.
      """)
    try scratch.write("project/.agents/skills/two/SKILL.md", "---\nname: 'review'\n---\nDuplicate")
    try scratch.write(".claude/skills/SKILL.md", "---\nname: direct\ndescription: 'Right here'\n---\nBody")
    try scratch.write(".codex/skills/.system/three/SKILL.md", "---\ndescription: |\n  One\n  Two\n---\nBody")
    try scratch.write(".agents/skills/four/SKILL.md", "\n\n## Title\nBody")
    try scratch.write(".agents/skills/five/SKILL.md", "---\nname: REVIEW\n---\nDuplicate")
    let local = ComposerSkillCatalog.localSkills(workingDirectory: scratch.root.appending(path: "project").path,
      homeDirectory: scratch.root.path)
    #expect(local.map(\.name) == ["Review", "direct", "three", "four"])
    #expect(local.map(\.source) == ["workspace", "claude", "codex", "agents"])
    #expect(local.map(\.description) == ["Check code before release", "Right here", "One\nTwo", "Title"])
    #expect(local.first?.instruction == "Inspect this diff.")
    #expect(local.first?.filePath?.hasSuffix("one/SKILL.md") == true)
    let extra = ComposerSkillItem(id: "k", name: "Extra", description: "", source: "knowledge")
    let merged = ComposerSkillCatalog.merged(local: local, knowledge: [
      ComposerSkillItem(id: "r", name: "rEVIEW", description: "", source: "knowledge"), extra, extra,
    ])
    #expect(merged == local + [extra])
  }

  @Test func gitUnbornRenameBinaryDetachedAndCheckout() async throws {
    let scratch = try Scratch()
    defer { scratch.clean() }
    let path = scratch.root.path
    #expect(await !GitWorkspaceInspector.inspect(directory: path).isGitRepo)
    try scratch.git("init", "-b", "main")
    try scratch.write("origin", "line\n")
    try scratch.write("binary", "\0one")
    try scratch.git("add", ".")
    try scratch.write("origin", "line\nanother\n")
    let unborn = await GitWorkspaceInspector.inspect(directory: path)
    #expect(unborn.isGitRepo && unborn.branch == "main" && unborn.upstream == nil)
    #expect(unborn.addedLines == 2 && unborn.deletedLines == 0)
    try scratch.git("commit", "-am", "start")
    try scratch.git("branch", "feature")
    try await GitWorkspaceInspector.switchBranch("feature", in: path)
    try scratch.git("branch", "--set-upstream-to=main")
    try scratch.git("mv", "origin", "改名 -> file")
    try scratch.write("改名 -> file", "line\nanother\nextra\n")
    try scratch.write("binary", "\0two")
    try scratch.write("new file")
    let snapshot = await GitWorkspaceInspector.inspect(directory: path)
    #expect(snapshot.branch == "feature" && snapshot.upstream == "main")
    #expect(Set(snapshot.localBranches) == ["main", "feature"])
    #expect(snapshot.changedFiles.count == 3)
    #expect(snapshot.changedFiles.contains(.init(path: "改名 -> file", status: "R", added: 1, deleted: 0)))
    #expect(snapshot.changedFiles.contains(.init(path: "binary", status: "M", added: 0, deleted: 0)))
    #expect(snapshot.changedFiles.contains(.init(path: "new file", status: "??", added: 0, deleted: 0)))
    #expect(snapshot.addedLines == 1 && snapshot.deletedLines == 0)
    for invalid in [" ", "--force", "does-not-exist", "binary"] {
      await #expect(throws: RuntimeFailure.self) {
        try await GitWorkspaceInspector.switchBranch(invalid, in: path)
      }
    }
    #expect(try Data(contentsOf: scratch.root.appending(path: "binary")) == Data("\0two".utf8))
    try scratch.git("commit", "-am", "rename")
    try scratch.git("checkout", "--detach")
    try scratch.git("rm", "改名 -> file")
    let detached = await GitWorkspaceInspector.inspect(directory: path)
    #expect(!detached.branch.isEmpty && detached.branch != "feature")
    #expect(detached.deletedLines == 3)
    #expect(detached.changedFiles.contains(.init(path: "改名 -> file", status: "D", added: 0, deleted: 3)))
  }

  @Test func machineLoadAndSummary() async throws {
    let sampler = MachineLoadSampler()
    for _ in 0..<2 {
      let sample = await sampler.sample()
      #expect((0...100).contains(sample.cpuPercent))
      #expect(sample.memoryUsedBytes > 0 && sample.memoryUsedBytes <= sample.memoryTotalBytes)
      #expect(sample.diskTotalBytes > 0 && sample.diskUsedBytes + sample.diskFreeBytes == sample.diskTotalBytes)
      #expect(!sample.hostName.isEmpty)
    }
    let usage = ContextWindowUsage(usedTokens: 1_200_000, maxTokens: 1_000_000)
    #expect(usage.usedPercentage == 100 && usage.formattedSummary == "1.2M / 1.0M")
    #expect(ContextWindowUsage(usedTokens: 204_000, maxTokens: 258_000).formattedSummary == "204k / 258k")
    #expect(ContextWindowUsage(usedTokens: 840, maxTokens: 200_000).formattedSummary == "840 / 200k")
    #expect(ContextWindowUsage(usedTokens: 12_000, isEstimated: true).formattedSummary == "估算 12k")
    #expect(ContextWindowUsage(usedTokens: 12_000).formattedSummary == "12k")
    #expect(ContextWindowUsage(usedTokens: 1, maxTokens: 0).usedPercentage == nil)
    #expect(ContextWindowUsage(usedTokens: -1, maxTokens: 2).usedPercentage == 0)
    #expect(ContextWindowUsage(usedTokens: 1, maxTokens: 4).usedPercentage == 25)
    #expect(try JSONDecoder().decode(ContextWindowUsage.self, from: JSONEncoder().encode(usage)) == usage)
  }

  @Test func codexPrefersLastRequestAndStreamUsagePreservesOtherEvents() throws {
    let usage: [String: Any] = ["last": ["inputTokens": 20, "cachedInputTokens": 8, "outputTokens": 3,
      "totalTokens": 23], "total": ["totalTokens": 1000], "modelContextWindow": 200_000]
    let expected = ContextWindowUsage(usedTokens: 23, maxTokens: 200_000, inputTokens: 20,
      cachedInputTokens: 8, outputTokens: 3)
    let updated = CodexProtocol.events(method: "thread/tokenUsage/updated", params: ["tokenUsage": usage])
    guard case .usage(let actual) = updated.first else { Issue.record("Expected usage event"); return }
    #expect(actual == expected)
    #expect(CodexProtocol.usageEvent(method: "turn/completed", params: ["turn": ["tokenUsage": usage]]) == expected)
    #expect(CodexProtocol.usageEvent(method: "turn/completed",
      params: ["usage": ["input_tokens": 4, "cached_input_tokens": 2, "output_tokens": 1]])?.usedTokens == 5)
    #expect(CodexProtocol.usageEvent(method: "other", params: ["usage": usage]) == nil)
    let counts = ["input_tokens": 2, "cache_read_input_tokens": 12, "cache_creation_input_tokens": 6, "output_tokens": 3]
    let claude: [String: Any] = ["type": "assistant", "message": ["usage": counts,
      "content": [["type": "tool_use", "id": "t", "name": "read"]]]]
    let events = StreamProtocol.events(claude, runtime: .claude)
    guard events.count == 2, case .usage(let tokens) = events.first, case .toolUse = events.last else {
      Issue.record("Expected both usage and tool use"); return
    }
    #expect(tokens.usedTokens == 23 && tokens.cachedInputTokens == 12)
    let result: [String: Any] = ["type": "result", "usage": counts,
      "modelUsage": ["model": ["contextWindow": 200_000]]]
    #expect(StreamProtocol.usageEvent(runtime: .claude, object: result)?.maxTokens == 200_000)
    let modelOnly: [String: Any] = ["type": "result",
      "modelUsage": ["model": ["contextWindow": 100, "inputTokens": 30, "cacheReadInputTokens": 50]]]
    #expect(StreamProtocol.usageEvent(runtime: .claude, object: modelOnly)?.usedTokens == 80)
    for type in ["message_end", "turn_end"] {
      let pi: [String: Any] = ["type": type, "message": [
        "usage": ["input": 2, "cacheRead": 12, "cacheWrite": 6, "output": 3]]]
      #expect(StreamProtocol.usageEvent(runtime: .pi, object: pi)?.usedTokens == 23)
    }
    for malformed in [["input": true] as [String: Any], ["input": -1], ["input": Int.max, "output": 1], [:]] {
      #expect(StreamProtocol.usageEvent(runtime: .pi, object: ["type": "message_end", "usage": malformed]) == nil)
    }
  }
}

@MainActor private final class ComposerConnection: RuntimeConnection {
  var permissions: [PermissionRequest] = []
  var acceptsSteering = false
  var rejectSteer = false
  var prompts: [String] = []
  var steers: [String] = []
  var emit: ((RuntimeEvent) -> Void)?

  func start(binary: String, directory: String, sessionID: String?, prompt: String, images: [AttachmentStore.Image],
    session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void) throws {
    prompts.append(prompt)
    self.emit = emit
    session(sessionID ?? UUID().uuidString)
  }
  func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
    if rejectSteer { throw RuntimeFailure("steer rejected") }
    steers.append(prompt)
    self.emit = emit
  }
  func answer(_ request: PermissionRequest, approve: Bool) {}
  func cancel() { emit = nil }
}

@Suite(.serialized) @MainActor struct T3ComposerStoreTests {
  private let container: ModelContainer
  private let store: SessionStore
  private let runtime: ComposerConnection
  private let thread: ChatThread
  private let bot: Agent

  init() throws {
    container = try Persistence.makeContainer(inMemory: true)
    let connection = ComposerConnection()
    runtime = connection
    store = SessionStore(context: container.mainContext, makeCodex: { _ in connection })
    bot = Agent(name: "Composer", runtime: .codex)
    bot.defaultWorkdir = "/tmp"
    container.mainContext.insert(bot)
    thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/bin/echo"
  }

  private func run(_ body: WorkspaceCommandBody) throws -> Bool {
    let command = WorkspaceCommand(body: body)
    let wire = try JSONEncoder().encode(command)
    let decoded = try JSONDecoder().decode(WorkspaceCommand.self, from: wire)
    #expect(decoded == command)
    return store.applyWorkspaceCommand(decoded).succeeded
  }

  #if DEBUG
  @Test func streamingRefreshOnlySnapshotsTheDirtyMessage() throws {
    let id = thread.id
    let messages = (0..<200).map { Message(role: .assistant, text: "history", sequence: $0) }
    thread.messages.append(contentsOf: messages)
    let worker = messages[198]
    let foreground = messages[199]
    foreground.replyToID = messages[0].id
    for model in [worker, foreground] {
      model.run = Run(status: .running)
      store.activeReplyByID[model.id] = model
    }
    worker.dispatchedTask = "work"
    let task = DelegationTask(id: worker.id, prompt: "work", botID: bot.id, threadID: id, workspace: "/tmp")
    task.workerMessageID = worker.id
    task.status = .running
    store.context.insert(task)
    #expect(store.save())
    store.refreshWorkspaceAfterExternalChange()
    let state = store.workspaceRuntime
    let initial = try #require(store.workspaceConversation(id))
    #expect(initial.messages.count == 200)
    #expect(initial.messages[198].delegationStatus == .running)
    let fetches = state.delegationFetchCount
    let snapshots = state.messageSnapshotCount
    let start = ContinuousClock.now
    for tick in 0..<200 {
      let reply = tick.isMultiple(of: 2) ? worker : foreground
      reply.text = "delta \(tick)"
      store.markWorkspaceDirty(threadID: id, messageID: reply.id)
      store.publishWorkspaceSnapshotIfDirty()
    }
    let elapsed = start.duration(to: .now)
    #expect(state.delegationFetchCount == fetches)
    #expect(state.messageSnapshotCount - snapshots == 200)
    #expect(initial.messages[198].text == "history")
    #expect(state.lastConversations[id]?.messages[199].quotedMessage?.id == messages[0].id)
    #expect(state.lastConversations[id]?.messages[198].text == "delta 198")
    #expect(state.lastConversations[id]?.messages[199].text == "delta 199")
    print("Streaming 200 ticks / 200 messages: \(elapsed), fetches \(state.delegationFetchCount - fetches), snapshots \(state.messageSnapshotCount - snapshots)")
    task.status = .paused
    store.markWorkspaceDirty(threadID: id, messageID: worker.id)
    store.publishWorkspaceSnapshotIfDirty()
    #expect(state.lastConversations[id]?.messages[198].delegationStatus == .paused)
    store.markWorkspaceDirty(catalog: true, threadID: id)
    store.publishWorkspaceSnapshotIfDirty()
    #expect(state.delegationFetchCount == fetches + 1)
  }
  #endif

  @Test func nativeTypingKeepsObserversQuietAndSendsLatestDraft() throws {
    let id = thread.id
    let draft = store.workspaceComposerDraft(in: id)
    let changes = Mutex(0)
    func observe() {
      withObservationTracking {
        _ = (draft.text, draft.hasNonEmptyText, draft.trigger, draft.attachments, draft.replyToID)
      } onChange: { changes.withLock { $0 += 1 } }
    }
    observe()
    draft.updateFromEditor("  ", cursorUTF16: 2)
    #expect(changes.withLock { $0 } == 0)
    draft.updateFromEditor("前后", cursorUTF16: 1)
    #expect(changes.withLock { $0 } == 1)
    observe()
    let start = ContinuousClock.now
    for i in 0..<1000 {
      let value = "前😀中文输入\(i)后"
      draft.updateFromEditor(value, cursorUTF16: value.utf16.count - 1)
      store.persistWorkspaceDraft(in: id, debounced: true)
    }
    print("1000 native draft updates + in-memory persistence: \(start.duration(to: .now))")
    #expect(changes.withLock { $0 } == 1)
    #expect(store.workspaceDraft(id)?.text == "前😀中文输入999后")
    store.syncComposerDraft(in: thread)
    #expect(thread.draft == "前😀中文输入999后")
    #expect(try run(.send(threadID: id, prompt: draft.text, attachments: [], replyTo: nil, preservingDraft: false)))
    #expect(thread.orderedMessages.first?.text == "前😀中文输入999后")
    #expect(!draft.hasNonEmptyText && draft.text.isEmpty)
    #expect(changes.withLock { $0 } == 2)
    draft.text = "history"
    observe()
    draft.text = "recalled"
    #expect(changes.withLock { $0 } == 3)
    for token in ["@bot", "$skill", "/model"] {
      draft.updateFromEditor(token, cursorUTF16: token.utf16.count)
      #expect(draft.trigger?.query == String(token.dropFirst()))
      draft.moveCursor(toUTF16: 0)
      #expect(draft.trigger == nil)
      draft.moveCursor(toUTF16: token.utf16.count)
      #expect(draft.trigger != nil)
      draft.updateFromEditor("plain", cursorUTF16: 5)
      #expect(draft.trigger == nil)
    }
  }

  @Test func senderAndThinkingSurviveSnapshotsAndBubbleMerges() throws {
    bot.model = "test-model"
    #expect(store.send("question", in: thread))
    let reply = try #require(thread.orderedMessages.last)
    #expect(reply.senderModel == "test-model")
    let run = try #require(reply.run)
    runtime.emit?(.thinkingStarted)
    let first = try #require(run.orderedSegments.last)
    #expect(first.startedAt != nil && first.duration == 0)
    first.startedAt = Date.now.addingTimeInterval(-3)
    runtime.emit?(.thinking("thought"))
    #expect((first.duration ?? 0) >= 3)
    runtime.emit?(.text("answer"))
    let frozen = first.duration
    runtime.emit?(.toolUse(callID: "a", name: "read", summary: "file"))
    runtime.emit?(.thinking("again"))
    let second = try #require(run.orderedSegments.last)
    #expect(second.startedAt != nil)
    second.startedAt = Date.now.addingTimeInterval(-2)
    runtime.emit?(.text("answer"))
    runtime.emit?(.toolUse(callID: "b", name: "read", summary: "file"))
    runtime.emit?(.thinking("tail"))
    let tail = try #require(run.orderedSegments.last)
    tail.startedAt = Date.now.addingTimeInterval(-1)
    runtime.emit?(.done)
    #expect(first.duration == frozen)
    let total = try #require(first.duration) + (second.duration ?? 0) + (tail.duration ?? 0)
    #expect(total >= 6)
    #expect(reply.bubbles.count == 1)
    #expect(reply.bubbles.first?.thinkingDuration == total)
    let snapshot = try #require(store.workspaceConversation(thread.id)?.messages.first { $0.id == reply.id })
    let decoded = try JSONDecoder().decode(WorkspaceMessage.self, from: JSONEncoder().encode(snapshot))
    #expect(decoded.senderModel == "test-model")
    #expect(decoded.liveBubbles.first?.thinkingDuration == total)
  }

  @Test func workerLaunchModelOverridesAgent() throws {
    let reply = store.newAssistantMessage(in: thread, agent: bot)
    #expect(reply.senderModel == nil)
    reply.dispatchedTask = "work"
    let run = Run(status: .running)
    reply.run = run
    thread.messages.append(reply)
    let task = DelegationTask(id: reply.id, prompt: "work", botID: bot.id, threadID: thread.id, workspace: "/tmp")
    task.launchModel = "bound"
    store.context.insert(task)
    bot.model = "changed"
    #expect(store.save())
    store.startTurn("work", reply: reply, run: run, in: thread, agent: bot, binary: "/bin/echo", prepared: runtime)
    #expect(reply.senderModel == "bound")
    runtime.emit?(.done)
  }

  @Test func estimatesAndPromptHistory() throws {
    let id = thread.id
    #expect(store.workspaceContextUsage(for: id) == nil)
    #expect(store.workspaceContextUsage(for: UUID()) == nil)
    thread.messages.append(Message(role: .user, text: " 你好世界  ", sequence: 0))
    let hidden = Message(role: .user, text: "invisible", sequence: 1)
    hidden.hidden = true
    thread.messages.append(hidden)
    #expect(store.save())
    #expect(store.workspaceContextUsage(for: id) == ContextWindowUsage(usedTokens: 4, isEstimated: true))
    for text in ["你好世界", "abc", "  ", "abc", "你好世界", "last"] {
      thread.messages.append(Message(role: .user, text: text, sequence: thread.messages.count))
    }
    thread.messages.append(Message(role: .assistant, text: "Response", sequence: thread.messages.count))
    #expect(store.save())
    #expect(store.workspacePromptHistory(in: id) == ["你好世界", "abc", "你好世界", "last"])
    #expect(store.workspacePromptHistory(in: id, limit: 2) == ["你好世界", "last"])
    #expect(store.workspacePromptHistory(in: id, limit: -1).isEmpty)
  }

  @Test func knowledgeIsScopedAndWorkspaceOverrides() throws {
    let scratch = try Scratch()
    defer { scratch.clean() }
    let name = UUID().uuidString
    for (suffix, status, owner) in [("keep", SkillStatus.candidate, bot.id), ("disabled", .disabled, bot.id),
      ("retired", .retired, bot.id), ("foreign", .enabled, UUID()), ("local", .enabled, bot.id)] {
      let record = SkillRecord(name: name + suffix, botID: owner, scope: .bot(owner))
      record.status = status
      record.currentVersion = 2
      store.context.insert(record)
      for version in 1...2 {
        let draft = SkillDraft(name: record.name, botID: owner, scope: .bot(owner),
          steps: [.init(name: "s", instruction: "version \(version)")], verificationMethod: "check", source: "tests")
        store.context.insert(SkillVersion(skillID: record.id, version: version, draft: draft, at: .now))
      }
    }
    #expect(store.save())
    try scratch.write(".agents/skills/override/SKILL.md", "---\nname: \(name)local\n---\nLocal")
    let skills = store.workspaceComposerSkills(agentID: bot.id, workingDirectory: scratch.root.path)
    let knowledge = skills.filter { $0.source == "knowledge" }
    #expect(knowledge.map(\.name) == [name + "keep"])
    #expect(knowledge.first?.instruction == "version 2")
    #expect(skills.first { $0.name == name + "local" }?.source == "workspace")
    let unscoped = store.workspaceComposerSkills(agentID: nil, workingDirectory: scratch.root.path)
    #expect(!unscoped.contains { $0.source == "knowledge" })
    let input = "please $\(name)keep"
    #expect(store.send(input, in: thread))
    #expect(thread.orderedMessages.first?.text == input)
    let prompt = try #require(runtime.prompts.first)
    #expect(prompt.contains("<invoked_skills>") && prompt.contains("version 2"))
  }

  @Test func roomSkillIsResolvedFromCurrentInputOnly() async throws {
    let scratch = try Scratch()
    defer { scratch.clean() }
    try scratch.write(".agents/skills/room-check/SKILL.md", "inspect the room fixture")
    let other = Agent(name: "Other", runtime: .codex)
    store.context.insert(other)
    let room = try #require(store.createRoom(title: "Room", agents: [bot, other]))
    room.workingDirectory = scratch.root.path
    room.binaryPath = "/bin/echo"
    for (index, input) in ["@Composer $room-check", "@Composer next"].enumerated() {
      try #require(store.send(input, in: room))
      for _ in 0..<100 where runtime.prompts.count <= index { try await Task.sleep(for: .milliseconds(10)) }
      try #require(runtime.prompts.count == index + 1)
      #expect(runtime.prompts[index].contains("<invoked_skills>") == (index == 0))
      #expect(runtime.prompts[index].contains("inspect the room fixture") == (index == 0))
      #expect(room.orderedMessages.last { $0.role == .user }?.text == input)
      runtime.emit?(.text("response \(index)"))
      runtime.emit?(.done)
      for _ in 0..<100 where store.isBusy(room) { try await Task.sleep(for: .milliseconds(10)) }
    }
  }

  // Restored drafts may still be pending even though new chat sends start immediately.
  @discardableResult private func pendingInput(_ text: String, quote: UUID? = nil,
    attachments: [LokiCore.Attachment] = []) throws -> Message {
    let input = Message(role: .user, text: text, sequence: store.nextSequence(in: thread))
    input.delivery = .pending
    input.replyToID = quote
    input.attachments = attachments
    thread.messages.append(input)
    try store.context.save()
    return input
  }

  @Test func queuedEditsAndFailedThenSuccessfulSteeringPreserveDraft() throws {
    let id = thread.id
    #expect(store.send("active", in: thread))
    let active = try #require(thread.orderedMessages.first)
    #expect(try !run(.deleteQueued(threadID: id, messageID: active.id)))
    for text in ["a", "b", "c"] { try pendingInput(text) }
    let queued = thread.orderedMessages.suffix(3).map(\.id)
    #expect(store.workspaceQueuedPromoteHint(queued[0], in: id) == "当前运行时尚未就绪，将置顶待本轮完成后发送")
    func texts() -> [String] {
      let ids = store.workspaceQueuedMessageIDs(in: id)
      return thread.orderedMessages.filter { ids.contains($0.id) }.map(\.text)
    }
    #expect(try run(.reorderQueued(threadID: id, messageID: queued[1], moveUp: true)))
    #expect(texts() == ["b", "a", "c"])
    #expect(try run(.reorderQueued(threadID: id, messageID: queued[1], moveUp: false)))
    #expect(try run(.promoteQueued(threadID: id, messageID: queued[2])))
    #expect(texts() == ["c", "a", "b"])
    #expect(try !run(.updateQueued(threadID: id, messageID: queued[0], text: "  \n")))
    #expect(try run(.updateQueued(threadID: id, messageID: queued[0], text: " edited ")))
    let draft = store.workspaceComposerDraft(in: id)
    draft.text = "unsent"
    thread.draft = draft.text
    runtime.acceptsSteering = true
    #expect(store.workspaceQueuedPromoteHint(queued[0], in: id) == "立即补充到当前回复")
    #expect(store.workspaceCanSteerQueuedMessage(queued[0], in: id))
    #expect(!store.workspaceCanSteerQueuedMessage(active.id, in: id))
    runtime.rejectSteer = true
    #expect(try !run(.promoteQueued(threadID: id, messageID: queued[0])))
    #expect(texts() == ["c", "edited", "b"])
    runtime.rejectSteer = false
    let command = WorkspaceCommand(body: .promoteQueued(threadID: id, messageID: queued[0]))
    #expect(store.applyWorkspaceCommand(command).succeeded)
    #expect(store.applyWorkspaceCommand(command).duplicate)
    #expect(runtime.steers == ["edited"])
    #expect(texts() == ["c", "b"])
    #expect(thread.messages.filter { $0.text == "edited" }.count == 1)
    #expect(thread.draft == "unsent" && draft.text == "unsent")
    #expect(try !run(.deleteQueued(threadID: id, messageID: queued[0])))
  }

  @Test func quotedAndAttachedMessagesStayInQueueAndDeleteCleansStorage() throws {
    #expect(store.send("active", in: thread))
    let active = try #require(thread.orderedMessages.first)
    try pendingInput("first")
    let quote = try pendingInput("quote", quote: active.id)
    let file = AttachmentStore.Pending(filename: "notes.txt", mimeType: "text/plain", data: Data("test".utf8))
    let attached = try pendingInput("attached", attachments: [AttachmentStore.store(file)])
    let url = try #require(attached.attachments.first?.url)
    defer { try? FileManager.default.removeItem(at: url) }
    runtime.acceptsSteering = true
    let id = thread.id
    for message in [quote, attached] {
      #expect(!store.workspaceCanSteerQueuedMessage(message.id, in: id))
      #expect(store.workspaceQueuedPromoteHint(message.id, in: id) == "含附件或引用的消息将在当前回复完成后优先发送")
      #expect(try run(.promoteQueued(threadID: id, messageID: message.id)))
      let pending = store.queuedMessageIDs(in: thread)
      #expect(thread.orderedMessages.first { pending.contains($0.id) }?.id == message.id)
    }
    #expect(runtime.steers.isEmpty)
    #expect(try run(.updateQueued(threadID: id, messageID: attached.id, text: "")))
    let draft = store.workspaceComposerDraft(in: id)
    draft.text = "other"
    draft.replyToID = active.id
    #expect(FileManager.default.fileExists(atPath: url.path))
    #expect(try run(.deleteQueued(threadID: id, messageID: attached.id)))
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(draft.text == "other" && draft.replyToID == active.id)
  }

  @Test func idlePromotionDispatchesInOrder() throws {
    let a = Message(role: .user, text: "older", sequence: 1)
    let b = Message(role: .user, text: "promoted", sequence: 4)
    a.delivery = .pending
    b.delivery = .pending
    thread.messages = [a, b]
    #expect(store.save())
    #expect(try run(.promoteQueued(threadID: thread.id, messageID: b.id)))
    #expect(runtime.prompts.first?.hasPrefix("promoted\n\nolder") == true)
    #expect(store.queuedMessageIDs(in: thread).isEmpty)
  }

  @Test func usageAndFreshSessionPreserveTranscriptAndOtherRuntimes() throws {
    let id = thread.id
    #expect(store.send("question", in: thread))
    let usage = ContextWindowUsage(usedTokens: 300, maxTokens: 1000)
    runtime.emit?(.usage(usage))
    #expect(store.workspaceContextUsage(for: id) == usage)
    #expect(store.isBusy(thread))
    #expect(try !run(.freshSession(threadID: id)))
    runtime.emit?(.text("answer"))
    runtime.emit?(.done)
    #expect(!store.isBusy(thread))
    #expect(store.contextUsageByThread[id] == usage)
    let messages = thread.orderedMessages.map(\.id)
    let other = RuntimeSessionRecord(runtime: RuntimeKind.pi.rawValue, sessionID: "other", cursor: 1, continuityKey: "b")
    thread.storeRuntimeSessions([.init(runtime: bot.runtime.rawValue, sessionID: "old", cursor: 1, continuityKey: "a"), other])
    let resident = StreamAdapter(runtime: .claude)
    store.resident[id] = resident
    store.active[id] = resident
    thread.archived = true
    #expect(try !run(.freshSession(threadID: id)))
    thread.archived = false
    #expect(try run(.freshSession(threadID: id)))
    #expect(store.contextUsageByThread[id] == nil)
    #expect(store.workspaceContextUsage(for: id)?.isEstimated == true)
    #expect(thread.cliSessionID == nil && thread.contextKey == nil && thread.contextCursor == -1)
    #expect(thread.runtimeSessionRecords() == [other])
    #expect(store.resident[id] == nil && store.active[id] == nil)
    #expect(thread.orderedMessages.map(\.id) == messages)
    #expect(thread.orderedMessages.map(\.text) == ["question", "answer"])
  }

  @Test func localComputerNameIsNonEmptyAndDoesNotBlock() {
    let start = ContinuousClock.now
    let name = MachineLoadSampler.localComputerName
    let elapsed = ContinuousClock.now - start
    #expect(!name.isEmpty)
    #expect(elapsed < .seconds(1))
  }

  @Test func liveStreamingUpdatesWatchedWorkspaceConversationWithoutSwitchingThreads() async throws {
    let id = thread.id
    let client = store.workspaceClient
    _ = client.conversation(id)
    // Allow scheduled watch registration & observation arming to complete.
    for _ in 0..<4 { await Task.yield() }

    #expect(client.apply(.send(threadID: id, prompt: "你好", attachments: [], replyTo: nil,
      preservingDraft: false)).succeeded)
    let assistantID = try #require(client.messages(in: id).first { $0.role == .assistant }?.id)

    func settle() async {
      try? await Task.sleep(for: .milliseconds(25))
    }

    runtime.emit?(.thinkingStarted)
    runtime.emit?(.thinking("正在分析"))
    await settle()
    #expect(client.messages(in: id).first { $0.id == assistantID }?.thinking.contains("正在分析") == true)

    runtime.emit?(.text("第一句"))
    await settle()
    #expect(client.messages(in: id).first { $0.id == assistantID }?.text == "第一句")

    runtime.emit?(.text("第二句"))
    await settle()
    #expect(client.messages(in: id).first { $0.id == assistantID }?.text == "第一句第二句")

    runtime.emit?(.toolUse(callID: "call-1", name: "Read", summary: "README.md"))
    await settle()
    #expect(client.messages(in: id).first { $0.id == assistantID }?.run?.steps.first?.callID == "call-1")

    runtime.emit?(.toolResult(callID: "call-1", summary: "ok", outcome: .success, duration: 0.2))
    await settle()
    #expect(client.messages(in: id).first { $0.id == assistantID }?.run?.steps.first?.outcome == .success)

    runtime.emit?(.done)
    await settle()
    let finished = try #require(client.messages(in: id).first { $0.id == assistantID })
    #expect(finished.run?.status == .completed)
    #expect(finished.text == "第一句第二句")
  }
}
