import AppKit
import GrolliaCore
import SwiftData
import SwiftUI

struct ConversationView: View {
  @Bindable var thread: ChatThread
  let store: SessionStore
  @Query(sort: \Agent.name) private var agents: [Agent]
  @State private var showMembers = false
  @State private var editingBot = false
  @State private var showSettings = false
  @State private var follow = true
  /// The span the reader has selected in the transcript, offered as a quote.
  @State private var quote: QuoteSelection?
  @FocusState private var composing: Bool

  private var bot: Agent? { thread.kind == .direct ? thread.agent : nil }

  /// A room reply keeps its own sender's mark; a direct reply uses the bot's.
  private func avatar(for message: Message) -> AvatarStyle? {
    if let id = message.senderAgentID, let agent = agents.first(where: { $0.id == id }) {
      return agent.avatarStyle
    }
    return thread.agent?.avatarStyle
  }

  /// A direct reply already sits under the bot it belongs to, so repeating the
  /// runtime next to the name only adds noise. A room needs it: the same name can
  /// exist on two runtimes, and the reader has to know which one answered.
  private func byline(for message: Message) -> String {
    guard let sender = message.senderName, !sender.isEmpty else {
      return thread.agent?.name ?? "Assistant"
    }
    guard thread.kind == .group else { return sender }
    guard let runtime = message.senderRuntime, !runtime.isEmpty else { return sender }
    return "\(sender) · \(runtime)"
  }

  /// Re-running a prompt only makes sense where the answer did not stand: a reply
  /// that failed, one the reader stopped, or the newest reply in the conversation.
  /// Replaying it appends the same prompt as a fresh turn rather than rewriting
  /// history, because the CLI session has already moved on.
  private func retryAction(for message: Message) -> (() -> Void)? {
    guard message.role == .assistant, !store.isBusy(thread), !thread.archived else { return nil }
    let visible = thread.orderedMessages.filter { !$0.hidden }
    guard let index = visible.firstIndex(where: { $0.id == message.id }), index > 0 else {
      return nil
    }
    let status = message.run?.status
    let retryable = status == .failed || status == .cancelled || index == visible.count - 1
    guard retryable,
      let prompt = visible[..<index].last(where: { $0.role == .user })?.text,
      !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    return {
      follow = true
      store.send(prompt, in: thread)
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Spacer()
        if bot != nil { statusBadge }
        Menu {
          Button("Thread settings…") { showSettings = true }
          if bot != nil {
            Button("Edit bot…") { editingBot = true }
          }
          if thread.kind == .group {
            Button("Manage members…") { showMembers = true }
              .disabled(store.isBusy(thread) || thread.archived)
          }
          Divider()
          Button(thread.archived ? "Restore conversation" : "Archive conversation") {
            store.archive(thread, archived: !thread.archived)
          }
        } label: {
          Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold))
            .frame(width: 26, height: 22)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Conversation menu")
        .help("Conversation menu")
      }
      .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 4)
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
          }.padding(24).frame(width: 560)
        }
      }
      .sheet(isPresented: $showSettings) {
        ThreadSettingsSheet(thread: thread, store: store)
      }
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
          // Only reachable when a CLI asks on its own; the normal turn runs in the
          // CLI's own no-approval mode. The request reads as a sentence first, and
          // the wire payload stays behind one disclosure so it cannot dominate the
          // conversation.
          if let line = permissionLine(request.detail) {
            Text(line).font(.system(size: 12)).foregroundStyle(.secondary)
          }
          DisclosureGroup("Request detail") {
            ScrollView {
              Text(request.detail).textSelection(.enabled).font(
                .system(size: 11, design: .monospaced))
            }.frame(maxHeight: 140)
          }.font(.caption)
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
      ScrollViewReader { proxy in
        ScrollView {
          VStack(alignment: .leading, spacing: 24) {
            if thread.messages.isEmpty {
              VStack(alignment: .leading, spacing: 12) {
                Text("A fresh conversation").font(.title2.weight(.semibold))
                Text(
                  thread.kind == .group
                    ? "Mention members above to choose exact identities, or send without a mention for one relevant responder. Manage members to add, remove or reorder identities."
                    : "Write a message to \(thread.agent?.name ?? "your assistant") to start a local CLI session. Set its working directory and CLI path under Thread settings."
                )
                .foregroundStyle(.secondary)
              }.padding(.vertical, 50)
            }
            ForEach(thread.orderedMessages.filter { !$0.hidden }) { message in
              MessageView(
                message: message,
                agentName: byline(for: message),
                avatar: message.role == .user ? nil : avatar(for: message),
                activity: store.activity(for: message),
                retry: retryAction(for: message)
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
          .padding(.horizontal, 32).padding(.top, 18).padding(.bottom, 26)
          // The selection lives in AppKit views the transcript does not own, so
          // it is watched here and offered as a quote over the selected text.
          .background(SelectionWatcher { quote = $0 })
          .overlay(alignment: .topLeading) {
            if let quote {
              AddToChatPill { quoteIntoDraft(quote) }
                .offset(x: pillOffset(for: quote), y: max(0, quote.rect.minY - 42))
                .transition(.opacity)
            }
          }
          .animation(.easeOut(duration: 0.12), value: quote)
        }
        .defaultScrollAnchor(.bottom)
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
      ComposerView(thread: thread, store: store, composing: $composing)
    }
    .background(Color(nsColor: .textBackgroundColor))
    .background(
      Button("Quote selection") { quoteSelection() }
        .keyboardShortcut("l", modifiers: .command)
        .opacity(0)
        .accessibilityHidden(true)
        .frame(width: 0, height: 0)
    )
    .sheet(isPresented: $showMembers) {
      RoomMembersEditor(room: thread, store: store)
    }
  }

  /// Keeps the pill near the selected text without letting it leave the column.
  private func pillOffset(for selection: QuoteSelection) -> CGFloat {
    let halfPill: CGFloat = 58
    let width = max(selection.container.width, 240)
    let centred = selection.rect.midX - halfPill
    return min(max(centred, 0), width - halfPill * 2)
  }

  /// ⌘L quotes what the reader selected. When the watcher has not seen the
  /// selection yet, fall back to asking the responder chain for a copy and putting
  /// the pasteboard back exactly as it was.
  private func quoteSelection() {
    if let quote {
      quoteIntoDraft(quote)
      return
    }
    let pasteboard = NSPasteboard.general
    let saved = pasteboard.pasteboardItems?.map { item -> NSPasteboardItem in
      let copy = NSPasteboardItem()
      for type in item.types {
        if let data = item.data(forType: type) { copy.setData(data, forType: type) }
      }
      return copy
    }
    guard NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil),
      let text = pasteboard.string(forType: .string),
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return }
    pasteboard.clearContents()
    if let saved { pasteboard.writeObjects(saved) }
    quoteIntoDraft(QuoteSelection(text: text, rect: .zero, container: .zero))
  }

  /// Quotes the selection into the draft as a Markdown blockquote and puts the
  /// caret back in the composer, so the reader can add their own sentence.
  private func quoteIntoDraft(_ selection: QuoteSelection) {
    let quoted = QuotedText.blockquote(selection.text)
    guard !quoted.isEmpty else { return }
    thread.draft = quoted + thread.draft
    _ = store.save()
    quote = nil
    composing = true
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

  /// One badge only: a running turn speaks through the live status line instead.
  @ViewBuilder private var statusBadge: some View {
    if store.isBusy(thread) {
      EmptyView()
    } else if let runtime = bot?.runtime {
      let verified = runtime == .codex || runtime == .claude
      Text(verified ? "Verified" : "Unverified")
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(verified ? Color.secondary : Color.orange)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(.primary.opacity(0.06), in: Capsule())
        .help(
          verified
            ? "\(runtime.rawValue.capitalized) chat, resume and tool calls are verified. Commands run without an approval prompt."
            : "\(runtime.rawValue.capitalized) is an unverified adapter.")
    }
  }
}

/// Reads a permission request as one sentence: the tool and what it would do.
private func permissionLine(_ detail: String) -> String? {
  guard let data = detail.data(using: .utf8),
    let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
  else { return nil }
  let name =
    object["display_name"] as? String ?? object["tool_name"] as? String
    ?? object["displayName"] as? String
  var line = name ?? ""
  if let input = object["input"], JSONSerialization.isValidJSONObject(input),
    let payload = try? JSONSerialization.data(withJSONObject: input),
    let text = String(data: payload, encoding: .utf8)
  {
    let described = ToolSummary.line(text, limit: 160)
    if !described.isEmpty { line = line.isEmpty ? described : "\(line) · \(described)" }
  }
  return line.isEmpty ? nil : line
}

/// Settings live in a sheet so opening them can never resize the window.
private struct ThreadSettingsSheet: View {
  @Bindable var thread: ChatThread
  let store: SessionStore
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Thread settings").font(.title2)
      if thread.kind == .group {
        TextField("Room title", text: $thread.title)
          .textFieldStyle(.roundedBorder).font(.system(size: 14))
          .onSubmit { store.rename(thread, to: thread.title) }
      }
      TextField("Working directory", text: $thread.workingDirectory)
      TextField("CLI path (automatic when empty)", text: $thread.binaryPath)
      if let agent = thread.agent, thread.kind == .direct {
        RuntimeSettingsView(
          agent: agent, override: thread.binaryPath, directory: thread.workingDirectory
        ) { store.save() }
      }
      Text(
        "Model and thinking follow bot settings. Codex and Claude chat, session resume and tool calls are verified; commands run without an approval prompt. Pi·omp and agy adapters remain unverified."
      )
      .font(.caption).foregroundStyle(.secondary)
      HStack {
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
      }
    }
    .padding(24).frame(width: 560)
    .disabled(store.isBusy(thread))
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
  @FocusState.Binding var composing: Bool

  /// Return is the send key. A running turn does not swallow the message: while
  /// the bot is working, Return hands the words to that same turn.
  private var canSend: Bool {
    !thread.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !thread.archived
      && (!store.isBusy(thread) || store.canSteer(thread))
  }

  private func sendDraft() {
    guard canSend else { return }
    // Steering first: the running turn takes the words, and an ordinary send is
    // the fallback when this runtime cannot accept them mid-turn.
    if store.isBusy(thread), store.steer(thread.draft, in: thread) { return }
    store.send(thread.draft, in: thread)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .bottom, spacing: 10) {
        TextField(
          thread.kind == .group ? "Message room…" : "Message \(thread.agent?.name ?? thread.title)…",
          text: $thread.draft, axis: .vertical
        )
        .textFieldStyle(.plain).lineLimit(1...8)
        .font(.system(size: 14)).padding(.vertical, 7).padding(.leading, 4)
        .focused($composing)
        .background(
          ReturnToSend(
            isActive: composing, canSend: canSend, send: sendDraft,
            lineBreak: { thread.draft += "\n" })
        )
        .accessibilityLabel("Message")
        if store.isBusy(thread) {
          Button {
            store.cancel(thread)
          } label: {
            Image(systemName: "stop.fill").font(.system(size: 11, weight: .semibold))
              .frame(width: 26, height: 26)
          }
          .buttonStyle(.borderless).foregroundStyle(.secondary)
          .accessibilityLabel("Stop run")
          .help("Stop run")
        }
        Button {
          sendDraft()
        } label: {
          Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold))
            .frame(width: 26, height: 26)
        }
        .buttonStyle(.borderedProminent).buttonBorderShape(.circle).tint(.grolliaGreen)
        .disabled(!canSend)
        .keyboardShortcut(.return, modifiers: .command)
        .accessibilityLabel("Send message")
        .help(
          store.canSteer(thread)
            ? "Send into the running turn (Return, ⇧Return for a new line)"
            : "Send message (Return, ⇧Return for a new line)")
      }
      .padding(.leading, 12).padding(.trailing, 8).padding(.vertical, 6)
      .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 21))
      .overlay(RoundedRectangle(cornerRadius: 21).stroke(.primary.opacity(0.12), lineWidth: 1))
    }
    .frame(maxWidth: 720)
    .frame(maxWidth: .infinity)
    .padding(.horizontal, 32).padding(.top, 10).padding(.bottom, 16)
    .onChange(of: thread.title) { _, _ in store.save() }
    .onChange(of: thread.draft) { _, _ in store.save() }
    .onChange(of: thread.workingDirectory) { _, _ in store.save() }
    .onChange(of: thread.binaryPath) { _, _ in store.save() }
  }
}

private struct MessageView: View {
  let message: Message
  let agentName: String
  let avatar: AvatarStyle?
  /// Non-nil only for the reply that is streaming right now.
  let activity: LiveActivity?
  /// Set when this message's prompt can be run again.
  let retry: (() -> Void)?
  let send: (String) -> Void

  @State private var hovering = false

  private var isUser: Bool { message.role == .user }
  private var stage: RunStage? { activity?.stage }

  var body: some View {
    VStack(alignment: isUser ? .trailing : .leading, spacing: 8) {
      if isUser {
        HStack(alignment: .center, spacing: 8) {
          Spacer(minLength: 0)
          // The bot's own prompt must never read as something the reader typed.
          if message.isProactive {
            Text("On its own")
              .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
              .padding(.horizontal, 6).padding(.vertical, 2)
              .background(.primary.opacity(0.06), in: Capsule())
              .help("\(agentName) started this turn unprompted.")
          }
          actions
          Text(message.text)
            .font(.system(size: 14)).lineSpacing(4).textSelection(.enabled)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Color.grolliaGreen.opacity(0.16), in: RoundedRectangle(cornerRadius: 16))
            .frame(maxWidth: 520, alignment: .trailing)
        }
      } else {
        HStack(spacing: 9) {
          if let avatar {
            AvatarView(style: avatar, size: 20)
          } else {
            Image(systemName: "asterisk.circle.fill").font(.system(size: 18))
              .foregroundStyle(Color.grolliaGreen)
          }
          Text(agentName).font(.system(size: 12, weight: .semibold))
          if message.run?.isDemo == true {
            Text("STATIC SAMPLE").font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
          }
        }
        if let error = message.run?.errorMessage {
          Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
        }
        // A turn that narrated, acted, then reported reads as several chat
        // bubbles; each carries the reasoning and tool rows that produced it.
        // A turn that only spoke once renders exactly as before.
        let bubbles = message.bubbles
        let running = message.run?.status == .running
        if bubbles.count > 1 {
          VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(bubbles.enumerated()), id: \.element.id) { index, bubble in
              ReplyBubbleView(
                bubble: bubble,
                isLast: index == bubbles.count - 1,
                isRunning: running,
                stage: stage
              )
            }
          }
        } else {
          let rows = message.traceRows
          if !rows.isEmpty {
            TimelineView(rows: rows, isRunning: running, stage: stage)
          }
          MarkdownView(source: message.text)
        }
        // The caption belongs to the reply, so it sits under it instead of
        // floating at the far edge of the byline.
        HStack(spacing: 10) {
          statusCaption
          if !message.followUps.isEmpty && message.run?.isDemo != true {
            ViewThatFits(in: .horizontal) {
              HStack(spacing: 8) { chips }
              VStack(alignment: .leading, spacing: 8) { chips }
            }
          }
          Spacer(minLength: 8)
          actions
        }
        .padding(.top, 2)
      }
    }
    .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    .onHover { hovering = $0 }
  }

  /// The bar holds its width while hidden, so hovering never shifts the text.
  private var actions: some View {
    MessageActions(message: message, retry: retry)
      .opacity(hovering ? 1 : 0)
      .allowsHitTesting(hovering)
      .animation(.easeOut(duration: 0.12), value: hovering)
  }

  /// One line for the run's state: the live stage while it streams, then the
  /// finished caption in the same place, in the same type.
  @ViewBuilder private var statusCaption: some View {
    if let run = message.run, !run.isDemo {
      switch run.status {
      case .running:
        if let activity {
          LiveCaption(activity: activity)
        } else {
          EmptyView()
        }
      case .completed:
        Text(run.duration < 0.5 ? "Replied" : "Replied in \(formatElapsed(run.duration))")
          .font(.system(size: 11)).foregroundStyle(.secondary)
      case .failed:
        Text("Failed").font(.system(size: 11)).foregroundStyle(.red)
      case .cancelled:
        Text("Stopped").font(.system(size: 11)).foregroundStyle(.secondary)
      case .unavailable:
        Text("Unavailable").font(.system(size: 11)).foregroundStyle(.secondary)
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

/// One spoken stretch of a reply: the trace that led to it, then the words.
///
/// The rows sit above the text because that is the order they happened in: the
/// model thought and acted, then said this. Only the newest bubble owns the
/// live stage, so a finished bubble never shows a spinner.
private struct ReplyBubbleView: View {
  let bubble: ReplyBubble
  let isLast: Bool
  let isRunning: Bool
  let stage: RunStage?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      if !bubble.rows.isEmpty {
        TimelineView(rows: bubble.rows, isRunning: isRunning && isLast, stage: stage)
      }
      if !bubble.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        MarkdownView(source: bubble.text)
      }
    }
  }
}

/// Sends on Return.
///
/// A multiline `TextField` cannot report Return: AppKit's field editor turns the
/// key into a newline before SwiftUI sees it, and `onSubmit` never fires. A local
/// key-down monitor runs before the event reaches the field editor, so it can
/// claim Return and Shift+Return; every other key stays untouched.
private struct ReturnToSend: NSViewRepresentable {
  var isActive: Bool
  var canSend: Bool
  var send: () -> Void
  var lineBreak: () -> Void

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSView {
    context.coordinator.start()
    return NSView(frame: .zero)
  }

  func updateNSView(_ view: NSView, context: Context) {
    context.coordinator.host = view
    context.coordinator.isActive = isActive
    context.coordinator.canSend = canSend
    context.coordinator.send = send
    context.coordinator.lineBreak = lineBreak
  }

  static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.stop() }

  @MainActor final class Coordinator {
    weak var host: NSView?
    var isActive = false
    var canSend = false
    var send: () -> Void = {}
    var lineBreak: () -> Void = {}
    private var monitor: Any?

    func start() {
      guard monitor == nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self else { return event }
        return MainActor.assumeIsolated { self.claims(event) } ? nil : event
      }
    }

    func stop() {
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
    }

    /// `true` when this Return press was consumed by the composer.
    private func claims(_ event: NSEvent) -> Bool {
      guard isActive, let window = host?.window else { return false }
      // A local monitor sees keys for every window in the app. Focus state can lag
      // one runloop behind a sheet, so also require that the composer's window is
      // still the key one; otherwise Return in a sheet's text field would send.
      if let key = NSApp.keyWindow, key !== window { return false }
      guard event.keyCode == 36 || event.keyCode == 76 else { return false }
      // Command combinations belong to the menu bar, and Option+Return is the
      // field editor's own line break.
      if event.modifierFlags.contains(.command) { return false }
      if event.modifierFlags.contains(.option) { return false }
      if event.modifierFlags.contains(.shift) {
        // Shift+Return must insert a line break. Leaving it to the field editor
        // left the whole draft selected, so the break is applied to the draft.
        if !event.isARepeat { lineBreak() }
        return true
      }
      if event.isARepeat { return true }
      if canSend { send() }
      return true
    }
  }
}
