import GrolliaCore
import SwiftData
import SwiftUI

struct WorkspaceView: View {
  @Query(sort: \ChatThread.updatedAt, order: .reverse) private var threads: [ChatThread]
  @Query(sort: \Agent.name) private var agents: [Agent]
  @State private var store: SessionStore
  @State private var selection: UUID?
  @State private var search = ""
  @State private var showArchived = false
  @State private var showAgents = false
  @State private var showRoom = false
  @State private var chosen: Set<UUID> = []

  init(store: SessionStore) { _store = State(initialValue: store) }

  private var selectedThread: ChatThread? { threads.first { $0.id == selection } }

  var body: some View {
    NavigationSplitView {
      VStack(spacing: 0) {
        HStack {
          Text("Grollia").font(.title2.weight(.semibold))
          Spacer()
          Menu {
            Button("New group room") { showRoom = true }
            Button("Manage agents") { showAgents = true }
            Divider()
            ForEach(agents) { agent in
              Button(
                "\(agent.name) · \(agent.runtime == .codex || agent.runtime == .claude ? "Chat verified" : "Unverified adapter")"
              ) {
                if let thread = store.createThread(agent: agent) { selection = thread.id }
              }
            }
          } label: {
            Image(systemName: "square.and.pencil").frame(width: 32, height: 32)
          }
          .menuStyle(.borderlessButton)
          .fixedSize()
          .accessibilityLabel("New conversation, choose an agent")
          .help("New conversation")
        }
        .padding(.horizontal, 18).padding(.vertical, 16)

        TextField("Search conversations", text: $search).textFieldStyle(.roundedBorder).padding(
          .horizontal)
        Toggle("Archived", isOn: $showArchived).padding(.horizontal)
        List(selection: $selection) {
          Section("Conversations") {
            ForEach(store.search(threads, query: search, archived: showArchived)) { thread in
              ThreadRow(thread: thread).tag(thread.id)
                .contextMenu {
                  Button(thread.archived ? "Restore" : "Archive") {
                    store.archive(thread, archived: !thread.archived)
                  }
                }
            }
          }
        }
        .listStyle(.sidebar)
        Spacer(minLength: 0)
        Label("Local workspace", systemImage: "internaldrive")
          .font(.caption).foregroundStyle(.secondary)
          .padding(20)
        if store.search(threads, query: search, archived: showArchived).isEmpty {
          Text(
            showArchived
              ? "No archived conversations" : "No matching conversations. Create one from the menu."
          )
          .font(.caption).foregroundStyle(.secondary).padding()
        }
      }
      .navigationSplitViewColumnWidth(min: 245, ideal: 270, max: 340)
    } detail: {
      if let thread = selectedThread {
        ConversationView(thread: thread, store: store).id(thread.id)
      } else {
        ContentUnavailableView(
          "Choose a conversation", systemImage: "text.alignleft",
          description: Text("Create a Codex thread to begin."))
      }
    }
    .sheet(isPresented: $showRoom) {
      VStack(alignment: .leading, spacing: 14) {
        Text("Choose room identities").font(.headline)
        Text(
          "Codex members only. One responder by default. Explicit mentions select up to two identities. Domain keywords filter candidates; each local agent judges whether to contribute."
        ).font(.caption)
        ForEach(agents.filter { $0.runtime == .codex }) { agent in
          Toggle(
            agent.name + " · " + agent.domain,
            isOn: Binding(
              get: { chosen.contains(agent.id) },
              set: { value in
                if value { chosen.insert(agent.id) } else { chosen.remove(agent.id) }
              }))
        }
        HStack {
          Button("Cancel") { showRoom = false }
          Button("Create room") {
            if let room = store.createRoom(
              title: "New room", agents: agents.filter { chosen.contains($0.id) })
            {
              selection = room.id
              chosen = []
              showRoom = false
            }
          }.disabled(chosen.count < 2)
        }
      }.padding(24).frame(width: 460)
    }
    .sheet(isPresented: $showAgents) {
      VStack(alignment: .leading) {
        Text("Agents").font(.title2)
        ScrollView {
          ForEach(agents) { agent in
            AgentEditor(agent: agent).padding(.vertical, 8).disabled(
              !store.active.isEmpty || !store.groupTasks.isEmpty)
          }
        }
        HStack {
          Button("Add Codex identity") {
            store.context.insert(Agent(name: "New identity", runtime: .codex))
            store.save()
          }
          Button("Done") {
            store.save()
            showAgents = false
          }
        }
      }.padding(24).frame(width: 540, height: 580)
    }
    .tint(.grolliaGreen)
    .frame(minWidth: 820, minHeight: 620)
    .onAppear { if selection == nil { selection = threads.first?.id } }
    .alert(
      "Local storage",
      isPresented: Binding(
        get: { store.errorMessage != nil },
        set: { if !$0 { store.errorMessage = nil } })
    ) {
      Button("OK") { store.errorMessage = nil }
    } message: {
      Text(store.errorMessage ?? "")
    }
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
      Text(
        thread.kind == .group
          ? thread.members.sorted { $0.position < $1.position }.compactMap { $0.agent?.name }
            .joined(separator: ", ")
          : thread.agent?.name ?? "Assistant"
      ).font(.caption).foregroundStyle(.secondary).lineLimit(1)
      Text(thread.preview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
    }
    .padding(.vertical, 9)
    .accessibilityElement(children: .combine)
  }
}

extension Color {
  static let grolliaGreen = Color(red: 0.23, green: 0.43, blue: 0.32)
}

private struct AgentEditor: View {
  @Bindable var agent: Agent
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      TextField("Name", text: $agent.name)
      Picker("Runtime", selection: $agent.runtime) {
        ForEach(RuntimeKind.allCases, id: \.self) { runtime in
          Text(runtime == .codex ? "Codex" : runtime.rawValue + " · Unverified").tag(runtime)
        }
      }
      TextField("Domain keywords (general accepts all)", text: $agent.domain)
      TextField("Instructions", text: $agent.instructions, axis: .vertical).lineLimit(2...6)
      TextField("Default working directory", text: $agent.defaultWorkdir)
      TextField("Model ID (empty uses runtime default)", text: $agent.model).disabled(
        agent.runtime != .codex)
      TextField("Thinking effort ID (runtime validates)", text: $agent.effort).disabled(
        agent.runtime != .codex)
      Text(
        "Model and effort overrides use the Codex public protocol. Other runtime controls are unavailable."
      ).font(.caption).foregroundStyle(.secondary)
      Divider()
    }
  }
}
