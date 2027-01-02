import Foundation
import Testing
@testable import LokiCore

/// Opt in only on a Mac with Magpie and Pi configured for this subscription.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["LOKI_LIVE_PI_COLLEAGUE"] == "1"))
func livePiAutonomousColleague() async throws {
  let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  let container = try Persistence.makeContainer(inMemory: true)
  let store = SessionStore(context: container.mainContext, controlBridgeBaseDirectory: root)
  defer {
    store.cancelAll()
    try? FileManager.default.removeItem(at: root)
  }
  let bot = try #require(store.createBot(name: "Loki", runtime: .pi, workdir: root.path,
    selection: .init(model: "magpie/codex/gpt-6-luna")))
  let thread = try #require(store.homeThread(for: bot))
  func until(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(90)
    while !condition(), ContinuousClock.now < deadline {
      if let error = thread.messages.compactMap({ $0.run?.errorMessage }).first {
        throw RuntimeFailure(error)
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    try #require(condition(), "Timed out. Turns: \(thread.messages.map { $0.text.prefix(150) })")
  }
  try #require(store.send("My ferry is Iris 62. Wait 30 seconds using sleep, then tell me exactly 'Iris ready'. I will keep chatting.", in: thread))
  try await until { store.colleagueListJobs(in: thread).contains { $0.status == .running } }
  try #require(store.send("Only give me the sum of 25 and 17.", in: thread))
  try await until { thread.messages.contains { $0.text.contains("42") && $0.role == .assistant && !$0.isWorkerTask && !$0.hidden } }
  #expect(store.colleagueListJobs(in: thread).first?.status == .running)
  try #require(store.send("What is the name and number of my ferry? Answer briefly.", in: thread))
  try await until { thread.messages.contains { $0.text.contains("Iris 62") && $0.role == .assistant && !$0.isWorkerTask && !$0.hidden && $0.sequence >= 5 } }
  try await until { thread.messages.contains {
    $0.isProactive && !$0.hidden && $0.role == .assistant && $0.run?.status == .completed && $0.text.contains("Iris ready")
  } }
  #expect(store.colleagueListJobs(in: thread).count == 1)
  for item in thread.orderedMessages where !item.hidden {
    print("Live Pi \(item.createdAt) \(item.role.rawValue): \(item.text.prefix(180))")
  }
}
