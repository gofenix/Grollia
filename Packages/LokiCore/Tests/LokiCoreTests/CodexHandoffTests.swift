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
