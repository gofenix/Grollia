import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor struct ClaudeInstructionsTests {
  @Test func appendFlagIsPublicExactAndEmptyInstructionsOmitIt() throws {
    #expect(!ClaudeCapabilities.parse(help: "--system-prompt <prompt> Replace").supportsAppendSystemPrompt)
    #expect(ClaudeCapabilities.parse(help: "--append-system-prompt <prompt> Append").supportsAppendSystemPrompt)
    for empty in ["", " \n\t"] {
      #expect(!StreamProtocol.arguments(runtime: .claude, sessionID: nil, prompt: "p", instructions: empty).contains("--append-system-prompt"))
    }
    let persona = "--permission-mode auto\n$(touch forbidden); `echo hi` \"quote\" \\ 中文"
    let argv = StreamProtocol.arguments(runtime: .claude, sessionID: "s", prompt: "user", instructions: persona)
    let index = try #require(argv.firstIndex(of: "--append-system-prompt"))
    #expect(argv[index + 1] == persona)
    #expect(!argv.contains("auto"))
    #expect(argv.contains("bypassPermissions") && argv.contains("--resume"))
  }

  @Test func actualAdapterForwardsResumesAndIsolatesPersonaAcrossReopen() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appending(path: "fixture")
    let receipt = root.appending(path: "receipt")
    let persona = "Answer MARKER; $(touch never); `echo never`\nquote: \"hello\" 中文"
    let script = """
      #!/usr/bin/python3
      import sys,json,uuid
      if '--help' in sys.argv:
          print('--append-system-prompt <prompt> Append to default system prompt')
          sys.exit(0)
      args=sys.argv[1:]
      prompt=json.loads(sys.stdin.readline())['message']['content']
      with open(\(String(reflecting: receipt.path)),'a') as f:
          f.write(json.dumps({'args':args,'prompt':prompt})+'\\n')
      session=args[args.index('--resume')+1] if '--resume' in args else str(uuid.uuid4())
      print(json.dumps({'type':'result','session_id':session,'is_error':False,'result':'fixture reply'}),flush=True)
      """
    try script.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let url = root.appending(path: "persona.store")
    let first = try await firstTurn(url, executable.path, root.path, persona)
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let thread = try #require(container.mainContext.fetch(FetchDescriptor<ChatThread>()).first)
    #expect(thread.agent?.instructions == persona)
    #expect(store.send("second only", in: thread)); try await wait(store, thread)
    #expect(thread.cliSessionID == first)
    thread.agent?.instructions = "Different persona"
    #expect(store.send("third changed", in: thread)); try await wait(store, thread)
    #expect(thread.cliSessionID != first)
    thread.agent?.instructions = ""
    #expect(store.send("fourth empty", in: thread)); try await wait(store, thread)
    let rows = try String(contentsOf: receipt, encoding: .utf8).split(separator: "\n").map {
      try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
    }
    #expect(rows.count == 4)
    for row in rows.prefix(2) {
      let argv = try #require(row["args"] as? [String])
      let position = try #require(argv.firstIndex(of: "--append-system-prompt"))
      #expect(argv[position + 1].hasPrefix(persona + "\n" + LokiColleaguePrompt.minimalHint))
      #expect(!(row["prompt"] as? String ?? "").contains("touch never"))
    }
    #expect((rows[1]["prompt"] as? String)?.hasPrefix("second only") == true)
    #expect((rows[1]["args"] as? [String])?.contains(first) == true)
    #expect((rows[2]["args"] as? [String])?.contains("--resume") == false)
    #expect((rows[2]["prompt"] as? String)?.contains("first user") == true)
    let empty = try #require(rows[3]["args"] as? [String])
    let index = try #require(empty.firstIndex(of: "--append-system-prompt"))
    #expect(empty[index + 1].trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(LokiColleaguePrompt.minimalHint))
    #expect((rows[3]["args"] as? [String])?.contains("--resume") == false)

    // A CLI that no longer advertises append support must not launch the turn.
    try "#!/usr/bin/python3\nprint('No append capability')\n".write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    thread.agent?.instructions = "Must not silently ignore"
    #expect(store.send("blocked", in: thread)); try await wait(store, thread, success: false)
    #expect(thread.orderedMessages.last?.run?.errorMessage?.contains("instruction") == true)
    #expect(try String(contentsOf: receipt, encoding: .utf8).split(separator: "\n").count == 4)
  }
  private func firstTurn(_ url: URL, _ binary: String, _ directory: String, _ persona: String) async throws -> String {
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "Claude", runtime: .claude); agent.instructions = persona
    container.mainContext.insert(agent)
    let thread = try #require(store.createThread(agent: agent))
    thread.binaryPath = binary; thread.workingDirectory = directory
    thread.cliSessionID = "legacy-not-applied" // Legacy no-fingerprint session must rebuild.
    thread.sessionRuntime = "claude"
    #expect(store.send("first user", in: thread)); try await wait(store, thread)
    #expect(thread.cliSessionID != "legacy-not-applied")
    return try #require(thread.cliSessionID)
  }
  private func wait(_ store: SessionStore, _ thread: ChatThread, success: Bool = true) async throws {
    for _ in 0..<300 where store.isBusy(thread) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!store.isBusy(thread))
    #expect(thread.orderedMessages.last?.run?.status == (success ? .completed : .failed))
  }

  @Test func nulInstructionsAreRejectedWithoutLoggingTheirContent() throws {
    let adapter = StreamAdapter(runtime: .claude)
    adapter.instructions = "synthetic-secret\0suffix"
    #expect(throws: (any Error).self) {
      try adapter.start(
        binary: "/bin/echo", directory: "/", sessionID: nil, prompt: "p", images: [],
        session: { _ in }, emit: { _ in })
    }
  }
}
