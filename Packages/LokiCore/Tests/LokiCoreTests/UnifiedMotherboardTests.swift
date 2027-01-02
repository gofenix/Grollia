import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor struct UnifiedMotherboardTests {
  @Test func localChatDoesNotCreateACredential() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Offline", runtime: .local, workdir: "/tmp"))
    let thread = try #require(store.homeThread(for: bot))
    let stream = StreamAdapter(runtime: .local)
    store.configureColleague(stream, runtime: .local, thread: thread, run: Run(status: .running),
      bot: bot, jobID: nil, isWorker: false)
    #expect(store.controlBridge == nil)
    #expect(stream.extraEnvironment.isEmpty && stream.instructions.isEmpty && stream.extraSkills.isEmpty)
  }

  // The fixture speaks native RPC, app-server, ACP, stream-json or HTTP/SSE. Only the model is simulated.
  @Test(arguments: [RuntimeKind.pi, .agy, .opencode, .claude, .codex])
  func commandsAndWakesWhilePrimaryIsBusy(_ runtime: RuntimeKind) async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext, controlBridgeBaseDirectory: root)
    defer { store.cancelAll(); try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: runtime.rawValue)
    try Self.fixture.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let bot = try #require(store.createBot(name: "Test", runtime: runtime, workdir: root.path))
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = binary.path
    store.colleagueEnvironmentProvider = { _, _, _, worker in ["ROLE": worker ? "worker" : "host"] }
    try #require(store.send("hold-primary", in: thread))
    let primary = try #require(thread.orderedMessages.last)
    try #require(store.send("start-controls", in: thread))
    let side = try #require(thread.orderedMessages.last)
    let deadline = ContinuousClock.now + .seconds(12)
    var events: [BotEvent] = []
    repeat {
      try await Task.sleep(for: .milliseconds(30))
      events = try container.mainContext.fetch(FetchDescriptor<BotEvent>())
      if events.count == 2 && events.allSatisfy({ $0.status == .consumed }) { break }
    } while ContinuousClock.now < deadline && side.run?.status != .failed
    #expect(primary.run?.status == .running)
    #expect(side.run?.status == .completed && side.hidden, "\(side.run?.errorMessage ?? "")")
    #expect(events.contains { $0.kind == .workerFinished && $0.status == .consumed })
    #expect(events.contains { $0.kind == .timerFired && $0.status == .consumed })
    #expect(thread.messages.filter { $0.isProactive }.allSatisfy { $0.hidden })
    #expect(!thread.messages.contains { $0.scheduleRaw == "wrap" })
    #expect(store.colleagueListJobs(in: thread).first?.status == .succeeded)
  }

  private static let fixture = #"""
    #!/usr/bin/python3 -u
    import json, os, sys, subprocess, pathlib, time
    if '--version' in sys.argv: print('2.1.0'); sys.exit()
    if '--help' in sys.argv: print('--append-system-prompt'); sys.exit()
    root = pathlib.Path(sys.argv[0]).parent
    assert os.environ['LOKI_CTL_SOCKET'] and os.environ['LOKI_CTL_TOKEN']
    assert os.environ['PATH'].split(':')[0] == str(root / 'bin')
    def ctl(*args):
        return subprocess.check_output(['loki-ctl', *args], text=True)
    def turn(msg, hint):
        assert 'loki-ctl' in hint
        if '--skill' not in sys.argv:
            assert 'See '+str(root / 'Skills/loki-colleague/SKILL.md')+' for loki-ctl usage.' in hint
        if os.environ['ROLE'] == 'worker': return 'job completed'
        if 'New events for this conversation' in msg:
            ctl('silent')
        elif 'Current user message' in msg:
            job = ctl('job','start','fixture-task').split()[0]
            assert job in ctl('job','list')
            ctl('remind','1','fixture-alarm')
            ctl('silent')
        else: time.sleep(20)
        return ''
    if 'serve' in sys.argv:
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        from queue import Queue
        events = Queue()
        class API(BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                if self.path.endswith('/event'):
                    self.send_header('Content-Type','text/event-stream')
                    self.end_headers()
                    self.wfile.write(b': ready\n\n')
                    while True: self.wfile.write(('data: '+json.dumps(events.get())+'\n\n').encode())
                self.end_headers()
                self.wfile.write(b'{"version":"2.1.0","id":"s"}')
            def do_POST(self):
                data=json.loads(self.rfile.read(int(self.headers.get('Content-Length',0))) or '{}')
                if 'value' in data: self.server.hint=data['value']
                if 'text' in data:
                    text=turn(data['text'],self.server.hint)
                    if text: events.put(dict(type='session.text.delta',data=dict(sessionID='s',delta=text)))
                    events.put(dict(type='session.execution.succeeded',data=dict(sessionID='s')))
                self.do_GET()
            do_PUT=do_POST
        port=int(sys.argv[-1].split('=')[1])
        http=ThreadingHTTPServer(('127.0.0.1',port),API)
        print('listening on http://127.0.0.1:'+str(port))
        http.serve_forever()
    for line in sys.stdin:
        req=json.loads(line)
        if 'app-server' in sys.argv:
            if 'id' not in req: continue
            method=req['method']
            result={}
            if method in ('thread/start','thread/resume'):
                hint=req['params']['developerInstructions']
                result=dict(thread=dict(id='s'))
            elif method=='turn/start':
                turn(line,hint)
                result=dict(turn=dict(id=str(req['id']),status='completed'))
            print(json.dumps(dict(id=req['id'],result=result)))
            if method=='turn/start': print(json.dumps(dict(method='turn/completed',params=result)))
        elif 'acp' in sys.argv:
            method=req['method']
            result={}
            if method=='session/new': result=dict(sessionId='s')
            if method=='session/prompt':
                msg=req['params']['prompt'][0]['text']
                text=turn(msg,msg)
                if text: print(json.dumps(dict(jsonrpc='2.0',method='session/update',params=dict(sessionId='s',
                    update=dict(sessionUpdate='agent_message_chunk',content=dict(type='text',text=text))))))
                result=dict(stopReason='end_turn')
            print(json.dumps(dict(jsonrpc='2.0',id=req['id'],result=result)))
        elif '--skill' in sys.argv:
            text=turn(req['message'],' '.join(sys.argv))
            if text: print(json.dumps(dict(type='message_update',assistantMessageEvent=dict(type='text_delta',delta=text))))
            print('{"type":"agent_settled"}')
        else:
            text=turn(req['message']['content'],' '.join(sys.argv))
            print(json.dumps(dict(type='result',session_id='s',result=text,is_error=False)))
    """#
}
