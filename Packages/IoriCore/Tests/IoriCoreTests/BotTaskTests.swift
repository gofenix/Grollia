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

  @Test func disabledBotSkipsDueRoutinesButKeepsTheirIndividualSettings() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Paused Bot fixture", runtime: .pi, workdir: "/tmp"))
    let thread = try #require(store.homeThread(for: bot))
    thread.binaryPath = "/nonexistent/iori-test-runtime"
    #expect(store.teachTask(name: "Daily", prompt: "Daily task", dailyMinute: 9 * 60, in: thread))
    #expect(store.teachTask(name: "Paused", prompt: "Paused task", dailyMinute: 9 * 60, in: thread))
    #expect(store.teachTask(name: "Manual", prompt: "Manual task", dailyMinute: nil, in: thread))
    let daily = try #require(thread.savedTasks.first)
    let paused = thread.savedTasks[1]
    let manual = thread.savedTasks[2]
    let due = try #require(daily.nextRun)
    store.pauseTask(paused.id, paused: true, in: thread)

    #expect(store.setBotEnabled(false, for: bot, now: due.addingTimeInterval(-60)))
    store.checkInitiative(now: due)
    #expect(thread.messages.isEmpty)
    #expect(thread.savedTasks.first?.nextRun == due)
    store.runTask(manual.id, in: thread)
    #expect(thread.messages.contains(where: { $0.savedTaskID == manual.id }))

    let resumedAt = due.addingTimeInterval(30)
    #expect(store.setBotEnabled(true, for: bot, now: resumedAt))
    store.checkInitiative(now: resumedAt)
    #expect(!thread.messages.contains(where: { $0.savedTaskID == daily.id }))
    #expect(thread.savedTasks[1].id == paused.id)
    #expect(thread.savedTasks[1].nextRun == nil)
    #expect(thread.savedTasks[2].id == manual.id)
    #expect(thread.savedTasks[2].nextRun == nil)
    let next = try #require(thread.savedTasks.first?.nextRun)
    #expect(next > resumedAt)
    store.checkInitiative(now: next)
    #expect(thread.messages.filter { $0.savedTaskID == daily.id }.count == 1)
    #expect(!thread.messages.contains(where: { $0.savedTaskID == paused.id }))
  }

  @Test func removingRoutinePreservesRunningWorkAndHistory() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(name: "Removed fixture", runtime: .pi, workdir: "/tmp"))
    let thread = try #require(store.homeThread(for: bot))
    #expect(store.teachTask(name: "Daily", prompt: "Write a note", dailyMinute: 540, in: thread))
    let task = try #require(thread.savedTasks.first)
    let due = try #require(task.nextRun)

    let completed = Message(role: .assistant, text: "Prior result", sequence: 0)
    completed.kind = .workerTask
    completed.dispatchedTask = task.prompt
    completed.savedTaskID = task.id
    completed.run = Run(status: .completed)
    let running = Message(role: .assistant, text: "", sequence: 1)
    running.kind = .workerTask
    running.dispatchedTask = task.prompt
    running.savedTaskID = task.id
    running.run = Run(status: .running)
    thread.messages.append(contentsOf: [completed, running])
    #expect(store.save())

    store.removeTask(task.id, in: thread)
    store.runTask(task.id, in: thread)
    store.checkInitiative(now: due)
    #expect(thread.savedTasks.isEmpty)
    #expect(thread.messages.count == 2)
    #expect(running.run?.status == .running && !running.hidden)
    #expect(completed.run?.status == .completed && completed.text == "Prior result")
  }
}
