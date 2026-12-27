import Foundation
import Testing
@testable import LokiCore

@Suite @MainActor struct AntigravityAdapterTests {
  private typealias ACP = AntigravityACPProtocol
  private typealias Object = [String: Any]

  @Test func modesAndLaunchEnvironment() {
    let modes = ["default", "accept-edits", "auto", "plan"]
    for mode in BotPermissionMode.allCases {
      let bypass = mode == .bypassPermissions
      let args = ["acp", "--stdio"] + (bypass ? ["--dangerously-skip-permissions"] : [])
      #expect(ACP.arguments(permissionMode: mode.rawValue, readOnly: false) == args)
      #expect(ACP.arguments(permissionMode: mode.rawValue, readOnly: true) == ["acp", "--stdio"])
      let target = mode == .plan ? "plan" : mode == .acceptEdits ? "accept-edits" : "default"
      #expect(ACP.sessionMode(permissionMode: mode.rawValue, readOnly: false, availableModes: modes) == target)
      #expect(ACP.sessionMode(permissionMode: mode.rawValue, readOnly: true, availableModes: modes) == "plan")
      #expect(ACP.sessionMode(permissionMode: mode.rawValue, readOnly: false, availableModes: ["auto"]) == nil)
    }
    #expect(ACP.sessionMode(permissionMode: "acceptEdits", readOnly: false, availableModes: ["auto_edit"]) == "auto_edit")
    let env = ["T3": "a", "T3_CODE": "b", "AGY_PROFILE": "c", "ANTIGRAVITY_CSRF": "d", "PATH": "p", "HOME": "h"]
    #expect(ACP.cleanEnvironment(env) == ["PATH": "p", "HOME": "h"])
    for key in ["T3_CODE", "ANTIGRAVITY_PROFILE", "AGY_HOME"] {
      #expect(ACP.cleanEnvironment([key: "x", "GEMINI_HOME": "/custom"]).isEmpty)
    }
    #expect(ACP.cleanEnvironment(["GEMINI_HOME": "/home/.t3/profile"]).isEmpty)
    #expect(ACP.cleanEnvironment(["GEMINI_HOME": "/custom"])["GEMINI_HOME"] == "/custom")
    #expect(ACP.isAuthError(code: -32000, message: ""))
    for phrase in ["Sign in", "Unauthenticated", "not logged in", "Login", "AUTH required", "OAuth", "Unauthorized"] {
      #expect(ACP.isAuthError(code: nil, message: phrase))
    }
    #expect(!ACP.isAuthError(code: -32602, message: "author not found"))
  }

  @Test func instructionsAndImages() throws {
    #expect(ACP.sessionMeta(instructions: "Hello", supportsSystemPromptAppend: false) == nil)
    #expect(ACP.sessionMeta(instructions: " \n ", supportsSystemPromptAppend: true) == nil)
    let meta = ACP.sessionMeta(instructions: "\n Hi \t", supportsSystemPromptAppend: true)
    #expect(meta?["antigravity"] as? [String: [String: String]] == ["systemPrompt": ["append": "Hi"]])
    let image = AttachmentStore.Image(mediaType: "image/png", data: Data([1, 2, 3]))
    #expect(throws: RuntimeFailure.self) { try ACP.promptBlocks(prompt: "", images: [image], supportsImage: false) }
    let blocks = try ACP.promptBlocks(prompt: "", images: [image], supportsImage: true)
    #expect(blocks as? [[String: String]] == [["type": "image", "mimeType": "image/png", "data": "AQID"]])
    let empty = try ACP.promptBlocks(prompt: "", images: [], supportsImage: false)
    #expect(empty as? [[String: String]] == [["type": "text", "text": ""]])
  }

  @Test func catalog164KeepsOrchestratorsSeparate() throws {
    // Catalog fields from agy 1.6.4 session/new, in server order.
    let json = #"""
      {"configOptions":[
        {"id":"model","type":"select","category":"model","currentValue":"gemini-4-neon","options":[
          {"value":"gemini-4-neon","name":"Gemini Neon"},
          {"value":"gemini-4-carbon","name":"Gemini Carbon"},
          {"value":"gemini-helium","name":"Gemini Helium"},
          {"value":"gemini-4-hydrogen","name":"Gemini Hydrogen"},
          {"value":"gemini-pro-orchestrator-neon","name":"Orchestrator (Neon)"},
          {"value":"gemini-pro-orchestrator","name":"Orchestrator (Carbon)"},
          {"value":"claude-opus-5-5","name":"Claude Opus 5.5"},
          {"value":"claude-sonnet-5-5","name":"Claude Sonnet 5.5"}]},
        {"id":"thought_level","type":"select","category":"thought_level","currentValue":"high","options":[
          {"value":"low","name":"Low"},{"value":"medium","name":"Medium"},
          {"value":"high","name":"High"},{"value":"xhigh","name":"Extra"}]}
      ],"models":{"currentModelId":"gemini-4-neon-high","availableModels":[
        {"modelId":"gemini-4-neon-high","name":"Gemini Neon (High)"},
        {"modelId":"gemini-4-neon-xhigh","name":"Gemini Neon (XHigh)"},
        {"modelId":"gemini-4-neon-medium","name":"Gemini Neon (Medium)"},
        {"modelId":"gemini-4-neon-low","name":"Gemini Neon (Low)"},
        {"modelId":"gemini-4-carbon-medium","name":"Gemini Carbon (Medium)"},
        {"modelId":"gemini-4-carbon-high","name":"Gemini Carbon (High)"},
        {"modelId":"gemini-4-carbon-low","name":"Gemini Carbon (Low)"},
        {"modelId":"gemini-helium-high","name":"Gemini Helium (High)"},
        {"modelId":"gemini-helium-xhigh","name":"Gemini Helium (XHigh)"},
        {"modelId":"gemini-helium-medium","name":"Gemini Helium (Medium)"},
        {"modelId":"gemini-helium-low","name":"Gemini Helium (Low)"},
        {"modelId":"gemini-4-hydrogen-high","name":"Gemini Hydrogen (High)"},
        {"modelId":"gemini-4-hydrogen-xhigh","name":"Gemini Hydrogen (XHigh)"},
        {"modelId":"gemini-4-hydrogen-medium","name":"Gemini Hydrogen (Medium)"},
        {"modelId":"gemini-4-hydrogen-low","name":"Gemini Hydrogen (Low)"},
        {"modelId":"gemini-pro-orchestrator-neon","name":"Orchestrator (Neon)"},
        {"modelId":"gemini-pro-orchestrator","name":"Orchestrator (Carbon)"},
        {"modelId":"claude-opus-5-5-low","name":"Claude Opus 5.5 (Low)"},
        {"modelId":"claude-opus-5-5-medium","name":"Claude Opus 5.5 (Medium)"},
        {"modelId":"claude-opus-5-5-high","name":"Claude Opus 5.5 (High)"},
        {"modelId":"claude-sonnet-5-5-low","name":"Claude Sonnet 5.5 (Low)"},
        {"modelId":"claude-sonnet-5-5-medium","name":"Claude Sonnet 5.5 (Medium)"},
        {"modelId":"claude-sonnet-5-5-high","name":"Claude Sonnet 5.5 (High)"}]}}
      """#
    let result = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? Object)
    let catalog = ACP.parseCatalog(sessionResult: result)
    let standard = ["low", "medium", "high"]
    let extra = standard + ["xhigh"]
    #expect(catalog.map(\.efforts) == [extra, standard, extra, extra, [], [], standard, standard])
    #expect(catalog.filter(\.isDefault).map(\.id) == ["gemini-4-neon"])
    #expect(catalog.filter { $0.efforts.isEmpty }.map(\.id) ==
      ["gemini-pro-orchestrator-neon", "gemini-pro-orchestrator"])
  }

  @Test func groupedOptionsDeduplicationAndThoughtFallback() throws {
    let json = #"""
      {"configOptions":[
        {"id":"model","type":"select","currentValue":"gemini-4-neon","options":[
          {"group":"Gemini","options":[
            {"value":"gemini-4-neon","name":"Gemini 4 Neon"},
            {"value":"gemini-pro-orchestrator-neon","name":"Pro Orchestrator Neon"}]},
          {"value":"gemini-pro-orchestrator","name":"Pro Orchestrator"},
          {"value":"gemini-4-neon","name":"Duplicate"}]},
        {"id":"level","category":"thought_level","type":"select","options":[{"value":"minimal"},{"value":"max"}]}
      ],"models":{"currentModelId":"gemini-4-neon-high","availableModels":[
        {"modelId":"gemini-4-neon-high","name":"Gemini 4 Neon High"},
        {"modelId":"gemini-pro-orchestrator-neon","name":"Pro Orchestrator Neon"},
        {"modelId":"gemini-4-neon-low","name":"Gemini 4 Neon Low"},
        {"modelId":"gemini-4-neon-xhigh","name":"Gemini 4 Neon Extra High"},
        {"modelId":"gemini-pro-orchestrator","name":"Pro Orchestrator"}]}}
      """#
    var result = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? Object)
    let catalog = ACP.parseCatalog(sessionResult: result)
    #expect(catalog.map(\.id) == ["gemini-4-neon", "gemini-pro-orchestrator-neon", "gemini-pro-orchestrator"])
    #expect(catalog.first?.name == "Gemini 4 Neon")
    #expect(catalog.map(\.isDefault) == [true, false, false])
    #expect(catalog.map(\.efforts) == [["low", "high", "xhigh"], [], []])
    var options = try #require(result["configOptions"] as? [Object])
    options[0]["currentValue"] = "gemini-pro-orchestrator-neon"
    result["configOptions"] = options
    #expect(ACP.parseCatalog(sessionResult: result).map(\.efforts) == catalog.map(\.efforts))
    result["models"] = nil
    #expect(ACP.parseCatalog(sessionResult: result).map(\.efforts) == [[], ["minimal", "max"], []])
  }

  @Test func legacyModels() {
    let models: Object = ["currentModelId": "b-medium", "availableModels": [
      ["modelId": "a"], ["modelId": "b-max"], ["modelId": "a"], ["modelId": "b-medium"], ["modelId": "c-other"],
    ]]
    let catalog = ACP.parseCatalog(sessionResult: ["models": models])
    #expect(catalog.map(\.id) == ["a", "b", "c-other"])
    #expect(catalog.map(\.efforts) == [[], ["medium", "max"], []])
    #expect(catalog.map(\.isDefault) == [false, true, false])
  }

  @Test func updatesPreserveRawTextAndTrackOnlyParentTools() throws {
    let parent = UUID().uuidString
    var times: [String: ContinuousClock.Instant] = [:]
    var names: [String: String] = [:]
    func events(_ update: Object, session: String? = nil) -> [RuntimeEvent] {
      ACP.parseSessionUpdate(["sessionId": session ?? parent, "update": update], expectedSessionID: parent,
        toolStartTimes: &times, toolNames: &names)
    }
    let text: Object = ["sessionUpdate": "agent_message_chunk", "content": "  raw\n"]
    #expect(events(text, session: "other").isEmpty)
    guard case .text("  raw\n") = events(text).first else { Issue.record("Lost text"); return }
    let block = ["type": "text", "text": "  \n"]
    guard case .thinking("  \n") = events(["sessionUpdate": "agent_thought_chunk", "content": block]).first
    else { Issue.record("Lost thought"); return }
    for kind in ["agent_thought", "agent_message"] {
      #expect(events(["sessionUpdate": kind, "content": [block, ["type": "image"], block]]).count == 2)
    }
    #expect(events(["sessionUpdate": "agent_message_chunk", "content": ""]).isEmpty)
    var call: Object = ["sessionUpdate": "tool_call", "toolCallId": UUID().uuidString + ":child",
      "title": "Run", "rawInput": ["CommandLine": "exit 2"]]
    #expect(events(call).isEmpty)
    #expect(times.isEmpty)
    let id = parent.lowercased() + ":run"
    call["toolCallId"] = id
    guard case .toolUse(let received, "Run", "exit 2") = events(call).first else { Issue.record("Missing tool"); return }
    #expect(received == id && names[id] == "Run")
    var update: Object = ["sessionUpdate": "tool_call_update", "toolCallId": id, "status": "in_progress"]
    #expect(events(update).isEmpty)
    times[id] = ContinuousClock.now.advanced(by: .seconds(-2))
    update["status"] = "completed"
    update["rawOutput"] = ["combined_output": "error\n", "exit_code": 2] as Object
    guard case .toolResult(_, "error\n", .failure, let duration) = events(update).first
    else { Issue.record("Nonzero exit was lost"); return }
    #expect(try #require(duration) >= 2)
    #expect(times.isEmpty && names.isEmpty)
    update["status"] = "pending"
    #expect(events(update).count == 1)
    #expect(events(update).isEmpty)
    update["status"] = "completed"
    update["rawOutput"] = ["exitCode": false]
    update["content"] = [["type": "content", "content": block] as Object]
    guard case .toolResult(_, "  \n", .success, _) = events(update).first else { Issue.record("Missing content"); return }
    let usage: Object = ["sessionUpdate": "usage_update", "used": 18, "size": 90,
      "_meta": ["input_tokens": 10, "cachedInputTokens": 4, "output_tokens": 8]]
    guard case .usage(let value) = events(usage).first else { Issue.record("Missing usage"); return }
    #expect(value == ContextWindowUsage(usedTokens: 18, maxTokens: 90, inputTokens: 10, cachedInputTokens: 4, outputTokens: 8))
    for invalid in [true, -1, 1.5] as [Any] {
      #expect(events(["sessionUpdate": "usage_update", "used": invalid]).isEmpty)
    }
  }

  @Test func workspaceJailAndLineBounds() throws {
    let fixture = try Fixture()
    let root = fixture.root
    let file = root.appending(path: "file")
    try "first\n第二行\nthird\n".write(to: file, atomically: false, encoding: .utf8)
    func read(_ request: Object) -> (content: String?, errorCode: Int?, errorMessage: String?) {
      ACP.readWorkspaceTextFile(request: request, workspaceRoot: root.path)
    }
    #expect(read(["path": file.path]).content == "first\n第二行\nthird\n")
    #expect(read(["path": "file", "line": 2, "limit": 1]).content == "第二行")
    #expect(read(["path": "file", "line": Int.max, "limit": Int.max]).content == "")
    #expect(read(["path": "file", "line": true]).errorCode == -32602)
    #expect(read(["path": "file", "limit": -1]).errorCode == -32602)
    let sibling = root.deletingLastPathComponent().appending(path: "repo2")
    try "private".write(to: sibling, atomically: false, encoding: .utf8)
    try FileManager.default.createSymbolicLink(at: root.appending(path: "escape"), withDestinationURL: sibling)
    for path in [sibling.path, "escape", "../repo2", "/etc/hosts", ".", "file\0"] {
      #expect(read(["path": path]).errorCode == -32602)
    }
    for data in [Data([0xff]), Data([65, 0]), Data(repeating: 32, count: 8 * 1024 * 1024 + 1)] {
      try data.write(to: file)
      #expect(read(["path": "file"]).errorCode == -32602)
    }
    try Data().write(to: file)
    #expect(read(["path": "file"]).content == "")
  }

  private final class Fixture {
    let root: URL
    var binary: String { root.appending(path: "agy").path }
    var marker: Bool { FileManager.default.fileExists(atPath: root.appending(path: "verified").path) }

    init(_ scenario: String = "") throws {
      root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "repo")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try (Self.script + "\n" + scenario + "\n").write(toFile: binary, atomically: false, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary)
    }

    deinit { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

    static let script = #"""
      #!/usr/bin/env python3
      import json, os, sys, time

      assert not any(k.startswith(('T3', 'ANTIGRAVITY_', 'AGY_')) for k in os.environ)
      assert sys.argv[1:3] == ['acp', '--stdio']
      def receive():
          frame = json.loads(sys.stdin.readline())
          assert frame['jsonrpc'] == '2.0'
          return frame
      last = 0
      def request(method):
          global last
          frame = receive()
          assert frame['method'] == method and type(frame['id']) == int and frame['id'] > last
          last = frame['id']
          return frame['params']
      def send(**frame):
          print(json.dumps(dict(jsonrpc='2.0', **frame)), flush=True)
      def result(**values):
          send(id=last, result=values)
      def error(code, message):
          send(id=last, error=dict(code=code, message=message))
      def verify():
          open('verified', 'w').close()
      def initialize(probe=False, version='1.6.4'):
          p = request('initialize')
          assert last == 1 and p == dict(protocolVersion=1, clientInfo=dict(name='loki',version='0.2.0'),
              clientCapabilities=dict(fs=dict(readTextFile=not probe,writeTextFile=False),terminal=False))
          if probe: assert len(sys.argv) == 3
          send(id=True, error=dict(code=-1, message='bad id'))
          result(agentInfo=dict(version=version), agentCapabilities=dict(promptCapabilities=dict(image=True),
              _meta=dict(antigravity=dict(systemPrompt=dict(append=True)))))
      def session(method='session/new'):
          p = request(method)
          assert os.path.realpath(p['cwd']) == os.getcwd() and p['mcpServers'] == []
          if method == 'session/new': assert 'sessionId' not in p
          else: assert p['sessionId'] == 'sid'
          return p
      def start(version='1.6.4'):
          initialize(version=version)
          session()
          result(sessionId='sid')
          prompt()
      def prompt():
          p = request('session/prompt')
          assert p == dict(sessionId='sid',prompt=[dict(type='text',text='hello')])
      def update(event, **kwargs):
          send(method='session/update', params=dict(sessionId='sid',update=dict(sessionUpdate=event,**kwargs)))
      def permission(i, kinds=('allow_always','reject_once','allow_once')):
          opts = [dict(optionId='id-'+k,kind=k,name=k) for k in kinds]
          send(id=i,method='session/request_permission',params=dict(sessionId='sid',options=opts,toolCall=dict(title='Run')))
      def check(i, choice):
          r = receive()
          assert r['id'] == i and type(r['id']) == type(i)
          expected = dict(outcome='selected',optionId='id-'+choice) if choice else dict(outcome='cancelled')
          assert r['result'] == dict(outcome=expected)
      """#
  }

  private func waitFor(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(6))
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(condition())
  }

  @Test func catalogProbeSuccessAndClose() async throws {
    let fixture = try Fixture(#"""
      initialize(probe=True)
      session()
      assert last == 2
      result(sessionId='catalog',models=dict(currentModelId='a-low',availableModels=[dict(modelId='a-low',name='A')]))
      assert request('session/close') == dict(sessionId='catalog') and last == 3
      verify()
      """#)
    let probe = AntigravityCatalogProbe()
    probe.environment["AGY_PRIVATE"] = "fixture"
    var results: [Result<([RuntimeModel], String), Error>] = []
    try probe.start(binary: fixture.binary, directory: fixture.root.path) { results.append($0) }
    try await waitFor { !results.isEmpty }
    let (models, message) = try results[0].get()
    #expect(models.map(\.id) == ["a"])
    #expect(message == "Antigravity 1.6.4 · 1 个模型可用（登录由 agy 管理）。")
    try await waitFor { fixture.marker }
    probe.cancel()
    #expect(results.count == 1)
  }

  @Test(arguments: [true, false])
  func catalogRespawnsOnceAfterTwoEmptySessions(recovers: Bool) async throws {
    let fixture = try Fixture(#"""
      initialize(probe=True)
      fresh = os.path.exists('retried')
      with open('starts', 'a') as log:
          log.write('start\n')
      session()
      assert last == 2
      if fresh and \#(recovers ? "True" : "False"):
          result(sessionId='ready', models=dict(availableModels=[dict(modelId='a-low',name='A')]))
      else:
          result(sessionId='empty')
          assert request('session/close') == dict(sessionId='empty') and last == 3
          session()
          assert last == 4
          open('retried', 'w').close()
          result(sessionId='empty-again')
      sys.stdin.read()
      """#)
    let probe = AntigravityCatalogProbe()
    var results: [Result<([RuntimeModel], String), Error>] = []
    try probe.start(binary: fixture.binary, directory: fixture.root.path) { results.append($0) }
    try await waitFor { !results.isEmpty }
    let starts = try String(contentsOf: fixture.root.appending(path: "starts"), encoding: .utf8)
    #expect(starts == "start\nstart\n")
    if recovers {
      let (models, _) = try results[0].get()
      #expect(models.map(\.id) == ["a"])
    } else {
      guard case .failure(let error) = results[0] else { Issue.record("Expected failure"); return }
      #expect(error.localizedDescription == "Antigravity 暂未返回可用模型列表，请稍后点击刷新重试。")
    }
    #expect(results.count == 1)
  }

  @Test func catalogAuthAndCancellation() async throws {
    for cancel in [false, true] {
      let scenario = cancel ? "verify()\ntime.sleep(10)" : "error(-32000,'CSRF token=private')"
      let fixture = try Fixture("initialize(probe=True)\nsession()\n" + scenario)
      let probe = AntigravityCatalogProbe()
      var results: [Result<([RuntimeModel], String), Error>] = []
      try probe.start(binary: fixture.binary, directory: fixture.root.path) { results.append($0) }
      if cancel {
        try await waitFor { fixture.marker }
        probe.cancel()
        probe.cancel()
      }
      try await waitFor { !results.isEmpty }
      guard case .failure(let failure) = results.first else { Issue.record("Expected failure"); return }
      let expected = cancel ? "已取消读取模型目录。" : "Antigravity 尚未登录。请在终端运行 agy login 登录后刷新。"
      #expect(failure.localizedDescription == expected)
      try await Task.sleep(for: .milliseconds(50))
      #expect(results.count == 1)
    }
  }

  @MainActor private final class Run {
    let adapter: AntigravityAdapter
    let fixture: Fixture
    var events: [RuntimeEvent] = []
    var sessions: [String] = []
    var exits = 0

    init(_ scenario: String, instructions: String = "") throws {
      fixture = try Fixture(scenario)
      adapter = AntigravityAdapter(instructions: instructions)
      adapter.environment["T3_PROFILE"] = "fixture"
      adapter.environment["ANTIGRAVITY_CSRF_TOKEN"] = "fixture"
      adapter.onProcessExit = { [weak self] in self?.exits += 1 }
    }

    func start(sessionID: String? = nil, images: [AttachmentStore.Image] = []) throws {
      try adapter.start(binary: fixture.binary, directory: fixture.root.path, sessionID: sessionID, prompt: "hello",
        images: images, session: { [weak self] in self?.sessions.append($0) },
        emit: { [weak self] in self?.events.append($0) })
      #expect(adapter.awaitingConfirmedExit)
    }

    func expectDone() {
      #expect(sessions == ["sid"])
      #expect(!adapter.awaitingConfirmedExit)
      #expect(!adapter.acceptsSteering)
      #expect(adapter.permissions.isEmpty)
      #expect(exits == 1)
      guard case .done = events.last else { Issue.record("Missing done event, got \(events)"); return }
    }
  }

  @Test(arguments: [false, true])
  func configuredSessionStreamsImageAndEvents(rejectEffort: Bool) async throws {
    let run = try Run(#"""
      assert sys.argv[3:] == ['--dangerously-skip-permissions']
      initialize()
      assert session()['_meta'] == dict(antigravity=dict(systemPrompt=dict(append='system')))
      result(sessionId='sid',modes=dict(currentModeId='plan',availableModes=[dict(id='default'),dict(id='plan')]),
          configOptions=[dict(id='model',type='select',currentValue='old',options=[dict(value='new')])])
      assert request('session/set_mode') == dict(sessionId='sid',modeId='default')
      result()
      assert request('session/set_config_option') == dict(sessionId='sid',configId='model',value='new')
      result(configOptions=[dict(id='thought_level',type='select',currentValue='low',options=[dict(value='high')])])
      assert request('session/set_config_option') == dict(sessionId='sid',configId='thought_level',value='high')
      \#(rejectEffort ? "error(-32602,'invalid effort')" : "result()")
      assert request('session/prompt') == dict(sessionId='sid',prompt=[dict(type='text',text='hello'),
          dict(type='image',data='AQID',mimeType='image/png')])
      update('agent_thought_chunk',content='thinking')
      update('agent_message_chunk',content=dict(type='text',text=' raw\n'))
      update('tool_call',toolCallId='t',kind='read',rawInput=dict(Path='file'))
      update('tool_call_update',toolCallId='t',status='completed',rawOutput=dict(exitCode=0,output='OK'))
      update('usage_update',used=10,size=20)
      result(stopReason='end_turn')
      """#, instructions: " system ")
    run.adapter.model = "new"
    run.adapter.effort = "high"
    try run.start(images: [.init(mediaType: "image/png", data: Data([1, 2, 3]))])
    try await waitFor { run.exits == 1 }
    run.expectDone()
    try #require(run.events.count == 6)
    guard case .thinking("thinking") = run.events[0], case .text(" raw\n") = run.events[1],
      case .toolUse("t", "read", "file") = run.events[2],
      case .toolResult("t", "OK", .success, .some) = run.events[3],
      case .usage(let usage) = run.events[4] else { Issue.record("Unexpected events"); return }
    #expect(usage == ContextWindowUsage(usedTokens: 10, maxTokens: 20))
  }

  @Test(arguments: [false, true])
  func resumeOrLoad(fallback: Bool) async throws {
    let run = try Run(#"""
      initialize()
      p = session('session/resume')
      \#(fallback ? "error(-32601,'not supported')\nassert session('session/load') == p" : "")
      result()
      prompt()
      result(stopReason='max_tokens')
      """#)
    try run.start(sessionID: "sid")
    try await waitFor { run.exits == 1 }
    run.expectDone()
  }

  @Test func failedResumeDoesNotStartFreshOrExposeSecrets() async throws {
    for sensitive in [false, true] {
      let reason = sensitive ? "invalid CSRF token=private" : "Session expired"
      let run = try Run("initialize()\nsession('session/resume')\nerror(-32602,'\(reason)')\ntime.sleep(1)")
      try run.start(sessionID: "sid")
      try await waitFor { run.exits == 1 }
      #expect(run.sessions.isEmpty)
      guard case .error(let message) = run.events.first else { Issue.record("Expected resume error"); return }
      #expect(sensitive ? !message.contains("private") : message == reason)
    }
  }

  @Test func bypassAndWorkspaceRequests() async throws {
    let run = try Run(#"""
      start()
      permission(10)
      check(10,'allow_once')
      permission('fallback',['allow_always'])
      check('fallback','allow_always')
      permission('none',['reject_once'])
      check('none',None)
      send(id='read',method='fs/read_text_file',params=dict(path='agy',line=1,limit=1))
      r = receive()
      assert r['id'] == 'read' and r['result']['content'] == '#!/usr/bin/env python3'
      send(id=43,method='fs/read_text_file',params=dict(path='/etc/hosts'))
      r = receive()
      assert r['id'] == 43 and r['error']['code'] == -32602
      send(id='other',method='fs/write_text_file',params={})
      assert receive()['error']['code'] == -32601
      result(stopReason='end_turn')
      """#)
    try run.start()
    try await waitFor { run.exits == 1 }
    run.expectDone()
  }

  @Test func manualDecisionsMatchRequestOccurrence() async throws {
    let run = try Run(#"""
      start()
      permission('7')
      permission(7)
      check(7,'allow_once')
      check('7','reject_once')
      result(stopReason='end_turn')
      """#)
    run.adapter.permissionMode = "default"
    try run.start()
    try await waitFor { run.adapter.permissions.count == 2 }
    let pending = run.adapter.permissions
    #expect(pending.map(\.requestID) == [.string("7"), .integer(7)])
    run.adapter.answer(pending[1], approve: true)
    run.adapter.answer(pending[1], approve: false)
    run.adapter.answer(pending[0], approve: false)
    try await waitFor { run.exits == 1 }
    run.expectDone()
  }

  @Test(arguments: [false, true])
  func automaticRejection(readOnly: Bool) async throws {
    let run = try Run(#"""
      assert len(sys.argv) == 3
      start()
      permission('deny')
      check('deny','reject_once')
      permission(42,['allow_once'])
      check(42,None)
      result(stopReason='end_turn')
      """#)
    run.adapter.readOnly = readOnly
    if !readOnly { run.adapter.permissionMode = "dontAsk" }
    try run.start()
    try await waitFor { run.exits == 1 }
    run.expectDone()
  }

  @Test func cancellationNotifiesServerAndReapsProcess() async throws {
    let run = try Run(#"""
      start('1.4.9')
      permission(8)
      assert receive() == dict(jsonrpc='2.0',method='session/cancel',params=dict(sessionId='sid'))
      check(8,None)
      verify()
      time.sleep(10)
      """#)
    run.adapter.permissionMode = "default"
    try run.start()
    try await waitFor { !run.adapter.permissions.isEmpty }
    #expect(!run.adapter.acceptsSteering)
    run.adapter.cancel()
    run.adapter.cancel()
    #expect(run.adapter.permissions.isEmpty)
    #expect(run.adapter.awaitingConfirmedExit)
    try await waitFor { run.exits == 1 }
    #expect(run.fixture.marker)
    #expect(!run.adapter.awaitingConfirmedExit)
    #expect(run.events.isEmpty)
  }

  @Test(arguments: [true, false])
  func coldSessionRetriesOnlyOnce(recovers: Bool) async throws {
    let run = try Run(#"""
      initialize()
      session()
      if not os.path.exists('cold'):
          open('cold','w').close()
          result(sessionId='discarded',configOptions=[])
          time.sleep(5)
      elif \#(recovers ? "True" : "False"):
          result(sessionId='sid',configOptions=[dict(id='model',type='select',currentValue='old')])
          assert request('session/set_config_option') == dict(sessionId='sid',configId='model',value='new')
          result(configOptions=[dict(id='thought_level',type='select',currentValue='low',options=[dict(value='high')])])
          assert request('session/set_config_option') == dict(sessionId='sid',configId='thought_level',value='high')
          result()
          assert request('session/prompt')['prompt'] == [dict(type='text',text='hello'),
              dict(type='image',data='AQID',mimeType='image/png')]
          verify()
          result(stopReason='end_turn')
      else:
          assert not os.path.exists('verified')
          verify()
          result(sessionId='sid',configOptions=[])
          assert not sys.stdin.readline()
      """#)
    run.adapter.model = "new"
    run.adapter.effort = "high"
    try run.start(images: [.init(mediaType: "image/png", data: Data([1, 2, 3]))])
    try await waitFor { run.exits == 1 }
    #expect(run.fixture.marker)
    #expect(run.events.count == 1)
    if recovers { run.expectDone() }
    else {
      #expect(run.sessions.isEmpty)
      guard case .error(let message) = run.events.last else { Issue.record("Expected model error"); return }
      #expect(message == "Antigravity 未返回可选模型列表，无法切换到指定模型（new），请重试。")
    }
  }

  @Test(arguments: ["end_turn", "cancelled", "refusal", "error", "latest-first"])
  func steerUsesActiveSessionAndNewEmitter(older: String) async throws {
    let run = try Run(#"""
      start('1.5.0')
      old = last
      assert request('session/prompt') == dict(sessionId='sid',prompt=[dict(type='text',text='more')])
      reason = '\#(older)'
      if reason == 'error': send(id=old,error=dict(code=-32800,message='cancelled'))
      elif reason == 'latest-first': result(stopReason='end_turn')
      else: send(id=old,result=dict(stopReason=reason))
      update('agent_message_chunk',content='steered')
      if reason == 'latest-first': send(id=old,result=dict(stopReason='refusal'))
      else: result(stopReason='end_turn')
      """#)
    try run.start()
    try await waitFor { run.adapter.acceptsSteering }
    var events: [RuntimeEvent] = []
    try run.adapter.steer("more") { events.append($0) }
    try await waitFor { run.exits == 1 }
    #expect(run.events.isEmpty)
    #expect(events.count == 2)
    guard case .text("steered") = events.first, case .done = events.last else { Issue.record("Steer failed"); return }
  }

  @Test func rejectsBooleanPermissionIDWithoutApproval() async throws {
    let run = try Run("start()\npermission(True)\ntime.sleep(10)")
    try run.start()
    try await waitFor { run.exits == 1 }
    guard case .error(let message) = run.events.first else { Issue.record("Expected invalid id error"); return }
    #expect(message.contains("ID 无效"))
    #expect(run.adapter.permissions.isEmpty)
  }

  @Test func serverCancellationAndRefusal() async throws {
    for reason in ["cancelled", "refusal"] {
      let run = try Run("start()\nresult(stopReason='\(reason)')\ntime.sleep(10)")
      try run.start()
      try await waitFor { run.exits == 1 }
      #expect(!run.adapter.acceptsSteering)
      if reason == "cancelled" { #expect(run.events.isEmpty) }
      else if case .error = run.events.first { #expect(run.events.count == 1) }
      else { Issue.record("Missing refusal") }
    }
  }
}

extension AntigravityAdapterTests {
  @Test(arguments: ["cancel", "timeout", "exit", "error"])
  func residentTurns(end: String) async throws {
    let run = try Run(#"""
      initialize()
      with open('log','a') as f: print('init',os.getpid(),file=f)
      session()
      def options(model, effort):
          return [dict(id='model',type='select',currentValue=model,options=[dict(value='a'),dict(value='b')]),
                  dict(id='thought_level',type='select',currentValue=effort,options=[dict(value='low'),dict(value='high')])]
      result(sessionId='sid',configOptions=options('a','low'))
      for i in range(1,4):
          if i==1 or i==3:
              model,effort=('b','high') if i==1 else ('a','low')
              assert request('session/set_config_option')==dict(sessionId='sid',configId='model',value=model)
              result(configOptions=options(model,'low' if i==1 else 'high'))
              assert request('session/set_config_option')==dict(sessionId='sid',configId='thought_level',value=effort)
              result(configOptions=options(model,effort))
          p=request('session/prompt')
          assert p==dict(sessionId='sid',prompt=[dict(type='text',text='hello' if i==1 else str(i))])
          with open('log','a') as f: print('turn',os.getpid(),file=f)
          result(stopReason='end_turn')
      if '\#(end)'=='exit': sys.exit(2)
      if '\#(end)'=='error':
          request('session/prompt')
          error(-1,'fixture failure')
      sys.stdin.read()
      """#, instructions: "rules")
    let adapter = run.adapter
    defer { adapter.cancel() }
    adapter.keepsProcessAlive = true
    adapter.model = "b"
    adapter.effort = "high"
    try run.start()
    try await waitFor { !adapter.isRunningTurn }
    checkResidentConfig(binary: run.fixture.binary, directory: run.fixture.root.path,
      permission: adapter.permissionMode, matches: adapter.matchesResidentConfig)
    var done: [Int] = []
    var errors: [Int] = []
    for turn in 2...3 {
      if turn == 3 && end == "timeout" { adapter.idleTimeout = .milliseconds(150) }
      try adapter.beginTurn(prompt: String(turn), images: [], model: turn == 2 ? "b" : "a",
        effort: turn == 2 ? "high" : "low") {
        if case .done = $0 { done.append(turn) }
        if case .error = $0 { errors.append(turn) }
      }
      #expect(adapter.isRunningTurn && !adapter.canReuseForNextTurn)
      try await waitFor { !adapter.isRunningTurn }
      try #require(done.last == turn)
    }
    let log = try String(contentsOf: run.fixture.root.appending(path: "log"), encoding: .utf8)
    let lines = log.split(separator: "\n").map { $0.split(separator: " ") }
    #expect(lines.map { $0.first } == ["init", "turn", "turn", "turn"])
    #expect(Set(lines.compactMap { $0.last }).count == 1)
    if end == "cancel" { adapter.cancel() }
    if end == "error" {
      try adapter.beginTurn(prompt: "fail", images: [], model: "a", effort: "low") {
        if case .error = $0 { errors.append(4) }
      }
    }
    try await waitFor { run.exits == 1 }
    #expect(run.events.count == 1)
    run.expectDone()
    #expect(done == [2, 3])
    #expect(errors == (end == "error" ? [4] : []))
    #expect(!adapter.isRunningTurn && !adapter.canReuseForNextTurn)
  }
}
