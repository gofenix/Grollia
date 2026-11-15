import Foundation
import Observation
import SwiftData

@MainActor public enum Persistence {
    public static let schema = Schema([Agent.self, ChatThread.self, Message.self, Run.self, ToolStep.self])

    public static func makeContainer(at url: URL? = nil, inMemory: Bool = false) throws -> ModelContainer {
        let configuration: ModelConfiguration
        if inMemory {
            configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        } else {
            let storeURL: URL
            if let url { storeURL = url } else {
                storeURL = try FileManager.default.url(for: .applicationSupportDirectory,
                    in: .userDomainMask, appropriateFor: nil, create: true)
                    .appending(path: "Grollia", directoryHint: .isDirectory).appending(path: "Grollia.store")
            }
            try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            configuration = ModelConfiguration(schema: schema, url: storeURL, cloudKitDatabase: .none)
        }
        return try ModelContainer(for: schema, configurations: [configuration])
    }
}

@MainActor @Observable public final class SessionStore {
    public let context: ModelContext
    public var errorMessage: String?
    public init(context: ModelContext) { self.context = context }

    /// Agent presence is the first-launch marker; seed and marker save atomically.
    public func seedIfNeeded() throws {
        guard try context.fetchCount(FetchDescriptor<Agent>()) == 0 else { return }
        do {
            let agents = [Agent(name: "Codex", runtime: .codex), Agent(name: "Claude Code", runtime: .claude),
                          Agent(name: "Pi / omp", runtime: .pi), Agent(name: "agy", runtime: .agy)]
            agents.forEach { context.insert($0) }
            let date = Date.now.addingTimeInterval(-240)
            let thread = ChatThread(title: "A quieter place to think", agent: agents[0], at: date)
            context.insert(thread)
            let user = Message(role: .user, text: "What will our first version of Grollia feel like?", sequence: 0, at: date)
            let reply = Message(role: .assistant, text: """
            ## A workspace for the conversation
            A focused, local-first place to work with your assistants. Your conversation is the document: readable replies, visible decisions, and the details a click away.

            ### Start with the essentials
            - **One thread, one assistant.** Pick a local agent and keep the context together.
            - **Readable by default.** Headings, lists, and `inline code` give answers structure.
            - **Inspect when you need to.** Tool activity stays folded until you open it.

            > This is a static preview. The sample activity below did not execute any tools.

            Your threads and drafts stay on this Mac in SwiftData. Runtime connections come in a later milestone.
            """, sequence: 1, at: date.addingTimeInterval(12), followUps: [
                FollowUp(label: "Explore the layout", prompt: "Walk me through the layout and the information shown in a Grollia thread."),
                FollowUp(label: "What stays local?", prompt: "Explain what Grollia stores locally in milestone 1.")])
            let run = Run(status: .completed, duration: 4.8, isDemo: true)
            run.steps = [
                ToolStep(callID: "demo_read_01", name: "Read", summary: "Review the product brief", result: "Native macOS, local storage, single-chat shell.", duration: 1.6, sequence: 0),
                ToolStep(callID: "demo_outline_02", name: "Outline", summary: "Organize the first milestone", result: "Thread list, structured replies, tool disclosure, follow-ups.", duration: 3.2, sequence: 1)]
            reply.run = run
            thread.messages = [user, reply]
            thread.updatedAt = reply.createdAt
            try context.save()
        } catch { context.rollback(); throw error }
    }

    public func createThread(agent: Agent) -> ChatThread? {
        let thread = ChatThread(title: "New conversation", agent: agent)
        context.insert(thread)
        guard save() else { return nil }
        return thread
    }

    /// The shell accepts input but never fabricates a runtime-generated answer.
    @discardableResult public func send(_ prompt: String, in thread: ChatThread) -> Bool {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, thread.kind == .direct else { return false }
        let sequence = (thread.messages.map(\.sequence).max() ?? -1) + 1
        let user = Message(role: .user, text: text, sequence: sequence)
        let reply = Message(role: .assistant,
            text: "**Saved on this Mac.**\n\nThis is the milestone 1 UI shell. \(thread.agent?.name ?? "The agent") is a stub; no CLI was started. Your message is ready for a future runtime connection.",
            sequence: sequence + 1)
        reply.run = Run(status: .unavailable)
        thread.messages.append(contentsOf: [user, reply])
        if sequence == 0 { thread.title = String(text.prefix(60)) }
        thread.updatedAt = reply.createdAt
        thread.draft = ""
        return save()
    }

    @discardableResult public func save() -> Bool {
        do { try context.save(); return true }
        catch { context.rollback(); errorMessage = "Could not save your changes: \(error.localizedDescription)"; return false }
    }
}
