import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor struct ResidentModelTests {
  @Test(arguments: ["claude", "opus", "pi"])
  func refreshOnlyWhenTheEffectiveModelChanges(_ selection: String) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime: RuntimeKind = selection == "pi" ? .pi : .claude
    let binary = root.appending(path: runtime.rawValue)
    // Imitate a CLI that restores the saved model on resume unless --model overrides it.
    let script = """
      #!/usr/bin/python3 -u
      import json, os, sys, uuid
      if '--help' in sys.argv:
          print("--model <model> Example 'opus' or 'sonnet'\\n--effort <level> (low, high)\\n--append-system-prompt <text> Prompt")
          sys.exit()
      def arg(flag, fallback):
          return sys.argv[sys.argv.index(flag)+1] if flag in sys.argv else fallback
      pi = '--session-id' in sys.argv
      session = arg('--session-id' if pi else '--resume', str(uuid.uuid4()))
      config = json.load(open('settings.json'))
      default = config['defaultProvider']+'/'+config['defaultModel'] if pi else config['model']
      model = arg('--model', 'stale' if os.path.exists('started') else default)
      if model == 'opus': model = config['env']['ANTHROPIC_DEFAULT_OPUS_MODEL']
      if model == 'sonnet': model = 'test/C'
      model += arg('--effort' if not pi else '--thinking', '')
      open('started','a').close()
      for line in sys.stdin:
          if pi:
              print(json.dumps({'type':'message_update','assistantMessageEvent':{'type':'text_delta','delta':model}}))
              print('{"type":"agent_settled"}')
          else:
              print(json.dumps({'type':'result','session_id':session,'is_error':False,'result':model}))
      """
    try script.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    defer { store.cancelAll(); withExtendedLifetime(container) {} }
    store.streamEnvironment = ["CLAUDE_CONFIG_DIR": root.path, "PI_CODING_AGENT_DIR": root.path]
    let agent = Agent(name: "Resident", runtime: runtime)
    agent.defaultWorkdir = root.path
    if selection == "opus" { agent.model = selection }
    container.mainContext.insert(agent)
    let thread = try #require(store.homeThread(for: agent))
    thread.binaryPath = binary.path
    var previous: StreamAdapter?
    var session: String?
    for (index, expected) in ["A", "A", "B", "C", "Chigh", "Chigh", "B"].enumerated() {
      let model = index < 2 ? "A" : index == 5 ? "ignored" : "B"
      if index == 3 {
        agent.model = runtime == .pi ? "test/C" : "sonnet"
      } else if index == 4 {
        agent.effort = "high"
      } else if index == 6 {
        agent.model = ""
        agent.effort = ""
      }
      let config: [String: Any] = [
        "model": selection == "opus" && index < 6 ? "unused/\(index)" : "test/\(model)",
        "env": ["ANTHROPIC_DEFAULT_OPUS_MODEL": selection == "opus" ? "test/\(model)" : "unused/\(index)"],
        "defaultProvider": "test", "defaultModel": model, "unrelated": index,
      ]
      try JSONSerialization.data(withJSONObject: config).write(to: root.appending(path: "settings.json"))
      #expect(store.send("turn \(index)", in: thread))
      for _ in 0..<400 where store.isBusy(thread) { try await Task.sleep(for: .milliseconds(10)) }
      let reply = try #require(thread.orderedMessages.last)
      #expect(reply.run?.status == .completed)
      #expect(reply.text == "test/\(expected)")
      let adapter = try #require(store.resident[thread.id])
      if index == 0 {
        let id = try #require(thread.cliSessionID)
        session = id
      }
      #expect((adapter === previous) == (index == 1 || index == 5))
      previous = adapter
      #expect(thread.cliSessionID == session)
    }
  }
}
