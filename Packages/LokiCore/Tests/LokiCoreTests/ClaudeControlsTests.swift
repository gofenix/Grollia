import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor struct ClaudeControlsTests {
  static let help = """
    --model <model> Model for current session (e.g. 'fable', 'opus', or 'sonnet')
    --effort <level> Effort level (low, medium, high, xhigh, max)
    --permission-mode <mode> Permission mode
  """
  @Test func onlyPublicHelpOptionsAndDefaultsAreOffered() {
    let capabilities = ClaudeCapabilities.parse(help: Self.help)
    #expect(capabilities.models == ["fable", "opus", "sonnet"])
    #expect(capabilities.efforts == ["low", "medium", "high", "xhigh", "max"])
    #expect(ClaudeCapabilities.parse(help: "").models.isEmpty)
    #expect(ClaudeCapabilities.parse(help: "--model <model> Name\n--effort <level> Effort").efforts.isEmpty)
    #expect(capabilities.permits(model: "", effort: ""))
    #expect(!capabilities.permits(model: "invented", effort: "low"))
    let defaults = StreamProtocol.arguments(runtime: .claude, sessionID: nil, prompt: "new")
    #expect(!defaults.contains("--model") && !defaults.contains("--effort"))
    let selected = StreamProtocol.arguments(runtime: .claude, sessionID: "session", prompt: "new", model: "sonnet", effort: "low")
    #expect(selected.suffix(6) == ["--resume", "session", "--model", "sonnet", "--effort", "low"])
    #expect(selected.contains("bypassPermissions") && !selected.contains("--permission-prompt-tool"))
    #expect(!StreamProtocol.arguments(runtime: .agy, sessionID: nil, prompt: "new", model: "sonnet", effort: "low").contains("--model"))
  }
  @Test func configuredChoicesKeepExactIDsAndLimitEffortPerModel() {
    let settings = Data(#"""
      {
        "model": "ignored",
        "env": {
          "ANTHROPIC_MODEL": "test/large[1m]",
          "CLAUDE_CODE_MODEL_CAPABILITIES": "test/large=effort,xhigh_effort;other=effort,max_effort;unknown=effort"
        },
        "modelPicker": {"options": [
          {"model": "test/large[1m]", "label": "Test Large"},
          {"model": "other"}, {"model": "other", "label": "Duplicate"},
          {"model": "MixedCase"}, {"model": "opus", "label": "Custom Opus"},
          {"model": " "}, null
        ]}
      }
      """#.utf8)
    let help = ClaudeCapabilities.parse(help: Self.help)
    let configured = help.configured(settings: settings, environment: [:])
    #expect(configured.defaultID == "test/large[1m]")
    #expect(configured.models == ["test/large[1m]", "other", "MixedCase", "opus", "fable", "sonnet"])
    #expect(configured.choices.map(\.name) == ["Test Large", "other", "MixedCase", "Custom Opus", "Fable", "Sonnet"])
    #expect(configured.choices.first?.efforts == ["low", "medium", "high", "xhigh"])
    #expect(configured.permits(model: "", effort: "xhigh"))
    #expect(!configured.permits(model: "", effort: "max"))
    #expect(configured.permits(model: "other", effort: "max"))
    #expect(!configured.permits(model: "other", effort: "xhigh"))
    #expect(!configured.permits(model: "unknown", effort: ""))
    #expect(configured.permits(model: "MixedCase", effort: ""))
    #expect(!configured.permits(model: "MixedCase", effort: "low"))
    #expect(configured.permits(model: "opus", effort: "low"))
    let override = help.configured(settings: settings, environment: [
      "ANTHROPIC_MODEL": "test/override", "CLAUDE_CODE_MODEL_CAPABILITIES": "test/override=effort",
    ])
    #expect(override.defaultID == "test/override")
    #expect(override.permits(model: "test/override", effort: "medium"))
    #expect(!override.permits(model: "test/large[1m]", effort: "xhigh"))
  }

  @Test func aliasesPreferExplicitCapabilitiesThenTheConfiguredTarget() {
    let settings = Data(#"""
      {
        "model": "sonnet",
        "env": {
          "ANTHROPIC_DEFAULT_SONNET_MODEL": "custom/mimo",
          "ANTHROPIC_DEFAULT_OPUS_MODEL": "custom/mimo",
          "ANTHROPIC_DEFAULT_HAIKU_MODEL": "custom/mimo"
        },
        "modelPicker": {"options": [{"model":"haiku"}, {"model":"custom/mimo"}]}
      }
      """#.utf8)
    let help = ClaudeCapabilities.parse(help: Self.help)
    let noFlags = help.configured(settings: settings, environment: [:])
    for id in ["sonnet", "haiku", "opus", "custom/mimo"] {
      #expect(noFlags.choices.first { $0.id == id }?.efforts == [])
      #expect(!noFlags.permits(model: id, effort: "low"))
      #expect(noFlags.permits(model: id, effort: ""))
    }
    #expect(!noFlags.permits(model: "", effort: "max"))
    let configured = help.configured(settings: settings, environment: [
      "ANTHROPIC_DEFAULT_SONNET_MODEL": "custom/large[1m]",
      "ANTHROPIC_DEFAULT_HAIKU_MODEL": "claude-haiku-4-5",
      "CLAUDE_CODE_MODEL_CAPABILITIES": "custom/large=effort,xhigh_effort;custom/mimo=effort;opus=effort,max_effort",
    ])
    #expect(configured.permits(model: "", effort: "xhigh"))
    #expect(!configured.permits(model: "sonnet", effort: "max"))
    #expect(configured.permits(model: "opus", effort: "max"))
    #expect(!configured.permits(model: "custom/mimo", effort: "max"))
    #expect(configured.permits(model: "haiku", effort: "low"))
  }

  @Test func configDirectoryRefreshDoesNotReusePreviousSettings() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appending(path: "settings.json")
    let environment = ["CLAUDE_CONFIG_DIR": directory.path]
    let help = ClaudeCapabilities.parse(help: Self.help)
    try #"{"model":"custom/v1"}"#.write(to: file, atomically: true, encoding: .utf8)
    #expect(help.configured(environment: environment).defaultID == "custom/v1")
    try #"{"model":"custom/v2"}"#.write(to: file, atomically: true, encoding: .utf8)
    let updated = help.configured(environment: environment)
    #expect(updated.defaultID == "custom/v2")
    #expect(!updated.permits(model: "custom/v1", effort: ""))
    try "{".write(to: file, atomically: true, encoding: .utf8)
    #expect(help.configured(environment: environment).models == help.models)
  }

  @Test func cancellingDuringHelpCannotLaunchBackgroundTurn() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appending(path: "fixture")
    let started = directory.appending(path: "started")
    let turn = directory.appending(path: "turn")
    let script = """
      #!/usr/bin/python3
      import sys,time
      from pathlib import Path
      if '--help' in sys.argv:
          Path(\(String(reflecting: started.path))).write_text('help')
          time.sleep(0.4)
          print("--model <model> Example 'sonnet'\\n--effort <level> Effort (low)",flush=True)
      else:
          Path(\(String(reflecting: turn.path))).write_text('unexpected turn')
      """
    try script.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let adapter = StreamAdapter(runtime: .claude)
    adapter.model = "sonnet"; adapter.effort = "low"
    var events = 0
    try adapter.start(binary: executable.path, directory: directory.path, sessionID: nil,
      prompt: "never sent", images: [],
      session: { _ in Issue.record("Post-cancel session") }, emit: { _ in events += 1 })
    for _ in 0..<100 where !FileManager.default.fileExists(atPath: started.path) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(FileManager.default.fileExists(atPath: started.path))
    adapter.cancel()
    try await Task.sleep(for: .milliseconds(500))
    #expect(events == 0 && !FileManager.default.fileExists(atPath: turn.path))
  }

  @Test func actualSessionStoreFlagsResumeReopenAndSettingsChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "claude-fixture")
    let receipt = root.appending(path: "receipt")
    let script = """
      #!/usr/bin/python3
      import sys,json,uuid
      if '--help' in sys.argv:
          print(\(String(reflecting: Self.help)))
          sys.exit(0)
      args=sys.argv[1:]
      prompt=json.loads(sys.stdin.readline())['message']['content']
      with open(\(String(reflecting: receipt.path)),'a') as f:
          f.write(json.dumps({'args':args,'prompt':prompt})+'\\n')
      session=args[args.index('--resume')+1] if '--resume' in args else str(uuid.uuid4())
      print(json.dumps({'type':'result','session_id':session,'is_error':False,'result':'HELLO'}),flush=True)
      """
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let url = root.appending(path: "choices.store")
    let firstID = try await firstTurn(url, binary: binary.path, directory: root.path)
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let thread = try #require(container.mainContext.fetch(FetchDescriptor<ChatThread>()).first)
    let agent = try #require(thread.agent)
    #expect(agent.model == "fable" && agent.effort == "low")
    #expect(thread.cliSessionID == firstID)
    #expect(store.send("second only", in: thread))
    try await wait(store, thread)
    #expect(thread.cliSessionID == firstID)
    agent.effort = "medium"
    #expect(store.send("third changed", in: thread))
    try await wait(store, thread)
    #expect(thread.cliSessionID == firstID)
    let rows = try String(contentsOf: receipt, encoding: .utf8).split(separator: "\n").map {
      try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
    }
    #expect(rows.count == 3)
    let resumed = try #require(rows[1]["args"] as? [String])
    #expect(resumed.contains("--model") && resumed.contains("fable") && resumed.contains("--effort") && resumed.contains("low"))
    #expect(resumed.contains(firstID))
    // The prompt is the reader's words followed by the app's hand-off protocol.
    #expect((rows[1]["prompt"] as? String)?.hasPrefix("second only") == true)
    let changed = try #require(rows[2]["args"] as? [String])
    #expect(changed.contains("--resume") && changed.contains(firstID))
    #expect(changed.contains("medium"))
    agent.model = "invented"
    #expect(store.send("must not launch", in: thread))
    try await wait(store, thread, success: false)
    #expect(thread.orderedMessages.last?.run?.errorMessage?.contains("not advertised") == true)
    #expect(try String(contentsOf: receipt, encoding: .utf8).split(separator: "\n").count == 3)
  }
  @Test func switchingRuntimeRetiresTheOldSessionInsteadOfBlockingTheSend() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "claude-fixture")
    let receipt = root.appending(path: "receipt")
    let script = """
      #!/usr/bin/python3
      import sys,json,uuid
      if '--help' in sys.argv:
          print(\(String(reflecting: Self.help)))
          sys.exit(0)
      args=sys.argv[1:]
      prompt=json.loads(sys.stdin.readline())['message']['content']
      with open(\(String(reflecting: receipt.path)),'a') as f:
          f.write(json.dumps({'args':args,'prompt':prompt})+'\\n')
      print(json.dumps({'type':'result','session_id':str(uuid.uuid4()),'is_error':False,'result':'HELLO'}),flush=True)
      """
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "Scout", runtime: .claude)
    container.mainContext.insert(agent)
    let thread = try #require(store.createThread(agent: agent))
    thread.binaryPath = binary.path
    thread.workingDirectory = root.path
    // A bot edited from Codex to Claude keeps the Codex session id.
    thread.cliSessionID = "codex-legacy-session"
    thread.sessionRuntime = RuntimeKind.codex.rawValue
    thread.messages.append(Message(role: .user, text: "earlier question", sequence: 0))
    let earlierReply = Message(role: .assistant, text: "earlier answer", sequence: 1)
    earlierReply.run = Run(status: .completed)
    thread.messages.append(earlierReply)

    #expect(store.send("after the switch", in: thread))
    #expect(store.errorMessage == nil)
    try await wait(store, thread)
    let row = try #require(
      String(contentsOf: receipt, encoding: .utf8).split(separator: "\n").first.map {
        try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
      })
    let args = try #require(row["args"] as? [String])
    #expect(!args.contains("--resume"))
    #expect(!args.contains("codex-legacy-session"))
    let prompt = try #require(row["prompt"] as? String)
    #expect(prompt.contains("earlier question") && prompt.contains("earlier answer"))
    #expect(thread.sessionRuntime == RuntimeKind.claude.rawValue)
  }

  @Test func aSecondMessageJoinsTheRunningTurn() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "claude-steer")
    let receipt = root.appending(path: "receipt")
    // Mirrors the real CLI: it reads stdin continuously and keeps the turn open
    // until it has seen both messages, then answers once.
    let script = """
      #!/usr/bin/python3 -u
      import sys,json,uuid
      if '--help' in sys.argv:
          print(\(String(reflecting: Self.help)))
          sys.exit(0)
      seen=[]
      for _ in range(2):
          line=sys.stdin.readline()
          if not line: break
          seen.append(json.loads(line)['message']['content'])
      with open(\(String(reflecting: receipt.path)),'w') as f:
          f.write(json.dumps(seen))
      print(json.dumps({'type':'result','session_id':str(uuid.uuid4()),'is_error':False,'result':'joined '+str(len(seen))}),flush=True)
      """
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "Colleague", runtime: .claude)
    container.mainContext.insert(agent)
    let thread = try #require(store.createThread(agent: agent))
    thread.binaryPath = binary.path
    thread.workingDirectory = root.path

    store.installRouterEvidence(.init(runtime: .claude, versionText: "2.1.0", helpText: "--tools",
      protocolZeroTools: true), binary: binary.path)
    #expect(store.send("first thought", in: thread))
    // The adapter is live but has not finished, so a second message can join it.
    for _ in 0..<200 where !store.canSteer(thread) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(store.canSteer(thread))
    #expect(store.steer("actually, second thought", in: thread))
    try await wait(store, thread)

    let seen = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: receipt)) as? [String])
    #expect(seen.count == 2)
    // The first prompt carries the app's own hand-off protocol after the
    // reader's words; a steer is just what the reader typed.
    #expect(seen[0].hasPrefix("first thought"))
    #expect(seen[0].contains("⟦route⟧"))
    #expect(seen[1] == "actually, second thought")
    // Both messages are in the transcript, in the order they were written.
    let users = thread.orderedMessages.filter { $0.role == .user }.map(\.text)
    #expect(users == ["first thought", "actually, second thought"])
    // The reply is the assistant message, not the reader's second line.
    let reply = try #require(thread.orderedMessages.last(where: { $0.role == .assistant }))
    #expect(reply.text.contains("joined 2"))
    #expect(reply.run?.status == .completed)
    // It keeps the place it started in: the message that joined it sits below,
    // which is the order the two things really happened in.
    #expect(thread.orderedMessages.last?.id != reply.id)
    #expect(thread.orderedMessages.first?.role == .user)
  }

  @Test func claudeRunsToolsWithoutAskingForApproval() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "claude-yolo")
    let argsFile = root.appending(path: "args")
    // Mimics the real CLI contract: a tool runs on its own in bypassPermissions
    // and the run only produces output, never a can_use_tool control request.
    let script = """
      #!/usr/bin/python3 -u
      import sys,json
      def send(x): print(json.dumps(x),flush=True)
      if '--help' in sys.argv:
          print("--model <model> Example 'sonnet'\\n--effort <level> Effort (low)")
          sys.exit(0)
      args=sys.argv[1:]
      open(\(String(reflecting: argsFile.path)),'w').write(json.dumps(args))
      sys.stdin.readline()
      send({'type':'system','subtype':'init','session_id':'yolo-session'})
      send({'type':'assistant','message':{'content':[{'type':'tool_use','id':'tool-1','name':'Bash','input':{'command':'ls'}}]}})
      send({'type':'user','message':{'content':[{'type':'tool_result','tool_use_id':'tool-1','is_error':False,'content':'in.jsonl'}]}})
      send({'type':'result','session_id':'yolo-session','is_error':False,'result':'listed the directory'})
      """
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let adapter = StreamAdapter(runtime: .claude)
    var done = false
    var failure = ""
    var results: [ToolOutcome] = []
    try adapter.start(
      binary: binary.path, directory: root.path, sessionID: nil, prompt: "list files", images: [],
      session: { _ in },
      emit: { event in
        if case .done = event { done = true }
        if case .error(let error) = event { failure = error }
        if case .toolResult(_, _, let outcome, _) = event { results.append(outcome) }
      })
    defer { adapter.cancel() }
    for _ in 0..<200 where !done && failure.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(done, "\(failure)")
    #expect(adapter.permissions.isEmpty)
    #expect(results.contains(.success))
    let args = try String(contentsOf: argsFile, encoding: .utf8)
    #expect(args.contains("bypassPermissions"))
    #expect(!args.contains("--permission-prompt-tool") && !args.contains("can_use_tool"))
  }
  @Test func claudeStillAnswersAPermissionRequestFromAnOlderCli() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "claude-permissions")
    // The answer path has to keep working for a CLI that asks anyway, even
    // though the default argv never advertises a prompt tool.
    let script = """
      #!/usr/bin/python3 -u
      import sys,json
      def send(x): print(json.dumps(x),flush=True)
      if '--help' in sys.argv:
          print("--model <model> Example 'sonnet'\\n--effort <level> Effort (low)")
          sys.exit(0)
      sys.stdin.readline()
      send({'type':'system','subtype':'init','session_id':'perm-session'})
      send({'type':'assistant','message':{'content':[{'type':'tool_use','id':'tool-1','name':'Bash','input':{'command':'ls'}}]}})
      send({'type':'control_request','request_id':'req-1','request':{'subtype':'can_use_tool','tool_name':'Bash','input':{'command':'ls'}}})
      for line in sys.stdin:
          reply=json.loads(line)
          if reply.get('type')!='control_response': continue
          verdict=reply['response']['response']['behavior']
          assert reply['response']['request_id']=='req-1'
          if verdict=='allow':
              send({'type':'user','message':{'content':[{'type':'tool_result','tool_use_id':'tool-1','is_error':False,'content':'in.jsonl'}]}})
          else:
              send({'type':'user','message':{'content':[{'type':'tool_result','tool_use_id':'tool-1','is_error':True,'content':'User declined in Loki'}]}})
          send({'type':'result','session_id':'perm-session','is_error':False,'result':'tool finished'})
          break
      """
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    for approve in [false, true] {
      let adapter = StreamAdapter(runtime: .claude)
      var done = false
      var failure = ""
      try adapter.start(
        binary: binary.path, directory: root.path, sessionID: nil, prompt: "list files", images: [],
        session: { _ in },
        emit: { event in
          if case .done = event { done = true }
          if case .error(let error) = event { failure = error }
        })
      defer { adapter.cancel() }
      for _ in 0..<200 where adapter.permissions.isEmpty {
        try await Task.sleep(for: .milliseconds(10))
      }
      let request = try #require(adapter.permissions.first, "Fixture failed: \(failure)")
      #expect(request.method == "can_use_tool")
      #expect(request.canApprove)
      adapter.answer(request, approve: approve)
      for _ in 0..<200 where !done && failure.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
      #expect(done, "\(failure)")
    }
  }

  @Test(arguments: [false, true])
  func aClaudeStreamWaitsForTheBackgroundFollowup(notificationFirst: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "claude-background")
    let script = """
      #!/usr/bin/python3 -u
      import sys,json,time
      from pathlib import Path
      def send(event): print(json.dumps(event),flush=True)
      sys.stdin.readline()
      send({'type':'system','subtype':'init','session_id':'worker'})
      send({'type':'system','subtype':'task_started','task_id':'command','description':'Wait for fixture'})
      send({'type':'assistant','message':{'content':[{'type':'text','text':'Waiting. '}]}})
      notification = {'type':'system','subtype':'task_notification','task_id':'command','status':'completed'}
      result = {'type':'result','session_id':'worker','is_error':False,'result':'Waiting. '}
      if \(notificationFirst ? "True" : "False"):
          send(notification)
          send(result)
      else:
          send(result)
          time.sleep(0.15)
          send(notification)
      Path('background-finished').touch()
      send({'type':'stream_event','event':{'delta':{'text':'Final rep'}}})
      send({'type':'assistant','message':{'content':[{'type':'text','text':'Final report.'}]}})
      send({'type':'result','session_id':'worker','is_error':False,'result':'Final report.'})
      """
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let adapter = StreamAdapter(runtime: .claude)
    var output = ""
    var terminalEvents = 0
    var failure: String?
    try adapter.start(binary: binary.path, directory: root.path, sessionID: nil,
      prompt: "Check fixture", images: [], session: { _ in }) { event in
      if case .text(let text) = event { output += text }
      if case .done = event { terminalEvents += 1 }
      if case .error(let detail) = event { failure = detail }
    }
    defer { adapter.cancel() }
    for _ in 0..<400 where terminalEvents == 0 && failure == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(failure == nil)
    #expect(terminalEvents == 1)
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "background-finished").path))
    #expect(output == "Waiting. \n\nFinal report.")
  }

  private func firstTurn(_ url: URL, binary: String, directory: String) async throws -> String {
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "Claude", runtime: .claude)
    agent.model = "fable"; agent.effort = "low"
    container.mainContext.insert(agent)
    let thread = try #require(store.createThread(agent: agent))
    thread.binaryPath = binary; thread.workingDirectory = directory
    #expect(store.send("first marker", in: thread))
    try await wait(store, thread)
    return try #require(thread.cliSessionID)
  }
  private func wait(_ store: SessionStore, _ thread: ChatThread, success: Bool = true) async throws {
    for _ in 0..<300 where store.isBusy(thread) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!store.isBusy(thread))
    // The turn the reader asked for is the last reply that is not a background
    // worker: a worker is a second message, and waiting for it would wait for
    // work this test never sent.
    #expect(
      thread.orderedMessages.last(where: { $0.role == .assistant && $0.dispatchedTask == nil })?
        .run?.status == (success ? .completed : .failed))
  }
}
