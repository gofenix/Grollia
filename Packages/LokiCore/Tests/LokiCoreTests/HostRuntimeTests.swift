import Foundation
import SwiftData
import Testing

@testable import LokiCore

@MainActor @Suite(.serialized) struct HostRuntimeTests {
  @Test func startAcquiresLockBeforeOpeningStore() async throws {
    let directory = try isolatedDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appending(path: "Runtime.store")
    let runtime = HostRuntime(configuration: HostConfiguration(storeURL: storeURL))
    let store = try runtime.start(seed: true, runBackground: false)
    #expect(runtime.didAcquireLockBeforeOpen)
    #expect(runtime.storeOpened)
    #expect(runtime.lock?.isHeld == true)
    #expect(store.context.container.configurations.isEmpty == false)
    #expect(runtime.status.pid == getpid())
    runtime.stopAccepting()
    await runtime.stop()
  }

  @Test func secondHostIsRejectedBeforeOpeningDatabase() async throws {
    let directory = try isolatedDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appending(path: "Dual.store")
    let first = HostRuntime(configuration: HostConfiguration(storeURL: storeURL, role: .inProcess))
    try first.start(seed: true, runBackground: false)
    let firstPID = first.status.pid
    let firstClaims = first.claimCount()
    let second = HostRuntime(configuration: HostConfiguration(storeURL: storeURL, role: .independent))
    #expect(throws: HostError.self) {
      try second.start(seed: true, runBackground: false)
    }
    #expect(!second.storeOpened)
    #expect(second.lock == nil)
    #expect(first.status.pid == firstPID)
    #expect(first.claimCount() == firstClaims)
    await first.stop()
  }

  @Test func stopDrainReleaseLetsReplacementHostOpen() async throws {
    let directory = try isolatedDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appending(path: "Handoff.store")
    let first = HostRuntime(configuration: HostConfiguration(storeURL: storeURL))
    try first.start(seed: true, runBackground: false)
    let created = try first.submit(
      WorkspaceCommand(
        body: .createBot(
          name: "Handoff Bot", runtime: .pi, workdir: directory.path, shape: nil, color: nil,
          model: "", effort: "")))
    #expect(created.succeeded)
    await first.stop()
    #expect(first.lock == nil)
    #expect(!first.storeOpened)
    let second = HostRuntime(configuration: HostConfiguration(storeURL: storeURL))
    try second.start(seed: true, runBackground: false)
    let catalog = try second.catalog()
    #expect(catalog.agents.contains { $0.name == "Handoff Bot" })
    await second.stop()
  }

  @Test func workspaceCommandIsIdempotentAcrossRestart() async throws {
    let directory = try isolatedDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appending(path: "Idempotent.store")
    let command = WorkspaceCommand(
      body: .createBot(
        name: "Once Bot", runtime: .pi, workdir: directory.path, shape: nil, color: nil, model: "",
        effort: ""))
    let first = HostRuntime(configuration: HostConfiguration(storeURL: storeURL))
    try first.start(seed: true, runBackground: false)
    let initial = try first.submit(command)
    #expect(initial.succeeded)
    #expect(!initial.duplicate)
    let replay = try first.submit(command)
    #expect(replay.duplicate)
    await first.stop()

    let second = HostRuntime(configuration: HostConfiguration(storeURL: storeURL))
    try second.start(seed: true, runBackground: false)
    let recovered = try second.submit(command)
    #expect(recovered.duplicate)
    let altered = WorkspaceCommand(id: command.id, body: .createBot(
      name: "Changed Bot", runtime: .pi, workdir: directory.path, shape: nil, color: nil,
      model: "", effort: ""))
    #expect(throws: HostError.self) { try second.submit(altered) }
    let matches = try second.catalog().agents.filter { $0.name == "Once Bot" }
    #expect(matches.count == 1)
    await second.stop()
  }

  @Test func cursorGapRequiresSnapshotRecovery() async throws {
    let directory = try isolatedDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appending(path: "Cursor.store")
    let runtime = HostRuntime(configuration: HostConfiguration(storeURL: storeURL))
    try runtime.start(seed: true, runBackground: false)
    let start = runtime.cursor
    _ = try runtime.submit(
      WorkspaceCommand(
        body: .createBot(
          name: "Cursor Bot", runtime: .pi, workdir: directory.path, shape: nil, color: nil,
          model: "", effort: "")))
    let future = WorkspaceCursor(revision: runtime.cursor.revision + 25)
    let gap = try runtime.deltas(after: future)
    #expect(gap.gap)
    let snapshot = try runtime.recover(from: WorkspaceCursor(revision: 0))
    #expect(snapshot.catalog.agents.contains { $0.name == "Cursor Bot" })
    #expect(snapshot.cursor >= start)
    await runtime.stop()
  }

  @Test func callbackIsDeliveredOnceAfterClientDisconnect() async throws {
    let directory = try isolatedDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appending(path: "Callback.store")
    let runtime = HostRuntime(configuration: HostConfiguration(storeURL: storeURL, role: .independent))
    try runtime.start(seed: true, runBackground: false)
    let callback = DelegationCallback(
      source: "ci", scope: "local-standin", externalEventID: "ci-complete-1",
      correlationID: "wait-ci", revision: 1, upstreamSequence: 1, payload: "success")
    #expect(try runtime.injectCallback(callback))
    #expect(try runtime.injectCallback(callback))
    let receipts = runtime.journal?.callbackReceipts() ?? []
    #expect(receipts.filter { $0.externalEventID == "ci-complete-1" }.count == 1)
    let inbox = (try? runtime.store?.context.fetch(FetchDescriptor<DelegationInbox>())) ?? []
    #expect(inbox.filter { $0.externalEventID == "ci-complete-1" }.count == 1)
    await runtime.stop()

    let reopened = HostRuntime(configuration: HostConfiguration(storeURL: storeURL))
    try reopened.start(seed: true, runBackground: false)
    #expect(try reopened.injectCallback(callback))
    #expect(reopened.journal?.callbackReceipts().filter { $0.externalEventID == "ci-complete-1" }.count == 1)
    let again = (try? reopened.store?.context.fetch(FetchDescriptor<DelegationInbox>())) ?? []
    #expect(again.filter { $0.externalEventID == "ci-complete-1" }.count == 1)
    await reopened.stop()
  }

  @Test func backgroundExecutionUsesRealSessionStore() async throws {
    let directory = try isolatedDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appending(path: "Background.store")
    let runtime = HostRuntime(configuration: HostConfiguration(storeURL: storeURL))
    let store = try runtime.start(seed: true, runBackground: false)
    let created = try runtime.submit(
      WorkspaceCommand(
        body: .createBot(
          name: "Schedule Bot", runtime: .pi, workdir: directory.path, shape: nil, color: nil,
          model: "", effort: "")))
    let agentID = try #require(created.createdID)
    let threadID = try #require(try runtime.catalog().agents.first { $0.id == agentID }?.botThreadID)
    if let thread = store.fetchThread(threadID) {
      thread.binaryPath = "/nonexistent/loki-host-runtime"
      _ = store.save()
    }
    #expect(
      try runtime.submit(
        WorkspaceCommand(
          body: .teachTask(
            threadID: threadID, editing: nil, name: "Daily", prompt: "Write a note",
            dailyMinute: 9 * 60))
      ).succeeded)
    let due = try #require(store.fetchThread(threadID)?.savedTasks.first?.nextRun)
    try runtime.checkInitiative(now: due)
    try runtime.checkInitiative(now: due.addingTimeInterval(30))
    let workers = store.fetchThread(threadID)?.messages.filter { $0.savedTaskID != nil } ?? []
    #expect(workers.count == 1)
    await runtime.stop()
  }

  @Test func stoppedHostRefusesNewClaims() async throws {
    let directory = try isolatedDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let runtime = HostRuntime(
      configuration: HostConfiguration(storeURL: directory.appending(path: "Stopped.store")))
    try runtime.start(seed: true, runBackground: false)
    runtime.stopAccepting()
    #expect(throws: HostError.self) {
      _ = try runtime.submit(
        WorkspaceCommand(
          body: .createBot(
            name: "Nope", runtime: .pi, workdir: directory.path, shape: nil, color: nil, model: "",
            effort: "")))
    }
    await runtime.stop()
  }
}
