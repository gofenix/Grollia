import GrolliaCore
import SwiftData
import SwiftUI

struct ConversationView: View {
  @Bindable var thread: ChatThread
  let store: SessionStore
  @State private var showMembers = false
  @State private var editingBot = false
  @State private var follow = true

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Image(systemName: "text.alignleft").foregroundStyle(Color.grolliaGreen)
        VStack(alignment: .leading, spacing: 3) {
          if thread.kind == .group {
            TextField("Room title", text: $thread.title).textFieldStyle(.plain).font(.headline)
              .onSubmit { store.rename(thread, to: thread.title) }
          } else {
            Text(thread.agent?.name ?? thread.title).font(.headline).lineLimit(1)
          }
          Text(
            thread.kind == .group
              ? "Group · \(thread.members.count) identities"
              : "Bot · one long-running conversation"
          )
          .font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        if thread.agent != nil && thread.kind == .direct {
          Button("Edit bot") { editingBot = true }.font(.caption)
        }
        Text(
          !store.isBusy(thread)
            ? (thread.kind == .group ? "Codex room · Local CLI" : thread.agent?.runtime == .codex
              ? "Codex · Local CLI"
              : (thread.agent?.runtime == .claude
                ? "Claude · Chat verified" : "Unverified adapter")) : "Running"
        ).font(.caption).foregroundStyle(.secondary)
      }
      .padding(.horizontal, 28).padding(.vertical, 18)
      .sheet(isPresented: $editingBot) {
        if let agent = thread.agent {
          VStack(alignment: .leading, spacing: 14) {
            Text("Edit bot").font(.title2)
            AgentEditor(agent: agent, store: store)
            HStack {
              Spacer()
              Button("Done") {
                _ = store.save()
                editingBot = false
              }
            }
          }.padding(24).frame(width: 520)
        }
      }
      DisclosureGroup("Thread settings") {
        VStack(alignment: .leading) {
          TextField("Working directory", text: $thread.workingDirectory)
          TextField("CLI path (automatic when empty)", text: $thread.binaryPath)
          if let agent = thread.agent, thread.kind == .direct {
            RuntimeSettingsView(agent: agent, override: thread.binaryPath,
              directory: thread.workingDirectory) { store.save() }
          }
          Text(
            "Model and thinking follow agent settings. Codex chat and session resume are verified. Codex uses a read-only sandbox and asks you for permission. Claude text chat and resume are verified. Other adapters and live tool/permission UI remain unverified."
          )
          .font(.caption).foregroundStyle(.secondary)
        }.padding(12).disabled(store.isBusy(thread))
      }.padding(.horizontal, 28).padding(.bottom, 8)
      if let adapter = store.active[thread.id], let request = adapter.permissions.first {
        VStack(alignment: .leading) {
          Text("Runtime requests permission").font(.headline)
          Text(request.method).font(.caption)
          if !request.canApprove {
            Text(
              "This request requires the CLI's interactive client. Stop this run to continue there."
            )
            .font(.caption).foregroundStyle(.secondary)
          }
          ScrollView {
            Text(request.detail).textSelection(.enabled).font(
              .system(size: 12, design: .monospaced))
          }.frame(maxHeight: 160)
          HStack {
            Button("Decline") { adapter.answer(request, approve: false) }
            if request.canApprove {
              Button("Approve once") { adapter.answer(request, approve: true) }
            }
            Button("Stop run") { store.cancel(thread) }
          }
        }.padding(16)
      }
      if thread.kind == .group {
        HStack(alignment: .top) {
          ScrollView(.horizontal) {
            HStack {
              ForEach(thread.members.sorted { $0.position < $1.position }) { member in
                if let agent = member.agent {
                  Button("@" + agent.name) { thread.draft += RoomPolicy.mention(agent) + " " }
                    .help("Insert exact identity mention · " + agent.domain)
                }
              }
            }
          }
          Button("Manage members") { showMembers = true }
            .disabled(store.isBusy(thread) || thread.archived)
            .help("Stop replies and restore archived rooms before editing members")
        }.padding(.horizontal, 28).padding(.bottom, 8)
      }
      Divider()
      ScrollViewReader { proxy in
        ScrollView {
          VStack(alignment: .leading, spacing: 32) {
            if thread.messages.isEmpty {
              VStack(alignment: .leading, spacing: 12) {
                Text("A fresh conversation").font(.title2.weight(.semibold))
                Text(
                  thread.kind == .group
                    ? "Mention members above to choose exact identities, or send without a mention for one relevant responder. Manage members to add, remove or reorder identities."
                    : "Write a message to \(thread.agent?.name ?? "your assistant"). Choose a working directory above, then send to start a local CLI session."
                )
                .foregroundStyle(.secondary)
              }.padding(.vertical, 50)
            }
            ForEach(thread.orderedMessages.filter { !$0.hidden }) { message in
              MessageView(
                message: message,
                agentName: message.senderName.map {
                  "\($0) · \(message.senderRuntime ?? "runtime")"
                } ?? thread.agent?.name ?? "Assistant",
                stage: store.activity(for: message)?.stage
              ) {
                prompt in
                follow = true
                store.send(prompt, in: thread)
              }
              .id(message.id)
            }
            Color.clear.frame(height: 1).id("bottom")
          }
          .frame(maxWidth: 720, alignment: .leading)
          .frame(maxWidth: .infinity, alignment: .center)
          .padding(.horizontal, 32).padding(.vertical, 30)
        }
        .defaultScrollAnchor(.top)
        .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        // Follow the stream from the bottom, but never fight a reader who scrolled up.
        .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
          ScrollMetrics(
            height: geometry.contentSize.height, offset: geometry.contentOffset.y,
            viewport: geometry.containerSize.height)
        } action: { old, new in
          // Growing content moves the bottom away without any user input; only a
          // reader who scrolls up (offset shrinks) should pause following.
          if new.atBottom {
            follow = true
          } else if new.offset < old.offset {
            follow = false
          }
        }
        .onChange(of: scrollSignal) { _, _ in
          if follow { proxy.scrollTo("bottom", anchor: .bottom) }
        }
      }
      if let activity = store.activity(for: thread) {
        LiveStatusBar(activity: activity, showSender: thread.kind == .group)
      }
      ComposerView(thread: thread, store: store)
    }
    .background(Color(nsColor: .textBackgroundColor))
    .sheet(isPresented: $showMembers) {
      RoomMembersEditor(room: thread, store: store)
    }
  }

  /// Changes whenever the visible tail of the conversation grows, including the
  /// streaming text and trace rows that do not add a message.
  private var scrollSignal: ScrollSignal {
    let visible = thread.orderedMessages.filter { !$0.hidden }
    let last = visible.last
    return ScrollSignal(
      count: visible.count,
      text: last?.text.count ?? 0,
      thinking: last?.thinking.count ?? 0,
      segments: last?.run?.segments.count ?? 0,
      steps: last?.run?.steps.count ?? 0
    )
  }
}

private struct ScrollSignal: Equatable {
  let count: Int
  let text: Int
  let thinking: Int
  let segments: Int
  let steps: Int
}

private struct ScrollMetrics: Equatable {
  let height: CGFloat
  let offset: CGFloat
  let viewport: CGFloat

  var atBottom: Bool { height - offset - viewport < 80 }
}

/// A draft roster: cancelling the sheet never mutates SwiftData or CLI sessions.
private struct RoomMembersEditor: View {
  let room: ChatThread
  let store: SessionStore
  @Query(sort: \Agent.name) private var agents: [Agent]
  @Environment(\.dismiss) private var dismiss
  @State private var selection: [UUID]
  @State private var originalMemberships: [UUID]
  @State private var saveError: String?

  init(room: ChatThread, store: SessionStore) {
    self.room = room
    self.store = store
    let members = room.members.sorted { $0.position < $1.position }
    _originalMemberships = State(initialValue: members.map(\.id))
    _selection = State(initialValue: members.compactMap { $0.agent?.id })
  }

  private var chosen: [Agent] { selection.compactMap { id in agents.first { $0.id == id } } }
  private var valid: Bool {
    chosen.count == selection.count && chosen.count >= 2
      && chosen.allSatisfy { $0.runtime == .codex }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Manage room members").font(.title2)
      Text("Order sets the default responder priority. Exact mentions still select up to two members, one at a time.")
        .font(.callout).foregroundStyle(.secondary)
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          Text("Members · \(selection.count)").font(.headline)
          ForEach(Array(selection.enumerated()), id: \.element) { index, id in
            HStack {
              VStack(alignment: .leading, spacing: 3) {
                Text(agents.first { $0.id == id }?.name ?? "Missing identity")
                if let agent = agents.first(where: { $0.id == id }) {
                  Text(agent.runtime.rawValue + " · " + agent.domain)
                    .font(.caption).foregroundStyle(.secondary)
                  if agent.runtime != .codex {
                    Text("Unavailable in rooms. Remove this member or change its runtime in Manage agents.")
                      .font(.caption).foregroundStyle(.red)
                  }
                }
              }
              Spacer()
              Button { selection.swapAt(index, index - 1) } label: {
                Image(systemName: "arrow.up")
              }.disabled(index == 0).accessibilityLabel("Move member up")
              Button { selection.swapAt(index, index + 1) } label: {
                Image(systemName: "arrow.down")
              }.disabled(index == selection.count - 1).accessibilityLabel("Move member down")
              Button("Remove") { selection.removeAll { $0 == id } }
            }
          }
          Divider()
          Text("Add Codex identities").font(.headline)
          let available = agents.filter { $0.runtime == .codex && !selection.contains($0.id) }
          if available.isEmpty {
            Text("No more Codex identities. Create one in the sidebar's Manage agents menu.")
              .font(.caption).foregroundStyle(.secondary)
          }
          ForEach(available) { agent in
            HStack {
              Text(agent.name + " · " + agent.domain)
              Spacer()
              Button("Add") { selection.append(agent.id) }
            }
          }
        }
      }
      Text("Keep at least two Codex members. New members receive the existing visible room history. Removing a member keeps its past replies, but discards its room continuation; rejoining starts a new session. Retained members keep their sessions. Draft mentions are unchanged.")
        .font(.caption).foregroundStyle(.secondary)
      if let saveError { Text(saveError).font(.caption).foregroundStyle(.red) }
      HStack {
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        Button("Save members") {
          if store.updateRoomMembers(room, agents: chosen, expectedMemberIDs: originalMemberships) {
            dismiss()
          } else {
            // Keep validation/storage failures visible in this sheet.
            saveError = store.errorMessage
            store.errorMessage = nil
          }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(!valid || store.isBusy(room) || room.archived)
      }
    }.padding(24).frame(width: 600, height: 560)
  }
}

private struct ComposerView: View {
  @Bindable var thread: ChatThread
  let store: SessionStore

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      VStack(spacing: 8) {
        TextField(
          thread.kind == .group ? "Message room…" : "Message \(thread.agent?.name ?? "assistant")…",
          text: $thread.draft, axis: .vertical
        )
        .textFieldStyle(.plain).lineLimit(2...6)
        .font(.system(size: 14)).padding(.top, 3)
        .accessibilityLabel("Message")
        HStack {
          Text("Local history · ⌘Return to send").font(.caption).foregroundStyle(.secondary)
          Spacer()
          if store.isBusy(thread) { Button("Stop") { store.cancel(thread) } }
          Button {
            store.send(thread.draft, in: thread)
          } label: {
            Image(systemName: "arrow.up").font(.system(size: 14, weight: .semibold))
              .frame(width: 32, height: 28)
          }
          .buttonStyle(.borderedProminent).tint(.grolliaGreen)
          .disabled(
            thread.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              || store.isBusy(thread) || thread.archived
          )
          .keyboardShortcut(.return, modifiers: .command)
          .accessibilityLabel("Send message")
          .help("Send message (⌘Return)")
        }
      }
      .padding(14)
      .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
      .overlay(RoundedRectangle(cornerRadius: 12).stroke(.primary.opacity(0.14), lineWidth: 1))
      Text("The local CLI connects to its configured provider.").font(.system(size: 11))
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: 720)
    .frame(maxWidth: .infinity)
    .padding(.horizontal, 32).padding(.top, 12).padding(.bottom, 18)
    .onChange(of: thread.title) { _, _ in store.save() }
    .onChange(of: thread.draft) { _, _ in store.save() }
    .onChange(of: thread.workingDirectory) { _, _ in store.save() }
    .onChange(of: thread.binaryPath) { _, _ in store.save() }
  }
}

private struct MessageView: View {
  let message: Message
  let agentName: String
  let stage: RunStage?
  let send: (String) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 9) {
        Image(systemName: message.role == .user ? "person.crop.circle" : "asterisk.circle.fill")
          .font(.system(size: 20)).foregroundStyle(
            message.role == .user ? Color.secondary : .grolliaGreen)
        Text(message.role == .user ? "You" : agentName).font(.system(size: 13, weight: .semibold))
        if message.run?.isDemo == true {
          Text("STATIC SAMPLE").font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
        }
        Spacer()
        Text(message.createdAt, style: .time).font(.caption).foregroundStyle(.secondary)
      }
      statusCaption
      if let error = message.run?.errorMessage {
        Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
      }
      let rows = message.traceRows
      if !rows.isEmpty {
        TimelineView(
          rows: rows, isRunning: message.run?.status == .running, stage: stage)
      }
      if message.role == .assistant {
        MarkdownView(source: message.text)
      } else {
        Text(message.text).font(.system(size: 15)).lineSpacing(5).textSelection(.enabled)
      }
      if !message.followUps.isEmpty && message.run?.isDemo != true {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 8) { chips }
          VStack(alignment: .leading, spacing: 8) { chips }
        }
        .padding(.top, 2)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// The live status line already shows a running turn, so this only speaks once.
  @ViewBuilder private var statusCaption: some View {
    if let run = message.run, !run.isDemo {
      switch run.status {
      case .running:
        EmptyView()
      case .completed:
        Text(run.duration < 0.5 ? "Replied" : "Replied in \(formatElapsed(run.duration))")
          .font(.caption).foregroundStyle(.secondary)
      case .failed:
        Text("Failed").font(.caption).foregroundStyle(.red)
      case .cancelled:
        Text("Stopped").font(.caption).foregroundStyle(.secondary)
      case .unavailable:
        Text("Unavailable").font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder private var chips: some View {
    ForEach(Array(message.followUps.enumerated()), id: \.offset) { _, followUp in
      Button {
        send(followUp.prompt)
      } label: {
        HStack(spacing: 8) {
          Text(followUp.label)
          Image(systemName: "arrow.up.left").font(.caption)
        }
        .padding(.vertical, 5)
      }
      .buttonStyle(.bordered).controlSize(.regular)
      .help(followUp.prompt)
    }
  }
}
