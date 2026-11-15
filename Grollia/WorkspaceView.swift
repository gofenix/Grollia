import SwiftUI
import SwiftData
import GrolliaCore

struct WorkspaceView: View {
    @Query(sort: \ChatThread.updatedAt, order: .reverse) private var threads: [ChatThread]
    @Query(sort: \Agent.name) private var agents: [Agent]
    @State private var store: SessionStore
    @State private var selection: UUID?

    init(context: ModelContext) { _store = State(initialValue: SessionStore(context: context)) }

    private var selectedThread: ChatThread? { threads.first { $0.id == selection } }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                HStack {
                    Text("Grollia").font(.title2.weight(.semibold))
                    Spacer()
                    Menu {
                        ForEach(agents) { agent in
                            Button("\(agent.name) · Stub") {
                                if let thread = store.createThread(agent: agent) { selection = thread.id }
                            }
                        }
                    } label: { Image(systemName: "square.and.pencil").frame(width: 32, height: 32) }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("New conversation, choose an agent")
                    .help("New conversation")
                }
                .padding(.horizontal, 18).padding(.vertical, 16)

                List(selection: $selection) {
                    Section("Conversations") {
                        ForEach(threads.filter { $0.kind == .direct }) { thread in
                            ThreadRow(thread: thread).tag(thread.id)
                        }
                    }
                }
                .listStyle(.sidebar)
                Spacer(minLength: 0)
                Label("Local workspace · Preview", systemImage: "internaldrive")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(20)
            }
            .navigationSplitViewColumnWidth(min: 245, ideal: 270, max: 340)
        } detail: {
            if let thread = selectedThread {
                ConversationView(thread: thread, store: store).id(thread.id)
            } else {
                ContentUnavailableView("Choose a conversation", systemImage: "text.alignleft",
                    description: Text("Create a thread with any stub agent to begin."))
            }
        }
        .tint(.grolliaGreen)
        .frame(minWidth: 820, minHeight: 620)
        .onAppear { if selection == nil { selection = threads.first?.id } }
        .alert("Local storage", isPresented: Binding(get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } })) {
                Button("OK") { store.errorMessage = nil }
            } message: { Text(store.errorMessage ?? "") }
    }
}

private struct ThreadRow: View {
    let thread: ChatThread
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(thread.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Text(thread.updatedAt, style: .time).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Text(thread.agent?.name ?? "Assistant").font(.caption).foregroundStyle(.secondary)
            Text(thread.preview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }
}

extension Color {
    static let grolliaGreen = Color(red: 0.23, green: 0.43, blue: 0.32)
}
