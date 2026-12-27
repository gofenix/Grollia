import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor final class ResidentFixture {
  let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  let container: ModelContainer
  let store: SessionStore
  let thread: ChatThread
  let runtime: RuntimeKind

  init(_ runtime: RuntimeKind) throws {
    self.runtime = runtime
    container = try Persistence.makeContainer(inMemory: true)
    store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "Fixture", runtime: runtime)
    agent.model = "a"
    thread = ChatThread(title: "Fixture", agent: agent)
    agent.botThreadID = thread.id
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    thread.workingDirectory = root.path
    let binary = root.appending(path: runtime.rawValue)
    thread.binaryPath = binary.path
    try Self.script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    container.mainContext.insert(agent)
    container.mainContext.insert(thread)
    try container.mainContext.save()
  }

  func close() {
    store.cancelAll()
    try? FileManager.default.removeItem(at: root)
  }

  var connection: AnyObject? {
    runtime == .codex ? store.residentCodex[thread.id] : store.residentAntigravity[thread.id]
  }

  func turn(fail: Bool = false) async throws {
    try #require(store.send(fail ? "fixture-fail" : "hello", in: thread))
    let reply = try #require(thread.orderedMessages.last)
    let deadline = ContinuousClock.now + .seconds(5)
    while reply.run?.status == .running && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(1))
    }
    try #require(reply.run?.status == (fail ? .failed : .completed), "Error: \(reply.run?.errorMessage ?? "-")")
    #expect(store.active[thread.id] == nil)
  }

  private static let script = #"""
    #!/usr/bin/python3 -u
    import json, os, sys
    model = 'a'
    def options():
        return [dict(id='model',type='select',currentValue=model,options=[dict(value='a'),dict(value='b')])]
    for line in sys.stdin:
        frame = json.loads(line)
        if 'id' not in frame: continue
        method = frame['method']
        p = frame.get('params', {})
        def send(**fields): print(json.dumps(fields), flush=True)
        def result(**fields): send(id=frame['id'],result=fields)
        if method == 'initialize':
            result(agentInfo=dict(version='1.6.4'),agentCapabilities=dict(_meta=dict(antigravity=dict(systemPrompt=dict(append=True)))))
        elif method in ('thread/start','thread/resume'): result(thread=dict(id='sid'))
        elif method == 'config/read': result(config=dict(model=model,model_reasoning_effort='low'))
        elif method in ('session/new','session/load','session/resume'): result(sessionId='sid',configOptions=options())
        elif method == 'session/set_config_option':
            model = p['value']
            result(configOptions=options())
        elif method in ('turn/start','session/prompt'):
            with open('turns','a') as f: print(os.getpid(),p.get('model',model),file=f)
            if 'fixture-fail' in line: send(id=frame['id'],error=dict(code=-1,message='fixture failure'))
            elif method == 'session/prompt': result(stopReason='end_turn')
            else:
                turn = dict(id=str(frame['id']),status='completed')
                result(turn=turn)
                send(method='turn/completed',params=dict(turn=turn))
        else: result()
    """#
}

@MainActor struct SessionResidentTests {
  @Test(arguments: [RuntimeKind.codex, .agy])
  func reuseSwitchDiscardAndError(_ runtime: RuntimeKind) async throws {
    let fixture = try ResidentFixture(runtime)
    defer { fixture.close() }
    try await fixture.turn()
    let original = try #require(fixture.connection)
    try await fixture.turn()
    #expect(fixture.connection === original)
    try #require(fixture.store.selectHarness(runtime, model: .init(model: "b"), in: fixture.thread))
    try await fixture.turn()
    #expect(fixture.connection === original)
    let lines = try String(contentsOf: fixture.root.appending(path: "turns"), encoding: .utf8).split(separator: "\n")
    #expect(lines.map { $0.split(separator: " ").last } == ["a", "a", "b"])
    #expect(Set(lines.map { $0.split(separator: " ").first }).count == 1)
    fixture.thread.agent?.permissionMode = "plan"
    try await fixture.turn()
    #expect(fixture.connection !== original)
    try await fixture.turn(fail: true)
    #expect(fixture.connection == nil)
  }
}
