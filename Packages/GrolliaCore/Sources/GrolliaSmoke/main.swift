import Foundation
import GrolliaCore
import SwiftData

/// Explicit opt-in integration probe using exactly the app's SessionStore and adapter.
@main struct Smoke {
  @MainActor static func main() async {
    do { try await run() } catch {
      print("LIVE PROBE FAILED: \(error.localizedDescription)")
      exit(1)
    }
  }
  @MainActor static func run() async throws {
    guard (2...3).contains(CommandLine.arguments.count) else {
      throw RuntimeFailure("Pass a writable working directory")
    }
    let directory = CommandLine.arguments[1]
    let runtime =
      CommandLine.arguments.count == 3
      ? RuntimeKind(rawValue: CommandLine.arguments[2]) ?? .codex : .codex
    let url = URL(filePath: directory).appending(
      path: ".build/live-probe-\(UUID().uuidString).store")
    let id = try await firstTurn(url: url, directory: directory, runtime: runtime)
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let thread = try requireThread(container)
    guard thread.cliSessionID == id else { throw RuntimeFailure("Persisted session id changed") }
    guard
      store.send(
        "What greeting word did I ask you to remember? Reply with only that word.", in: thread)
    else { throw RuntimeFailure(store.errorMessage ?? "Send failed") }
    try await wait(store: store, thread: thread)
    guard thread.cliSessionID == id else { throw RuntimeFailure("Second turn changed sessions") }
    guard thread.orderedMessages.last?.text.contains("HELLO-GROLLIA") == true else {
      throw RuntimeFailure("Second turn did not recall the greeting word")
    }
    print("CONTINUITY VERIFIED \(id)")
    print(thread.orderedMessages.last?.text ?? "")
  }
  @MainActor static func requireThread(_ container: ModelContainer) throws -> ChatThread {
    guard let thread = try container.mainContext.fetch(FetchDescriptor<ChatThread>()).first else {
      throw RuntimeFailure("No persisted thread")
    }
    return thread
  }
  @MainActor static func firstTurn(url: URL, directory: String, runtime: RuntimeKind) async throws
    -> String
  {
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    try store.seedIfNeeded()
    guard
      let agent = try container.mainContext.fetch(FetchDescriptor<Agent>()).first(where: {
        $0.runtime == runtime
      }),
      let thread = store.createThread(agent: agent)
    else { throw RuntimeFailure("No Codex agent") }
    thread.workingDirectory = directory
    guard
      store.send(
        "Remember the greeting word HELLO-GROLLIA. Reply with only that word. Do not use tools.",
        in: thread)
    else { throw RuntimeFailure(store.errorMessage ?? "Send failed") }
    try await wait(store: store, thread: thread)
    guard let id = thread.cliSessionID else { throw RuntimeFailure("No CLI thread id") }
    print("FIRST TURN \(id)")
    print(thread.orderedMessages.last?.text ?? "")
    return id
  }
  @MainActor static func wait(store: SessionStore, thread: ChatThread) async throws {
    for _ in 0..<600 {
      if let adapter = store.active[thread.id], !adapter.permissions.isEmpty {
        store.cancel(thread)
        throw RuntimeFailure("Permission requires interactive user approval. Probe stopped.")
      }
      if store.active[thread.id] == nil {
        guard thread.orderedMessages.last?.run?.status == .completed else {
          throw RuntimeFailure(thread.orderedMessages.last?.text ?? "Run failed")
        }
        return
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    store.cancel(thread)
    throw RuntimeFailure("Live probe timed out after 60 seconds")
  }
}
