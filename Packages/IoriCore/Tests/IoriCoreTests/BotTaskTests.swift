import Foundation
import SwiftData
import Testing

@testable import IoriCore

@MainActor struct BotTaskTests {
  @Test func editingAStoredRoutineKeepsItsIdentityAndPausedState() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Routine fixture", runtime: .pi, workdir: "/tmp"))
    let thread = try #require(store.homeThread(for: bot))
    #expect(store.teachTask(name: "Local reminder", prompt: "Before", dailyMinute: 540, in: thread))
    let id = try #require(thread.savedTasks.first?.id)
    store.pauseTask(id, paused: true, in: thread)
    #expect(store.teachTask(editing: id, name: "Updated", prompt: "After", dailyMinute: 600, in: thread))
    #expect(thread.savedTasks.count == 1)
    #expect(thread.savedTasks.first?.id == id)
    #expect(thread.savedTasks.first?.prompt == "After")
    #expect(thread.savedTasks.first?.dailyMinute == 600)
    #expect(thread.savedTasks.first?.nextRun == nil)
    store.pauseTask(id, paused: false, in: thread)
    #expect(thread.savedTasks.first?.nextRun != nil)
  }

  @Test func savedTasksSurviveReloadAndOnlyEnqueueOncePerDay() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Tasks.store")
    let id: UUID
    let due: Date
    do {
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext)
      let agent = Agent(name: "Pi test bot", runtime: .pi)
      container.mainContext.insert(agent)
      let thread = try #require(store.homeThread(for: agent))
      #expect(store.teachTask(name: "Daily note", prompt: "Write a note", dailyMinute: 9 * 60, in: thread))
      let task = try #require(thread.savedTasks.first)
      id = task.id
      due = try #require(task.nextRun)
      #expect(thread.messages.isEmpty)
    }
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    let thread = try #require(container.mainContext.fetch(FetchDescriptor<ChatThread>()).first)
    thread.binaryPath = "/nonexistent/grollia-test-runtime"
    #expect(thread.savedTasks.first?.id == id)
    store.checkInitiative(now: due)
    store.checkInitiative(now: due.addingTimeInterval(30))
    let workers = thread.messages.filter { $0.savedTaskID == id }
    #expect(workers.count == 1)
    #expect(workers.first?.dispatchedTask == "Write a note")
    let next = try #require(thread.savedTasks.first?.nextRun)
    #expect(next > due)
    store.pauseTask(id, paused: true, in: thread)
    store.checkInitiative(now: next)
    #expect(thread.savedTasks.first?.nextRun == nil)
    #expect(thread.messages.filter { $0.savedTaskID == id }.count == 1)
  }

  @Test func overdueDayIsSkippedAndOnDemandTaskStaysIdle() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "Pi test bot", runtime: .pi)
    container.mainContext.insert(agent)
    let thread = try #require(store.homeThread(for: agent))
    #expect(store.teachTask(name: "Daily note", prompt: "Write a note", dailyMinute: 9 * 60, in: thread))
    #expect(store.teachTask(name: "Manual note", prompt: "Write once", dailyMinute: nil, in: thread))
    let first = try #require(thread.savedTasks.first?.nextRun)
    let reopened = try #require(Calendar.current.date(byAdding: .day, value: 5, to: first))
    store.checkInitiative(now: reopened)
    #expect(thread.messages.isEmpty)
    let next = try #require(thread.savedTasks.first?.nextRun)
    #expect(next > reopened)
    #expect(thread.savedTasks.last?.nextRun == nil)
  }

  @Test func manuallyRunningAPausedRoutineKeepsItPaused() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Manual routine fixture", runtime: .pi, workdir: "/tmp"))
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/nonexistent/iori-test-runtime"
    #expect(store.teachTask(name: "Daily note", prompt: "Write a note", dailyMinute: 540, in: thread))
    let id = try #require(thread.savedTasks.first?.id)
    store.pauseTask(id, paused: true, in: thread)
    store.runTask(id, in: thread)

    #expect(thread.savedTasks.first?.nextRun == nil)
    let worker = try #require(thread.messages.first(where: { $0.savedTaskID == id }))
    #expect(worker.isWorkerTask)
    #expect(worker.dispatchedTask == "Write a note")
  }
}
