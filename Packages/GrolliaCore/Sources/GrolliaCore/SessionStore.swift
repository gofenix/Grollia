import Foundation
import Observation
import SwiftData

@MainActor public enum Persistence {
  public static let schema = Schema([
    Agent.self, ChatThread.self, Message.self, Run.self, ToolStep.self,
  ])

  public static func makeContainer(at url: URL? = nil, inMemory: Bool = false) throws
    -> ModelContainer
  {
    let configuration: ModelConfiguration
    if inMemory {
      configuration = ModelConfiguration(
        schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
    } else {
      let storeURL: URL
      if let url {
        storeURL = url
      } else {
        storeURL = try FileManager.default.url(
          for: .applicationSupportDirectory,
          in: .userDomainMask, appropriateFor: nil, create: true
        )
        .appending(path: "Grollia", directoryHint: .isDirectory).appending(path: "Grollia.store")
      }
      try FileManager.default.createDirectory(
        at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      configuration = ModelConfiguration(schema: schema, url: storeURL, cloudKitDatabase: .none)
    }
    return try ModelContainer(for: schema, configurations: [configuration])
  }
}

@MainActor @Observable public final class SessionStore {
  public let context: ModelContext
  public var errorMessage: String?
  public init(context: ModelContext) { self.context = context }

  public var active: [UUID: any RuntimeConnection] = [:]
  private var started: [UUID: Date] = [:]

  public func seedIfNeeded() throws {
    if try context.fetchCount(FetchDescriptor<Agent>()) == 0 {
      for (name, runtime) in [
        ("Codex", RuntimeKind.codex), ("Claude Code", .claude), ("Pi / omp", .pi), ("agy", .agy),
      ] {
        context.insert(Agent(name: name, runtime: runtime))
      }
    }
    // A process cannot survive app relaunch. Preserve partial output honestly.
    for run in try context.fetch(FetchDescriptor<Run>()) where run.status == .running {
      run.status = .failed
      run.message?.text += "\n\nRun interrupted when Grollia closed."
    }
    try context.save()
  }

  public func createThread(agent: Agent) -> ChatThread? {
    let thread = ChatThread(title: "New conversation", agent: agent)
    context.insert(thread)
    guard save() else { return nil }
    return thread
  }

  @discardableResult public func send(_ prompt: String, in thread: ChatThread) -> Bool {
    let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, thread.kind == .direct, active[thread.id] == nil else { return false }
    let runtime = thread.agent?.runtime ?? .codex
    guard let binary = RuntimeDiscovery.find(runtime, override: thread.binaryPath) else {
      errorMessage = "CLI was not found. Set an absolute executable path in the thread settings."
      return false
    }
    var isDirectory: ObjCBool = false
    guard thread.workingDirectory.hasPrefix("/"),
      FileManager.default.fileExists(atPath: thread.workingDirectory, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      errorMessage = "Choose an existing absolute working directory."
      return false
    }
    let sequence = (thread.messages.map(\.sequence).max() ?? -1) + 1
    let user = Message(role: .user, text: text, sequence: sequence)
    let reply = Message(role: .assistant, text: "", sequence: sequence + 1)
    let run = Run(status: .running)
    reply.run = run
    thread.messages.append(contentsOf: [user, reply])
    if sequence == 0 { thread.title = String(text.prefix(60)) }
    thread.updatedAt = .now
    thread.draft = ""
    guard save() else { return false }
    let adapter: any RuntimeConnection =
      runtime == .codex ? CodexAdapter() : StreamAdapter(runtime: runtime)
    active[thread.id] = adapter
    started[thread.id] = .now
    do {
      try adapter.start(
        binary: binary, directory: thread.workingDirectory, sessionID: thread.cliSessionID,
        prompt: text,
        session: { [weak self] id in
          thread.cliSessionID = id
          run.cliSessionID = id
          if self?.save() == false { self?.cancel(thread) }
        }, emit: { [weak self] event in self?.apply(event, reply: reply, thread: thread) })
    } catch { apply(.error(error.localizedDescription), reply: reply, thread: thread) }
    return true
  }

  private func apply(_ event: RuntimeEvent, reply: Message, thread: ChatThread) {
    guard let run = reply.run else { return }
    run.duration = Date.now.timeIntervalSince(started[thread.id] ?? .now)
    switch event {
    case .text(let delta): reply.text += delta
    case .thinking(let delta): reply.thinking += delta
    case .toolUse(let id, let name, let summary):
      if !run.steps.contains(where: { $0.callID == id }) {
        run.steps.append(
          ToolStep(callID: id, name: name, summary: summary, duration: 0, sequence: run.steps.count)
        )
      }
    case .toolResult(let id, let summary):
      if let step = run.steps.first(where: { $0.callID == id }) {
        step.result = summary
        step.duration = Date.now.timeIntervalSince(step.startedAt)
      } else {
        run.steps.append(
          ToolStep(
            callID: id, name: "Tool", summary: "Completed tool", result: summary, duration: 0,
            sequence: run.steps.count))
      }
    case .error(let message):
      reply.text += "\n\n" + message
      run.status = .failed
      active.removeValue(forKey: thread.id)?.cancel()
      started.removeValue(forKey: thread.id)
    case .done:
      run.status = .completed
      active.removeValue(forKey: thread.id)
      started.removeValue(forKey: thread.id)
    case .followUps(let values): reply.followUps = values
    }
    if !save() { cancel(thread) }
  }

  public func cancelAll() {
    for adapter in active.values { adapter.cancel() }
    active.removeAll()
    if let runs = try? context.fetch(FetchDescriptor<Run>()) {
      for run in runs where run.status == .running { run.status = .cancelled }
    }
    save()
  }

  public func cancel(_ thread: ChatThread) {
    active.removeValue(forKey: thread.id)?.cancel()
    if let run = thread.orderedMessages.last?.run, run.status == .running {
      run.status = .cancelled
      run.duration = Date.now.timeIntervalSince(started[thread.id] ?? .now)
    }
    started.removeValue(forKey: thread.id)
    save()
  }

  @discardableResult public func save() -> Bool {
    do {
      try context.save()
      return true
    } catch {
      context.rollback()
      errorMessage = "Could not save your changes: \(error.localizedDescription)"
      return false
    }
  }
}
