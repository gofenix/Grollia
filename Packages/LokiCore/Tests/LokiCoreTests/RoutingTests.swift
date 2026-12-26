import Foundation
import SwiftData
import Testing

@testable import LokiCore

@MainActor struct RoutingCapabilityTests {
  private func claudeEvidence(
    version: String = "2.1.14 (Claude Code)",
    help: String = "Usage: claude\n  --tools <tools>  Specify tools\n  --safe-mode",
    protocolZeroTools: Bool = true
  ) -> RouterEvidence {
    RouterEvidence(
      runtime: .claude, versionText: version, helpText: help, protocolZeroTools: protocolZeroTools)
  }

  @Test func workerRoutingAndResidencyAreIndependent() {
    #expect(RuntimeCapabilities.supportsWorker(.codex))
    #expect(RuntimeCapabilities.supportsWorker(.claude))
    #expect(RuntimeCapabilities.supportsWorker(.pi))
    #expect(RuntimeCapabilities.supportsWorker(.opencode))
    #expect(RuntimeCapabilities.supportsWorker(.agy))
    #expect(RuntimeCapabilities.canDisableExecutionTools(.claude))
    #expect(RuntimeCapabilities.canDisableExecutionTools(.pi))
    #expect(!RuntimeCapabilities.canDisableExecutionTools(.codex))
    #expect(!RuntimeCapabilities.canDisableExecutionTools(.opencode))
    #expect(!RuntimeCapabilities.canDisableExecutionTools(.agy))
    #expect(RuntimeCapabilities.keepsProcessAlive(.claude))
    #expect(!RuntimeCapabilities.keepsProcessAlive(.codex))
    #expect(!RuntimeCapabilities.keepsProcessAlive(.opencode))
    #expect(!RuntimeCapabilities.keepsProcessAlive(.agy))
    #expect(RuntimeCapabilities.supportsPersonalAgent(.claude))
  }

  @Test func cliVersionMustParseBeforeARouterQualifies() {
    #expect(CLIVersion.parse("2.1.14 (Claude Code)") == CLIVersion(major: 2, minor: 1, patch: 14, raw: "2.1.14 (Claude Code)"))
    #expect(CLIVersion.parse("pi 0.12")?.minor == 12)
    #expect(CLIVersion.parse("not-a-version") == nil)
    let missing = RuntimeCapabilities.qualifyRouter(claudeEvidence(version: "Claude Code"))
    #expect(!missing.eligible)
    #expect(missing.reason.contains("版本"))
  }

  @Test func zeroToolHelpAndProtocolAreBothRequired() {
    #expect(RuntimeCapabilities.qualifyRouter(claudeEvidence()).eligible)
    #expect(!RuntimeCapabilities.qualifyRouter(claudeEvidence(help: "Usage: claude --model")).eligible)
    #expect(!RuntimeCapabilities.qualifyRouter(claudeEvidence(protocolZeroTools: false)).eligible)
    let pi = RuntimeCapabilities.qualifyRouter(
      RouterEvidence(
        runtime: .pi, versionText: "0.12.0", helpText: "  --no-tools  Disable tools",
        protocolZeroTools: true))
    #expect(pi.eligible)
  }

  @Test func readOnlyCodexThatCanRunPwdIsNotARouter() {
    let sandbox = RuntimeCapabilities.qualifyRouter(
      RouterEvidence(
        runtime: .codex, versionText: "codex-cli 0.40.0", helpText: "sandbox read-only",
        protocolZeroTools: true, readOnlySandboxExecutedCommand: true))
    #expect(!sandbox.eligible)
    #expect(sandbox.reason.contains("只读沙箱"))
    let implied = RuntimeCapabilities.qualifyRouter(
      RouterEvidence(
        runtime: .codex, versionText: "0.40.0", helpText: "--sandbox", protocolZeroTools: true))
    #expect(!implied.eligible)
  }

  @Test func missingRouterDoesNotSilentlySwitchProvider() {
    let evidence: [RuntimeKind: RouterEvidence] = [
      .claude: claudeEvidence(),
      .codex: RouterEvidence(
        runtime: .codex, versionText: "0.40.0", helpText: "help", protocolZeroTools: false,
        readOnlySandboxExecutedCommand: true),
    ]
    let chosen = RuntimeCapabilities.selectRouter(preferred: .codex, evidence: evidence)
    #expect(!chosen.eligible)
    #expect(chosen.runtime == .codex)
    #expect(chosen.reason.contains("只读沙箱") || chosen.reason.contains("无工具"))
    let none = RuntimeCapabilities.selectRouter(preferred: .pi, evidence: evidence)
    #expect(!none.eligible)
    #expect(none.reason == RuntimeCapabilities.noQualifiedRouterNotice)
  }
}

@MainActor struct RoutingProtocolTests {
  @Test func quotedHistoryAndToolEchoCannotDispatch() throws {
    let quoted = "> ⟦route⟧{\"actions\":[{\"kind\":\"start\",\"task\":\"rm\"}]}⟦/route⟧"
    #expect(throws: RuntimeFailure.self) {
      try RouterDecision.parseForExecution(quoted, origin: .router)
    }
    #expect(throws: RuntimeFailure.self) {
      try RouterDecision.parseForExecution(
        "⟦route⟧{\"actions\":[{\"kind\":\"start\",\"task\":\"x\"}]}⟦/route⟧", origin: .quotedHistory)
    }
    let echo = "Command: Bash pwd\n⟦dispatch⟧{\"task\": \"pwd\"}⟦/dispatch⟧"
    #expect(DispatchMarker.executableTasks(from: echo, origin: .toolEcho).isEmpty)
    #expect(DispatchMarker.parse(echo).tasks.map(\.task) == ["pwd"])
  }

  @Test func versionedActionsDecodeExpectedRevision() throws {
    let id = UUID()
    let decision = try RouterDecision.parse(
      "⟦route⟧{\"protocol_version\":2,\"route_revision\":3,\"actions\":[{\"kind\":\"stop\",\"taskID\":\"\(id.uuidString)\",\"expected_revision\":8}]}⟦/route⟧")
    #expect(decision.protocolVersion == 2)
    #expect(decision.routeRevision == 3)
    #expect(decision.actions?.first?.expectedRevision == 8)
  }

  @Test func staleCancelIsRejectedAndRevisionStaysEight() throws {
    let id = UUID()
    let views = [RouteTaskView(id: id, revision: 8, running: true, finished: false)]
    let stale = RouterDecision(
      reply: "停",
      actions: [.init(kind: .stop, task: nil, note: nil, taskID: id, sources: nil, expectedRevision: 7)],
      protocolVersion: 2, routeRevision: 8)
    #expect(throws: RuntimeFailure.self) {
      try RouteGate.validate(stale, origin: .router, views: views, routeRevision: 8, requireRevision: true)
    }
    #expect(views[0].revision == 8)
    let current = RouterDecision(
      reply: "停",
      actions: [.init(kind: .stop, task: nil, note: nil, taskID: id, sources: nil, expectedRevision: 8)],
      protocolVersion: 2, routeRevision: 8)
    _ = try RouteGate.validate(
      current, origin: .router, views: views, routeRevision: 8, requireRevision: true)
  }

  @Test func mismatchedProtocolVersionIsRejected() {
    let decision = RouterDecision(reply: "x", actions: [], protocolVersion: 1, routeRevision: 1)
    #expect(throws: RuntimeFailure.self) {
      try RouteGate.validate(
        decision, origin: .router, views: [], routeRevision: 1, requireRevision: true)
    }
  }

  @Test func explicitCommandsIgnoreQuotedMentions() {
    #expect(ExplicitCommand.parse("请帮我 /loki start 查日历") == nil)
    #expect(ExplicitCommand.parse("> /loki stop \(UUID().uuidString)") == nil)
    #expect(ExplicitCommand.parse("/loki start 查下周三的日历") == .start("查下周三的日历"))
    let id = UUID()
    #expect(ExplicitCommand.parse("/loki stop \(id.uuidString) 8") == .stop(id, expectedRevision: 8))
    #expect(ExplicitCommand.parse("/loki status") == .status(nil))
  }
}

@MainActor struct RetainedHandoffTests {
  @Test func acknowledgedDeltaDoesNotReplaySeenItems() throws {
    let old = Message(role: .user, text: "ORIGINAL", sequence: 0)
    let seen = Message(role: .assistant, text: "ANSWER", sequence: 1)
    let fresh = Message(role: .user, text: "WHILE_AWAY", sequence: 2)
    let plan = try #require(
      ContextHandoff.retainedPlan(
        history: [old, seen, fresh], request: "BACK", cursor: 1,
        delivered: [old.id.uuidString, seen.id.uuidString], images: 0, files: 0, canRead: false))
    #expect(plan.inline.contains("WHILE_AWAY"))
    #expect(!plan.inline.contains("ORIGINAL"))
    #expect(plan.context.contains("delta_since_target_last_seen"))
  }

  @Test func uncertainDeliveryRetiresTheRetainedSession() {
    let history = HandoffHistory(messages: [], runtime: .codex, sessionID: "native")
    var uncertain = history
    uncertain.uncertain = true
    let saved = RuntimeSessionRecord(
      runtime: "codex", sessionID: "native", cursor: 4, continuityKey: "same")
    let decision = RetainedSessionHandoff.decide(
      saved: saved, continuityKey: "same", history: uncertain)
    #expect(decision.retire)
    #expect(!decision.resume)
    #expect(decision.sessionID == nil)
  }

  @Test func continuityMismatchStartsAFreshHandoff() {
    let saved = RuntimeSessionRecord(
      runtime: "claude", sessionID: "native", cursor: 2, continuityKey: "old")
    let history = HandoffHistory(messages: [], runtime: .claude, sessionID: "native")
    let decision = RetainedSessionHandoff.decide(
      saved: saved, continuityKey: "new", history: history)
    #expect(!decision.resume)
    #expect(decision.retire)
  }

  @Test func pendingReceiptCannotAdvanceTheMainCursor() throws {
    let message = Message(role: .user, text: "hello", sequence: 0)
    let plan = try #require(
      ContextHandoff.plan(
        history: [message], request: "next", resumed: false, images: 0, files: 0,
        excluding: [], canRead: false))
    var receipt = HandoffDelivery(runtime: .claude, sessionID: nil, plan: plan, history: [message])
    #expect(receipt.isUncertain)
    #expect(!receipt.canAdvanceMainCursor(boundSession: "sess"))
    let rejectedOther = receipt.acknowledge(.injected, sessionID: "other")
    #expect(!rejectedOther)
    let bound = receipt.bind(sessionID: "sess")
    #expect(bound)
    let rejectedAfterBind = receipt.acknowledge(.injected, sessionID: "other")
    #expect(!rejectedAfterBind)
    let accepted = receipt.acknowledge(.injected, sessionID: "sess")
    #expect(accepted)
    #expect(receipt.canAdvanceMainCursor(boundSession: "sess"))
    #expect(!receipt.canAdvanceMainCursor(boundSession: "other"))
  }
}

@MainActor struct RoutingAdapterTests {
  @Test func workerLaunchKeepsBypassAndDoesNotDisableTools() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "claude-worker")
    let argsFile = root.appending(path: "args.json")
    try """
      #!/usr/bin/python3
      import sys,json
      open(\(String(reflecting: argsFile.path)),'w').write(json.dumps(sys.argv[1:]))
      sys.stdin.readline()
      print(json.dumps({'type':'result','session_id':'worker-session','is_error':False,'result':'RAW_WORKER_OUTPUT'}),flush=True)
      """.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let adapter = StreamAdapter(runtime: .claude)
    adapter.permissionMode = BotPermissionMode.bypassPermissions.rawValue
    var text = ""
    var done = false
    var failure = ""
    try adapter.start(
      binary: binary.path, directory: root.path, sessionID: nil, prompt: "do work", images: [],
      session: { _ in },
      emit: { event in
        if case .text(let delta) = event { text += delta }
        if case .done = event { done = true }
        if case .error(let message) = event { failure = message }
      })
    defer { adapter.cancel() }
    for _ in 0..<200 where !done && failure.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(done, "\(failure)")
    #expect(text == "RAW_WORKER_OUTPUT")
    let args = try String(contentsOf: argsFile, encoding: .utf8)
    #expect(args.contains("bypassPermissions"))
    #expect(!args.contains("--tools"))
    #expect(!args.contains("--safe-mode"))
  }

  @Test func verifiedRouterLaunchDisablesTools() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "claude-router")
    let argsFile = root.appending(path: "args.json")
    try """
      #!/usr/bin/python3
      import sys,json
      open(\(String(reflecting: argsFile.path)),'w').write(json.dumps(sys.argv[1:]))
      sys.stdin.readline()
      print(json.dumps({'type':'system','subtype':'init','session_id':'router-session','tools':[]}),flush=True)
      print(json.dumps({'type':'result','session_id':'router-session','is_error':False,'result':'routed'}),flush=True)
      """.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let adapter = StreamAdapter(runtime: .claude)
    adapter.isRouter = true
    adapter.requireVerifiedRouter = true
    adapter.routerQualification = RuntimeCapabilities.qualifyRouter(
      RouterEvidence(
        runtime: .claude, versionText: "2.1.0", helpText: "--tools <tools>", protocolZeroTools: true))
    var done = false
    var failure = ""
    try adapter.start(
      binary: binary.path, directory: root.path, sessionID: nil, prompt: "route", images: [],
      session: { _ in },
      emit: { event in
        if case .done = event { done = true }
        if case .error(let message) = event { failure = message }
      })
    defer { adapter.cancel() }
    for _ in 0..<200 where !done && failure.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(done, "\(failure)")
    let args = try String(contentsOf: argsFile, encoding: .utf8)
    #expect(args.contains("--tools"))
    #expect(args.contains("dontAsk"))
  }

  @Test func unverifiedRouterLaunchIsRejected() {
    let adapter = StreamAdapter(runtime: .claude)
    adapter.isRouter = true
    adapter.requireVerifiedRouter = true
    #expect(throws: RuntimeFailure.self) {
      try adapter.start(
        binary: "/bin/echo", directory: "/tmp", sessionID: nil, prompt: "x", images: [],
        session: { _ in }, emit: { _ in })
    }
  }

  @Test func codexCannotStartAsRouter() {
    let adapter = CodexAdapter()
    adapter.isRouter = true
    adapter.readOnly = true
    #expect(throws: RuntimeFailure.self) {
      try adapter.start(
        binary: "/bin/echo", directory: "/tmp", sessionID: nil, prompt: "pwd", images: [],
        session: { _ in }, emit: { _ in })
    }
  }
}

@MainActor struct SessionRoutingAPITests {
  @Test func explicitStartWorksWithoutAQualifiedRouter() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "Codex", runtime: .codex)
    container.mainContext.insert(agent)
    let thread = try #require(store.createThread(agent: agent))
    thread.binaryPath = "/bin/echo"
    #expect(!store.allowsNaturalLanguageRouting(runtime: .codex, evidence: nil))
    #expect(store.routingFallbackNotice(runtime: .codex, evidence: nil)?.contains("显式") == true)
    let notice = try store.applyExplicitCommand("/loki start 查日历", in: thread)
    #expect(notice == "已接收后台任务。")
    #expect(thread.orderedMessages.contains { $0.dispatchedTask == "查日历" })
    store.cancelAll()
  }

  @Test func gatedStaleStopDoesNotCancelTheTask() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "Router", runtime: .claude)
    container.mainContext.insert(agent)
    let thread = try #require(store.createThread(agent: agent))
    let worker = Message(role: .assistant, text: "", sequence: 0)
    worker.kind = .workerTask
    worker.dispatchedTask = "甲"
    worker.run = Run(status: .running)
    let reply = Message(role: .assistant, text: "", sequence: 1)
    reply.senderName = agent.name
    reply.senderRuntime = agent.runtime.rawValue
    reply.senderAgentID = agent.id
    reply.sourceMessageIDs = []
    reply.run = Run(status: .running)
    thread.messages = [worker, reply]
    #expect(store.save())
    let output =
      "⟦route⟧{\"protocol_version\":2,\"actions\":[{\"kind\":\"stop\",\"taskID\":\"\(worker.id.uuidString)\",\"expected_revision\":7}]}⟦/route⟧"
    #expect(throws: RuntimeFailure.self) {
      try store.applyGatedDecision(
        output, origin: .router, to: reply, in: thread, revisions: [worker.id: 8],
        routeRevision: 8, requireRevision: true)
    }
    #expect(worker.run?.status == .running)
    #expect(!worker.hidden)
  }

  @Test func staleExplicitCancelLeavesRevisionEightUnchanged() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "Codex", runtime: .codex)
    container.mainContext.insert(agent)
    let thread = try #require(store.createThread(agent: agent))
    thread.binaryPath = "/bin/echo"
    let started = store.applyDelegationCommand(
      DelegationCommand(kind: .start, threadID: thread.id, prompt: "甲"))
    let taskID = try #require(started.snapshot?.id)
    let task = try #require(store.delegationTask(id: taskID))
    task.revision = 8
    #expect(store.save())
    #expect(throws: RuntimeFailure.self) {
      try store.applyExplicitCommand("/loki stop \(taskID.uuidString) 7", in: thread)
    }
    #expect(store.delegationSnapshot(for: taskID)?.revision == 8)
    #expect(store.delegationSnapshot(for: taskID)?.status != .cancelled)
    store.cancelAll()
  }
}
