import Foundation
import Testing
@testable import LokiCore

@Suite(.serialized)
@MainActor struct CodexHandoffTests {
  @Test(arguments: ["inject", "resume", "fallback", "legacy", "error", "lost", "invalid", "save"])
  func confirmsBeforeStartingTurn(mode: String) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "fixture")
    let script = #"""
      #!/usr/bin/python3 -u
      import sys,json
      mode = "\#(mode)"
      def send(obj): print(json.dumps(obj),flush=True)
      def read(n,thread,item):
          send(dict(method='item/tool/call',id=n,params=dict(threadId=thread,turnId='t',tool='loki_thread_read',arguments=dict(itemId=item,textOffset=1))))
      for line in sys.stdin:
          request=json.loads(line)
          rid=request['id'] if 'id' in request else None
          method=request.get('method')
          params=request.get('params',{})
          def reply(data): send(dict(id=rid,result=data))
          def reject(code): send(dict(id=rid,error=dict(code=code,message='rejected')))
          if method=='initialize' or method=='account/read': reply({})
          elif method in ('thread/start','thread/resume'):
              assert (method=='thread/resume') == (mode=='resume')
              if mode=='legacy' and 'dynamicTools' in params:
                  reject(-32600)
                  continue
              if mode not in ('resume','legacy'): assert params['dynamicTools'][0]['name']=='loki_thread_read'
              reply(dict(thread=dict(id='native')))
          elif method=='thread/inject_items':
              items=params['items']
              assert params['threadId']=='native'
              assert [i['role'] for i in items]==['user','user','assistant']
              assert items[2]['content'][0]['type']=='output_text'
              assert ('loki_thread_read' in items[0]['content'][0]['text'])==(mode!='legacy')
              assert 'secret' not in str(items)
              if mode=='fallback': reject(-32601)
              elif mode=='error': reject(-32602)
              elif mode=='lost': sys.exit(1)
              elif mode=='invalid': reply(None)
              else:
                  reply({})
                  reply({})
          elif method=='turn/start':
              with open('sent','a') as f: f.write('x')
              prompt=params['input'][0]['text']
              assert prompt.endswith('current')
              assert ('history' in prompt)==(mode=='fallback')
              reply(dict(turn=dict(id='t')))
              read(101,'other','hidden')
          elif rid in [101,102,103]:
              result=request['result']
              if rid in [101,102] or mode=='legacy':
                  assert not result['success'] and 'secret' not in str(result)
              else:
                  assert result['success'] and 'secret' in result['contentItems'][0]['text']
              if rid==101: read(102,'native','invalid')
              elif rid==102: read(103,'native','hidden')
              else: send(dict(method='turn/completed',params=dict(turn=dict(status='completed'))))
      """#
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let adapter = CodexAdapter()
    defer { adapter.cancel() }
    adapter.canReadHistory = mode == "resume"
    adapter.handoff = .init(context: ContextHandoff.Plan.toolNote, inline: "history", selected: [
      .init(id: "a", role: "user", kind: "user_message", text: "question", sequence: 0),
      .init(id: "b", role: "assistant", kind: "assistant_message", text: "answer", sequence: 1),
    ], omitted: [.init(id: "hidden", role: "user", kind: "user_message", text: "_secret", sequence: 2)])
    var statuses: [String] = []
    adapter.onHandoff = { status, thread in
      statuses.append(status)
      return thread == "native" && !(mode == "save" && status == "injected")
    }
    var done = false
    var failure: String?
    try adapter.start(binary: binary.path, directory: root.path, sessionID: mode == "resume" ? "native" : nil,
      prompt: "current", images: [], session: { _ in }, emit: {
        if case .done = $0 { done = true }
        if case .error(let why) = $0 { failure = why }
      })
    for _ in 0..<250 where !done && failure == nil { try await Task.sleep(for: .milliseconds(20)) }
    let sent = try? String(contentsOf: root.appending(path: "sent"), encoding: .utf8)
    if ["error", "lost", "invalid", "save"].contains(mode) {
      #expect(!done && failure != nil)
      #expect(sent == nil)
      #expect(statuses == (mode == "save" ? ["pending", "injected"] : ["pending"]))
    } else {
      #expect(done && failure == nil)
      #expect(sent == "x")
      #expect(statuses == ["pending", mode == "fallback" ? "inline" : "injected"])
    }
  }
}

@MainActor
func checkResidentConfig(binary: String, directory: String, permission: String,
  matches: (String, String, String, Bool, String, String?) -> Bool) {
  #expect(matches(binary, directory, permission, false, "rules", "sid"))
  #expect(!matches(binary + "x", directory, permission, false, "rules", "sid"))
  #expect(!matches(binary, directory + "x", permission, false, "rules", "sid"))
  #expect(!matches(binary, directory, permission + "x", false, "rules", "sid"))
  #expect(!matches(binary, directory, permission, true, "rules", "sid"))
  #expect(!matches(binary, directory, permission, false, "", "sid"))
  #expect(!matches(binary, directory, permission, false, "rules", "other"))
  #expect(!matches(binary, directory, permission, false, "rules", nil))
}

extension CodexHandoffTests {
  @Test(arguments: ["cancel", "timeout", "exit", "error"])
  func residentTurns(end: String) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "codex")
    let script = #"""
      #!/usr/bin/python3 -u
      import json, os, sys
      last = 0
      def request(method):
          global last
          frame = json.loads(sys.stdin.readline())
          assert frame['method'] == method and frame['id'] > last
          last = frame['id']
          return frame['params']
      def send(**frame): print(json.dumps(frame), flush=True)
      def result(**data): send(id=last, result=data)
      request('initialize')
      with open('log','a') as f: print('init',os.getpid(),file=f)
      result()
      assert json.loads(sys.stdin.readline())['method']=='initialized'
      request('account/read')
      result()
      request('thread/start')
      result(thread=dict(id='sid'))
      for i in range(1,4):
          if i==2:
              assert request('thread/inject_items')['threadId']=='sid'
              result()
          if i==3:
              request('config/read')
              result(config=dict(model='base'))
              request('model/list')
              result(data=[dict(model='base',defaultReasoningEffort='low')])
          p=request('turn/start')
          assert p['threadId']=='sid' and p['input'][0]['text']==str(i)
          assert (p.get('model'),p.get('effort'))==[(None,None),('custom','high'),('base','low')][i-1]
          with open('log','a') as f: print('turn',os.getpid(),file=f)
          result(turn=dict(id=str(i)))
          send(method='turn/completed',params=dict(turn=dict(id=str(i),status='completed')))
      if '\#(end)'=='exit': sys.exit(2)
      if '\#(end)'=='error':
          request('turn/start')
          send(id=last,error=dict(code=-1,message='fixture failure'))
      sys.stdin.read()
      """#
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let adapter = CodexAdapter(instructions: "rules")
    defer { adapter.cancel() }
    adapter.keepsProcessAlive = true
    var exits = 0
    adapter.onProcessExit = { exits += 1 }
    var done: [Int] = []
    var errors: [Int] = []
    func wait(_ condition: () -> Bool) async throws {
      let deadline = ContinuousClock.now.advanced(by: .seconds(5))
      while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
      try #require(condition())
    }
    for turn in 1...3 {
      let emit: (RuntimeEvent) -> Void = {
        if case .done = $0 { done.append(turn) }
        if case .error = $0 { errors.append(turn) }
      }
      if turn == 1 {
        try adapter.start(binary: binary.path, directory: root.path, sessionID: nil, prompt: "1",
          images: [], session: { #expect($0 == "sid") }, emit: emit)
      } else {
        if turn == 3 && end == "timeout" { adapter.idleTimeout = .milliseconds(150) }
        try adapter.beginTurn(prompt: String(turn), images: [], model: turn == 2 ? "custom" : "",
          effort: turn == 2 ? "high" : "", handoff: turn == 2
            ? .init(context: "context", inline: "history", selected: [], omitted: []) : nil, emit: emit)
      }
      #expect(adapter.isRunningTurn && !adapter.canReuseForNextTurn)
      try await wait { done.count == turn || exits > 0 }
      try #require(done == Array(1...turn))
      if turn == 1 {
        checkResidentConfig(binary: binary.path, directory: root.path, permission: adapter.permissionMode,
          matches: adapter.matchesResidentConfig)
      }
    }
    let log = try String(contentsOf: root.appending(path: "log"), encoding: .utf8)
    let lines = log.split(separator: "\n").map { $0.split(separator: " ") }
    #expect(lines.map { $0.first } == ["init", "turn", "turn", "turn"])
    #expect(Set(lines.compactMap { $0.last }).count == 1)
    if end == "cancel" { adapter.cancel() }
    if end == "error" {
      try adapter.beginTurn(prompt: "fail", images: [], model: "", effort: "") {
        if case .error = $0 { errors.append(4) }
      }
    }
    try await wait { exits == 1 }
    #expect(errors == (end == "error" ? [4] : []))
    #expect(!adapter.isRunningTurn && !adapter.canReuseForNextTurn && !adapter.awaitingConfirmedExit)
  }
}
