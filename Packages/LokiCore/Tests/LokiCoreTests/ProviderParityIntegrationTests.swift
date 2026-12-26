import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor struct ProviderParityIntegrationTests {
  private final class FakeConnection: RuntimeConnection {
    var permissions: [PermissionRequest] = []
    var acceptsSteering = false
    let name: String
    let sessionToEmit: String
    var lastEmit: ((RuntimeEvent) -> Void)?
    var startedCount = 0
    var lastSessionID: String?
    var lastPrompt: String?

    init(name: String, sessionToEmit: String) {
      self.name = name
      self.sessionToEmit = sessionToEmit
    }

    func start(
      binary: String, directory: String, sessionID: String?, prompt: String,
      images: [AttachmentStore.Image],
      session: @escaping (String) -> Void, emit: @escaping (RuntimeEvent) -> Void
    ) throws {
      startedCount += 1
      lastSessionID = sessionID
      lastPrompt = prompt
      lastEmit = emit
      session(sessionID ?? sessionToEmit)
    }

    func steer(_ prompt: String, emit: @escaping (RuntimeEvent) -> Void) throws {
      lastEmit = emit
    }

    func answer(_ request: PermissionRequest, approve: Bool) {}
    func cancel() {}
  }

  private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<100 {
      if condition() { return }
      try? await Task.sleep(for: .milliseconds(10))
    }
  }

  @Test func switchingAcrossCodexOpenCodeAndAntigravityParksAndRestoresSessions() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let dir = FileManager.default.temporaryDirectory.path
    let bot = try #require(store.createBot(name: "Multi", runtime: .codex, workdir: dir))
    let thread = try #require(bot.threads.first)
    thread.binaryPath = "/bin/echo"
    let continuity = SessionContext.continuityKey(bot, directory: dir, binary: "/bin/echo")

    thread.sessionRuntime = RuntimeKind.codex.rawValue
    thread.cliSessionID = "codex-sess-1"
    thread.contextCursor = 3
    thread.rememberRuntimeSession(id: "codex-sess-1", runtime: RuntimeKind.codex.rawValue, continuityKey: continuity)

    #expect(store.selectHarness(.opencode, model: .init(model: "opencode/deepseek-v4.1-flash-free", effort: "low"), in: thread))
    #expect(thread.cliSessionID == nil)
    thread.binaryPath = "/bin/echo"
    let opencodeContinuity = SessionContext.continuityKey(bot, directory: dir, binary: "/bin/echo")
    thread.sessionRuntime = RuntimeKind.opencode.rawValue
    thread.cliSessionID = "oc-sess-1"
    thread.contextCursor = 5
    thread.rememberRuntimeSession(id: "oc-sess-1", runtime: RuntimeKind.opencode.rawValue, continuityKey: opencodeContinuity)

    #expect(store.selectHarness(.agy, model: .init(model: "gemini-4-hydrogen", effort: "low"), in: thread))
    #expect(thread.cliSessionID == nil)
    thread.binaryPath = "/bin/echo"
    let agyContinuity = SessionContext.continuityKey(bot, directory: dir, binary: "/bin/echo")
    thread.sessionRuntime = RuntimeKind.agy.rawValue
    thread.cliSessionID = "agy-sess-1"
    thread.contextCursor = 7
    thread.rememberRuntimeSession(id: "agy-sess-1", runtime: RuntimeKind.agy.rawValue, continuityKey: agyContinuity)

    // Switch back to OpenCode -> parks agy, restores oc-sess-1 on alignSession.
    #expect(store.selectHarness(.opencode, model: .init(model: "opencode/deepseek-v4.1-flash-free", effort: "high"), in: thread))
    thread.binaryPath = "/bin/echo"
    _ = store.alignSession(thread, to: bot)
    #expect(thread.cliSessionID == "oc-sess-1")
    #expect(thread.sessionRuntime == RuntimeKind.opencode.rawValue)

    // Model/effort change inside OpenCode preserves native session ID.
    #expect(store.selectHarness(.opencode, model: .init(model: "opencode/big-pickle", effort: ""), in: thread))
    _ = store.alignSession(thread, to: bot)
    #expect(thread.cliSessionID == "oc-sess-1")

    // Switch to Antigravity -> restores agy-sess-1, and model/effort edit preserves it.
    #expect(store.selectHarness(.agy, model: .init(model: "gemini-4-neon", effort: "medium"), in: thread))
    thread.binaryPath = "/bin/echo"
    _ = store.alignSession(thread, to: bot)
    #expect(thread.cliSessionID == "agy-sess-1")
    #expect(store.selectHarness(.agy, model: .init(model: "gemini-4-carbon", effort: "high"), in: thread))
    _ = store.alignSession(thread, to: bot)
    #expect(thread.cliSessionID == "agy-sess-1")
  }

  @Test func opencodeAndAntigravityStreamLiveIntoWorkspaceConversation() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    var ocConn: FakeConnection?
    var agyConn: FakeConnection?
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(
      context: container.mainContext,
      makeAntigravity: { _ in
        let conn = FakeConnection(name: "agy", sessionToEmit: "agy-live-1")
        agyConn = conn
        return conn
      },
      makeOpenCode: { _ in
        let conn = FakeConnection(name: "opencode", sessionToEmit: "oc-live-1")
        ocConn = conn
        return conn
      })
    defer {
      store.cancelAll()
      withExtendedLifetime(container) {}
    }

    let ocBot = try #require(store.createBot(name: "OC", runtime: .opencode, workdir: dir.path))
    let ocThread = try #require(ocBot.threads.first)
    ocThread.binaryPath = "/bin/echo"
    let agyBot = try #require(store.createBot(name: "AGY", runtime: .agy, workdir: dir.path))
    let agyThread = try #require(agyBot.threads.first)
    agyThread.binaryPath = "/bin/echo"

    let client = store.workspaceClient
    _ = client.conversation(ocThread.id)
    _ = client.conversation(agyThread.id)
    for _ in 0..<4 { await Task.yield() }

    #expect(client.apply(.send(threadID: ocThread.id, prompt: "Hello OC", attachments: [], replyTo: nil,
      preservingDraft: false)).succeeded)
    await waitUntil {
      ocConn?.lastEmit != nil && client.messages(in: ocThread.id).contains { $0.role == .assistant }
    }
    let ocAssistantID = try #require(client.messages(in: ocThread.id).first { $0.role == .assistant }?.id)
    let ocEmit = try #require(ocConn?.lastEmit)
    ocEmit(.thinking("思考中"))
    ocEmit(.text("OC 实时第一段"))
    store.flushStreamUI()
    await waitUntil {
      client.messages(in: ocThread.id).first { $0.id == ocAssistantID }?.text == "OC 实时第一段"
    }
    #expect(client.messages(in: ocThread.id).first { $0.id == ocAssistantID }?.text == "OC 实时第一段")
    ocEmit(.text(" + 第二段"))
    ocEmit(.done)
    store.flushStreamUI()
    await waitUntil {
      client.messages(in: ocThread.id).first { $0.id == ocAssistantID }?.text == "OC 实时第一段 + 第二段"
    }
    #expect(client.messages(in: ocThread.id).first { $0.id == ocAssistantID }?.text == "OC 实时第一段 + 第二段")
    #expect(ocThread.cliSessionID == "oc-live-1")

    #expect(client.apply(.send(threadID: agyThread.id, prompt: "Hello AGY", attachments: [], replyTo: nil,
      preservingDraft: false)).succeeded)
    await waitUntil {
      agyConn?.lastEmit != nil && client.messages(in: agyThread.id).contains { $0.role == .assistant }
    }
    let agyAssistantID = try #require(client.messages(in: agyThread.id).first { $0.role == .assistant }?.id)
    let agyEmit = try #require(agyConn?.lastEmit)
    agyEmit(.text("AGY 实时回复"))
    store.flushStreamUI()
    await waitUntil {
      client.messages(in: agyThread.id).first { $0.id == agyAssistantID }?.text == "AGY 实时回复"
    }
    #expect(client.messages(in: agyThread.id).first { $0.id == agyAssistantID }?.text == "AGY 实时回复")
    agyEmit(.done)
    store.flushStreamUI()
    #expect(agyThread.cliSessionID == "agy-live-1")
  }
}
