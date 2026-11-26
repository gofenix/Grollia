import AppKit
import IoriCore
import SwiftData
import SwiftUI

struct ConversationView: View {
  @Bindable var thread: ChatThread
  let store: SessionStore
  /// The reader's own colour, for their message bubbles.
  var readerColor: AvatarColor? = nil
  @Query(sort: \Agent.name) private var agents: [Agent]
  @State private var showMembers = false
  @State private var editingBot = false
  @State private var showSettings = false
  @State private var showDetails = false
  @State private var teachingTask = false
  @State private var previewedArtifact: ConversationArtifact?
  @State private var follow = true
  @State private var seenFinishedWorkerIDs: Set<UUID> = []
  @State private var readReplySequence = -1
  @State private var transcriptJump: TranscriptJump?
  @State private var highlightedMessageID: UUID?
  @State private var highlightTask: Task<Void, Never>?
  /// Whether the transcript has been scrolled off its top, which is when the
  /// fade under the header has something to hide.
  @State private var scrolled = false
  /// The span the reader has selected in the transcript, offered as a quote.
  @State private var quote: QuoteSelection?
  /// The message the composer is answering, chosen from its hover actions.
  @State private var quoting: UUID?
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

  private func jumpTo(_ messageID: UUID) {
    follow = false
    transcriptJump = TranscriptJump(messageID: messageID)
    highlightedMessageID = messageID
    highlightTask?.cancel()
    highlightTask = Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(1500))
      guard !Task.isCancelled else { return }
      if highlightedMessageID == messageID { highlightedMessageID = nil }
    }
  }

  /// Re-running a prompt only makes sense where the answer did not stand: a reply
  /// that failed, one the reader stopped, or the newest reply in the conversation.
  /// Replaying it appends the same prompt as a fresh turn rather than rewriting
  /// history, because the CLI session has already moved on.
  private func retryAction(
    for message: Message, at index: Int, in visible: [Message], newest: UUID?, busy: Bool
  ) -> (() -> Void)? {
    guard message.role == .assistant, !thread.archived else { return nil }
    if let worker = message.workerTask {
      guard store.canRetryWorker(worker) else { return nil }
      return { follow = true; store.retryWorker(worker) }
    }
    guard !message.isWorkerTask, !message.isWorkerResult, !busy, index > 0 else { return nil }
    let status = message.run?.status
    if message.sourceMessageIDs != nil,
      (status == .failed || status == .cancelled)
    {
      return { follow = true; store.retryReply(message, in: thread) }
    }
    let retryable = status == .failed || status == .cancelled || message.id == newest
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
      ZStack {
        // The title is centred on the column, not on the space left over beside
        // the menu: a header whose title shifts with the status badge reads as
        // misaligned every time a run starts or ends.
        Button { showDetails.toggle() } label: {
          HStack(spacing: 7) {
            if let bot {
              AvatarView(style: bot.avatarStyle, size: 20)
            } else {
              RoomMark(members: thread.members)
            }
            Text(thread.title).font(Theme.Typography.headerTitle)
              .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
            Image(systemName: "chevron.down").font(Theme.Typography.micro)
              .foregroundStyle(Theme.Palette.textTertiary)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(thread.title) details")
        .popover(isPresented: $showDetails, arrowEdge: .bottom) {
          ConversationDetails(thread: thread, store: store, jumpTo: { id in
            showDetails = false
            jumpTo(id)
          }, teach: {
            showDetails = false
            teachingTask = true
          }, settings: {
            showDetails = false
            showSettings = true
          }, openArtifact: { artifact in
            showDetails = false
            previewedArtifact = artifact
          })
        }
        HStack(spacing: 10) {
          Spacer()
          if bot != nil { statusBadge }
          Menu {
            Button("Thread settings…", systemImage: "slider.horizontal.3") { showSettings = true }
            if bot != nil {
              Button("Edit bot…", systemImage: "pencil") { editingBot = true }
            }
            if thread.kind == .group {
              Button("Manage members…", systemImage: "person.2") { showMembers = true }
                .disabled(store.isBusy(thread) || thread.archived)
            }
            // A reply ends on its own; this is the escape hatch for one that will
            // not, not a control the reader is meant to reach for mid-conversation.
            if store.isBusy(thread) {
              Divider()
              Button("Stop this reply", systemImage: "stop.circle") { store.cancelReply(in: thread) }
            }
            Divider()
            Button(thread.archived ? "Restore conversation" : "Archive conversation",
              systemImage: thread.archived ? "arrow.uturn.backward" : "archivebox") {
              store.archive(thread, archived: !thread.archived)
            }
          } label: {
            Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold))
              .foregroundStyle(Theme.Palette.textSecondary)
              .frame(width: 28, height: 24)
              .contentShape(Rectangle())
          }
          .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
          .accessibilityLabel("Conversation menu")
          .help("Conversation menu")
        }
      }
      .padding(.horizontal, 20).padding(.top, 11).padding(.bottom, 10)
      Hairline()
        .opacity(scrolled ? 1 : 0)
        .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: scrolled)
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
        VStack(alignment: .leading, spacing: 8) {
          Text("Allow \(thread.agent?.name ?? "the bot") to continue?").font(Theme.Typography.h3)
            .foregroundStyle(Theme.Palette.textPrimary)
          if !request.canApprove {
            Text(
              "This request requires the CLI's interactive client. Stop this run to continue there."
            )
            .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
          }
          // Only reachable when a CLI asks on its own; the normal turn runs in the
          // CLI's own no-approval mode. The request reads as a sentence first, and
          // the wire payload stays behind one disclosure so it cannot dominate the
          // conversation.
          if let line = permissionLine(request.detail) {
            Text(line).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
          }
          DisclosureGroup("Request detail") {
            ScrollView {
              Text(request.method + "\n\n" + request.detail).textSelection(.enabled)
                .font(Theme.Typography.monoSmall)
            }.frame(maxHeight: 140)
          }.font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
          HStack {
            Button("Decline") { adapter.answer(request, approve: false) }
            if request.canApprove {
              Button("Approve once") { adapter.answer(request, approve: true) }
                .buttonStyle(PrimaryButtonStyle())
            }
            Button("Stop run") { store.cancel(thread) }
          }
        }
        .padding(16)
        .gSurface(Theme.Metrics.radiusCard)
        .gHairlineBorder(Theme.Metrics.radiusCard)
        .padding(.horizontal, 20).padding(.bottom, 10)
      }
      if thread.kind == .group {
        HStack(alignment: .top) {
          ScrollView(.horizontal) {
            HStack {
              ForEach(thread.members.sorted { $0.position < $1.position }) { member in
                if let agent = member.agent {
                  Button("@" + agent.name) {
                    thread.draft += RoomPolicy.readableMention(agent, in: thread.members) + " "
                  }
                  .buttonStyle(QuietChipStyle())
                  .help("Insert mention · " + agent.domain)
                }
              }
            }
          }
          Button("Manage members") { showMembers = true }
            .buttonStyle(.plain)
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
            .disabled(store.isBusy(thread) || thread.archived)
            .help("Stop replies and restore archived rooms before editing members")
        }.padding(.horizontal, 20).padding(.bottom, 8)
      }
      let activeWorkers = store.activeWorkers(in: thread)
      let visible = thread.orderedMessages.filter { !$0.hidden && !$0.isInFlightWorker }
      let outcomes = visible.filter(\.isWorkerResult)
      let outcomeByTaskID = outcomes.reduce(into: [UUID: Message]()) { map, outcome in
        if let taskID = outcome.workerTaskID ?? outcome.replyToID {
          map[taskID] = outcome
        }
      }
      let finishedWorkers = visible.filter {
        $0.isWorkerTask && ($0.run?.status == .completed || $0.run?.status == .failed)
      }
      let finishedWorkerIDs = finishedWorkers.map(\.id)
      let unseenUpdates = finishedWorkers
        .filter { !seenFinishedWorkerIDs.contains($0.id) }
        .map { (worker: $0, target: outcomeByTaskID[$0.id] ?? $0) }
        .sorted { $0.target.sequence < $1.target.sequence }
      let newest = visible.last { !$0.isWorkerResult }?.id
      let latestReply = visible.last(where: isReadableReply)?.sequence ?? -1
      let newReplies = follow || latestReply <= readReplySequence ? 0 : visible.reversed()
        .prefix { $0.sequence > readReplySequence }.count(where: isReadableReply)
      let newReplyLabel = newReplies == 1 ? "1 new message" : "\(newReplies) new messages"
      let busy = store.isBusy(thread)
      let rowIDs = visible.isEmpty && thread.messages.isEmpty ? [thread.id] : visible.map(\.id)
      let rowSpacings =
        visible.isEmpty && thread.messages.isEmpty
        ? [CGFloat(0)] : visible.indices.map { spacingAfter(index: $0, in: visible) }
      TranscriptScroll(
        ids: rowIDs,
        spacings: rowSpacings,
        jump: transcriptJump,
        follow: $follow,
        scrolled: $scrolled,
        onSelectionChange: { quote = $0 }
      ) { index in
        if visible.isEmpty {
          VStack(alignment: .leading, spacing: 12) {
            if let bot {
              AvatarView(style: bot.avatarStyle, size: 46)
            } else {
              RoomMark(members: thread.members, size: 46)
            }
            Text(thread.kind == .group ? "Start the conversation" : "Say hello to \(bot?.name ?? thread.title)")
              .font(Theme.Typography.h2)
              .foregroundStyle(Theme.Palette.textPrimary)
            Text(
              thread.kind == .group
                ? "Mention someone to bring them in, or ask the room."
                : "Ask a question, share a file, or start with an idea below."
            )
            .font(.system(size: 13.5)).lineSpacing(5)
            .foregroundStyle(Theme.Palette.textSecondary)
            if thread.kind == .direct, !thread.archived, thread.draft.isEmpty {
              ForEach([("What can you help me with?", "sparkles"), ("Help me plan my next steps.", "list.bullet")],
                id: \.0) { prompt, icon in
                Button(prompt, systemImage: icon) { thread.draft = prompt }
                  .buttonStyle(QuietChipStyle())
              }
            }
          }
          .padding(.vertical, 50)
        } else {
          let message = visible[index]
          let retry = retryAction(
            for: message, at: index, in: visible, newest: newest, busy: busy)
          VStack(alignment: .leading, spacing: Theme.Metrics.turnSpacing) {
            if showsDaySeparator(before: index, in: visible) {
              DaySeparator(date: message.createdAt)
            }
            MessageView(
              message: message,
              agentName: byline(for: message),
              showsByline: thread.kind == .group,
              avatar: message.role == .user ? nil : avatar(for: message),
              readerColor: readerColor,
              activity: store.activity(for: message),
              retry: retry,
              workerOutcome: outcomeByTaskID[message.id],
              isHighlighted: highlightedMessageID == message.id,
              jumpTo: jumpTo,
              reply: { quoting = message.id },
              openArtifact: { previewedArtifact = $0 },
              react: { emoji in
                message.reaction = message.reaction == emoji ? nil : emoji
                store.save()
              }
            ) { prompt in
              follow = true
              store.send(prompt, in: thread)
            }
          }
        }
      }
      .onAppear {
        if follow {
          seenFinishedWorkerIDs.formUnion(finishedWorkerIDs)
          store.markTaskUpdatesRead(in: thread)
        }
      }
      .onDisappear { highlightTask?.cancel() }
      .onChange(of: latestReply, initial: true) { _, latest in
        if follow { readReplySequence = max(readReplySequence, latest) }
      }
      .onChange(of: finishedWorkerIDs, initial: true) { _, ids in
        if follow {
          seenFinishedWorkerIDs.formUnion(ids)
          store.markTaskUpdatesRead(in: thread)
        }
      }
      .onChange(of: follow) { _, following in
        if following {
          readReplySequence = max(readReplySequence, latestReply)
          seenFinishedWorkerIDs.formUnion(finishedWorkerIDs)
          store.markTaskUpdatesRead(in: thread)
        }
      }
      .onChange(of: thread.hasUnreadTaskUpdate) { _, unread in
        if follow, unread == true {
          seenFinishedWorkerIDs.formUnion(finishedWorkerIDs)
          store.markTaskUpdatesRead(in: thread)
        }
      }
      // A floating control over live text covers the line it lands on. The
      // bottom edge fades into the page while the reader is away from the tail,
      // so the jump button sits over faded words instead of cutting a sentence.
      .overlay(alignment: .bottom) {
        LinearGradient(
          stops: [
            .init(color: Theme.Palette.canvas.opacity(0), location: 0),
            .init(color: Theme.Palette.canvas, location: 0.62),
            .init(color: Theme.Palette.canvas, location: 1),
          ],
          startPoint: .top, endPoint: .bottom
        )
        .frame(height: 64)
        .opacity(!follow && !visible.isEmpty ? 1 : 0)
        .allowsHitTesting(false)
        .gAnimation(Theme.Motion.pill, value: follow)
      }
      .overlay(alignment: .bottom) {
        HStack(spacing: 8) {
          if !follow, let first = unseenUpdates.first {
            let labelText: String = {
              if unseenUpdates.count > 1 { return "\(unseenUpdates.count) new task updates" }
              return first.target.isWorkerFailure || first.worker.run?.status == .failed
                ? "Task failed" : "New task result"
            }()
            Button {
              seenFinishedWorkerIDs.insert(first.worker.id)
              jumpTo(first.target.id)
              if unseenUpdates.count <= 1 { store.markTaskUpdatesRead(in: thread) }
            } label: {
              Label(labelText, systemImage: "arrow.down")
            }
            .buttonStyle(PrimaryButtonStyle(compact: true))
            .transition(.opacity.combined(with: .offset(y: 6)))
          }
          if !follow && !visible.isEmpty {
            Button {
              follow = true
            } label: {
              if newReplies > 0 {
                Label(newReplyLabel, systemImage: "arrow.down")
                  .font(Theme.Typography.meta)
                  .padding(.horizontal, 10)
                  .frame(height: 32)
                  .background(Theme.Palette.surfaceRaised, in: Capsule())
                  .overlay(Capsule().strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1))
              } else {
                Image(systemName: "arrow.down")
                  .font(.system(size: 12, weight: .semibold))
                  .foregroundStyle(Theme.Palette.textPrimary)
                  .frame(width: 32, height: 32)
                  .background(Theme.Palette.surfaceRaised, in: Circle())
                  .overlay(Circle().strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1))
                  .shadow(color: Theme.Palette.composerShadow, radius: 6, y: 2)
                  .contentShape(Circle())
              }
            }
            .buttonStyle(PressableButtonStyle(scale: 0.94))
            .accessibilityLabel(newReplies > 0 ? newReplyLabel : "Scroll to bottom")
            .help("Jump to latest messages")
            .transition(.opacity.combined(with: .offset(y: 6)))
          }
        }
        .padding(.bottom, 12)
        .gAnimation(Theme.Motion.pill, value: follow)
      }
      .overlay(alignment: .topLeading) {
        if let quote, quote.rect.intersects(CGRect(origin: .zero, size: quote.container)) {
          AddToChatPill { quoteIntoDraft(quote) }
            .offset(x: pillOffset(for: quote), y: max(0, quote.rect.minY - 42))
            .transition(.opacity.combined(with: .offset(y: 4)))
        }
      }
      .gAnimation(Theme.Motion.pill, value: quote)
      // Once the transcript scrolls, its top edge dissolves into the header
      // instead of being cut by a hard line. The fade has to cover a whole line
      // of body text: at 16 pt it ended mid-glyph and the line looked clipped
      // rather than faded. It only appears once there is something to hide: at
      // rest it would dim the first message for nothing.
      .overlay(alignment: .top) {
        LinearGradient(
          stops: [
            .init(color: Theme.Palette.canvas, location: 0),
            .init(color: Theme.Palette.canvas, location: 0.35),
            .init(color: Theme.Palette.canvas.opacity(0), location: 1),
          ],
          startPoint: .top, endPoint: .bottom
        )
        .frame(height: 34)
        .opacity(scrolled ? 1 : 0)
        .allowsHitTesting(false)
      }
      if !activeWorkers.isEmpty {
        LiveWorkersCapsule(workers: activeWorkers, thread: thread, store: store)
      }
      ComposerView(thread: thread, store: store, composing: $composing, replyingTo: $quoting,
        teach: bot != nil ? { teachingTask = true } : nil)
    }
    .background(Theme.Palette.canvas)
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
    .sheet(isPresented: $teachingTask) { TeachTaskSheet(thread: thread, store: store) }
    .sheet(item: $previewedArtifact) { artifact in
      if let directory = store.artifactStore?.directory(for: artifact) {
        ArtifactPreview(item: artifact, directory: directory)
      }
    }
  }

  private func isReadableReply(_ message: Message) -> Bool {
    message.role == .assistant && !message.isWorkerTask && !message.isWorkerResult
      && (message.text.contains(where: { !$0.isWhitespace }) || !message.attachments.isEmpty
        || message.run?.errorMessage != nil)
  }

  private func spacingAfter(index: Int, in visible: [Message]) -> CGFloat {
    guard index + 1 < visible.count else { return 0 }
    if showsDaySeparator(before: index + 1, in: visible) { return Theme.Metrics.turnSpacing }
    let current = visible[index]
    let next = visible[index + 1]
    if current.role == .user && next.role == .user {
      return Theme.Metrics.sameSenderSpacing
    }
    if current.role == .assistant && next.role == .assistant
      && current.senderAgentID == next.senderAgentID
      && current.senderName == next.senderName
    {
      return Theme.Metrics.consecutiveReplySpacing
    }
    return Theme.Metrics.turnSpacing
  }

  /// True when this message is the first one on its calendar day.
  ///
  /// Takes the index the loop already has. Looking it up by id would sort the
  /// whole thread again for every message, which is the most expensive thing a
  /// body pass did.
  private func showsDaySeparator(before index: Int, in visible: [Message]) -> Bool {
    guard index > 0 else { return false }
    return !Calendar.current.isDate(
      visible[index - 1].createdAt, inSameDayAs: visible[index].createdAt)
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

  @ViewBuilder private var statusBadge: some View {
    if !store.isBusy(thread), let runtime = bot?.runtime,
      !RuntimeCapabilities.isVerified(runtime)
    {
      Text("Unverified")
        .font(Theme.Typography.micro)
        .foregroundStyle(Theme.Palette.warning)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .gSurface(999)
        .help("\(runtime.rawValue.capitalized) is an unverified adapter.")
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
        "Model and thinking follow bot settings. Codex, Claude and Pi chat, session resume and tool calls are verified; commands run without an approval prompt. The agy adapter remains unverified."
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

private struct TranscriptJump: Equatable {
  let messageID: UUID
  private let requestID = UUID()
}

private struct TranscriptScroll<Row: View>: NSViewRepresentable {
  let ids: [UUID]
  let spacings: [CGFloat]
  let jump: TranscriptJump?
  @Binding var follow: Bool
  @Binding var scrolled: Bool
  let onSelectionChange: (QuoteSelection?) -> Void
  @ViewBuilder let row: (Int) -> Row

  func makeNSView(context: Context) -> TranscriptScrollView {
    TranscriptScrollView()
  }

  func updateNSView(_ view: TranscriptScrollView, context: Context) {
    view.selectionWatcher.onChange = onSelectionChange
    view.onScroll = { atTail, offTop in
      if follow != atTail { follow = atTail }
      if scrolled != offTop { scrolled = offTop }
    }
    view.update(ids: ids, spacings: spacings, following: follow, jump: jump) { index in
      AnyView(TranscriptRowContent { row(index) })
    }
  }

  static func dismantleNSView(_ view: TranscriptScrollView, coordinator: ()) {
    view.selectionWatcher.stop()
  }
}

private struct TranscriptRowContent<Content: View>: View {
  let content: () -> Content

  var body: some View {
    content()
  }
}

/// Hosts the visible rows in a native scroll view. An offscreen row keeps its
/// last measured height even when its view is released. Accessibility can read
/// the hosted rows without causing AppKit to instantiate the rest of the list.
private final class TranscriptScrollView: NSScrollView {
  private final class DocumentView: NSView {
    override var isFlipped: Bool { true }
  }

  var onScroll: ((Bool, Bool) -> Void)?
  lazy var selectionWatcher = SelectionWatcher(transcript: self)
  private var ids: [UUID] = []
  private var spacings: [CGFloat] = []
  private var laidOutIDs: [UUID] = []
  private var origins: [CGFloat] = [18]
  private var heights: [UUID: CGFloat] = [:]
  private var hosts: [UUID: NSHostingView<AnyView>] = [:]
  private var makeRow: ((Int) -> AnyView)?
  private var rowWidth: CGFloat = 0
  private var requestedFollowing = true
  private var following = true
  private var jump: TranscriptJump?
  private var performedJump: TranscriptJump?
  private var arranging = false
  private var lastOffset: CGFloat = 0
  private var reported: (Bool, Bool) = (true, false)

  init() {
    super.init(frame: .zero)
    documentView = DocumentView()
    drawsBackground = false
    hasVerticalScroller = true
    autohidesScrollers = true
  }

  required init?(coder: NSCoder) { nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { selectionWatcher.stop() }
    else { selectionWatcher.start() }
  }

  func update(
    ids: [UUID], spacings: [CGFloat], following: Bool, jump: TranscriptJump?,
    makeRow: @escaping (Int) -> AnyView
  ) {
    self.ids = ids
    self.spacings = spacings
    self.jump = jump
    if requestedFollowing != following {
      requestedFollowing = following
      self.following = following
    }
    self.makeRow = makeRow
    for (index, id) in ids.enumerated() {
      hosts[id]?.rootView = row(makeRow(index), id: id)
    }
    needsLayout = true
  }

  private func gap(after index: Int) -> CGFloat {
    spacings.indices.contains(index) ? spacings[index] : Theme.Metrics.turnSpacing
  }

  override func layout() {
    super.layout()
    arrange()
  }

  override func reflectScrolledClipView(_ clip: NSClipView) {
    super.reflectScrolledClipView(clip)
    guard !arranging, clip === contentView, let documentView else { return }
    let offset = clip.bounds.minY
    let maxOffset = max(0, documentView.bounds.height - clip.bounds.height)
    guard offset >= 0, offset <= maxOffset, offset != lastOffset else { return }
    if offset >= maxOffset - 0.5 { following = true }
    else if offset < lastOffset { following = false }
    let distanceUp = lastOffset - offset
    arrange(
      upwardStep: (0...clip.bounds.height).contains(distanceUp) ? distanceUp : 0,
      nearTail: maxOffset - offset < clip.bounds.height
    )
  }

  private func row(_ content: AnyView, id: UUID) -> AnyView {
    AnyView(
      content
        .frame(width: rowWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { [weak self] size in
          guard let self, size.width == rowWidth, size.height > 0,
            heights[id] != ceil(size.height)
          else { return }
          heights[id] = ceil(size.height)
          needsLayout = true
        }
    )
  }

  private func rowHeight(at index: Int, makeRow: (Int) -> AnyView) -> CGFloat {
    let id = ids[index]
    let host = hosts[id] ?? NSHostingView(rootView: row(makeRow(index), id: id))
    hosts[id] = host
    if let height = heights[id] { return height }
    let height = max(1, ceil(host.fittingSize.height))
    heights[id] = height
    return height
  }

  private func arrange(upwardStep: CGFloat = 0, nearTail: Bool = false) {
    guard !arranging, let documentView, let makeRow else { return }
    let viewport = contentView.bounds
    guard viewport.width > 0, viewport.height > 0 else { return }
    arranging = true
    defer { arranging = false }

    // Preserve the visible message and the distance into it when a measured
    // row replaces its estimate. At the tail, preserve the bottom edge instead.
    let referenceOffset = viewport.minY + upwardStep
    let oldIndex = laidOutIDs.indices.last { origins[$0] <= referenceOffset }
    var anchor = oldIndex.flatMap { ids.firstIndex(of: laidOutIDs[$0]) } ?? 0
    var anchorOffset = oldIndex.map { viewport.minY - origins[$0] } ?? viewport.minY - 18
    let jumpIndex = jump == performedJump ? nil : jump.flatMap { ids.firstIndex(of: $0.messageID) }
    if let jumpIndex {
      performedJump = jump
      following = false
      anchor = jumpIndex
      anchorOffset = -20
    }
    let width = floor(min(Theme.Metrics.readingWidth, max(1, viewport.width - 2 * Theme.Metrics.gutter)))
    if rowWidth != width {
      rowWidth = width
      heights.removeAll(keepingCapacity: true)
      for (index, id) in ids.enumerated() {
        hosts[id]?.rootView = row(makeRow(index), id: id)
      }
    }

    if jumpIndex == nil, !following, let oldIndex, ids.indices.contains(anchor),
      ids[anchor] == laidOutIDs[oldIndex]
    {
      // Walk back from the previously visible message. An upward step can
      // cross an estimate without crossing the actual long reply it represents.
      if upwardStep > 0 {
        while anchorOffset < 0, anchor > 0 {
          anchor -= 1
          anchorOffset += rowHeight(at: anchor, makeRow: makeRow) + gap(after: anchor)
        }
      } else {
        let previousSpan = origins[oldIndex + 1] - origins[oldIndex]
        let distanceFromEnd = previousSpan - anchorOffset
        let keepEnd = nearTail && heights[ids[anchor]] == nil
          || previousSpan > viewport.height && distanceFromEnd < viewport.height
        if keepEnd {
          anchorOffset = max(
            0, rowHeight(at: anchor, makeRow: makeRow) + gap(after: anchor) - distanceFromEnd)
        }
      }
    }
    var visible: [Int] = []
    var available = viewport.height + (following ? -24 : max(0, anchorOffset))
    var index = following ? ids.count - 1 : anchor
    while ids.indices.contains(index), available > 0 {
      visible.append(index)
      available -= rowHeight(at: index, makeRow: makeRow) + gap(after: index)
      index += following ? -1 : 1
    }
    if jumpIndex != nil {
      var before = anchor - 1
      var beforeAvailable = max(20, available + 20)
      while before >= 0, beforeAvailable > 0 {
        visible.append(before)
        beforeAvailable -= rowHeight(at: before, makeRow: makeRow) + gap(after: before)
        before -= 1
      }
    }
    // Keep the adjacent rows mounted when already measured, so small wheel
    // reversals and selection drags don't recreate their text views.
    let keep = (max(0, (visible.min() ?? 0) - 1))..<(min(ids.count, (visible.max() ?? -1) + 2))
    let keptIDs = Set(keep.map { ids[$0] })
    for (id, host) in hosts where !keptIDs.contains(id) {
      host.removeFromSuperview()
      hosts.removeValue(forKey: id)
    }

    origins = [18]
    for index in ids.indices {
      origins.append(origins[index] + (heights[ids[index]] ?? 56) + gap(after: index))
    }
    laidOutIDs = ids
    let height = max(viewport.height, origins[ids.count] + 24)
    let maxOffset = height - viewport.height
    let offset = following ? maxOffset : min(maxOffset, max(0, origins[anchor] + anchorOffset))
    let documentSize = NSSize(width: viewport.width, height: height)
    if documentView.frame.size != documentSize { documentView.setFrameSize(documentSize) }
    for index in keep {
      guard let host = hosts[ids[index]], let height = heights[ids[index]] else { continue }
      host.frame = NSRect(
        x: floor((viewport.width - rowWidth) / 2), y: origins[index],
        width: rowWidth, height: height)
      if host.superview == nil {
        let next = ((index + 1)..<keep.upperBound)
          .compactMap { hosts[ids[$0]] }.first { $0.superview != nil }
        documentView.addSubview(host, positioned: next == nil ? .above : .below, relativeTo: next)
      }
    }
    if contentView.bounds.minY != offset {
      contentView.scroll(to: NSPoint(x: 0, y: offset))
      super.reflectScrolledClipView(contentView)
    }
    lastOffset = offset
    selectionWatcher.layoutChanged()
    let status = (following, offset > 1)
    if status != reported {
      reported = status
      DispatchQueue.main.async { [weak self] in
        guard let self, reported == status else { return }
        onScroll?(status.0, status.1)
      }
    }
  }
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
      && chosen.allSatisfy { RuntimeCapabilities.isVerified($0.runtime) }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Manage room members").font(.title2)
      Text("Order sets who answers first when the whole room is asked. Each member decides for itself whether to add anything. An exact mention chooses exactly who answers.")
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
                  if !RuntimeCapabilities.isVerified(agent.runtime) {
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
          Text("Add identities").font(.headline)
          let available = agents.filter {
            RuntimeCapabilities.isVerified($0.runtime) && !selection.contains($0.id)
          }
          if available.isEmpty {
            Text("No more verified identities. Create one in the sidebar's Manage agents menu.")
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
      Text("Keep at least two verified members. New members receive the existing visible room history. Removing a member keeps its past replies, but discards its room continuation; rejoining starts a new session. Retained members keep their sessions. Draft mentions are unchanged.")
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
  /// Files picked but not sent. They only reach the store on send, so an
  /// abandoned message leaves nothing behind.
  @State private var pending: [AttachmentStore.Pending] = []
  /// The message the reader chose to answer, if any. Owned by the conversation
  /// so a hover action can point the composer at a message.
  @Binding var replyingTo: UUID?
  var teach: (() -> Void)?
  @State private var dropping = false
  @State private var voiceMode: VoiceMode?
  @State private var selection: TextSelection?

  /// Return is the send key, and it is always available.
  ///
  /// A chat never refuses what you typed. While a reply runs, the message is
  /// taken and answered when that reply ends, so the send button does not blink
  /// out mid-conversation.
  private var canSend: Bool {
    let hasText = !thread.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    return (hasText || !pending.isEmpty) && !thread.archived
      && (thread.kind == .direct || !store.isBusy(thread))
  }

  private func sendDraft() {
    guard canSend else { return }
    // Keep what the reader attached unless the turn was really accepted: a
    // refused send (busy room, missing CLI) must not eat their files.
    guard store.send(thread.draft, in: thread, attachments: pending, replyingTo: replyingTo)
    else { return }
    // The chips and the quote fold away with the same timing the composer takes
    // to shrink back to one line, so the send reads as one motion.
    withAnimation(Theme.Motion.ease(Theme.Motion.standard)) {
      pending = []
      replyingTo = nil
    }
  }

  private func addFiles(_ urls: [URL]) {
    for url in urls {
      guard let file = try? AttachmentStore.pending(at: url) else { continue }
      guard !pending.contains(where: { $0.filename == file.filename && $0.data == file.data })
      else { continue }
      pending.append(file)
    }
  }

  private func chooseFiles() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.message = "Attach files to this message"
    guard panel.runModal() == .OK else { return }
    addFiles(panel.urls)
  }

  var body: some View {
    let isBusy = store.isBusy(thread)
    let queued = isBusy ? store.queuedMessageCount(in: thread) : 0
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 8) {
        if let replyingTo, let quoted = thread.messages.first(where: { $0.id == replyingTo }) {
          HStack(spacing: 6) {
            Image(systemName: "arrowshape.turn.up.left")
              .font(.system(size: 10)).foregroundStyle(Theme.Palette.textTertiary)
            QuotedMessageBlock(text: quoted.quotePreviewText,
              sender: quoted.role == .user ? "You" : quoted.senderName ?? thread.title)
            Spacer(minLength: 4)
            Button {
              self.replyingTo = nil
            } label: {
              Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.Palette.textTertiary)
            }
            .buttonStyle(PressableButtonStyle())
            .help("Stop quoting this message")
          }
          .padding(.horizontal, 10).padding(.vertical, 5)
          .gSurface(Theme.Metrics.radiusRow)
          .gHairlineBorder(Theme.Metrics.radiusRow)
          .transition(.opacity.combined(with: .move(edge: .top)))
          .gAnimation(Theme.Motion.ease(Theme.Motion.standard), value: replyingTo)
        }
        if !pending.isEmpty {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
              ForEach(pending) { file in
                PendingAttachmentChip(file: file) {
                  pending.removeAll { $0.id == file.id }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
              }
            }
          }
          .gAnimation(Theme.Motion.ease(Theme.Motion.standard), value: pending.count)
        }
        HStack(alignment: .bottom, spacing: 8) {
          Menu {
            Button("Attach files…", systemImage: "paperclip", action: chooseFiles)
            if let teach { Button("Teach a task…", systemImage: "calendar.badge.plus", action: teach) }
          } label: {
            Image(systemName: "plus").font(.system(size: 13, weight: .medium))
              .foregroundStyle(Theme.Palette.textSecondary)
              .frame(width: 30, height: 30)
              .contentShape(Circle())
          }
          .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
          .help("Add to conversation")
          .accessibilityLabel("Add to conversation")
          .disabled(thread.archived)
          TextField(
            thread.kind == .group ? "Message room…" : "Message \(thread.agent?.name ?? thread.title)…",
            text: $thread.draft, selection: $selection, axis: .vertical
          )
          .textFieldStyle(.plain).lineLimit(1...10)
          .font(Theme.Typography.body).padding(.vertical, 5)
          .foregroundStyle(Theme.Palette.textPrimary)
          .focused($composing)
          .background(
            ReturnToSend(
              isActive: composing, canSend: canSend, send: sendDraft,
              lineBreak: { thread.draft += "\n" })
          )
          .accessibilityLabel("Message")
          Button { voiceMode = .dictation } label: {
            Image(systemName: "mic").frame(width: 24, height: 30)
          }
          .buttonStyle(.plain).help("Dictate message").accessibilityLabel("Dictate message")
          .disabled(thread.archived)
          if thread.kind == .direct {
            Button { voiceMode = .conversation } label: {
              Image(systemName: "waveform").frame(width: 24, height: 30)
            }
            .buttonStyle(.plain).help("Voice chat").accessibilityLabel("Voice chat")
            .disabled(thread.archived)
          }
          if isBusy {
            Button { store.cancelReply(in: thread) } label: {
              Image(systemName: "stop.fill").frame(width: 30, height: 30)
            }
            .buttonStyle(CircleGlyphStyle()).help("Stop current reply")
            .accessibilityLabel("Stop current reply")
          }
          Button {
            sendDraft()
          } label: {
            SendGlyph(canSend: canSend)
          }
          .buttonStyle(PressableButtonStyle(scale: 0.94))
          .disabled(!canSend)
          .keyboardShortcut(.return, modifiers: .command)
          .accessibilityLabel("Send message")
          .help("Send message (Return, ⇧Return for a new line)")
        }
        if queued > 0 {
          Text(queued == 1 ? "1 message queued" : "\(queued) messages queued")
            .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
            .padding(.leading, 38)
        } else if isBusy && thread.kind == .group {
          Text(store.nextRoomResponder[thread.id].map { "Up next · \($0)" } ?? "Waiting for the room to finish replying")
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
            .padding(.leading, 38)
        }
        if let target = mentionTarget {
          let members = suggestions(for: target.prefix)
          if !members.isEmpty {
            MentionSuggestions(members: members) { member in
              complete(member, replacing: target.range)
            }
          }
        }
      }
      .padding(.leading, 8).padding(.trailing, 8).padding(.vertical, 8)
      .background(
        Theme.Palette.composer, in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusComposer)
      )
      .overlay(
        RoundedRectangle(cornerRadius: Theme.Metrics.radiusComposer)
          .strokeBorder(
            composing ? Theme.Palette.hairlineStrong : Theme.Palette.hairline, lineWidth: 1)
      )
      .overlay(
        RoundedRectangle(cornerRadius: Theme.Metrics.radiusComposer)
          .strokeBorder(Theme.Palette.link, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
          .opacity(dropping ? 1 : 0)
      )
      .shadow(color: Theme.Palette.composerShadow, radius: 10, y: 2)
      .gAnimation(Theme.Motion.ease(0.15), value: composing)
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: dropping)
      .dropDestination(for: URL.self) { urls, _ in
        addFiles(urls)
        return true
      } isTargeted: { dropping = $0 }
      .onPasteCommand(of: [.image, .fileURL]) { providers in
        for provider in providers {
          // A file dropped on the pasteboard arrives as a URL; a screenshot
          // arrives as raw image data and has to be encoded on the spot.
          if provider.canLoadObject(ofClass: URL.self) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
              guard let url else { return }
              Task { @MainActor in addFiles([url]) }
            }
          } else if provider.canLoadObject(ofClass: NSImage.self) {
            _ = provider.loadObject(ofClass: NSImage.self) { object, _ in
              guard let image = object as? NSImage,
                let png = image.pastedPNG()
              else { return }
              Task { @MainActor in
                pending.append(
                  AttachmentStore.Pending(
                    filename: "Pasted image \(pending.count + 1).png",
                    mimeType: "image/png", data: png))
              }
            }
          }
        }
      }
    }
    .frame(maxWidth: Theme.Metrics.composerWidth)
    .frame(maxWidth: .infinity)
    .padding(.horizontal, Theme.Metrics.gutter).padding(.top, 8).padding(.bottom, 16)
    .sheet(item: $voiceMode) { mode in
      VoiceCapture(mode: mode, thread: thread, store: store) { text in
        if !thread.draft.isEmpty { thread.draft += " " }
        thread.draft += text
      }
    }
    .onChange(of: thread.title) { _, _ in store.save() }
    .onChange(of: thread.workingDirectory) { _, _ in store.save() }
    .onChange(of: thread.binaryPath) { _, _ in store.save() }
    // The draft is written by the keystroke and nothing else, so it is saved on a
    // pause instead of on every character: a save per key press serializes the
    // whole store while the reader is typing.
    .task(id: thread.draft) {
      try? await Task.sleep(for: .milliseconds(600))
      guard !Task.isCancelled else { return }
      store.save()
    }
  }

  private var mentionTarget: (range: Range<String.Index>, prefix: Substring)? {
    guard thread.kind == .group else { return nil }
    let draft = thread.draft
    let caret: String.Index
    if let selection {
      guard case .selection(let range) = selection.indices, range.isEmpty,
        range.lowerBound.samePosition(in: draft) != nil
      else { return nil }
      caret = range.lowerBound
    } else {
      caret = draft.endIndex
    }
    let start = draft[..<caret].lastIndex(where: \.isWhitespace).map { draft.index(after: $0) }
      ?? draft.startIndex
    guard start < caret, draft[start] == "@" else { return nil }
    let end = draft[caret...].firstIndex(where: \.isWhitespace) ?? draft.endIndex
    return (start..<end, draft[draft.index(after: start)..<caret])
  }

  private func suggestions(for prefix: Substring) -> [RoomMember] {
    let typed = prefix.lowercased()
    return thread.members
      .filter { member in
        guard let name = member.agent?.name.lowercased() else { return false }
        return typed.isEmpty || name.hasPrefix(typed)
      }
      .sorted { $0.position < $1.position }
  }

  /// Swaps the partial mention for the member's name. Only a name two members
  /// share falls back to the id form, because then the name picks nobody.
  private func complete(_ member: RoomMember, replacing target: Range<String.Index>) {
    guard let agent = member.agent, mentionTarget?.range == target else { return }
    let atEnd = target.upperBound == thread.draft.endIndex
    let replacement = RoomPolicy.readableMention(agent, in: thread.members)
      + (atEnd ? " " : "")
    let offset = thread.draft.distance(from: thread.draft.startIndex, to: target.lowerBound)
    thread.draft.replaceSubrange(target, with: replacement)
    let index = thread.draft.index(thread.draft.startIndex,
      offsetBy: offset + replacement.count + (atEnd ? 0 : 1))
    selection = TextSelection(insertionPoint: index)
    composing = true
  }
}

extension NSImage {
  /// PNG bytes for a picture that arrived as data rather than as a file.
  ///
  /// A screenshot on the pasteboard has no filename and no type the provider can
  /// hand over directly, so it is re-encoded here. Returns nil rather than an
  /// empty payload when the image cannot be rendered.
  func pastedPNG() -> Data? {
    guard let tiff = tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else {
      return nil
    }
    return bitmap.representation(using: .png, properties: [:])
  }
}

/// The day a run of messages belongs to. Only drawn when the day changes, so a
/// long conversation reads as dated stretches rather than one undated block.
private struct DaySeparator: View {
  let date: Date

  private var label: String {
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return "Today" }
    if calendar.isDateInYesterday(date) { return "Yesterday" }
    return date.formatted(.dateTime.month(.wide).day())
  }

  /// A date, centred, with no rules on either side: two lines across the column
  /// would read as a section break in a document rather than a day in a
  /// conversation.
  var body: some View {
    Text(label)
      .font(Theme.Typography.micro)
      .foregroundStyle(Theme.Palette.textTertiary)
      .frame(maxWidth: .infinity)
      .padding(.vertical, 4)
  }
}

/// One file waiting to be sent. Shows the picture itself when there is one.
private struct PendingAttachmentChip: View {
  let file: AttachmentStore.Pending
  let remove: () -> Void

  var body: some View {
    HStack(spacing: 5) {
      if file.isImage, let image = NSImage(data: file.data) {
        Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
          .frame(width: 22, height: 22).clipShape(RoundedRectangle(cornerRadius: 4))
      } else {
        Image(systemName: "doc").font(.system(size: 11))
          .foregroundStyle(Theme.Palette.textTertiary)
      }
      Text(file.filename).font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
      Button(action: remove) {
        Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
          .foregroundStyle(Theme.Palette.textTertiary)
      }
      .buttonStyle(PressableButtonStyle())
      .help("Remove \(file.filename)")
    }
    .padding(.horizontal, 8).padding(.vertical, 4)
    .gSurface(Theme.Metrics.radiusChip)
    .gHairlineBorder(Theme.Metrics.radiusChip)
  }
}

/// The room's members, offered as the reader types an `@`.
private struct MentionSuggestions: View {
  let members: [RoomMember]
  let pick: (RoomMember) -> Void

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 5) {
        ForEach(members) { member in
          if let agent = member.agent {
            Button {
              pick(member)
            } label: {
              HStack(spacing: 5) {
                AvatarView(style: agent.avatarStyle, size: 14)
                Text(agent.name).font(Theme.Typography.meta)
                  .foregroundStyle(Theme.Palette.textPrimary)
              }
            }
            .buttonStyle(QuietChipStyle())
          }
        }
      }
    }
  }
}

/// A quoted message above the reply that answers it.
struct QuotedMessageBlock: View {
  let text: String
  let sender: String

  var body: some View {
    HStack(alignment: .top, spacing: 8) {
      Rectangle().fill(Theme.Palette.hairlineStrong).frame(width: 2)
      VStack(alignment: .leading, spacing: 2) {
        Text(sender).font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textTertiary)
        Text(text.replacingOccurrences(of: "\n", with: " "))
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary).lineLimit(2)
      }
    }
    .padding(.vertical, 2).padding(.horizontal, 6)
  }
}

/// The files a message carried: pictures as thumbnails, everything else as a card.
///
/// A file is a first-class thing a message can contain, not a footnote to its
/// text, so it gets a card of its own — icon plate, name, size — instead of the
/// narrow chip that made an attachment read as metadata.
struct AttachmentStrip: View {
  let attachments: [Attachment]
  var trailing = false

  var body: some View {
    HStack(spacing: 8) {
      if trailing { Spacer(minLength: 0) }
      ForEach(attachments) { attachment in
        if attachment.isImage, let image = NSImage(contentsOf: attachment.url) {
          Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            .frame(width: 108, height: 108).clipShape(RoundedRectangle(cornerRadius: 10))
            .help(attachment.filename)
        } else {
          AttachmentCard(attachment: attachment)
        }
      }
    }
  }
}

/// One file: an icon plate, the name, and how big it is.
private struct AttachmentCard: View {
  let attachment: Attachment

  private var size: String {
    ByteCountFormatter.string(fromByteCount: Int64(attachment.byteCount), countStyle: .file)
  }

  var body: some View {
    HStack(spacing: 10) {
      attachment.fileGlyph(size: 34)
      VStack(alignment: .leading, spacing: 1) {
        Text(attachment.filename).font(Theme.Typography.metaMedium)
          .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
        Text(size).font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textTertiary).monospacedDigit()
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 10).padding(.vertical, 8)
    .frame(width: 232, alignment: .leading)
    .background(
      Theme.Palette.surfaceRaised,
      in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard))
    .gHairlineBorder(Theme.Metrics.radiusCard)
    .help(attachment.url.path)
  }
}

private struct MessageView: View {
  let message: Message
  let agentName: String
  /// Whether this reply names its sender above the bubble.
  ///
  /// A room needs it — the reader has to know which bot answered. A direct chat
  /// already shows the bot's mark and name in the header, so repeating them on
  /// every turn only crowds the transcript.
  let showsByline: Bool
  let avatar: AvatarStyle?
  /// The reader's own colour, for the bubble on the right.
  let readerColor: AvatarColor?
  /// Non-nil only for the reply that is streaming right now.
  let activity: LiveActivity?
  /// Set when this message's prompt can be run again.
  let retry: (() -> Void)?
  let workerOutcome: Message?
  let isHighlighted: Bool
  let jumpTo: (UUID) -> Void
  /// Points the composer at this message so the next turn answers it.
  let reply: (() -> Void)?
  let openArtifact: (ConversationArtifact) -> Void
  let react: (String) -> Void
  let send: (String) -> Void

  @State private var hovering = false

  private var isUser: Bool { message.role == .user }
  private var stage: RunStage? { activity?.stage }
  private var showsWorkerResultElsewhere: Bool { workerOutcome?.kind == .workerResult }
  private var cleanWorkerReplyText: String {
    let text = message.displayReplyText
    return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? "Background task completed." : text
  }
  private var copyText: String {
    if showsWorkerResultElsewhere {
      let parts = message.workerProgressBubbles
        .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      if !parts.isEmpty { return parts.joined(separator: "\n\n") }
      return message.dispatchedTask ?? ""
    }
    if message.isWorkerTask && message.run?.status == .completed {
      return cleanWorkerReplyText
    }
    if message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      let task = message.dispatchedTask
    {
      return task
    }
    return message.text
  }

  /// A sender's name in its own colour where the mark has one, so a room reads
  /// as several identities rather than one grey wall.
  private var bylineColor: Color {
    if let avatar { return Theme.Palette.byline(avatar.color) }
    return Theme.Palette.textPrimary
  }

  /// Only a message that just arrived animates in. Scrolling back through an
  /// old conversation must not replay every entrance.
  private var isFresh: Bool { message.createdAt.timeIntervalSinceNow > -2 }

  var body: some View {
    VStack(alignment: isUser ? .trailing : .leading, spacing: 8) {
      if isUser {
        HStack(alignment: .center, spacing: 8) {
          Spacer(minLength: 0)
          // The bot's own prompt must never read as something the reader typed.
          if message.isProactive {
            Text("On its own")
              .font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textSecondary)
              .padding(.horizontal, 7).padding(.vertical, 2)
              .gSurface(999)
              .help("\(agentName) started this turn unprompted.")
          }
          actions
          VStack(alignment: .trailing, spacing: 6) {
            if let quoted = message.quotedMessage {
              let preview = quoted.quotePreviewText
              let sender = quoted.senderName ?? (quoted.isWorkerTask ? "Background task" : "You")
              Button {
                jumpTo(quoted.id)
              } label: {
                QuotedMessageBlock(text: preview, sender: sender)
              }
              .buttonStyle(.plain)
              .help("Jump to quoted message")
            }
            if !message.attachments.isEmpty {
              AttachmentStrip(attachments: message.orderedAttachments, trailing: true)
            }
            if !message.text.isEmpty {
              let parts = QuotedText.splitLeadingQuote(message.text)
              VStack(alignment: .leading, spacing: 7) {
                if let quote = parts.quote {
                  HStack(alignment: .top, spacing: 6) {
                    RoundedRectangle(cornerRadius: 1)
                      .fill(Theme.Palette.onBubble.opacity(0.45))
                      .frame(width: 2)
                    Text(quote)
                      .font(Theme.Typography.meta)
                      .lineSpacing(3)
                      .foregroundStyle(Theme.Palette.onBubble.opacity(0.84))
                      .lineLimit(4)
                      .textSelection(.enabled)
                  }
                  .padding(.horizontal, 8).padding(.vertical, 6)
                  .background(
                    Theme.Palette.onBubble.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 8))
                }
                if !parts.body.isEmpty {
                  Text(parts.body)
                    .font(Theme.Typography.body)
                    .lineSpacing(Theme.Typography.bodyLineSpacing)
                    .foregroundStyle(Theme.Palette.onBubble)
                    .textSelection(.enabled)
                }
              }
              .padding(.horizontal, 15).padding(.vertical, 10)
              .background(
                Theme.Palette.readerBubble(readerColor),
                in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusBubble))
              .frame(maxWidth: Theme.Metrics.bubbleMax, alignment: .trailing)
            }
          }
        }
      } else {
        HStack(alignment: .top, spacing: 10) {
          // The mark hangs in the gutter so every reply's words share one left
          // edge; the avatar is identity, not part of the sentence. A direct
          // chat already names the bot in the header, so repeating the mark on
          // every reply only adds a column of noise — the room keeps it,
          // because there the sender is what the reader has to tell apart.
          if showsByline {
            if let avatar {
              AvatarView(style: avatar, size: Theme.Metrics.avatar)
                // The name beside it already says who answered; a picture of the
                // sender is one more platform accessibility node to build every
                // time a row is laid out, and it says nothing new.
                .accessibilityHidden(true)
            } else {
              Image(systemName: "asterisk.circle.fill").font(.system(size: 20))
                .foregroundStyle(Theme.Palette.textSecondary)
                .frame(width: Theme.Metrics.avatar, height: Theme.Metrics.avatar)
                .accessibilityHidden(true)
            }
          }
          VStack(alignment: .leading, spacing: 7) {
            if showsByline {
              HStack(spacing: 8) {
                // The sender's name carries the bot's own colour, which is the
                // only place a reply is allowed to be anything but grey.
                Text(agentName).font(Theme.Typography.byline)
                  .foregroundStyle(bylineColor)
                if message.run?.isDemo == true {
                  Text("STATIC SAMPLE").font(Theme.Typography.micro)
                    .foregroundStyle(Theme.Palette.textTertiary)
                }
                // The time appears on hover only: a transcript read as a
                // conversation does not need a clock on every line. It is also
                // decoration to a reader who hears the row rather than sees it.
                Text(message.createdAt.formatted(date: .omitted, time: .shortened))
                  .font(Theme.Typography.micro).monospacedDigit()
                  .foregroundStyle(Theme.Palette.textTertiary)
                  .opacity(hovering ? 1 : 0)
                  .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovering)
                  .accessibilityHidden(true)
              }
              // One element for the byline instead of one per label: a name, a
              // sample tag and a clock were three nodes rebuilt on every layout.
              .accessibilityElement(children: .combine)
            }
            if message.run?.isDemo == true, !showsByline {
              Text("STATIC SAMPLE").font(Theme.Typography.micro)
                .foregroundStyle(Theme.Palette.textTertiary)
            }
            if message.isWorkerResult, let worker = message.workerTask,
              let task = worker.dispatchedTask
            {
              Button { jumpTo(worker.id) } label: {
                HStack(spacing: 4) {
                  QuotedMessageBlock(text: task, sender: "Background task")
                  Image(systemName: "arrow.up.left")
                    .font(Theme.Typography.micro)
                    .foregroundStyle(Theme.Palette.textSecondary)
                }
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .accessibilityLabel("Open background task")
              .accessibilityValue(task)
              .help("Jump to the original task")
            } else if message.isWorkerTask, let quoted = message.quotedMessage {
              let preview = quoted.quotePreviewText
              let sender = quoted.senderName ?? "You"
              Button { jumpTo(quoted.id) } label: {
                HStack(spacing: 4) {
                  QuotedMessageBlock(text: preview, sender: sender)
                  Image(systemName: "arrow.up.left")
                    .font(Theme.Typography.micro)
                    .foregroundStyle(Theme.Palette.textSecondary)
                }
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .help("Jump to your message")
            }
            if message.isWorkerTask, let workerOutcome {
              HStack(spacing: 12) {
                statusCaption
                if let retry { Button("Retry", action: retry) }
                Button {
                  jumpTo(workerOutcome.id)
                } label: {
                  Label(
                    workerOutcome.isWorkerFailure ? "Jump to failure" : "Jump to result",
                    systemImage: "arrow.down.right")
                }
                .foregroundStyle(Theme.Palette.textSecondary)
              }
              .buttonStyle(.borderless)
              .font(Theme.Typography.meta)
              .padding(.vertical, 2)
            }
            if message.isWorkerFailure {
              Text(message.text)
                .font(Theme.Typography.meta)
                .foregroundStyle(Theme.Palette.textSecondary)
                .textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .gSurface(Theme.Metrics.radiusBlock)
                .gHairlineBorder(Theme.Metrics.radiusBlock)
            } else if message.isWorkerTask && !showsWorkerResultElsewhere {
              let rows = message.traceRows
              if !rows.isEmpty {
                TimelineView(rows: rows, isRunning: false, stage: nil)
              }
              if message.run?.status == .failed {
                if let error = message.run?.errorMessage {
                  Text(error)
                    .font(Theme.Typography.meta)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .gSurface(Theme.Metrics.radiusBlock)
                    .gHairlineBorder(Theme.Metrics.radiusBlock)
                }
                if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                  ReplyMarkdownView(source: message.text, isStreaming: false).replyBubble()
                }
              } else if message.run?.status == .completed {
                ReplyMarkdownView(source: cleanWorkerReplyText, isStreaming: false).replyBubble()
              } else if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ReplyMarkdownView(source: message.text, isStreaming: false).replyBubble()
              }
            } else {
              if let error = message.run?.errorMessage {
                Text(error).font(Theme.Typography.meta)
                  .foregroundStyle(Theme.Palette.textSecondary).textSelection(.enabled)
              }
              // A turn that narrated, acted, then reported reads as several chat
              // bubbles; each carries the reasoning and tool rows that produced it.
              // A turn that only spoke once renders exactly as before.
              let displayBubbles = showsWorkerResultElsewhere
                ? message.workerProgressBubbles : message.bubbles
              let running = message.run?.status == .running
              if displayBubbles.count > 1 {
                VStack(alignment: .leading, spacing: Theme.Metrics.bubbleSpacing) {
                  ForEach(Array(displayBubbles.enumerated()), id: \.element.id) { index, bubble in
                    ReplyBubbleView(
                      bubble: bubble,
                      isLast: index == displayBubbles.count - 1,
                      isRunning: running,
                      stage: stage
                    )
                  }
                }
              } else if let only = displayBubbles.first {
                if !only.rows.isEmpty {
                  TimelineView(rows: only.rows, isRunning: running, stage: stage)
                }
                if !only.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                  ReplyMarkdownView(source: only.text, isStreaming: running).replyBubble()
                }
              } else {
                let rows = message.traceRows
                // The trace is the run's own record, so it sits on the page above
                // the words rather than inside the bubble the words live in.
                if !rows.isEmpty {
                  TimelineView(rows: rows, isRunning: running, stage: stage)
                }
              }
            }
            if message.isWorkerTask {
              ForEach(message.artifacts) { artifact in
                Button { openArtifact(artifact) } label: {
                  Label {
                    Text(artifact.title).lineLimit(1)
                  } icon: {
                    Image(systemName: artifact.kind.symbol)
                      .foregroundStyle(Theme.Palette.byline(artifact.kind.iconColor))
                  }
                }
                .buttonStyle(QuietChipStyle())
              }
              if message.hasRejectedArtifacts == true {
                Text("Some deliverables could not be added to the Library.")
                  .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
              }
            }
            // The caption belongs to the reply, so it sits under it instead of
            // floating at the far edge of the byline.
            //
            // It spans the whole reading column rather than hugging the words:
            // the hover actions live at the end of this line, and a line as wide
            // as the reply's text would park them in the middle of the page.
            HStack(spacing: 10) {
              if !(message.isWorkerTask && workerOutcome != nil) { statusCaption }
              if message.isWorkerFailure || (message.isWorkerTask && message.run?.status == .failed && workerOutcome == nil) {
                if let retry {
                  Button("Retry", action: retry)
                    .buttonStyle(.borderless)
                    .font(Theme.Typography.meta)
                }
                if message.isWorkerFailure, let worker = message.workerTask {
                  Button("Open task") { jumpTo(worker.id) }
                    .buttonStyle(.borderless)
                    .font(Theme.Typography.meta)
                    .foregroundStyle(Theme.Palette.textSecondary)
                }
              }
              if !showsWorkerResultElsewhere, !message.followUps.isEmpty, message.run?.isDemo != true {
                ViewThatFits(in: .horizontal) {
                  HStack(spacing: 8) { chips }
                  VStack(alignment: .leading, spacing: 8) { chips }
                }
              }
              Spacer(minLength: 8)
              actions
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 1)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      if let reaction = message.reaction {
        Button(reaction) { react(reaction) }
          .buttonStyle(QuietChipStyle()).help("Remove reaction")
          .accessibilityLabel("Remove \(reaction) reaction")
      }
    }
    .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    .background {
      if isHighlighted {
        RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard)
          .fill(Theme.Palette.selection.opacity(0.45))
          .padding(-6)
      }
    }
    .overlay {
      if isHighlighted {
        RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard)
          .strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1)
          .padding(-6)
      }
    }
    .gAnimation(Theme.Motion.ease(Theme.Motion.standard), value: isHighlighted)
    .gEntrance(active: isFresh, rise: isUser ? 6 : 4, scale: isUser ? 0.98 : 1)
    .onHover { hovering = $0 }
  }

  /// The bar holds its width while hidden, so hovering never shifts the text.
  ///
  /// It stays out of the accessibility tree: it is four controls a row would
  /// otherwise have to build a platform node for on every layout pass, which is
  /// the most expensive thing a scroll does. A reader who hears the transcript
  /// reaches the same actions by selecting the text they want to copy.
  private var actions: some View {
    MessageActions(
      message: message,
      retry: (message.isWorkerFailure || (message.isWorkerTask && (workerOutcome != nil || message.run?.status == .failed))) ? nil : retry,
      reply: reply,
      copyText: copyText,
      react: message.run?.status == .running ? nil : react
    )
      .accessibilityHidden(true)
      .opacity(hovering ? 1 : 0)
      .allowsHitTesting(hovering)
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovering)
  }

  /// One line for the run's state: the live stage while it streams, then the
  /// finished caption in the same place, in the same type.
  ///
  /// A background task says so. Its reply is not an answer to what the reader
  /// just said — it is work the bot handed off earlier, finishing on its own —
  /// and a caption reading "Replied in 4m" would be a lie about who replied.
  /// `Replied in 4s`, or `Finished in 4m 12s` for a background task.
  private func caption(prefix: String) -> String {
    guard let run = message.run else { return prefix }
    return run.duration < 0.5 ? prefix : "\(prefix) in \(formatElapsed(run.duration))"
  }

  @ViewBuilder private var statusCaption: some View {
    if message.isWorkerFailure {
      Text("Background task failed")
        .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.danger)
    } else if message.dispatchedTask != nil, message.run == nil {
      Text("Starting")
        .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
    } else if let run = message.run, !run.isDemo {
      switch run.status {
      case .running:
        if message.dispatchedTask != nil {
          HStack(spacing: 5) {
            Image(systemName: "gearshape.2")
              .font(.system(size: 9))
              .foregroundStyle(Theme.Palette.textTertiary)
            Text(activity?.stage == .waitingForBackgroundCommand
              ? "Waiting for background command" : "Working in the background")
              .font(Theme.Typography.meta)
              .foregroundStyle(Theme.Palette.textSecondary)
            if let activity { ElapsedLabel(startedAt: activity.startedAt, size: 10.5) }
          }
        } else if let activity {
          LiveCaption(activity: activity)
        } else {
          EmptyView()
        }
      case .completed:
        let isBackgroundCompletion = message.dispatchedTask != nil || message.isWorkerResult
        Text(caption(prefix: isBackgroundCompletion ? "Finished" : "Replied"))
          .font(Theme.Typography.meta).monospacedDigit()
          .foregroundStyle(Theme.Palette.textSecondary)
          .opacity(isBackgroundCompletion || hovering ? 1 : 0)
          .contentTransition(.opacity)
          .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovering)
      case .failed:
        Text(message.dispatchedTask == nil ? "Failed" : "Background task failed")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.danger)
          .contentTransition(.opacity)
      case .cancelled:
        let interrupted = run.errorMessage.map {
          $0.hasPrefix("Interrupted when Iori closed.")
            || $0.hasPrefix("Interrupted when Grollia closed.")
        } ?? false
        Text(interrupted
          ? "Interrupted"
          : (message.dispatchedTask == nil ? "Stopped" : "Background task stopped"))
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
          .contentTransition(.opacity)
      case .unavailable:
        Text("Unavailable").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
          .contentTransition(.opacity)
      }
    }
  }

  @ViewBuilder private var chips: some View {
    ForEach(Array(message.followUps.enumerated()), id: \.offset) { _, followUp in
      Button {
        send(followUp.prompt)
      } label: {
        HStack(spacing: 7) {
          Text(followUp.label)
          Image(systemName: "arrow.up.left").font(.system(size: 10, weight: .medium))
            .foregroundStyle(Theme.Palette.textTertiary)
        }
      }
      .buttonStyle(QuietChipStyle())
      .help(followUp.prompt)
    }
  }
}

/// The send control: a plate that inverts the page, and a glyph that dims when
/// there is nothing to send.
///
/// It draws itself rather than borrowing `.borderedProminent`, so the accent
/// stays out of the conversation: the button reads as the page's own foreground
/// pressed into a circle, in both appearances.
private struct SendGlyph: View {
  let canSend: Bool

  var body: some View {
    Image(systemName: "arrow.up")
      .font(.system(size: 13, weight: .bold))
      .foregroundStyle(canSend ? Theme.Palette.actionGlyph : Theme.Palette.textTertiary)
      .frame(width: 30, height: 30)
      .background(canSend ? Theme.Palette.actionFill : Theme.Palette.surface, in: Circle())
      .contentShape(Circle())
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: canSend)
  }
}

private struct LiveWorkersCapsule: View {
  let workers: [Message]
  let thread: ChatThread
  let store: SessionStore
  @State private var expanded = false

  private var permissionWorkers: [Message] {
    workers.filter { store.workerPermission(for: $0) != nil }
  }
  private var runningWorkers: [Message] {
    workers.filter { store.workerPermission(for: $0) == nil }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(permissionWorkers) { worker in
        if let request = store.workerPermission(for: worker) {
          VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
              Image(systemName: "hand.raised.fill")
                .font(.system(size: 10))
                .foregroundStyle(Theme.Palette.warning)
              Text("Background task needs permission")
                .font(Theme.Typography.metaMedium)
                .foregroundStyle(Theme.Palette.textPrimary)
              Spacer(minLength: 4)
            }
            Text(store.originPrompt(for: worker, in: thread))
              .font(Theme.Typography.meta)
              .foregroundStyle(Theme.Palette.textSecondary)
              .lineLimit(1)
            if let line = permissionLine(request.detail) {
              Text(line).font(Theme.Typography.meta)
                .foregroundStyle(Theme.Palette.textPrimary).lineLimit(2)
            }
            HStack(spacing: 8) {
              Button("Decline") {
                store.answerWorkerPermission(request, for: worker, approve: false)
              }
              if request.canApprove {
                Button("Approve once") {
                  store.answerWorkerPermission(request, for: worker, approve: true)
                }
                .buttonStyle(PrimaryButtonStyle(compact: true))
              }
              Button("Stop") { store.stopWorker(worker) }
            }
          }
          .padding(12)
          .gSurface(Theme.Metrics.radiusCard)
          .gHairlineBorder(Theme.Metrics.radiusCard)
        }
      }
      if !runningWorkers.isEmpty {
        VStack(alignment: .leading, spacing: 0) {
          if expanded {
            ScrollView {
              VStack(alignment: .leading, spacing: 10) {
                ForEach(runningWorkers) { worker in
                  let activity = store.activity(for: worker)
                  VStack(alignment: .leading, spacing: 6) {
                    if runningWorkers.count > 1 {
                      HStack(spacing: 6) {
                        Text(store.originPrompt(for: worker, in: thread))
                          .font(Theme.Typography.metaMedium)
                          .foregroundStyle(Theme.Palette.textPrimary)
                          .lineLimit(1)
                        Spacer(minLength: 4)
                        if let label = stageSummary(for: worker, activity: activity) {
                          Text(label).font(Theme.Typography.meta)
                            .foregroundStyle(Theme.Palette.textSecondary)
                        }
                        if let activity {
                          ElapsedLabel(startedAt: activity.startedAt, size: 10.5)
                        }
                        Button("Stop") { store.stopWorker(worker) }
                          .buttonStyle(.borderless)
                          .font(Theme.Typography.meta)
                          .foregroundStyle(Theme.Palette.textSecondary)
                      }
                    }
                    if worker.traceRows.isEmpty {
                      Text("Starting…")
                        .font(Theme.Typography.meta)
                        .foregroundStyle(Theme.Palette.textSecondary)
                    } else {
                      TimelineView(rows: worker.traceRows, isRunning: true, stage: activity?.stage)
                    }
                  }
                  if worker.id != runningWorkers.last?.id {
                    Hairline()
                  }
                }
              }
              .padding(12)
            }
            .frame(maxHeight: 220)
            Hairline()
          }
          if runningWorkers.count == 1, let worker = runningWorkers.first {
            let activity = store.activity(for: worker)
            HStack(spacing: 8) {
              Button {
                expanded.toggle()
              } label: {
                HStack(spacing: 7) {
                  if worker.run?.status == .running {
                    BreathingDot()
                  } else {
                    Image(systemName: "clock").font(.system(size: 10))
                      .foregroundStyle(Theme.Palette.textTertiary)
                  }
                  Text(store.originPrompt(for: worker, in: thread))
                    .font(Theme.Typography.metaMedium)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                  Spacer(minLength: 6)
                  if let label = stageSummary(for: worker, activity: activity) {
                    Text(label)
                      .font(Theme.Typography.meta)
                      .foregroundStyle(Theme.Palette.textSecondary)
                      .lineLimit(1)
                  }
                  if let activity {
                    ElapsedLabel(startedAt: activity.startedAt, size: 10.5)
                  }
                  Image(systemName: expanded ? "chevron.down" : "chevron.up")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Theme.Palette.textTertiary)
                }
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .help(expanded ? "Hide progress" : "Show live progress")
              Button("Stop") { store.stopWorker(worker) }
                .buttonStyle(.borderless)
                .font(Theme.Typography.meta)
                .foregroundStyle(Theme.Palette.textSecondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
          } else {
            let runningCount = runningWorkers.count { $0.run?.status == .running }
            Button {
              expanded.toggle()
            } label: {
              HStack(spacing: 7) {
                if runningCount > 0 { BreathingDot() }
                Text("\(runningWorkers.count) background tasks running")
                  .font(Theme.Typography.metaMedium)
                  .foregroundStyle(Theme.Palette.textPrimary)
                Spacer(minLength: 4)
                Image(systemName: expanded ? "chevron.down" : "chevron.up")
                  .font(.system(size: 8.5, weight: .semibold))
                  .foregroundStyle(Theme.Palette.textTertiary)
              }
              .padding(.horizontal, 12).padding(.vertical, 7)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
        }
        .background(
          Theme.Palette.surfaceRaised,
          in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard))
        .gHairlineBorder(Theme.Metrics.radiusCard)
        .shadow(color: Theme.Palette.composerShadow, radius: 6, y: 1)
      }
    }
    .frame(maxWidth: Theme.Metrics.composerWidth - 28, alignment: .leading)
    .frame(maxWidth: .infinity)
    .padding(.horizontal, Theme.Metrics.gutter).padding(.top, 6).padding(.bottom, 0)
  }

  private func stageSummary(for worker: Message, activity: LiveActivity?) -> String? {
    if let activity {
      let stageText = activity.stage == .waitingForBackgroundCommand
        ? "Waiting for command" : activity.stage.label
      let stepCount = worker.run?.steps.count ?? 0
      return stepCount > 0
        ? "\(stageText) · \(stepCount == 1 ? "1 step" : "\(stepCount) steps")"
        : stageText
    }
    return worker.run == nil ? "Starting" : nil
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
        ReplyMarkdownView(source: bubble.text, isStreaming: isRunning && isLast).replyBubble()
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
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
      // An input method owns Return while it is composing. Typing "ni hao" and
      // pressing Return to commit 你好 must reach the field editor, not send a
      // half-typed draft. `hasMarkedText` is the only reliable signal: the
      // keydown carries no hint that it belongs to the IME.
      if isComposing() { return false }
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

    /// Whether an input method is mid-composition in the focused text field.
    ///
    /// The field editor is the `NSTextView` AppKit installs for the first
    /// responder. While a Chinese, Japanese or Korean IME has uncommitted text,
    /// it reports a non-empty marked range, and Return belongs to the IME: it
    /// commits the candidate rather than ending the message.
    private func isComposing() -> Bool {
      guard let editor = host?.window?.firstResponder as? NSTextView else { return false }
      if editor.hasMarkedText() { return true }
      let marked = editor.markedRange()
      return marked.location != NSNotFound && marked.length > 0
    }
  }
}
