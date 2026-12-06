import Darwin
import Foundation
import SwiftData
import Testing

@testable import LokiCore

@MainActor struct SessionTests {
  @Test func continuationHasOnlyNewInput() throws {
    let (method, parameters) = CodexProtocol.threadRequest(
      sessionID: "persisted-thread", directory: "/tmp")
    #expect(method == "thread/resume")
    #expect(parameters["threadId"] as? String == "persisted-thread")
    #expect(parameters["history"] == nil)
    // YOLO: the bot never routes a command back to this host for approval.
    #expect(parameters["approvalPolicy"] as? String == "never")
    #expect(parameters["sandbox"] as? String == "danger-full-access")
    let turn = CodexProtocol.turnRequest(sessionID: "persisted-thread", prompt: "Second message")
    let input = try #require(turn["input"] as? [[String: Any]])
    #expect(input.count == 1)
    #expect(input[0]["text"] as? String == "Second message")
    // Without a summary request the CLI returns empty reasoning summaries.
    #expect(turn["summary"] as? String == "auto")
  }

  @Test func reasoningSummaryIsAnnouncedThenFilledExactlyOnce() {
    let started: [String: Any] = [
      "item": ["id": "rs-1", "type": "reasoning", "summary": []] as [String: Any]
    ]
    let adapter = CodexAdapter()
    if case .thinkingStarted = adapter.reasoningEvents("item/started", started)?.first {
    } else {
      Issue.record("Missing reasoning start")
    }
    // Non-reasoning items keep flowing through the stateless mapper.
    #expect(
      adapter.reasoningEvents(
        "item/started", ["item": ["id": "c1", "type": "commandExecution"]]) == nil)
    var completed = started
    completed["item"] = [
      "id": "rs-1", "type": "reasoning",
      "summary": ["**Checking the file**", ["text": "**Then editing**"]],
    ] as [String: Any]
    if case .thinking(let text) = adapter.reasoningEvents("item/completed", completed)?.first {
      #expect(text == "**Checking the file**\n**Then editing**")
    } else {
      Issue.record("Missing reasoning summary")
    }
    // A turn that resumes after approval resends the same block; it must not double.
    #expect(adapter.reasoningEvents("item/completed", completed)?.isEmpty == true)

    // A CLI that streams the summary must not repeat it when the item completes.
    let streamed = CodexAdapter()
    if case .thinking(let delta) = streamed.reasoningEvents(
      "item/reasoning/summaryTextDelta", ["itemId": "rs-2", "delta": "Half"]
    )?.first {
      #expect(delta == "Half")
    } else {
      Issue.record("Missing streamed delta")
    }
    var block = started
    block["item"] = ["id": "rs-2", "type": "reasoning", "summary": ["Half and more"]]
      as [String: Any]
    if case .thinking(let rest) = streamed.reasoningEvents("item/completed", block)?.first {
      #expect(rest == " and more")
    } else {
      Issue.record("Missing unstreamed remainder")
    }
  }

  @Test func permissionApprovalIsExplicitAndCapabilitySpecific() {
    #expect(
      PermissionRequest(id: 1, method: "item/commandExecution/requestApproval", detail: "pwd")
        .canApprove)
    #expect(!PermissionRequest(id: 2, method: "unknown/request", detail: "").canApprove)
  }

  @Test func cancellationOnlyTargetsOwnedProcessGroup() async throws {
    let unrelated = OwnedProcess()
    let owned = OwnedProcess()
    var unrelatedExited = false
    var ownedExited = false
    try unrelated.start(
      binary: "/bin/sleep", arguments: ["20"], directory: "/tmp", receive: { _ in },
      exited: { _ in unrelatedExited = true })
    defer { unrelated.stop() }
    try owned.start(
      binary: "/bin/sh", arguments: ["-c", "sleep 20 & wait"], directory: "/tmp", receive: { _ in },
      exited: { _ in ownedExited = true })
    let pid = owned.pid
    #expect(getpgid(pid) == pid)
    owned.stop()
    for _ in 0..<100 where !ownedExited { try await Task.sleep(for: .milliseconds(20)) }
    #expect(ownedExited)
    #expect(!unrelatedExited)
    #expect(kill(unrelated.pid, 0) == 0)
    #expect(owned.pid == 0)
  }

  @Test func leaderExitCleansDescendantsAndLargeInputDoesNotBlock() async throws {
    let leader = OwnedProcess()
    var childPID: pid_t = 0
    var exited = false
    try leader.start(
      binary: "/bin/sh", arguments: ["-c", "sleep 20 & echo $!"], directory: "/tmp",
      receive: { data in
        childPID =
          Int32(
            String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
          ?? 0
      },
      exited: { _ in exited = true })
    defer { leader.stop() }
    for _ in 0..<100 where !exited { try await Task.sleep(for: .milliseconds(20)) }
    #expect(exited)
    #expect(childPID > 0)
    // A killed descendant may briefly be a zombie until launchd reaps it.
    var info = proc_bsdinfo()
    var stopped = false
    for _ in 0..<100 {
      let count = proc_pidinfo(
        childPID, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
      stopped = count == 0 || info.pbi_status == SZOMB
      if stopped { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(stopped)
    let blocked = OwnedProcess()
    var blockedExited = false
    try blocked.start(
      binary: "/bin/sleep", arguments: ["20"], directory: "/tmp", receive: { _ in },
      exited: { _ in blockedExited = true })
    try blocked.write(Data(repeating: 65, count: 2 * 1024 * 1024))
    // This line must remain reachable while the CLI refuses stdin.
    blocked.stop()
    for _ in 0..<100 where !blockedExited { try await Task.sleep(for: .milliseconds(20)) }
    #expect(blockedExited)
  }

  @Test func quietProcessesDoNotStarveAnIndependentChild() async throws {
    let quiet = (0..<max(16, ProcessInfo.processInfo.activeProcessorCount)).map { _ in OwnedProcess() }
    defer { quiet.forEach { $0.stop() } }
    for process in quiet {
      // cat holds stdout open and reads no data until the owner writes or stops it.
      try process.start(binary: "/bin/cat", arguments: [], directory: "/tmp",
        receive: { _ in }, exited: { _ in })
    }

    let probe = OwnedProcess()
    var output = Data()
    var exitStatus: Int32?
    try probe.start(binary: "/bin/echo", arguments: ["ready"], directory: "/tmp",
      receive: { output.append($0) }, exited: { exitStatus = $0 })
    defer { probe.stop() }
    for _ in 0..<100 where exitStatus == nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(exitStatus == 0)
    #expect(String(decoding: output, as: UTF8.self) == "ready\n")
    let allStillRunning = quiet.allSatisfy { $0.isRunning }
    #expect(allStillRunning)
  }

  @Test func diskPersistsCLISessionAndNewSeedHasNoSamples() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "test.store")
    try writeStore(url)
    let reopened = try Persistence.makeContainer(at: url)
    let thread = try #require(
      reopened.mainContext.fetch(FetchDescriptor<ChatThread>()).first {
        $0.cliSessionID == "persisted-codex-thread"
      })
    #expect(thread.cliSessionID == "persisted-codex-thread")
    #expect(thread.workingDirectory == "/tmp")
    #expect(thread.messages.isEmpty)
    let agents = try reopened.mainContext.fetch(FetchDescriptor<Agent>())
    #expect(agents.count == 3)
    #expect(Set(agents.map(\.runtime)) == [.codex, .claude, .pi])
  }

  @Test func restartPreservesPartialReplyAndMarksInterruptedRun() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "restart.store")
    try writeInterruptedRun(url)
    let reopened = try Persistence.makeContainer(at: url)
    try SessionStore(context: reopened.mainContext).seedIfNeeded()
    let thread = try #require(
      reopened.mainContext.fetch(FetchDescriptor<ChatThread>()).first {
        !$0.messages.isEmpty
      })
    // An interrupted run loses its CLI session so the next turn starts clean.
    #expect(thread.cliSessionID == nil)
    let message = try #require(thread.messages.first)
    #expect(message.text.hasPrefix("Partial streamed answer"))
    // Interrupted, not failed: the app closed, nothing went wrong.
    #expect(message.run?.status == .cancelled)
  }

  private func writeInterruptedRun(_ url: URL) throws {
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    try store.seedIfNeeded()
    let agent = try #require(
      container.mainContext.fetch(FetchDescriptor<Agent>()).first { $0.runtime == .codex })
    let thread = try #require(store.createThread(agent: agent))
    thread.cliSessionID = "interrupted-thread"
    let message = Message(role: .assistant, text: "Partial streamed answer", sequence: 0)
    message.run = Run(status: .running)
    thread.messages = [message]
    #expect(store.save())
  }

  @Test func codexHandshakeWaitsForUserAndResumes() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appending(path: "fixture")
    let script = #"""
      #!/usr/bin/python3 -u
      import json, sys
      def send(x):
          print(json.dumps(x), flush=True)
      for line in sys.stdin:
          req=json.loads(line)
          method=req.get('method')
          rid=req.get('id')
          if method=='initialize': send({'id':rid,'result':{}})
          elif method=='account/read': send({'id':rid,'result':{'requiresOpenaiAuth':False}})
          elif method in ['thread/start','thread/resume']:
              assert 'history' not in req['params']
              if method=='thread/resume': assert req['params']['threadId']=='fixture-thread'
              send({'id':rid,'result':{'thread':{'id':'fixture-thread'}}})
          elif method=='turn/start':
              assert len(req['params']['input'])==1
              send({'id':rid,'result':{'turn':{'id':'turn'}}})
              send({'id':100,'method':'item/commandExecution/requestApproval','params':{'command':'pwd','cwd':'/tmp'}})
          elif rid==100:
              assert req['result']['decision'] in ['decline','accept']
              send({'method':'item/agentMessage/delta','params':{'delta':'User '+req['result']['decision']}})
              send({'method':'turn/completed','params':{'turn':{'status':'completed'}}})
      """#
    try script.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    var sessionID: String?
    for approve in [false, true] {
      let adapter = CodexAdapter()
      var text = ""
      var done = false
      var failure = ""
      try adapter.start(
        binary: executable.path, directory: directory.path, sessionID: sessionID, prompt: "hello", images: [],
        session: { sessionID = $0 },
        emit: { event in
          if case .text(let delta) = event { text += delta }
          if case .done = event { done = true }
          if case .error(let error) = event { failure = error }
        })
      defer { adapter.cancel() }
      for _ in 0..<150 where adapter.permissions.isEmpty {
        try await Task.sleep(for: .milliseconds(20))
      }
      let request = try #require(adapter.permissions.first, "Fixture failed: \(failure)")
      #expect(text.isEmpty)
      #expect(!done)
      adapter.answer(request, approve: approve)
      for _ in 0..<150 where !done { try await Task.sleep(for: .milliseconds(20)) }
      #expect(done)
      #expect(text == (approve ? "User accept" : "User decline"))
      #expect(sessionID == "fixture-thread")
    }
  }

  @Test func streamAdaptersMapEventsAndUseResumeFlags() throws {
    #expect(
      StreamProtocol.arguments(runtime: .claude, sessionID: "c1", prompt: "hello").suffix(2) == [
        "--resume", "c1",
      ])
    #expect(
      StreamProtocol.arguments(runtime: .agy, sessionID: "a1", prompt: "hello").suffix(2) == [
        "--conversation", "a1",
      ])
    #expect(
      StreamProtocol.arguments(runtime: .pi, sessionID: "/tmp/p.jsonl", prompt: "new").contains(
        "/tmp/p.jsonl"))
    for runtime in [RuntimeKind.claude, .pi, .agy] {
      #expect(
        !StreamProtocol.arguments(runtime: runtime, sessionID: nil, prompt: "hello").contains(
          "--dangerously-skip-permissions"))
    }
    let event: [String: Any] = [
      "type": "message_update",
      "assistantMessageEvent": ["type": "text_delta", "delta": "pi text"],
    ]
    if case .text("pi text") = StreamProtocol.events(event, runtime: .pi).first {
    } else {
      Issue.record("Pi delta missing")
    }
    let agy: [String: Any] = [
      "type": "step_update",
      "step_update": ["step_type": "agent_response", "text_delta": "agy text"],
    ]
    if case .text("agy text") = StreamProtocol.events(agy, runtime: .agy).first {
    } else {
      Issue.record("agy delta missing")
    }
  }

  @Test func unsupportedCodexRequestWaitsThenStopsWithoutApproval() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appending(path: "unknown-request")
    try #"""
    #!/usr/bin/python3 -u
    import sys,json,time
    print(json.dumps({'id':900,'method':'unknown/permission','params':{'reason':'fixture'}}),flush=True)
    time.sleep(10)
    """#.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let adapter = CodexAdapter()
    var failed = false
    var done = false
    try adapter.start(
      binary: executable.path, directory: root.path, sessionID: nil, prompt: "fixture", images: [],
      session: { _ in },
      emit: { event in
        if case .error = event { failed = true }
        if case .done = event { done = true }
      })
    defer { adapter.cancel() }
    for _ in 0..<150 where adapter.permissions.isEmpty {
      try await Task.sleep(for: .milliseconds(10))
    }
    let request = try #require(adapter.permissions.first)
    #expect(!failed && !done)
    adapter.answer(
      PermissionRequest(id: 404, method: "item/fileChange/requestApproval", detail: "forged"),
      approve: true)
    #expect(adapter.permissions.count == 1)
    adapter.answer(request, approve: true)
    #expect(failed && !done)
    #expect(adapter.permissions.isEmpty)
  }

  @Test func streamErrorsAndPiAbortsAreNotSuccess() {
    for runtime in [RuntimeKind.claude, .agy] {
      let events = StreamProtocol.events(
        ["type": "error", "message": "fixture failure"], runtime: runtime)
      if case .error("fixture failure") = events.first {
      } else {
        Issue.record("Missing stream failure")
      }
    }
    let pi = StreamProtocol.events(
      ["type": "turn_end", "message": ["stopReason": "aborted"]], runtime: .pi)
    if case .error = pi.first {} else { Issue.record("Pi abort was ignored") }
    let args = StreamProtocol.arguments(runtime: .claude, sessionID: "s", prompt: "hello")
    #expect(args.contains("bypassPermissions"))
    #expect(!args.contains("--permission-prompt-tool"))
  }

  @Test func hungStreamRuntimeTerminatesWithoutClaimingSuccess() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appending(path: "hang")
    try "#!/bin/sh\nsleep 10\n".write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let adapter = StreamAdapter(runtime: .claude, deadline: .milliseconds(50))
    var failed = false
    var done = false
    try adapter.start(
      binary: executable.path, directory: root.path, sessionID: nil, prompt: "fixture", images: [],
      session: { _ in },
      emit: { event in
        if case .error = event { failed = true }
        if case .done = event { done = true }
      })
    defer { adapter.cancel() }
    for _ in 0..<150 where !failed { try await Task.sleep(for: .milliseconds(10)) }
    #expect(failed && !done)
  }

  /// Router used an absolute 30s cutoff. Progress must restart the idle window,
  /// otherwise a cold start that spends most of the window booting still dies
  /// mid-reply and the UI stays on Starting until the hard fail.
  @Test func routerIdleTimeoutRestartsOnProgress() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appending(path: "router-progress")
    try #"""
    #!/usr/bin/python3 -u
    import sys,json,time,threading
    def send(x):
        print(json.dumps(x),flush=True)
    # Drain stdin off-thread: the adapter writes the prompt asynchronously.
    threading.Thread(target=sys.stdin.readline, daemon=True).start()
    # Idle is long enough for interpreter startup; each gap is shorter than idle,
    # but the gaps together exceed it, so only renewal keeps the turn alive.
    send({'type':'system','subtype':'init','session_id':'router-session','tools':[]})
    time.sleep(0.8)
    send({'type':'stream_event','event':{'type':'content_block_delta','delta':{'type':'text_delta','text':'你'}}})
    time.sleep(0.8)
    send({'type':'assistant','message':{'role':'assistant','content':[{'type':'text','text':'你好'}]}})
    send({'type':'result','session_id':'router-session','is_error':False,'result':'你好'})
    # Hold the process open briefly so the result path can finish before exit.
    time.sleep(0.2)
    """#.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let adapter = StreamAdapter(
      runtime: .claude, deadline: .seconds(60), routerIdleDeadline: .milliseconds(1500))
    adapter.isRouter = true
    var text = ""
    var failed = ""
    var done = false
    try adapter.start(
      binary: executable.path, directory: root.path, sessionID: nil, prompt: "你好", images: [],
      session: { _ in },
      emit: { event in
        if case .text(let delta) = event { text += delta }
        if case .error(let message) = event { failed = message }
        if case .done = event { done = true }
      })
    defer { adapter.cancel() }
    for _ in 0..<400 where !done && failed.isEmpty {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(failed.isEmpty, "\(failed)")
    #expect(done)
    #expect(text.contains("你好"))
  }

  /// A long tool emits nothing until it finishes. Arming the idle window at
  /// tool_use would kill real Scout workers (Bash 84s, WebFetch 70s) with the
  /// "no recognized output within 60 seconds" error minutes later.
  @Test func inFlightToolSuspendsIdleTimeout() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appending(path: "long-tool")
    try #"""
    #!/usr/bin/python3 -u
    import sys,json,time,threading
    def send(x): print(json.dumps(x),flush=True)
    threading.Thread(target=sys.stdin.readline, daemon=True).start()
    # Emit tool_use immediately so the idle window is suspended before startup lag
    # can burn it. Silence after that exceeds the deadline on purpose.
    send({'type':'system','subtype':'init','session_id':'tool-session','tools':[]})
    send({'type':'assistant','message':{'role':'assistant','content':[
      {'type':'tool_use','id':'tool-1','name':'Bash','input':{'command':'sleep 2'}}]}})
    # Longer than the idle deadline; only an open tool_use may suspend the timer.
    time.sleep(2.0)
    send({'type':'user','message':{'role':'user','content':[
      {'type':'tool_result','tool_use_id':'tool-1','is_error':False,'content':'done'}]}})
    send({'type':'stream_event','event':{'type':'content_block_delta','delta':{'type':'text_delta','text':'写好了'}}})
    send({'type':'result','session_id':'tool-session','is_error':False,'result':'写好了'})
    time.sleep(0.2)
    """#.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    // Long enough for Python startup to emit tool_use; shorter than the tool silence.
    let adapter = StreamAdapter(runtime: .claude, deadline: .milliseconds(1500))
    var text = ""
    var failed = ""
    var done = false
    try adapter.start(
      binary: executable.path, directory: root.path, sessionID: nil, prompt: "写指南", images: [],
      session: { _ in },
      emit: { event in
        if case .text(let delta) = event { text += delta }
        if case .error(let message) = event { failed = message }
        if case .done = event { done = true }
      })
    defer { adapter.cancel() }
    for _ in 0..<400 where !done && failed.isEmpty {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(failed.isEmpty, "\(failed)")
    #expect(done)
    #expect(text.contains("写好了"))
  }

  @Test(arguments: [false, true])
  func stalledToolExpiresEvenWhileOtherOutputArrives(isBackground: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appending(path: "stuck-tool")
    let toolStart = isBackground
      ? """
        {"type":"system","subtype":"task_started","task_id":"stalled"}
        {"type":"result","session_id":"tool-session","is_error":false,"result":"Waiting"}
        """
      : """
        {"type":"assistant","message":{"content":[{"type":"tool_use","id":"stalled","name":"Bash"}]}}
        """
    try """
      #!/bin/sh
      read -r prompt
      /bin/cat <<'EVENTS'
      {"type":"system","subtype":"init","session_id":"tool-session","tools":[]}
      \(toolStart)
      EVENTS
      while true; do
        printf '%s\\n' '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Progress"}}}'
        /bin/sleep 0.04
      done
      """.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let adapter = StreamAdapter(runtime: .claude, deadline: .seconds(4), toolDeadline: .milliseconds(250))
    var sawTool = false
    var sawProgress = false
    var failure: String?
    var done = false
    try adapter.start(binary: executable.path, directory: root.path, sessionID: nil,
      prompt: "fixture", images: [], session: { _ in }) { event in
      if case .toolUse = event { sawTool = true }
      if case .text("Progress") = event { sawProgress = true }
      if case .error(let detail) = event { failure = detail }
      if case .done = event { done = true }
    }
    defer { adapter.cancel() }
    for _ in 0..<400 where !done && failure == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(sawTool && sawProgress)
    #expect(!done)
    #expect(failure == "CLI tool did not finish within its execution limit. Run stopped.")
  }

  @Test func routerStillFailsWhenProgressNeverArrives() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appending(path: "router-hang")
    try "#!/bin/sh\nsleep 10\n".write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let adapter = StreamAdapter(
      runtime: .claude, deadline: .seconds(60), routerIdleDeadline: .milliseconds(50))
    adapter.isRouter = true
    var failed = false
    var done = false
    try adapter.start(
      binary: executable.path, directory: root.path, sessionID: nil, prompt: "你好", images: [],
      session: { _ in },
      emit: { event in
        if case .error = event { failed = true }
        if case .done = event { done = true }
      })
    defer { adapter.cancel() }
    for _ in 0..<150 where !failed { try await Task.sleep(for: .milliseconds(10)) }
    #expect(failed && !done)
  }

  @Test func permissionWireTypesReuseAndDuplicateResponsesAreIsolated() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appending(path: "typed-permissions")
    try #"""
    #!/usr/bin/python3 -u
    import sys,json
    def send(x): print(json.dumps(x),flush=True)
    def permission(rid): send({'id':rid,'method':'item/commandExecution/requestApproval','params':{'command':'fixture'}})
    permission(7)
    permission('7')
    numbers=0
    strings=0
    for line in sys.stdin:
        x=json.loads(line)
        if 'result' not in x: continue
        rid=x['id']
        decision=x['result']['decision']
        if type(rid) is int:
            numbers+=1
            assert (numbers==1 and decision=='decline') or (numbers==2 and decision=='accept')
            if numbers==1: permission(7)
        elif type(rid) is str:
            strings+=1
            assert rid=='7' and strings==1 and decision=='decline'
        else: raise AssertionError('wrong wire type')
        if numbers==2 and strings==1:
            send({'method':'item/agentMessage/delta','params':{'delta':'three explicit decisions'}})
            send({'method':'turn/completed','params':{'turn':{'status':'completed'}}})
    """#.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let adapter = CodexAdapter()
    var text = ""
    var done = false
    var failure = ""
    try adapter.start(
      binary: executable.path, directory: root.path, sessionID: nil, prompt: "fixture", images: [],
      session: { _ in },
      emit: { event in
        if case .text(let delta) = event { text += delta }
        if case .done = event { done = true }
        if case .error(let error) = event { failure = error }
      })
    defer { adapter.cancel() }
    for _ in 0..<150 where adapter.permissions.count != 2 {
      try await Task.sleep(for: .milliseconds(10))
    }
    let number = try #require(adapter.permissions.first { $0.requestID == .integer(7) })
    let string = try #require(adapter.permissions.first { $0.requestID == .string("7") })
    #expect(number.id != string.id)
    adapter.answer(
      PermissionRequest(wireID: "7", method: number.method, detail: "forged"), approve: true)
    #expect(adapter.permissions.count == 2)
    adapter.answer(number, approve: false)
    adapter.answer(number, approve: true)  // Duplicate response must be ignored.
    for _ in 0..<150 where !adapter.permissions.contains(where: { $0.requestID == .integer(7) }) {
      try await Task.sleep(for: .milliseconds(10))
    }
    let reused = try #require(adapter.permissions.first { $0.requestID == .integer(7) })
    #expect(reused.id != number.id)
    adapter.answer(number, approve: true)  // Old UI object cannot approve a reused id.
    #expect(adapter.permissions.count == 2)
    #expect(!done && failure.isEmpty)  // Refusal did not cancel the run.
    adapter.answer(string, approve: false)
    adapter.answer(reused, approve: true)
    for _ in 0..<150 where !done && failure.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(done, "\(failure)")
    #expect(text == "three explicit decisions")
    adapter.answer(reused, approve: true)  // Terminal stale response also ignored.
    #expect(adapter.permissions.isEmpty)
  }

  @Test func cancellationStopsOwnedBackgroundWrites() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let marker = root.appending(path: "ticks")
    let process = OwnedProcess()
    var exited = false
    try process.start(
      binary: "/bin/sh",
      arguments: ["-c", "while :; do echo tick >> ticks; sleep 0.01; done & wait"],
      directory: root.path,
      receive: { _ in }, exited: { _ in exited = true })
    defer { process.stop() }
    for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(FileManager.default.fileExists(atPath: marker.path))
    process.stop()
    for _ in 0..<100 where !exited { try await Task.sleep(for: .milliseconds(10)) }
    #expect(exited)
    let stopped = try Data(contentsOf: marker)
    try await Task.sleep(for: .milliseconds(80))
    #expect(try Data(contentsOf: marker) == stopped)
  }

  @Test func ambiguousOrBooleanPermissionIDsStopWithoutApproval() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for boolean in [false, true] {
      let executable = root.appending(path: "bad-ids")
      let script = """
        #!/usr/bin/python3 -u
        import json,time
        request={'id': \(boolean ? "True" : "7"), 'method':'item/commandExecution/requestApproval','params':{}}
        print(json.dumps(request),flush=True)
        \(boolean ? "" : "print(json.dumps(request),flush=True)")
        time.sleep(10)
        """
      try script.write(to: executable, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o700], ofItemAtPath: executable.path)
      let adapter = CodexAdapter()
      var failed = false
      var done = false
      try adapter.start(
        binary: executable.path, directory: root.path, sessionID: nil, prompt: "fixture", images: [],
        session: { _ in },
        emit: { event in
          if case .error = event { failed = true }
          if case .done = event { done = true }
        })
      defer { adapter.cancel() }
      for _ in 0..<150 where !failed { try await Task.sleep(for: .milliseconds(10)) }
      #expect(failed && !done)
      #expect(adapter.permissions.isEmpty)
    }
  }

  @Test func creatingABotPreservesExistingConversations() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let existing = try #require(store.createBot(name: "Existing", runtime: .codex, workdir: "/tmp"))
    let home = try #require(store.homeThread(for: existing))
    home.title = "Existing conversation"
    let message = Message(role: .user, text: "keep me", sequence: 0)
    home.messages.append(message)
    #expect(store.save())
    let botsBefore = try container.mainContext.fetchCount(FetchDescriptor<Agent>())
    let threadsBefore = try container.mainContext.fetchCount(FetchDescriptor<ChatThread>())

    let created = try #require(
      store.createBot(name: "Reviewer", runtime: .codex, workdir: "/tmp"))

    #expect(try container.mainContext.fetchCount(FetchDescriptor<Agent>()) == botsBefore + 1)
    #expect(try container.mainContext.fetchCount(FetchDescriptor<ChatThread>()) == threadsBefore + 1)
    #expect(existing.name == "Existing")
    #expect(home.title == "Existing conversation")
    #expect(home.messages.map(\.text) == ["keep me"])
    #expect(created.botThreadID != home.id)
  }

  private func writeStore(_ url: URL) throws {
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    try store.seedIfNeeded()
    try store.seedIfNeeded()
    // Seeding now gives every identity one empty Bot conversation and no demo runs.
    for thread in try container.mainContext.fetch(FetchDescriptor<ChatThread>()) {
      #expect(thread.messages.isEmpty)
    }
    #expect(try container.mainContext.fetchCount(FetchDescriptor<Run>()) == 0)
    let agent = try #require(
      container.mainContext.fetch(FetchDescriptor<Agent>()).first { $0.runtime == .codex })
    let thread = try #require(store.createThread(agent: agent))
    thread.cliSessionID = "persisted-codex-thread"
    thread.workingDirectory = "/tmp"
    #expect(store.save())
  }
}
