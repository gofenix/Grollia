import AppKit
import IoriCore
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct ConversationView: View {
  @Bindable var thread: ChatThread
  let store: SessionStore
  var searchJump: SearchMessageJump? = nil
  @Query(sort: \Agent.name) private var agents: [Agent]
  @State private var showMembers = false
  @State private var showDetails = false
  @AppStorage("iori.conversationDetailsWidth") private var savedDetailsWidth = 320.0
  @GestureState private var detailsDrag: CGFloat = 0
  @State private var detailsTab = ConversationDetails.Tab.activity
  @State private var previewedArtifact: ConversationArtifact?
  @State private var follow = true
  @State private var seenFinishedWorkerIDs: Set<UUID> = []
  @State private var readReplySequence = -1
  @State private var unreadDividerSequence: Int?
  @State private var transcriptJump: TranscriptJump?
  @State private var highlightedMessageID: UUID?
  @State private var requestedWorkerID: UUID?
  @State private var recallError: String?
  @State private var highlightTask: Task<Void, Never>?
  /// Whether the transcript has been scrolled off its top, which is when the
  /// fade under the header has something to hide.
  @State private var scrolled = false
  /// The span the reader has selected in the transcript, offered as a quote.
  @State private var quote: QuoteSelection?
  /// The message the composer is answering, chosen from its hover actions.
  @FocusState private var composing: Bool

  private var bot: Agent? { thread.kind == .direct ? thread.agent : nil }
  private var composerDraft: ComposerDraftContent { store.composerDraft(in: thread) }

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
      return thread.agent?.name ?? "Bot"
    }
    guard thread.kind == .group else { return sender }
    guard let runtime = message.senderRuntime, !runtime.isEmpty else { return sender }
    return "\(sender) · \(runtime)"
  }

  /// Action chips only on the newest look note — older notes keep their text,
  /// but must not re-show today's live suggestion list under every past card.
  private func lookActions(for message: Message) -> [BotSuggestion] {
    guard message.scheduleRaw == "look", !message.hidden,
      message.run?.status != .running,
      let latest = thread.orderedMessages.last(where: {
        $0.scheduleRaw == "look" && !$0.hidden && $0.role == .assistant
      }),
      latest.id == message.id
    else { return [] }
    return thread.agent?.lookSuggestions ?? []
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
      store.send(prompt, in: thread, preservingDraft: true)
    }
  }

  var body: some View {
    GeometryReader { geometry in
      let availableDetailsWidth = max(212, geometry.size.width - 318)
      let detailsWidth = min(availableDetailsWidth, max(212, savedDetailsWidth - detailsDrag))
      HStack(spacing: 0) {
        chatColumn.frame(maxWidth: .infinity, maxHeight: .infinity)
        if showDetails {
          Rectangle().fill(.clear).frame(width: 8)
            .overlay { Rectangle().fill(Theme.Palette.hairline).frame(width: 1).allowsHitTesting(false) }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
              .updating($detailsDrag) { value, state, _ in state = value.translation.width }
              .onEnded { value in
                savedDetailsWidth = min(availableDetailsWidth, max(212, savedDetailsWidth - value.translation.width))
              })
            .accessibilityLabel("调整详情栏宽度")
            .accessibilityValue("\(Int(detailsWidth)) 点")
            .accessibilityAdjustableAction { direction in
              switch direction {
              case .increment: savedDetailsWidth = min(availableDetailsWidth, detailsWidth + 16)
              case .decrement: savedDetailsWidth = max(212, detailsWidth - 16)
              @unknown default: break
              }
            }
          ConversationDetails(thread: thread, store: store, tab: $detailsTab,
            close: { showDetails = false }, jumpTo: jumpTo,
            editMembers: { showMembers = true },
            openArtifact: { previewedArtifact = $0 })
            .frame(width: detailsWidth)
        }
      }
    }
    .background(Theme.Palette.canvas)
    .onChange(of: searchJump, initial: true) { _, request in
      guard let request else { return }
      if store.activeWorkers(in: thread).contains(where: { $0.id == request.messageID }) {
        requestedWorkerID = request.messageID
      } else {
        requestedWorkerID = nil
        jumpTo(request.messageID)
      }
    }
    .background(
      Button("引用选中内容") { quoteSelection() }
        .keyboardShortcut("l", modifiers: .command)
        .opacity(0)
        .accessibilityHidden(true)
        .frame(width: 0, height: 0)
    )
    .sheet(isPresented: $showMembers) {
      RoomMembersEditor(room: thread, store: store)
    }
    .sheet(item: $previewedArtifact) { artifact in
      if let directory = store.artifactStore?.directory(for: artifact) {
        ArtifactPreview(item: artifact, directory: directory)
      }
    }
    .alert("未收回消息", isPresented: Binding(get: { recallError != nil },
      set: { if !$0 { recallError = nil } })) {
      Button("好") { recallError = nil }
    } message: {
      Text(recallError ?? "")
    }
    // Draft text lives in memory while typing; flush once when leaving the chat.
    .onDisappear {
      store.syncComposerDraft(in: thread)
      _ = store.save()
    }
  }

  private var chatColumn: some View {
    VStack(spacing: 0) {
      ZStack {
        // Grok: a centred identity pill opens conversation details — not a
        // left-flush title with a loose chevron.
        Button { showDetails.toggle() } label: {
          HStack(spacing: 7) {
            if let bot {
              AvatarView(style: bot.avatarStyle, size: 22)
            } else {
              RoomMark(members: thread.members, size: 22)
            }
            Text(thread.title).font(Theme.Typography.headerTitle)
              .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
          }
          .padding(.leading, 6)
          .padding(.trailing, 12)
          .padding(.vertical, 5)
          .background(Theme.Palette.surfaceRaised, in: Capsule())
          .overlay(Capsule().strokeBorder(Theme.Palette.hairline, lineWidth: 1))
          .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(showDetails ? "收起会话详情" : "查看会话详情")
        .accessibilityValue(thread.title)
        .help(showDetails ? "收起会话详情" : "查看会话详情")
        HStack {
          Spacer()
          if bot != nil { statusBadge }
        }
      }
      .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 8)
      // Grok keeps the header floating; a hairline only appears after scroll.
      Hairline()
        .opacity(scrolled ? 1 : 0)
        .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: scrolled)
      if let adapter = store.active[thread.id], let request = adapter.permissions.first {
        VStack(alignment: .leading, spacing: 8) {
          Text("允许 \(thread.agent?.name ?? "它") 继续？").font(Theme.Typography.h3)
            .foregroundStyle(Theme.Palette.textPrimary)
          if !request.canApprove {
            Text("这一步要在命令行里确认。先停止这次运行。")
              .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
          }
          // Only reachable when a CLI asks on its own; the normal turn runs in the
          // CLI's own no-approval mode. The request reads as a sentence first, and
          // the wire payload stays behind one disclosure so it cannot dominate the
          // conversation.
          if let line = permissionLine(request.detail) {
            Text(line).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
          }
          DisclosureGroup("请求详情") {
            ScrollView {
              Text(request.method + "\n\n" + request.detail).textSelection(.enabled)
                .font(Theme.Typography.monoSmall)
            }.frame(maxHeight: 140)
          }.font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
          HStack(spacing: 8) {
            Button("拒绝") { adapter.answer(request, approve: false) }
              .buttonStyle(QuietChipStyle())
            if request.canApprove {
              Button("允许一次") { adapter.answer(request, approve: true) }
                .buttonStyle(PrimaryButtonStyle())
            }
            Button(thread.kind == .group ? "停止这轮回复" : "停止这次回复") {
              store.cancelReply(in: thread)
            }
            .buttonStyle(QuietChipStyle())
          }
        }
        .padding(16)
        .gSurface(Theme.Metrics.radiusCard)
        .gHairlineBorder(Theme.Metrics.radiusCard)
        .padding(.horizontal, 20).padding(.bottom, 10)
      }
      let activeWorkers = store.activeWorkers(in: thread)
      let visible = thread.orderedMessages.filter {
        !$0.hidden && !$0.isInFlightWorker && !$0.isCrossBotStatus
      }
      // Grok leaves a new room blank — member @ chips only after the first turn,
      // so the empty transcript stays invitation-free like a 1:1.
      if thread.kind == .group, !visible.isEmpty {
        HStack(alignment: .top) {
          ScrollView(.horizontal) {
            HStack {
              ForEach(thread.members.sorted { $0.position < $1.position }) { member in
                if let agent = member.agent {
                  Button("@" + agent.name) {
                    composerDraft.text +=
                      RoomPolicy.readableMention(agent, in: thread.members) + " "
                  }
                  .buttonStyle(QuietChipStyle())
                  .help("插入提及 · " + agent.domain)
                }
              }
            }
          }
        }.padding(.horizontal, 20).padding(.bottom, 8)
      }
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
      let unreadDividerID = unreadDividerSequence.flatMap { unread in
        visible.first { $0.sequence >= unread && isReadableReply($0) }?.id
      }
      let newReplies = follow || latestReply <= readReplySequence ? 0 : visible.reversed()
        .prefix { $0.sequence > readReplySequence }.count(where: isReadableReply)
      let newReplyLabel = newReplies == 1 ? "新消息" : "\(newReplies) 条新消息"
      let busy = store.isBusy(thread)
      let queuedIDs = store.queuedMessageIDs(in: thread)
      // A direct chat takes its accent from the Bot — same as Grok's per-agent
      // `fill-*-bubble-user`. Rooms keep one stable accent.
      let userBubbleHue = bot?.avatarStyle.color
      let userBubbleRevision = userBubbleHue?.hashValue ?? 0
      let rowIDs = visible.isEmpty && thread.messages.isEmpty ? [thread.id] : visible.map(\.id)
      let rowSpacings =
        visible.isEmpty && thread.messages.isEmpty
        ? [CGFloat(0)] : visible.indices.map { spacingAfter(index: $0, in: visible) }
      let rowRevisions = visible.isEmpty && thread.messages.isEmpty
        ? [0] : visible.map {
          rowRevision($0, highlighted: highlightedMessageID == $0.id)
            &* 31 &+ (queuedIDs.contains($0.id) ? 1 : 0)
            &+ ($0.role == .user ? userBubbleRevision : 0)
        }
      let rowEstimates = visible.isEmpty && thread.messages.isEmpty
        ? [CGFloat(1)] : visible.map(rowEstimate)
      TranscriptScroll(
        ids: rowIDs,
        spacings: rowSpacings,
        revisions: rowRevisions,
        estimates: rowEstimates,
        jump: transcriptJump,
        follow: $follow,
        scrolled: $scrolled,
        onSelectionChange: { quote = $0 }
      ) { index in
        if visible.isEmpty {
          // Grok leaves a new chat blank. The invitation is the composer placeholder.
          Color.clear.frame(height: 1).accessibilityHidden(true)
        } else {
          let message = visible[index]
          let retry = retryAction(
            for: message, at: index, in: visible, newest: newest, busy: busy)
          VStack(alignment: .leading, spacing: Theme.Metrics.turnSpacing) {
            if showsDaySeparator(before: index, in: visible) {
              DaySeparator(date: message.createdAt)
            }
            if message.id == unreadDividerID {
              HStack(spacing: 10) {
                Hairline()
                Text("新消息").font(Theme.Typography.metaMedium)
                  .foregroundStyle(Theme.Palette.textSecondary)
                Hairline()
              }
              .accessibilityElement(children: .combine)
            }
            MessageView(
              message: message,
              agentName: byline(for: message),
              // Direct chat usually omits the name (the sidebar already says who).
              // `@Other` guests and room/worker turns must show who is speaking.
              showSpeakerIdentity: thread.kind == .group || message.isWorkerTask
                || message.isWorkerResult || message.run?.isDemo == true
                || (message.senderAgentID != nil
                  && message.senderAgentID != thread.agent?.id),
              avatar: message.role == .user ? nil : avatar(for: message),
              userBubbleHue: userBubbleHue,
              activity: store.activity(for: message),
              retry: retry,
              workerOutcome: outcomeByTaskID[message.id],
              isHighlighted: highlightedMessageID == message.id,
              lookSuggestions: lookActions(for: message),
              dismissLook: { id in
                if let agent = thread.agent {
                  store.dismissLookSuggestion(id, agent: agent)
                }
              },
              jumpTo: jumpTo,
              reply: thread.archived ? nil : {
                composerDraft.replyToID = message.id
                composing = true
              },
              recallQueued: queuedIDs.contains(message.id) ? {
                if store.recallQueuedMessage(message.id, in: thread) {
                  composing = true
                } else {
                  recallError = store.errorMessage ?? "这条消息没有收回。"
                  store.errorMessage = nil
                }
              } : nil,
              openArtifact: { previewedArtifact = $0 },
              recordTextAppearance: SessionStore.tracesReplyTiming
                ? { store.recordReplyPresentation(message) } : nil,
              react: { emoji in
                message.reaction = message.reaction == emoji ? nil : emoji
                store.save()
              }
            ) { prompt in
              follow = true
              store.send(prompt, in: thread, preservingDraft: true)
            }
          }
        }
      }
      .onAppear {
        unreadDividerSequence = thread.firstUnreadReplySequence
        if follow && searchJump == nil {
          seenFinishedWorkerIDs.formUnion(finishedWorkerIDs)
          store.markTaskUpdatesRead(in: thread)
          store.markRepliesRead(in: thread, through: latestReply)
        }
      }
      .onDisappear { highlightTask?.cancel() }
      .onChange(of: latestReply, initial: true) { _, latest in
        if follow {
          readReplySequence = max(readReplySequence, latest)
          if searchJump == nil { store.markRepliesRead(in: thread, through: latest) }
        }
      }
      .onChange(of: thread.firstUnreadReplySequence) { _, first in
        guard let first else { return }
        if follow { store.markRepliesRead(in: thread, through: latestReply) }
        else if (unreadDividerSequence ?? -1) <= readReplySequence { unreadDividerSequence = first }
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
          store.markRepliesRead(in: thread, through: latestReply)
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
              if unseenUpdates.count > 1 { return "\(unseenUpdates.count) 条新任务动态" }
              return first.target.isWorkerFailure || first.worker.run?.status == .failed
                ? "任务失败" : "新任务结果"
            }()
            Button {
              seenFinishedWorkerIDs.insert(first.worker.id)
              jumpTo(first.target.id)
              if unseenUpdates.count <= 1 { store.markTaskUpdatesRead(in: thread) }
            } label: {
              Label(labelText, systemImage: "arrow.down")
            }
            .buttonStyle(PrimaryButtonStyle(compact: true))
            .transition(.opacity)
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
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel(newReplies > 0 ? newReplyLabel : "回到底部")
            .help("跳到最新消息")
            .transition(.opacity)
          }
        }
        .padding(.bottom, 12)
        .gAnimation(Theme.Motion.pill, value: follow)
      }
      .overlay(alignment: .topLeading) {
        if let quote, quote.rect.intersects(CGRect(origin: .zero, size: quote.container)) {
          AddToChatPill { quoteIntoDraft(quote) }
            .offset(x: pillOffset(for: quote), y: max(0, quote.rect.minY - 42))
            .transition(.opacity)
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
        LiveWorkersCapsule(workers: activeWorkers, thread: thread, store: store,
          requestedWorkerID: requestedWorkerID)
      }
      ComposerView(thread: thread, store: store, draft: composerDraft,
        queued: queuedIDs.count, composing: $composing)
    }
  }

  private func isReadableReply(_ message: Message) -> Bool {
    message.isTranscriptReply
  }

  /// Cheap change token for one transcript row. A clock tick must not change it:
  /// rebuilding a long reply's tables on every second is what freezes the scroll.
  private func rowRevision(_ message: Message, highlighted: Bool) -> Int {
    var hash = message.text.utf16.count
    hash = hash &* 31 &+ (highlighted ? 1 : 0)
    hash = hash &* 31 &+ (message.reaction?.hashValue ?? 0)
    hash = hash &* 31 &+ message.followUps.count
    guard let run = message.run else { return hash }
    hash = hash &* 31 &+ run.segments.count
    hash = hash &* 31 &+ run.steps.count
    hash = hash &* 31 &+ (run.status == .running ? 1 : 0)
    if run.status == .running {
      // Only the live tip grows per token. Scanning every segment was O(n) on
      // each ConversationView body pass and forced expensive revision churn.
      hash = hash &* 31 &+ (run.segments.last?.text.utf16.count ?? 0)
    }
    return hash
  }

  /// Cheap stand-in height so a wheel gesture never has to `layoutSubtree` a
  /// long reply (huge thinking / tables) just to decide the next clip offset.
  private func rowEstimate(_ message: Message) -> CGFloat {
    if message.role == .user {
      let lines = max(1, (message.text.utf16.count + 28) / 28)
      return min(220, 36 + CGFloat(lines) * 20)
    }
    let spoken = message.text.utf16.count
    let spokenLines = max(1, (spoken + 36) / 36)
    let bubble = min(720, 28 + CGFloat(spokenLines) * 22)
    let tools = message.run?.steps.count ?? 0
    let thinking = message.thinking.utf16.count
    let trace: CGFloat = (tools > 0 || thinking > 0) ? 28 : 0
    return min(1400, bubble + trace + 20)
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

  /// Date and time mark a break in the conversation, not every individual turn.
  ///
  /// Takes the index the loop already has. Looking it up by id would sort the
  /// whole thread again for every message, which is the most expensive thing a
  /// body pass did.
  private func showsDaySeparator(before index: Int, in visible: [Message]) -> Bool {
    guard index > 0 else { return true }
    let previous = visible[index - 1].createdAt
    let date = visible[index].createdAt
    return !Calendar.current.isDate(previous, inSameDayAs: date)
      || date.timeIntervalSince(previous) >= 60 * 60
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
    let draft = composerDraft
    draft.text = quoted + draft.text
    store.syncComposerDraft(in: thread)
    _ = store.save()
    quote = nil
    composing = true
  }

  @ViewBuilder private var statusBadge: some View {
    if !store.isBusy(thread), let runtime = bot?.runtime,
      !RuntimeCapabilities.isVerified(runtime)
    {
      Text("未验证")
        .font(Theme.Typography.micro)
        .foregroundStyle(Theme.Palette.warning)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .gSurface(999)
        .help("\(runtime.chooserLabel) 尚未完成兼容验证。")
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

private struct TranscriptJump: Equatable {
  let messageID: UUID
  private let requestID = UUID()
}

private struct TranscriptScroll<Row: View>: NSViewRepresentable {
  let ids: [UUID]
  let spacings: [CGFloat]
  let revisions: [Int]
  let estimates: [CGFloat]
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
    view.update(
      ids: ids, spacings: spacings, revisions: revisions, estimates: estimates,
      following: follow, jump: jump
    ) { index in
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

  private final class TranscriptScroller: NSScroller {
    var tracking = false
    /// Grok Bot's scroller is only there while the reader scrolls. With a mouse
    /// attached, AppKit keeps an overlay scroller on screen for good, parked
    /// against the details divider; so the scroller fades itself out instead.
    private var hideWork: DispatchWorkItem?

    func reveal() {
      hideWork?.cancel()
      guard alphaValue < 1 else { return }
      NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.12
        animator().alphaValue = 1
      }
    }

    func conceal() {
      hideWork?.cancel()
      let work = DispatchWorkItem { [weak self] in
        guard let self, !self.tracking else { return }
        NSAnimationContext.runAnimationGroup { context in
          context.duration = 0.4
          self.animator().alphaValue = 0
        }
      }
      hideWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    override func mouseDown(with event: NSEvent) {
      tracking = true
      defer {
        tracking = false
        conceal()
      }
      super.mouseDown(with: event)
    }
  }

  var onScroll: ((Bool, Bool) -> Void)?
  lazy var selectionWatcher = SelectionWatcher(transcript: self)
  private var ids: [UUID] = []
  private var spacings: [CGFloat] = []
  private var estimates: [CGFloat] = []
  private var laidOutIDs: [UUID] = []
  private var origins: [CGFloat] = [18]
  private var heights: [UUID: CGFloat] = [:]
  /// Heights filled with `estimate(at:)` during a wheel — must be remasured
  /// once scrolling settles, or long replies stay permanently short.
  private var provisionalHeights: Set<UUID> = []
  private var hosts: [UUID: NSHostingView<AnyView>] = [:]
  private var appliedRevision: [UUID: Int] = [:]
  /// Rows whose SwiftUI tree must be rebuilt. Flushing every mounted host on
  /// each streaming tick re-parsed finished tables and froze the wheel.
  private var dirtyIDs: Set<UUID> = []
  private var contentDirty = false
  private var flushScheduled = false
  private var lastContentFlush = Date.distantPast
  private var heightChangedDuringScroll = false
  private var makeRow: ((Int) -> AnyView)?
  private var rowWidth: CGFloat = 0
  private var requestedFollowing = true
  private var following = true
  private var jump: TranscriptJump?
  private var performedJump: TranscriptJump?
  private var arranging = false
  private var lastViewportSize: CGSize = .zero
  private var handlingScrollInput = false
  /// Stays true briefly after the last wheel / scroller event so streaming
  /// flushes between ticks cannot still rebuild hosts mid-gesture.
  private var scrollSettling = false
  private var scrollSettleWork: DispatchWorkItem?
  private var lastOffset: CGFloat = 0
  private var reported: (Bool, Bool) = (true, false)

  private var deferHeavyWork: Bool {
    handlingScrollInput || scrollSettling
      || (verticalScroller as? TranscriptScroller)?.tracking == true
  }

  init() {
    super.init(frame: .zero)
    documentView = DocumentView()
    drawsBackground = false
    hasVerticalScroller = true
    verticalScroller = TranscriptScroller()
    verticalScroller?.alphaValue = 0
    autohidesScrollers = true
    // Grok Bot's scroller floats over the transcript and leaves when idle. The
    // legacy style reserves a grey track beside the details divider, which read
    // as a thick separator between the chat and the details column.
    scrollerStyle = .overlay
    NotificationCenter.default.addObserver(
      self, selector: #selector(didLiveScroll), name: NSScrollView.didLiveScrollNotification, object: self)
  }

  required init?(coder: NSCoder) { nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { selectionWatcher.stop() }
    else { selectionWatcher.start() }
  }

  func update(
    ids: [UUID], spacings: [CGFloat], revisions: [Int], estimates: [CGFloat],
    following: Bool, jump: TranscriptJump?,
    makeRow: @escaping (Int) -> AnyView
  ) {
    // A streaming token used to rebuild every mounted row and force a layout
    // that wrote the old scroll offset back. The wheel then went nowhere, and
    // a long table was parsed again on every tick.
    let structureChanged = ids != self.ids || spacings != self.spacings || jump != self.jump
    self.ids = ids
    self.spacings = spacings
    self.estimates = estimates
    self.jump = jump
    if requestedFollowing != following {
      requestedFollowing = following
      self.following = following
      needsLayout = true
    }
    self.makeRow = makeRow
    if revisions.count == ids.count {
      for (index, id) in ids.enumerated() where appliedRevision[id] != revisions[index] {
        appliedRevision[id] = revisions[index]
        dirtyIDs.insert(id)
        contentDirty = true
      }
    }
    if appliedRevision.count > ids.count {
      let live = Set(ids)
      appliedRevision = appliedRevision.filter { live.contains($0.key) }
      dirtyIDs = dirtyIDs.intersection(live)
    }
    if structureChanged { needsLayout = true }
    if contentDirty { noteContentChange() }
  }

  private func markScrollActivity() {
    (verticalScroller as? TranscriptScroller)?.reveal()
    scrollSettling = true
    scrollSettleWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.scrollSettling = false
      (self.verticalScroller as? TranscriptScroller)?.conceal()
      if !self.provisionalHeights.isEmpty {
        for id in self.provisionalHeights { self.heights.removeValue(forKey: id) }
        self.provisionalHeights.removeAll(keepingCapacity: true)
        self.heightChangedDuringScroll = true
      }
      if self.heightChangedDuringScroll || self.contentDirty || !self.dirtyIDs.isEmpty {
        self.heightChangedDuringScroll = false
        self.noteContentChange()
        self.needsLayout = true
      }
    }
    scrollSettleWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
  }

  /// Push new row bodies at a pace the main thread can scroll through.
  /// The hosted view keeps its own text between pushes.
  private func noteContentChange() {
    contentDirty = true
    guard !flushScheduled else { return }
    let wait = 0.15 - Date().timeIntervalSince(lastContentFlush)
    if wait <= 0, !deferHeavyWork, !arranging {
      flushContent()
      return
    }
    flushScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + max(wait, 0.05)) { [weak self] in
      guard let self else { return }
      self.flushScheduled = false
      if self.deferHeavyWork || self.arranging {
        self.noteContentChange()
        return
      }
      self.flushContent()
    }
  }

  private func flushContent() {
    guard contentDirty, let makeRow else { return }
    // Never rebuild SwiftUI hosts while the reader is still scrolling — that
    // was the "stream + wheel = stuck" feel even after dirty-only flushes.
    if deferHeavyWork {
      heightChangedDuringScroll = true
      return
    }
    contentDirty = false
    lastContentFlush = Date()
    let dirty = dirtyIDs
    dirtyIDs.removeAll(keepingCapacity: true)
    // Only rebuild rows that actually changed. A streaming tip used to refresh
    // every mounted host, re-parsing finished markdown tables on each tick.
    let targets = dirty.isEmpty ? Set(hosts.keys) : dirty
    var refreshed = false
    for (index, id) in ids.enumerated() where targets.contains(id) {
      guard hosts[id] != nil else { continue }
      hosts[id]?.rootView = row(makeRow(index), id: id)
      heights.removeValue(forKey: id)
      refreshed = true
    }
    if refreshed { needsLayout = true }
  }

  private func gap(after index: Int) -> CGFloat {
    spacings.indices.contains(index) ? spacings[index] : Theme.Metrics.turnSpacing
  }

  override func layout() {
    super.layout()
    // A layout queued by streaming must not pull the clip back to the offset
    // from before this wheel event.
    if handlingScrollInput {
      arrange(userOffset: contentView.bounds.minY)
    } else {
      arrange()
    }
  }

  override func scrollWheel(with event: NSEvent) {
    handlingScrollInput = true
    markScrollActivity()
    defer { handlingScrollInput = false }
    super.scrollWheel(with: event)
    if event.scrollingDeltaY < 0 { followAtBottomAfterInput() }
  }

  override func keyDown(with event: NSEvent) {
    handlingScrollInput = true
    markScrollActivity()
    defer { handlingScrollInput = false }
    super.keyDown(with: event)
  }

  private func followAtBottomAfterInput() {
    guard !following, let documentView,
      contentView.bounds.minY >= documentView.bounds.height - contentView.bounds.height - 0.5
    else { return }
    following = true
    arrange()
  }

  @objc private func didLiveScroll() {
    markScrollActivity()
    handleClipScroll(userDriven: true)
  }

  override func reflectScrolledClipView(_ clip: NSClipView) {
    super.reflectScrolledClipView(clip)
    guard clip === contentView else { return }
    let scrollerDrag = (verticalScroller as? TranscriptScroller)?.tracking == true
    if scrollerDrag { markScrollActivity() }
    handleClipScroll(userDriven: handlingScrollInput || scrollerDrag)
  }

  private func handleClipScroll(userDriven: Bool) {
    let clip = contentView
    guard !arranging, let documentView else { return }
    guard clip.bounds.size == lastViewportSize else {
      needsLayout = true
      return
    }
    let offset = clip.bounds.minY
    let maxOffset = max(0, documentView.bounds.height - clip.bounds.height)
    guard offset >= 0, offset <= maxOffset, abs(offset - lastOffset) > 0.5 else { return }
    guard userDriven else {
      // AppKit can clamp the clip several times when content or viewport sizes
      // change. Those corrections may not consume the reader's scroll anchor.
      needsLayout = true
      return
    }
    if offset >= maxOffset - 0.5 { following = true }
    else if offset < lastOffset { following = false }
    arrange(userOffset: offset)
  }

  private func row(_ content: AnyView, id: UUID) -> AnyView {
    AnyView(
      content
        .frame(width: rowWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { [weak self] size in
          // Exact equality drops a height that is a fraction off the column,
          // and the first fitting size then stays in place for the rest of the session.
          guard let self, abs(size.width - rowWidth) < 1, size.height > 1 else { return }
          let next = ceil(size.height)
          guard heights[id] != next else { return }
          heights[id] = next
          provisionalHeights.remove(id)
          if deferHeavyWork {
            heightChangedDuringScroll = true
          } else {
            needsLayout = true
          }
        }
    )
  }

  private func estimate(at index: Int) -> CGFloat {
    estimates.indices.contains(index) ? max(48, estimates[index]) : 96
  }

  private func rowHeight(at index: Int, makeRow: (Int) -> AnyView) -> CGFloat {
    let id = ids[index]
    if let height = heights[id], !provisionalHeights.contains(id) { return height }
    if let height = heights[id], provisionalHeights.contains(id), deferHeavyWork {
      return height
    }
    guard rowWidth > 1 else { return 56 }
    // Measuring / mounting during a live wheel blocks the clip. Keep a
    // content-aware stand-in and build the real host after the gesture settles.
    if deferHeavyWork {
      let guess = estimate(at: index)
      heights[id] = guess
      provisionalHeights.insert(id)
      heightChangedDuringScroll = true
      return guess
    }
    let host = hosts[id] ?? NSHostingView(rootView: row(makeRow(index), id: id))
    hosts[id] = host
    // fittingSize before the row has a width wraps a reply one character per
    // line. That height is cached, and the row then fills the viewport with
    // an empty plate where the sentence should be.
    if host.frame.width != rowWidth {
      host.frame.size.width = rowWidth
    }
    host.layoutSubtreeIfNeeded()
    let height = max(1, ceil(host.fittingSize.height))
    heights[id] = height
    provisionalHeights.remove(id)
    return height
  }

  private var laidOutIndex: [UUID: Int] = [:]

  private func previousRow(at offset: CGFloat) -> Int? {
    guard !laidOutIDs.isEmpty else { return nil }
    var lo = 0
    var hi = laidOutIDs.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if origins[mid] <= offset { lo = mid + 1 } else { hi = mid }
    }
    return max(0, lo - 1)
  }

  private func arrange(userOffset: CGFloat? = nil) {
    guard !arranging, let documentView, let makeRow else { return }
    let viewport = contentView.bounds
    guard viewport.width > 0, viewport.height > 0 else { return }
    arranging = true
    defer { arranging = false }

    // Preserve the visible message and the distance into it when a measured
    // row replaces its estimate. At the tail, preserve the bottom edge instead.
    let inputOffset = userOffset ?? lastOffset
    let step = userOffset.map { $0 - lastOffset } ?? 0
    // A wheel step measures each crossed row in reading order. A scrollbar
    // jump, in contrast, may land anywhere and must not mount all earlier rows.
    let referenceOffset = abs(step) > viewport.height ? inputOffset : lastOffset
    let oldIndex = previousRow(at: referenceOffset)
    var anchor = oldIndex.flatMap { ids.firstIndex(of: laidOutIDs[$0]) } ?? 0
    var anchorOffset = oldIndex.map { inputOffset - origins[$0] } ?? inputOffset - 18
    let jumpIndex = jump == performedJump ? nil : jump.flatMap { ids.firstIndex(of: $0.messageID) }
    if let jumpIndex {
      performedJump = jump
      following = false
      anchor = jumpIndex
      anchorOffset = -20
    }
    let width = floor(min(Theme.Metrics.readingWidth, max(1, viewport.width - 2 * Theme.Metrics.gutter)))
    let widthChanged = rowWidth != width
    if widthChanged {
      rowWidth = width
      heights.removeAll(keepingCapacity: true)
      for (index, id) in ids.enumerated() {
        hosts[id]?.rootView = row(makeRow(index), id: id)
      }
    }

    if jumpIndex == nil, !following, ids.indices.contains(anchor) {
      if userOffset != nil && abs(step) <= viewport.height {
        while anchorOffset < 0, anchor > 0 {
          anchor -= 1
          anchorOffset += rowHeight(at: anchor, makeRow: makeRow) + gap(after: anchor)
        }
        while anchor + 1 < ids.count {
          let span = rowHeight(at: anchor, makeRow: makeRow) + gap(after: anchor)
          guard anchorOffset >= span else { break }
          anchorOffset -= span
          anchor += 1
        }
      } else if widthChanged || userOffset != nil {
        // Keep the same message through reflow and clamp if it became shorter.
        let height = rowHeight(at: anchor, makeRow: makeRow)
        anchorOffset = min(anchorOffset, max(0, height - 1))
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
    if !following && (jumpIndex != nil || available > 24) {
      // If the requested position gets clamped at the document's end, the viewport
      // moves back up. Measure what is newly exposed instead of showing estimates.
      var before = (visible.min() ?? anchor) - 1
      var beforeAvailable = max(jumpIndex != nil ? 20 : 0, available - 24)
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
    if laidOutIDs != ids {
      laidOutIDs = ids
      laidOutIndex = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) })
    }
    let height = max(viewport.height, origins[ids.count] + 24)
    let maxOffset = height - viewport.height
    let offset = following ? maxOffset : min(maxOffset, max(0, origins[anchor] + anchorOffset))
    let documentSize = NSSize(width: viewport.width, height: height)
    if documentView.frame.size != documentSize { documentView.setFrameSize(documentSize) }
    for index in keep {
      if hosts[ids[index]] == nil, !deferHeavyWork {
        // Hosts skipped during the wheel are built once scrolling settles.
        _ = rowHeight(at: index, makeRow: makeRow)
      }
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
    lastViewportSize = viewport.size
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
    VStack(alignment: .leading, spacing: 14) {
      Text("管理成员").font(Theme.Typography.h2)
      Text("顺序决定先问谁。@ 某个人就只问那一个。")
        .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          membersCard
          addCard
        }
      }
      Text("至少保留两名成员。新成员可看到已有对话；移出成员会保留其历史回复，但会重置该成员的群聊上下文。")
        .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
      if let saveError {
        Text(saveError).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.danger)
      }
      HStack {
        Button("取消") { dismiss() }
          .buttonStyle(QuietChipStyle())
          .keyboardShortcut(.cancelAction)
        Spacer()
        Button("保存") {
          if store.updateRoomMembers(room, agents: chosen, expectedMemberIDs: originalMemberships) {
            dismiss()
          } else {
            // Keep validation/storage failures visible in this sheet.
            saveError = store.errorMessage
            store.errorMessage = nil
          }
        }
        .buttonStyle(PrimaryButtonStyle())
        .keyboardShortcut(.defaultAction)
        .disabled(!valid || store.isBusy(room) || room.archived)
      }
    }
    .padding(22).frame(width: 600, height: 560)
    .background(Theme.Palette.canvas)
  }

  private var membersCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("成员 · \(selection.count)").font(Theme.Typography.metaMedium)
        .foregroundStyle(Theme.Palette.textSecondary)
      VStack(alignment: .leading, spacing: 0) {
        ForEach(Array(selection.enumerated()), id: \.element) { index, id in
          if index > 0 { Hairline().padding(.vertical, 8) }
          HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
              Text(agents.first { $0.id == id }?.name ?? "缺少这个 Bot")
                .font(Theme.Typography.metaMedium)
                .foregroundStyle(Theme.Palette.textPrimary)
              if let agent = agents.first(where: { $0.id == id }) {
                Text(agent.runtime.rawValue + " · " + agent.domain)
                  .font(Theme.Typography.meta)
                  .foregroundStyle(Theme.Palette.textSecondary)
                if !RuntimeCapabilities.isVerified(agent.runtime) {
                  Text("群聊里用不了。先移出，或换一个可用的运行时。")
                    .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.danger)
                }
              }
            }
            Spacer(minLength: 8)
            Button { selection.swapAt(index, index - 1) } label: {
              Image(systemName: "arrow.up")
            }
            .buttonStyle(QuietChipStyle())
            .disabled(index == 0).accessibilityLabel("上移")
            Button { selection.swapAt(index, index + 1) } label: {
              Image(systemName: "arrow.down")
            }
            .buttonStyle(QuietChipStyle())
            .disabled(index == selection.count - 1).accessibilityLabel("下移")
            Button("移出") { selection.removeAll { $0 == id } }
              .buttonStyle(QuietChipStyle())
          }
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .gSurface(Theme.Metrics.radiusCard)
      .gHairlineBorder(Theme.Metrics.radiusCard)
    }
  }

  private var addCard: some View {
    let available = agents.filter {
      RuntimeCapabilities.isVerified($0.runtime) && !selection.contains($0.id)
    }
    return VStack(alignment: .leading, spacing: 8) {
      Text("添加").font(Theme.Typography.metaMedium)
        .foregroundStyle(Theme.Palette.textSecondary)
      VStack(alignment: .leading, spacing: 0) {
        if available.isEmpty {
          Text("没有更多可用的 Bot。")
            .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
        }
        ForEach(Array(available.enumerated()), id: \.element.id) { index, agent in
          if index > 0 { Hairline().padding(.vertical, 8) }
          HStack(spacing: 10) {
            Text(agent.name + " · " + agent.domain)
              .font(Theme.Typography.meta)
              .foregroundStyle(Theme.Palette.textPrimary)
            Spacer(minLength: 8)
            Button("添加") { selection.append(agent.id) }
              .buttonStyle(QuietChipStyle())
          }
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .gSurface(Theme.Metrics.radiusCard)
      .gHairlineBorder(Theme.Metrics.radiusCard)
    }
  }
}

private enum MentionCandidate: Identifiable {
  case member(RoomMember)
  case agent(Agent)
  case group(ChatThread)

  var id: UUID {
    switch self {
    case .member(let member): return member.id
    case .agent(let agent): return agent.id
    case .group(let room): return room.id
    }
  }

  var title: String {
    switch self {
    case .member(let member): return member.agent?.name ?? "Bot"
    case .agent(let agent): return agent.name
    case .group(let room): return room.title
    }
  }

  var avatarStyle: AvatarStyle? {
    switch self {
    case .member(let member): return member.agent?.avatarStyle
    case .agent(let agent): return agent.avatarStyle
    case .group: return nil
    }
  }

  var groupMembers: [RoomMember]? {
    if case .group(let room) = self { return room.members }
    return nil
  }

  /// Trailing kind mark, the way Grok labels each row `Bot` / `Group`.
  var kindLabel: String {
    switch self {
    case .member, .agent: return "Bot"
    case .group: return "群聊"
    }
  }

  /// Grok puts `3 Bots` beside group titles as secondary status.
  var kindDetail: String? {
    if case .group(let room) = self {
      let n = room.members.count
      return n == 1 ? "1 Bot" : "\(n) Bots"
    }
    return nil
  }
}

private struct ComposerView: View {
  @Bindable var thread: ChatThread
  let store: SessionStore
  @Bindable var draft: ComposerDraftContent
  let queued: Int
  @FocusState.Binding var composing: Bool
  @State private var attachmentError: String?
  private var pending: [AttachmentStore.Pending] {
    get { draft.attachments }
    nonmutating set { draft.attachments = newValue }
  }
  private var replyingTo: UUID? {
    get { draft.replyToID }
    nonmutating set { draft.replyToID = newValue }
  }
  @State private var dropping = false
  @State private var selection: TextSelection?
  @State private var selectedMention = 0
  /// Measured so the float can clear the island instead of covering it.
  /// Seeded from the row count so the first frame is already above the island.
  @State private var mentionMenuHeight: CGFloat = 0
  /// First appearance only. Focus and drop-target changes must not replay it.
  @State private var appeared = false
  @State private var teachingRoutine = false
  @State private var showComposerActions = false
  @State private var showHarnessPicker = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// Grok menu rows are ~36 pt; header + pad ≈ 32. Prefer this until GeometryReader reports.
  private func estimatedMentionHeight(count: Int) -> CGFloat {
    32 + CGFloat(min(max(count, 1), 8)) * 36
  }

  /// Return is the send key, and it is always available.
  ///
  /// A chat never refuses what you typed. While a reply runs, the message is
  /// taken and answered when that reply ends, so the send button does not blink
  /// out mid-conversation.
  private var canSend: Bool {
    let hasText = !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    return (hasText || !pending.isEmpty) && !thread.archived
  }

  /// Same three states Grok uses: files staged, a room, or one bot.
  private var composerPlaceholder: String {
    if !pending.isEmpty { return "输入消息，或直接发送" }
    if thread.kind == .group { return "给群聊发消息" }
    return "给 \(thread.agent?.name ?? thread.title) 发消息"
  }

  private func sendDraft() {
    guard canSend else { return }
    // Keep what the reader attached unless the turn was really accepted: a
    // refused send (busy room, missing CLI) must not eat their files.
    store.syncComposerDraft(in: thread)
    guard store.send(draft.text, in: thread, attachments: pending, replyingTo: replyingTo)
    else { return }
    // The chips and the quote fold away with the same timing the composer takes
    // to shrink back to one line, so the send reads as one motion.
    withAnimation(reduceMotion ? nil : Theme.Motion.ease(Theme.Motion.standard)) {
      pending = []
      attachmentError = nil
      replyingTo = nil
    }
  }

  private func addFiles(_ urls: [URL]) {
    attachmentError = nil
    for url in urls {
      let file: AttachmentStore.Pending
      do { file = try AttachmentStore.pending(at: url) }
      catch {
        attachmentError = error.localizedDescription
        continue
      }
      guard !pending.contains(where: { $0.filename == file.filename && $0.data == file.data })
      else { continue }
      pending.append(file)
    }
  }

  private func chooseImages() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.message = "添加图片"
    panel.allowedContentTypes = [.image]
    guard panel.runModal() == .OK else { return }
    addFiles(panel.urls)
  }

  private func chooseFiles() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.message = "添加文件"
    guard panel.runModal() == .OK else { return }
    addFiles(panel.urls)
  }

  var body: some View {
    let isBusy = store.isBusy(thread)
    let mention = mentionTarget
    let offered = mention.map { suggestions(for: $0.prefix) } ?? []
    // Grok floats the @ menu over the transcript, anchored to the top of the
    // composer island — never a second card stacked above that pushes it down.
    VStack(alignment: .leading, spacing: 8) {
        if let replyingTo, let quoted = thread.messages.first(where: { $0.id == replyingTo }) {
          HStack(spacing: 6) {
            Image(systemName: "arrowshape.turn.up.left")
              .font(.system(size: 10)).foregroundStyle(Theme.Palette.textTertiary)
            QuotedMessageBlock(text: quoted.quotePreviewText,
              sender: quoted.role == .user ? "你" : quoted.senderName ?? thread.title)
            Spacer(minLength: 4)
            Button {
              self.replyingTo = nil
            } label: {
              Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.Palette.textTertiary)
            }
            .buttonStyle(PressableButtonStyle())
            .help("取消引用")
          }
          .padding(.horizontal, 10).padding(.vertical, 5)
          .gSurface(Theme.Metrics.radiusRow)
          .gHairlineBorder(Theme.Metrics.radiusRow)
          .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
          .gAnimation(Theme.Motion.ease(Theme.Motion.standard), value: replyingTo)
        }
        if !pending.isEmpty {
          let images = pending.filter(\.isImage)
          let files = pending.filter { !$0.isImage }
          VStack(alignment: .leading, spacing: 6) {
            if !images.isEmpty {
              ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                  ForEach(images) { file in
                    PendingImageThumb(file: file) {
                      pending.removeAll { $0.id == file.id }
                    }
                  }
                }
              }
            }
            if !files.isEmpty {
              ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                  ForEach(files) { file in
                    PendingAttachmentChip(file: file) {
                      pending.removeAll { $0.id == file.id }
                    }
                  }
                }
              }
            }
          }
          .gAnimation(Theme.Motion.ease(Theme.Motion.standard), value: pending.count)
        }
        HStack(alignment: .bottom, spacing: 8) {
          Button {
            showComposerActions.toggle()
          } label: {
            Image(systemName: "plus").font(.system(size: 13, weight: .medium))
              .foregroundStyle(Theme.Palette.textSecondary)
              .frame(width: 28, height: 28)
              .contentShape(Circle())
          }
          .buttonStyle(.plain)
          .frame(width: 28, height: 28)
          .background(Theme.Palette.rowHover, in: Circle())
          .padding(.bottom, 1)
          .help("输入框操作")
          .accessibilityLabel("输入框操作")
          .disabled(thread.archived)
          // Grok: `+` opens a centred panel with a title, a close control and
          // one described row per action — not a bare context menu.
          .sheet(isPresented: $showComposerActions) {
            ComposerActionsMenu(
              canTeach: thread.kind == .direct && thread.agent != nil,
              canSteer: isBusy && store.canSteer(thread)
                && canSend && pending.isEmpty && replyingTo == nil,
              chooseImages: {
                showComposerActions = false
                chooseImages()
              },
              chooseFiles: {
                showComposerActions = false
                chooseFiles()
              },
              teach: {
                showComposerActions = false
                teachingRoutine = true
              },
              steer: {
                showComposerActions = false
                store.syncComposerDraft(in: thread)
                _ = store.steer(draft.text, in: thread)
              })
          }
          TextField(
            composerPlaceholder,
            text: $draft.text, selection: $selection, axis: .vertical
          )
          .textFieldStyle(.plain).lineLimit(1...10)
          .font(Theme.Typography.body).padding(.vertical, 5)
          .frame(minHeight: 30, alignment: .bottomLeading)
          .foregroundStyle(Theme.Palette.textPrimary)
          .focused($composing)
          .onKeyPress(.upArrow) { moveMention(by: -1, count: offered.count) }
          .onKeyPress(.downArrow) { moveMention(by: 1, count: offered.count) }
          .onKeyPress(.tab) { acceptMention() ? .handled : .ignored }
          .background(
            ReturnToSend(
              isActive: composing, canSend: canSend, send: sendDraft,
              lineBreak: insertLineBreak, acceptMention: acceptMention)
          )
          .background(
            ComposerImagePaste(
              isActive: composing, accept: acceptPastedImages, hasImage: pasteboardHasImage)
          )
          .accessibilityLabel("消息")
          if isBusy {
            Button { store.cancelReply(in: thread) } label: {
              Image(systemName: "stop.fill").frame(width: 30, height: 30)
            }
            .buttonStyle(CircleGlyphStyle()).help("停止这次回复")
            .accessibilityLabel("停止这次回复")
          }
          Button {
            sendDraft()
          } label: {
            // Grok tints the ready send disc with the bot's bubble ink.
            SendGlyph(
              canSend: canSend,
              fill: Theme.Palette.readerBubble(thread.agent?.avatarStyle.color))
          }
          .buttonStyle(PressableButtonStyle())
          .disabled(!canSend)
          .keyboardShortcut(.return, modifiers: .command)
          .accessibilityLabel("发送")
          .help("发送（Return，⇧Return 换行）")
        }
        if thread.kind == .direct, let agent = thread.agent {
          // Grok keeps the current model out in the open, one tap away. The
          // value sits under the input line, not beside the conversation title.
          let block = harnessSwitchBlock(thread, store: store)
          Button { showHarnessPicker = true } label: {
            HStack(spacing: 4) {
              Text("\(agent.runtime.chooserLabel) · \(agent.model.isEmpty ? "CLI 默认" : agent.model)")
                .lineLimit(1)
              Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Theme.Palette.surface, in: Capsule())
            .contentShape(Capsule())
          }
          .buttonStyle(PressableButtonStyle())
          .disabled(block != nil)
          .help(block ?? "切换这个 Bot 的运行时和模型")
          .accessibilityLabel("模型与运行时")
          .accessibilityValue("\(agent.runtime.chooserLabel) · \(agent.model.isEmpty ? "CLI 默认" : agent.model)")
          .popover(isPresented: $showHarnessPicker, arrowEdge: .top) {
            HarnessModelChooser(agent: agent, thread: thread, store: store)
          }
          if let block {
            Text(block)
              .font(Theme.Typography.micro)
              .foregroundStyle(Theme.Palette.textTertiary)
              .padding(.leading, 38)
          }
        }
        if queued > 0 {
          Text(queued == 1 ? "1 条消息在排队" : "\(queued) 条消息在排队")
            .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
            .padding(.leading, 38)
        }
        if isBusy && thread.kind == .group {
          Text(store.nextRoomResponder[thread.id].map { "下一位 · \($0)" } ?? "等待本轮群聊结束")
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
            .padding(.leading, 38)
        }
        if let attachmentError {
          Label(attachmentError, systemImage: "exclamationmark.circle")
            .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.danger)
            .padding(.leading, 38)
        }
      }
      .padding(.leading, 8).padding(.trailing, 8).padding(.vertical, 8)
      .background(
        Theme.Palette.composer,
        in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusComposer, style: .continuous)
      )
      .overlay(alignment: .top) {
        Capsule()
          .fill(Theme.Palette.composerSpecular)
          .frame(height: 1)
          .padding(.horizontal, 18)
          .padding(.top, 1)
          .allowsHitTesting(false)
      }
      .overlay(
        RoundedRectangle(cornerRadius: Theme.Metrics.radiusComposer, style: .continuous)
          .strokeBorder(
            composing ? Theme.Palette.hairlineStrong : Theme.Palette.composerRestingBorder,
            lineWidth: 1)
      )
      .overlay(
        RoundedRectangle(cornerRadius: Theme.Metrics.radiusComposer, style: .continuous)
          .strokeBorder(Theme.Palette.link, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
          .opacity(dropping ? 1 : 0)
      )
      .overlay {
        if dropping {
          Text("拖放文件以添加到聊天")
            .font(Theme.Typography.metaMedium)
            .foregroundStyle(Theme.Palette.textPrimary)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Theme.Palette.surfaceRaised, in: Capsule())
            .allowsHitTesting(false)
        }
      }
      .shadow(color: Theme.Palette.composerShadow, radius: 8, y: 3)
      .sheet(isPresented: $teachingRoutine) {
        RoutineEditorSheet(thread: thread, store: store, initialPrompt: draft.text)
      }
      .opacity(reduceMotion || appeared ? 1 : 0)
      .scaleEffect(reduceMotion || appeared ? 1 : Theme.Motion.composerScale)
      .gAnimation(Theme.Motion.ease(0.15), value: composing)
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: dropping)
      .onAppear {
        guard !appeared else { return }
        guard !reduceMotion else {
          appeared = true
          return
        }
        withAnimation(Theme.Motion.ease(Theme.Motion.composerIn)) { appeared = true }
      }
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
              Task { @MainActor in addPastedImage(data: png, mimeType: "image/png") }
            }
          }
        }
      }
      .overlay(alignment: .topLeading) {
        if let mention, !offered.isEmpty {
          MentionSuggestions(
            candidates: offered, selected: min(selectedMention, offered.count - 1)
          ) { candidate in
            complete(candidate, replacing: mention.range)
          }
          .background(
            GeometryReader { geo in
              Color.clear.preference(key: MentionMenuHeightKey.self, value: geo.size.height)
            }
          )
          // Lift by measured (or estimated) height so the sheet clears the
          // island on the first frame — covering transcript, not the composer.
          .offset(y: -(max(mentionMenuHeight, estimatedMentionHeight(count: offered.count)) + 4))
          .padding(.leading, 36)
          .transition(reduceMotion ? .identity : .opacity)
        }
      }
      .onPreferenceChange(MentionMenuHeightKey.self) { mentionMenuHeight = $0 }
      .onChange(of: offered.count) { _, count in
        if count == 0 { mentionMenuHeight = 0 }
      }
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: offered.map(\.id))
    .frame(maxWidth: Theme.Metrics.composerWidth)
    .frame(maxWidth: .infinity)
    .padding(.horizontal, Theme.Metrics.gutter).padding(.top, 4).padding(.bottom, 12)
    .onChange(of: thread.title) { _, _ in store.save() }
    .onChange(of: thread.workingDirectory) { _, _ in store.save() }
    .onChange(of: thread.binaryPath) { _, _ in store.save() }
    // Typing stays in ComposerDraftContent only. Persisting draft.text (and
    // save()) on a 600ms pause was still flushing SwiftData and rebuilding
    // every @Query in the chat — the input felt stuck even after leaving
    // TextField off ChatThread.draft. Flush on send / leave chat instead.
    .onChange(of: mention?.prefix) { _, _ in selectedMention = 0 }
  }

  private var hasMarkedText: Bool {
    (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
  }

  private func moveMention(by step: Int, count: Int) -> KeyPress.Result {
    guard count > 0, !hasMarkedText else { return .ignored }
    selectedMention = (min(selectedMention, count - 1) + count + step) % count
    return .handled
  }

  private func acceptMention() -> Bool {
    guard !hasMarkedText, let target = mentionTarget else { return false }
    let matches = suggestions(for: target.prefix)
    guard !matches.isEmpty else { return false }
    complete(matches[min(selectedMention, matches.count - 1)], replacing: target.range)
    return true
  }

  /// Cmd+V while the field editor is focused never reaches `onPasteCommand`.
  /// The monitor claims the key only when the pasteboard holds a picture.
  private func pasteboardHasImage() -> Bool {
    let pasteboard = NSPasteboard.general
    if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [
      .urlReadingFileURLsOnly: true
    ]) as? [URL], urls.contains(where: { $0.ioriIsImageFile }) {
      return true
    }
    return (pasteboard.pasteboardItems ?? []).contains { pastedImagePayload($0) != nil }
  }

  private func acceptPastedImages() -> Bool {
    let pasteboard = NSPasteboard.general
    if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [
      .urlReadingFileURLsOnly: true
    ]) as? [URL] {
      let images = urls.filter(\.ioriIsImageFile)
      if !images.isEmpty {
        addFiles(images)
        return true
      }
    }
    var found = false
    for item in pasteboard.pasteboardItems ?? [] {
      guard let payload = pastedImagePayload(item) else { continue }
      addPastedImage(data: payload.data, mimeType: payload.mimeType)
      found = true
    }
    return found
  }

  private func addPastedImage(data: Data, mimeType: String) {
    guard data.count <= 24 * 1024 * 1024 else {
      attachmentError = "图片超过 24 MB。"
      return
    }
    guard !pending.contains(where: { $0.data == data }) else { return }
    let ext: String
    switch mimeType {
    case "image/jpeg": ext = "jpg"
    case "image/gif": ext = "gif"
    case "image/webp": ext = "webp"
    default: ext = "png"
    }
    attachmentError = nil
    pending.append(AttachmentStore.Pending(
      filename: nextPastedImageName(ext: ext), mimeType: mimeType, data: data))
  }

  private func nextPastedImageName(ext: String) -> String {
    let used = Set(pending.map(\.filename))
    let first = "粘贴的图片.\(ext)"
    if !used.contains(first) { return first }
    var n = 2
    while used.contains("粘贴的图片 \(n).\(ext)") { n += 1 }
    return "粘贴的图片 \(n).\(ext)"
  }

  private func insertLineBreak() {
    // TextSelection indices can trap against a bridged/UTF-16 draft; append only.
    draft.text += "\n"
    selection = TextSelection(insertionPoint: draft.text.endIndex)
  }

  /// Detect an in-progress `@…` token at the *end* of the draft.
  ///
  /// Do not read `TextSelection` indices here: on macOS they are UTF-16-backed and
  /// `samePosition(in:)` / slicing with them traps when the draft holds CJK text.
  private var mentionTarget: (range: Range<String.Index>, prefix: Substring)? {
    let draft = draft.text
    guard !draft.isEmpty else { return nil }
    let caret = draft.endIndex
    let start = draft[..<caret].lastIndex(where: \.isWhitespace).map { draft.index(after: $0) }
      ?? draft.startIndex
    guard start < caret, draft[start] == "@" else { return nil }
    return (start..<caret, draft[draft.index(after: start)..<caret])
  }

  private func suggestions(for prefix: Substring) -> [MentionCandidate] {
    let typed = prefix.lowercased()
    if thread.kind == .group {
      return thread.members
        .filter { member in
          guard let name = member.agent?.name.lowercased() else { return false }
          return typed.isEmpty || name.hasPrefix(typed)
        }
        .sorted { $0.position < $1.position }
        .map { .member($0) }
    }
    let roster = store.mentionCandidates(excluding: thread.agent?.id)
    let bots = roster.agents
      .filter { typed.isEmpty || $0.name.lowercased().hasPrefix(typed) }
      .map { MentionCandidate.agent($0) }
    let rooms = roster.groups
      .filter { typed.isEmpty || $0.title.lowercased().hasPrefix(typed) }
      .map { MentionCandidate.group($0) }
    return bots + rooms
  }

  /// Swaps the partial mention for a readable token. Shared names fall back to
  /// the id form so the picker never inserts an ambiguous address.
  private func complete(_ candidate: MentionCandidate, replacing target: Range<String.Index>) {
    guard mentionTarget?.range == target else { return }
    let atEnd = target.upperBound == draft.text.endIndex
    let token: String
    switch candidate {
    case .member(let member):
      guard let agent = member.agent else { return }
      token = RoomPolicy.readableMention(agent, in: thread.members)
    case .agent(let agent):
      let agents = store.mentionCandidates(excluding: nil).agents
      token = CrossMention.readableMention(agent, among: agents)
    case .group(let room):
      let rooms = store.mentionCandidates(excluding: nil).groups
      token = CrossMention.readableGroupMention(room, among: rooms)
    }
    let replacement = token + (atEnd ? " " : "")
    let offset = draft.text.distance(from: draft.text.startIndex, to: target.lowerBound)
    draft.text.replaceSubrange(target, with: replacement)
    let index = draft.text.index(draft.text.startIndex,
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

/// Bytes already on the pasteboard, without re-encoding a screenshot.
private func pastedImagePayload(_ item: NSPasteboardItem) -> (data: Data, mimeType: String)? {
  let candidates: [(NSPasteboard.PasteboardType, String)] = [
    (.png, "image/png"),
    (NSPasteboard.PasteboardType(UTType.jpeg.identifier), "image/jpeg"),
    (NSPasteboard.PasteboardType(UTType.gif.identifier), "image/gif"),
    (NSPasteboard.PasteboardType(UTType.webP.identifier), "image/webp"),
  ]
  for (type, mime) in candidates {
    if let data = item.data(forType: type), !data.isEmpty { return (data, mime) }
  }
  guard let tiff = item.data(forType: .tiff),
    let image = NSImage(data: tiff),
    let png = image.pastedPNG()
  else { return nil }
  return (png, "image/png")
}

/// The day a run of messages belongs to. Only drawn when the day changes, so a
/// long conversation reads as dated stretches rather than one undated block.
private struct DaySeparator: View {
  let date: Date

  private var label: String {
    let calendar = Calendar.current
    let time = date.formatted(date: .omitted, time: .shortened)
    if calendar.isDateInToday(date) { return "今天 \(time)" }
    if calendar.isDateInYesterday(date) { return "昨天 \(time)" }
    return date.formatted(.dateTime.month(.wide).day().hour().minute())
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

/// A picture waiting in the composer. The thumb sits in the field, the way a
/// pasted screenshot does in Grok Bot, instead of as a filename chip.
private struct PendingImageThumb: View {
  let file: AttachmentStore.Pending
  let remove: () -> Void
  @State private var hovering = false

  var body: some View {
    ZStack(alignment: .topTrailing) {
      if let image = NSImage(data: file.data) {
        Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
          .frame(width: 72, height: 72)
          .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
      }
      Button(action: remove) {
        Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
          .foregroundStyle(.white)
          .frame(width: 16, height: 16)
          .background(Color.black.opacity(0.55), in: Circle())
      }
      .buttonStyle(.plain)
      .padding(4)
      .opacity(hovering ? 1 : 0)
      .allowsHitTesting(hovering)
      .accessibilityLabel("移除 \(file.filename)")
      .help("移除 \(file.filename)")
    }
    .onHover { hovering = $0 }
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
      .help("移除 \(file.filename)")
    }
    .padding(.horizontal, 8).padding(.vertical, 4)
    .gSurface(Theme.Metrics.radiusChip)
    .gHairlineBorder(Theme.Metrics.radiusChip)
  }
}

private struct MentionMenuHeightKey: PreferenceKey {
  static let defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
    value = max(value, nextValue())
  }
}

/// Offered as the reader types an `@` — room members, or other Bots / groups
/// when the current chat is a 1:1.
///
/// Grok's menu reads as a *vertical* list (~0.8–1.2 width/height when full).
/// Two short names in a 320-wide plate made a ~3:1 landscape strip — empty
/// middle, wrong proportion. Width tracks roster size; rows stay 36 pt.
private struct MentionSuggestions: View {
  let candidates: [MentionCandidate]
  let selected: Int
  let pick: (MentionCandidate) -> Void

  /// Width follows the longest title so a 2-row roster of "Codex"/"Pi"
  /// stays a compact popover (~1.8:1), not a 252pt banner with a hollow middle.
  private var panelWidth: CGFloat {
    let hasGroup = candidates.contains {
      if case .group = $0 { return true }
      return false
    }
    let titleW = candidates.map { candidate -> CGFloat in
      let title = Self.measureTitle(candidate.title)
      // Grok keeps `3 Bots` fully visible beside the group title.
      let detail = candidate.kindDetail.map { Self.measureTitle($0) + 8 } ?? 0
      return title + detail
    }.max() ?? 48
    let kindW = Self.measureTitle(hasGroup ? "群聊" : "Bot") + 4
    // outer 4+4, row pad 8+8, avatar 22, gap 10, min spacer 12, kind
    let chrome: CGFloat = 4 + 16 + 22 + 10 + 12 + kindW + 4
    // Groups need a wider floor so `3 Bots` is not clipped to `3 B…`.
    let floor: CGFloat = hasGroup ? 248 : 168
    return min(360, max(floor, chrome + titleW))
  }

  private static func measureTitle(_ title: String) -> CGFloat {
    let font = NSFont.systemFont(ofSize: 14)
    return ceil((title as NSString).size(withAttributes: [.font: font]).width)
  }

  private var panelShape: RoundedRectangle {
    RoundedRectangle(cornerRadius: 14, style: .continuous)
  }

  private var rowShape: RoundedRectangle {
    RoundedRectangle(cornerRadius: 8, style: .continuous)
  }

  private var list: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(Array(candidates.enumerated()), id: \.element.id) { index, candidate in
        Button {
          pick(candidate)
        } label: {
          HStack(spacing: 10) {
            if let members = candidate.groupMembers {
              RoomMark(members: members, size: 22)
            } else if let style = candidate.avatarStyle {
              AvatarView(style: style, size: 22)
            } else {
              Image(systemName: "person.3")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.Palette.textSecondary)
                .frame(width: 22, height: 22)
                .background(Theme.Palette.surface.opacity(0.8), in: Circle())
            }
            HStack(spacing: 6) {
              Text(candidate.title)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineLimit(1)
              if let detail = candidate.kindDetail {
                Text(detail)
                  .font(.system(size: 12, weight: .regular))
                  .foregroundStyle(Theme.Palette.textTertiary)
                  .lineLimit(1)
              }
            }
            Spacer(minLength: 8)
            Text(candidate.kindLabel)
              .font(.system(size: 12, weight: .regular))
              .foregroundStyle(Theme.Palette.textTertiary)
          }
          .padding(.horizontal, 8)
          .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36, alignment: .leading)
          .background(
            index == selected ? Theme.Palette.menuSelection.opacity(0.92) : Color.clear,
            in: rowShape
          )
          .contentShape(rowShape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(index == selected ? .isSelected : [])
        .accessibilityLabel("\(candidate.title)，\(candidate.kindLabel)")
      }
    }
  }

  var body: some View {
    // Grok's @ menu has no section header — just the roster rows.
    Group {
      if candidates.count > 8 {
        ScrollView(.vertical, showsIndicators: false) {
          list
        }
        .frame(maxHeight: 288)
      } else {
        list
      }
    }
    .padding(.horizontal, 4)
    .padding(.top, 4)
    .padding(.bottom, 4)
    .frame(width: panelWidth, alignment: .leading)
    .background {
      // Opaque plate above the material: without it light text behind bleeds
      // through in dark mode.
      ZStack {
        panelShape.fill(.regularMaterial)
        panelShape.fill(Theme.Palette.surfaceRaised)
      }
    }
    .overlay(panelShape.strokeBorder(Theme.Palette.composerRestingBorder, lineWidth: 1))
    .clipShape(panelShape)
    .shadow(color: Theme.Palette.menuShadowAmbient, radius: 16, y: 10)
    .shadow(color: Theme.Palette.menuShadowContact, radius: 2, y: 1)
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
  let showSpeakerIdentity: Bool
  let avatar: AvatarStyle?
  let userBubbleHue: AvatarColor?
  /// Non-nil only for the reply that is streaming right now.
  let activity: LiveActivity?
  /// Set when this message's prompt can be run again.
  let retry: (() -> Void)?
  let workerOutcome: Message?
  let isHighlighted: Bool
  var lookSuggestions: [BotSuggestion] = []
  var dismissLook: ((UUID) -> Void)? = nil
  let jumpTo: (UUID) -> Void
  /// Points the composer at this message so the next turn answers it.
  let reply: (() -> Void)?
  let recallQueued: (() -> Void)?
  let openArtifact: (ConversationArtifact) -> Void
  let recordTextAppearance: (() -> Void)?
  let react: (String) -> Void
  let send: (String) -> Void

  @State private var hovering = false

  private var isUser: Bool { message.role == .user }
  private var stage: RunStage? { activity?.stage }
  private var showsWorkerResultElsewhere: Bool { workerOutcome?.kind == .workerResult }
  private var cleanWorkerReplyText: String {
    let text = message.displayReplyText
    return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? "忙完了，没什么可写的。" : text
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

  var body: some View {
    VStack(alignment: isUser ? .trailing : .leading, spacing: 8) {
      if isUser {
        HStack(alignment: .center, spacing: 8) {
          Spacer(minLength: 0)
          actions
          VStack(alignment: .trailing, spacing: 6) {
            if let quoted = message.quotedMessage {
              let preview = quoted.quotePreviewText
              let sender = quoted.senderName ?? (quoted.isWorkerTask ? "后台任务" : "你")
              Button {
                jumpTo(quoted.id)
              } label: {
                QuotedMessageBlock(text: preview, sender: sender)
              }
              .buttonStyle(.plain)
              .help("跳到引用消息")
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
                Theme.Palette.readerBubble(userBubbleHue),
                in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusBubble))
              .frame(maxWidth: Theme.Metrics.bubbleMax, alignment: .trailing)
            }
            // Grok Bot prints the time under every message, the reader's own
            // included, so a turn can be dated without hovering for it.
            Text(message.createdAt.formatted(date: .omitted, time: .shortened))
              .font(Theme.Typography.micro).monospacedDigit()
              .foregroundStyle(Theme.Palette.textTertiary)
              .padding(.top, 1)
            if let recallQueued {
              HStack(spacing: 8) {
                Label("已排队", systemImage: "clock")
                  .foregroundStyle(Theme.Palette.textSecondary)
                Button("收回成草稿", action: recallQueued)
                  .buttonStyle(.borderless)
              }
              .font(Theme.Typography.meta)
            }
          }
        }
      } else if !message.scheduleRaw.isEmpty {
        scheduleNote
      } else {
        let running = message.run?.status == .running
        let separateWorkerBody = message.isWorkerTask && !showsWorkerResultElsewhere
        // Keep row-only stretches (thinking/tools before the first spoken line).
        // Filtering those out shoved the live stream into one trailing timeline.
        let turns = separateWorkerBody || message.isWorkerFailure ? [] :
          (showsWorkerResultElsewhere ? message.workerProgressBubbles : message.bubbles)
        let speech = turns.filter { $0.text.contains { !$0.isWhitespace } }
        let hasSpoken = !speech.isEmpty || (separateWorkerBody &&
          (message.run?.status == .completed || message.text.contains { !$0.isWhitespace }))
        let footerMax = footerIsWide(speech: speech, separateWorkerBody: separateWorkerBody)
          ? Theme.Metrics.structuredReplyMax : Theme.Metrics.replyMax
        VStack(alignment: .leading, spacing: 7) {
            if message.isProactive {
              Text("自己说的")
                .font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textSecondary)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .gSurface(999)
                .help("\(agentName) 自己找话开口的，不是你点的。")
            }
            if message.isWorkerResult, let worker = message.workerTask,
              let task = worker.dispatchedTask
            {
              Button { jumpTo(worker.id) } label: {
                HStack(spacing: 4) {
                  QuotedMessageBlock(text: task, sender: "后台任务")
                  Image(systemName: "arrow.up.left")
                    .font(Theme.Typography.micro)
                    .foregroundStyle(Theme.Palette.textSecondary)
                }
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .accessibilityLabel("打开后台任务")
              .accessibilityValue(task)
              .help("跳到原来的任务")
            } else if message.isWorkerTask, let quoted = message.quotedMessage {
              let preview = quoted.quotePreviewText
              let sender = quoted.senderName ?? "你"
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
              .help("跳到你的消息")
            }
            if message.isWorkerTask, let workerOutcome {
              HStack(spacing: 12) {
                statusCaption
                if let retry { Button("重试", action: retry) }
                Button {
                  jumpTo(workerOutcome.id)
                } label: {
                  Label(
                    workerOutcome.isWorkerFailure ? "查看失败详情" : "查看结果",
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
              // Each bubble owns the thinking/tools that led to it — rows above,
              // spoken line below — so the stream stays in the chat column instead
              // of dumping every trace into one region under the whole turn.
              if !turns.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Metrics.bubbleSpacing) {
                  ForEach(turns) { bubble in
                    let spoken = bubble.text.contains { !$0.isWhitespace }
                    if !bubble.rows.isEmpty {
                      TimelineView(
                        rows: bubble.rows,
                        isRunning: running && bubble.id == turns.last?.id,
                        stage: stage,
                        showsThinkingPreview: false)
                    }
                    if spoken {
                      let streaming = running && bubble.id == speech.last?.id
                      ReplyMarkdownView(source: bubble.text, isStreaming: streaming)
                        .overlay(alignment: .bottomTrailing) {
                          if streaming {
                            StreamingCaret()
                              .padding(.trailing, 2)
                              .padding(.bottom, 1)
                          }
                        }
                        .replyBubble()
                    } else if running && bubble.id == turns.last?.id {
                      // Grok shows a caret plate before the first spoken token.
                      StreamingCaret()
                        .padding(.trailing, 2)
                        .replyBubble()
                    }
                  }
                }
                .onAppear { recordTextAppearance?() }
              } else if running {
                StreamingCaret()
                  .padding(.trailing, 2)
                  .replyBubble()
              }
            }
            if hasSpoken && showSpeakerIdentity {
              speakerFooter(running: running, maxWidth: footerMax)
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
                Text("部分交付物无法加入产物。")
                  .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
              }
            }
            // Keep this row whenever a run exists. `statusCaption` already
            // hides "说完了" with opacity until hover; the old
            // `status != .completed` gate dropped the whole row for finished
            // short replies, so hover never revealed it.
            // The row also carries the message clock, so it stays for anything
            // that was said, even without a run.
            if hasSpoken || running || message.isWorkerTask || message.isWorkerResult
                || message.run != nil || !message.followUps.isEmpty {
            HStack(spacing: 10) {
              if !(message.isWorkerTask && workerOutcome != nil) { statusCaption }
              // Grok Bot dates every message. The clock sits in the caption row
              // and stays put, so the row never appears or disappears on hover.
              if hasSpoken && !showSpeakerIdentity {
                Text(message.createdAt.formatted(date: .omitted, time: .shortened))
                  .font(Theme.Typography.micro).monospacedDigit()
                  .foregroundStyle(Theme.Palette.textTertiary)
                  .accessibilityLabel("发送于 \(message.createdAt.formatted(date: .abbreviated, time: .shortened))")
              }
              if message.isWorkerFailure || (message.isWorkerTask && message.run?.status == .failed && workerOutcome == nil) {
                if let retry {
                  Button("重试", action: retry)
                    .buttonStyle(.borderless)
                    .font(Theme.Typography.meta)
                }
                if message.isWorkerFailure, let worker = message.workerTask {
                  Button("查看原任务") { jumpTo(worker.id) }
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
              if !hasSpoken { actions }
            }
            .frame(maxWidth: Theme.Metrics.replyMax, alignment: .leading)
            .padding(.top, 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topTrailing) {
          if hasSpoken && !showSpeakerIdentity && hovering {
            actions.padding(4)
              .background(Theme.Palette.canvas, in: Capsule())
              .padding(.trailing, 4)
          }
        }
      }
      if let reaction = message.reaction {
        Button(reaction) { react(reaction) }
          .buttonStyle(QuietChipStyle()).help("移除回应")
          .accessibilityLabel("移除 \(reaction) 回应")
      }
    }
    .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    .overlay {
      if isHighlighted {
        RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard, style: .continuous)
          .strokeBorder(Theme.Palette.textPrimary, lineWidth: 3)
      }
    }
    .onHover { hovering = $0 }
  }

  /// A fence or a table already widened the bubble, so the fold uses that outer width.
  private func footerIsWide(speech: [ReplyBubble], separateWorkerBody: Bool) -> Bool {
    let sources: [String]
    if message.isWorkerFailure {
      sources = []
    } else if separateWorkerBody {
      if message.run?.status == .completed {
        sources = [cleanWorkerReplyText]
      } else {
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        sources = text.isEmpty ? [] : [message.text]
      }
    } else {
      sources = speech.map(\.text)
    }
    return sources.contains(where: { ReplyBlockWidth.isWide($0) })
  }

  /// Guest / room turns: face + name under the spoken stretch. Thinking and
  /// tools already sit above each bubble, so this footer stays identity-only.
  private func speakerFooter(running: Bool, maxWidth: CGFloat) -> some View {
    HStack(alignment: .center, spacing: 8) {
      if showSpeakerIdentity, let avatar {
        AvatarView(style: avatar, size: Theme.Metrics.avatar)
      }
      HStack(spacing: 6) {
        if showSpeakerIdentity {
          Text(agentName).font(Theme.Typography.byline)
            .foregroundStyle(Theme.Palette.textSecondary)
        }
        if message.run?.isDemo == true {
          Text("静态示例").font(Theme.Typography.micro)
            .foregroundStyle(Theme.Palette.textTertiary)
        }
        if running, let activity {
          LiveCaption(activity: activity)
        } else {
          // Always on, like Grok Bot's per-message clock.
          Text(message.createdAt.formatted(date: .omitted, time: .shortened))
            .font(Theme.Typography.micro).monospacedDigit()
            .foregroundStyle(Theme.Palette.textTertiary)
            .accessibilityLabel("发送于 \(message.createdAt.formatted(date: .abbreviated, time: .shortened))")
        }
        Spacer(minLength: 8)
        actions
      }
    }
    .frame(maxWidth: maxWidth, alignment: .leading)
  }

  /// The bar holds its width while hidden, so hovering never shifts the text.
  ///
  /// Hidden from VoiceOver until hover reveals the tray, so a long transcript
  /// does not pay for four extra controls per row on every layout pass. When the
  /// tray is visible, the same reply / copy / retry actions are reachable.
  private var actions: some View {
    MessageActions(
      message: message,
      retry: (message.isWorkerFailure || (message.isWorkerTask && (workerOutcome != nil || message.run?.status == .failed))) ? nil : retry,
      reply: reply,
      copyText: copyText,
      react: message.run?.status == .running ? nil : react
    )
      .accessibilityHidden(!hovering)
      .opacity(hovering ? 1 : 0)
      .allowsHitTesting(hovering)
      .gAnimation(
        Theme.Motion.ease(Theme.Motion.hoverReveal)
          .delay(hovering ? Theme.Motion.hoverIntent : 0),
        value: hovering)
  }

  /// Look/tidy finish as a quiet system note, not a spoken reply bubble.
  @ViewBuilder private var scheduleNote: some View {
    let isLook = message.scheduleRaw == "look"
    let running = message.run?.status == .running
    let note = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let openLooks = isLook && !running ? lookSuggestions : []
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .top, spacing: 8) {
        Image(systemName: isLook ? "eye" : "sparkles")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(Theme.Palette.textTertiary)
          .frame(width: 14, height: 14)
          .padding(.top, 1)
        VStack(alignment: .leading, spacing: 3) {
          Text(note.isEmpty ? (running ? (isLook ? "正在巡视…" : "正在整理…") : (isLook ? "巡视" : "记忆整理")) : note)
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
            .textSelection(.enabled)
          if running, let activity {
            LiveCaption(activity: activity)
          } else if message.run?.status == .completed {
            Text(caption(prefix: isLook ? "已巡视" : "已整理"))
              .font(Theme.Typography.micro)
              .monospacedDigit()
              .foregroundStyle(Theme.Palette.textTertiary)
              .opacity(hovering ? 1 : 0)
              .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovering)
          } else if message.run?.status == .failed {
            Text("失败")
              .font(Theme.Typography.micro)
              .foregroundStyle(Theme.Palette.danger)
          }
        }
        Spacer(minLength: 0)
      }
      // Open look items live in the chat note itself, so the note is never a
      // count with nowhere to go.
      if !openLooks.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(openLooks) { item in
            VStack(alignment: .leading, spacing: 4) {
              if !note.contains(item.title) {
                Text(item.title)
                  .font(Theme.Typography.metaMedium)
                  .foregroundStyle(Theme.Palette.textPrimary)
                if !item.why.isEmpty {
                  Text(item.why)
                    .font(Theme.Typography.meta)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
              }
              HStack(spacing: 8) {
                if !item.ask.isEmpty {
                  Button("发给它") { send(item.ask) }
                    .buttonStyle(QuietChipStyle())
                }
                if let dismissLook {
                  Button("忽略") { dismissLook(item.id) }
                    .buttonStyle(QuietChipStyle())
                }
              }
            }
          }
        }
        .padding(.leading, 22)
      }
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 8)
    .frame(maxWidth: Theme.Metrics.replyMax, alignment: .leading)
    .background(
      Theme.Palette.surfaceRaised.opacity(0.72),
      in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusBlock))
    .overlay(
      RoundedRectangle(cornerRadius: Theme.Metrics.radiusBlock)
        .strokeBorder(Theme.Palette.hairline, lineWidth: 1))
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
    .accessibilityLabel(isLook ? "巡视注记" : "记忆整理注记")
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
    return run.duration < 0.5 ? prefix : "\(prefix) · \(formatElapsed(run.duration))"
  }

  @ViewBuilder private var statusCaption: some View {
    if message.isWorkerFailure {
      Text("后台任务失败")
        .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.danger)
    } else if message.dispatchedTask != nil, message.run == nil {
      Text("开始")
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
              ? "等后台命令" : "还在忙")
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
        Text(caption(prefix: isBackgroundCompletion ? "忙完了" : "说完了"))
          .font(Theme.Typography.meta).monospacedDigit()
          .foregroundStyle(Theme.Palette.textSecondary)
          .opacity(isBackgroundCompletion || hovering ? 1 : 0)
          .contentTransition(.opacity)
          .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovering)
      case .failed:
        Text(message.dispatchedTask == nil ? "失败" : "后台任务失败")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.danger)
          .contentTransition(.opacity)
      case .cancelled:
        let interrupted = run.errorMessage.map {
          $0.hasPrefix("Interrupted when Iori closed.") || $0.hasPrefix("Iori 在此轮运行期间关闭")
            || $0.hasPrefix("Interrupted when Grollia closed.")
        } ?? false
        Text(interrupted
          ? "已中断"
          : (message.dispatchedTask == nil ? "已停止" : "后台任务已停止"))
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
          .contentTransition(.opacity)
      case .unavailable:
        Text("不可用").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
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
/// Grok's composer + menu: material plate, ~36 pt rows, Attach / Teach.
/// Grok's `+` panel: a centred sheet, a title with a trailing close, and one
/// described row per action. Iori has no app catalogue to list, so the rows are
/// the composer's own actions.
private struct ComposerActionsMenu: View {
  let canTeach: Bool
  let canSteer: Bool
  let chooseImages: () -> Void
  let chooseFiles: () -> Void
  let teach: () -> Void
  let steer: () -> Void
  @Environment(\.dismiss) private var dismiss

  private struct Action: Identifiable {
    let id: String
    let title: String
    let detail: String
    let symbol: String
    let run: () -> Void
  }

  private var actions: [Action] {
    var list = [
      Action(id: "images", title: "添加图片", detail: "截图或图片，随这条消息一起发",
        symbol: "photo", run: chooseImages),
      Action(id: "files", title: "添加文件", detail: "本地文件，作为附件发给它",
        symbol: "paperclip", run: chooseFiles),
    ]
    if canTeach {
      list.append(Action(id: "teach", title: "添加常用任务", detail: "存成可复用的任务，随时或每天运行",
        symbol: "record.circle", run: teach))
    }
    if canSteer {
      list.append(Action(id: "steer", title: "补充到当前回复", detail: "把草稿作为补充，并入正在进行的回复",
        symbol: "arrow.turn.down.right", run: steer))
    }
    return list
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      HStack(spacing: 10) {
        Text("添加到消息")
          .font(Theme.Typography.h2)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        Button { dismiss() } label: {
          Image(systemName: "xmark")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.Palette.textSecondary)
            .frame(width: 28, height: 28)
            .background(Theme.Palette.surface, in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel("关闭")
      }
      VStack(spacing: 0) {
        ForEach(actions) { action in
          Button {
            dismiss()
            action.run()
          } label: {
            HStack(spacing: 12) {
              Image(systemName: action.symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.Palette.textSecondary)
                .frame(width: 34, height: 34)
                .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: 9))
              VStack(alignment: .leading, spacing: 2) {
                Text(action.title)
                  .font(Theme.Typography.body)
                  .foregroundStyle(Theme.Palette.textPrimary)
                Text(action.detail)
                  .font(Theme.Typography.meta)
                  .foregroundStyle(Theme.Palette.textSecondary)
                  .lineLimit(1)
              }
              Spacer(minLength: 8)
              Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.Palette.textTertiary)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .contentShape(Rectangle())
          }
          .buttonStyle(PressableButtonStyle())
          if action.id != actions.last?.id { Hairline() }
        }
      }
      .background(Theme.Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .strokeBorder(Theme.Palette.hairline, lineWidth: 1))
    }
    .padding(24)
    .frame(width: 460)
    .background(Theme.Palette.canvas)
  }
}

/// Ready send disc. Direct chats use the bot's bubble ink (Grok Nest green /
/// 论文解析 purple); rooms fall back to the page foreground when there is no
/// single agent.
private struct SendGlyph: View {
  let canSend: Bool
  var fill: Color = Theme.Palette.actionFill

  var body: some View {
    Image(systemName: "arrow.up")
      .font(.system(size: 13, weight: .bold))
      .foregroundStyle(canSend ? Theme.Palette.actionGlyph : Theme.Palette.textTertiary)
      .frame(width: 30, height: 30)
      .background(canSend ? fill : Theme.Palette.surface, in: Circle())
      .contentShape(Circle())
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: canSend)
  }
}

private struct LiveWorkersCapsule: View {
  let workers: [Message]
  let thread: ChatThread
  let store: SessionStore
  let requestedWorkerID: UUID?
  @State private var expanded = false
  @AccessibilityFocusState private var focusedPermission: UUID?

  private var permissionWorkers: [Message] {
    let pending = workers.filter { store.workerPermission(for: $0) != nil }
    guard let requestedWorkerID,
      let requested = pending.first(where: { $0.id == requestedWorkerID }) else { return pending }
    return [requested] + pending.filter { $0.id != requestedWorkerID }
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
              Text("后台任务需要批准")
                .font(Theme.Typography.metaMedium)
                .foregroundStyle(Theme.Palette.textPrimary)
                .accessibilityFocused($focusedPermission, equals: worker.id)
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
              Button("拒绝") {
                store.answerWorkerPermission(request, for: worker, approve: false)
              }
              .buttonStyle(QuietChipStyle())
              if request.canApprove {
                Button("允许一次") {
                  store.answerWorkerPermission(request, for: worker, approve: true)
                }
                .buttonStyle(PrimaryButtonStyle(compact: true))
              }
              Button("停止") { store.stopWorker(worker) }
                .buttonStyle(QuietChipStyle())
            }
          }
          .padding(12)
          .gSurface(Theme.Metrics.radiusCard)
          .gHairlineBorder(Theme.Metrics.radiusCard)
          .overlay {
            RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard)
              .strokeBorder(worker.id == requestedWorkerID ? Theme.Palette.hairlineStrong : .clear)
              .allowsHitTesting(false)
          }
        }
      }
      if !runningWorkers.isEmpty {
        VStack(alignment: .leading, spacing: 0) {
          if expanded {
            WorkerProgressHeight {
              ViewThatFits(in: .vertical) {
                workerProgress.fixedSize(horizontal: false, vertical: true)
                ScrollView { workerProgress }
              }
            }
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
              .help(expanded ? "收起进度" : "展开进度")
              Button("停止") { store.stopWorker(worker) }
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
                Text("\(runningWorkers.count) 个后台任务进行中")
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
    .onChange(of: requestedWorkerID, initial: true) { _, id in focusedPermission = id }
  }

  private var workerProgress: some View {
    let workers = runningWorkers
    let multiple = workers.count > 1
    return VStack(alignment: .leading, spacing: 10) {
      ForEach(workers) { worker in
        let activity = store.activity(for: worker)
        let trace = worker.traceRows
        VStack(alignment: .leading, spacing: 6) {
          if multiple {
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
              if let activity { ElapsedLabel(startedAt: activity.startedAt, size: 10.5) }
              Button("停止") { store.stopWorker(worker) }
                .buttonStyle(.borderless)
                .font(Theme.Typography.meta)
                .foregroundStyle(Theme.Palette.textSecondary)
            }
          }
          if trace.isEmpty {
            Text("开始…")
              .font(Theme.Typography.meta)
              .foregroundStyle(Theme.Palette.textSecondary)
          } else {
            TimelineView(rows: trace, isRunning: worker.run?.status == .running, stage: activity?.stage,
              showsDisclosure: multiple)
          }
        }
        if worker.id != workers.last?.id { Hairline() }
      }
    }
    .padding(12)
  }

  private func stageSummary(for worker: Message, activity: LiveActivity?) -> String? {
    if let activity {
      let stageText = activity.stage == .waitingForBackgroundCommand
        ? "等待命令" : activity.stage.label
      // A lone first step is noise; only count once the run has real progress.
      let stepCount = worker.run?.steps.count ?? 0
      return stepCount > 1
        ? "\(stageText) · \(stepCount) 步"
        : stageText
    }
    return worker.run == nil ? "开始" : nil
  }
}

/// One spoken stretch of a reply: the trace that led to it, then the words.
///
/// The rows sit above the text because that is the order they happened in: the
/// model thought and acted, then said this. Only the newest bubble owns the
/// live stage, so a finished bubble never shows a spinner.
/// Give ViewThatFits a height budget without giving the panel that height.
/// A flexible frame around a ScrollView would otherwise claim the entire cap.
private struct WorkerProgressHeight: Layout {
  private let limit: CGFloat = 220

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    subviews.first?.sizeThatFits(
      ProposedViewSize(width: proposal.width, height: min(proposal.height ?? limit, limit))
    ) ?? .zero
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(at: bounds.origin, anchor: .topLeading,
      proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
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
  /// When the `@` menu is open, Return picks the highlighted Bot instead of
  /// sending a half-typed mention — the same priority Grok gives the menu.
  var acceptMention: () -> Bool = { false }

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
    context.coordinator.acceptMention = acceptMention
  }

  static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.stop() }

  @MainActor final class Coordinator {
    weak var host: NSView?
    var isActive = false
    var canSend = false
    var send: () -> Void = {}
    var lineBreak: () -> Void = {}
    var acceptMention: () -> Bool = { false }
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
      if acceptMention() { return true }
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

/// Takes a pasted picture before the field editor sees Cmd+V or Edit > Paste.
///
/// A focused `TextField` handles paste itself and drops anything that is not
/// text, so `onPasteCommand` on the composer never runs for a screenshot.
/// The Edit menu validates Paste against that field, which leaves a screenshot
/// greyed out. While this composer is key, Paste is pointed here: an image is
/// taken, and text is handed back to the field editor.
private struct ComposerImagePaste: NSViewRepresentable {
  var isActive: Bool
  var accept: () -> Bool
  var hasImage: () -> Bool

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSView {
    context.coordinator.start()
    return NSView(frame: .zero)
  }

  func updateNSView(_ view: NSView, context: Context) {
    let coordinator = context.coordinator
    let becameActive = isActive && !coordinator.isActive
    let resigned = !isActive && coordinator.isActive
    coordinator.host = view
    coordinator.isActive = isActive
    coordinator.accept = accept
    coordinator.hasImage = hasImage
    if resigned { coordinator.restorePasteItems() }
    if becameActive { coordinator.retargetMainMenu() }
  }

  static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.stop() }

  @MainActor final class Coordinator: NSObject {
    weak var host: NSView?
    var isActive = false
    var accept: () -> Bool = { false }
    var hasImage: () -> Bool = { false }
    private var monitor: Any?
    private var hooks: [PasteHook] = []

    func start() {
      guard monitor == nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self else { return event }
        return MainActor.assumeIsolated { self.claims(event) } ? nil : event
      }
      let center = NotificationCenter.default
      // Selector delivery stays on the main thread, where menus are tracked.
      center.addObserver(
        self, selector: #selector(menuDidBeginTracking(_:)),
        name: NSMenu.didBeginTrackingNotification, object: nil)
      center.addObserver(
        self, selector: #selector(menuDidEndTracking(_:)),
        name: NSMenu.didEndTrackingNotification, object: nil)
    }

    func stop() {
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      NotificationCenter.default.removeObserver(self)
      restorePasteItems()
    }

    @objc private func menuDidBeginTracking(_ note: Notification) {
      retarget(menu: note.object as? NSMenu)
    }

    @objc private func menuDidEndTracking(_: Notification) {
      restorePasteItems()
      if composerIsKey { retargetMainMenu() }
    }

    private var composerIsKey: Bool {
      guard isActive, let window = host?.window else { return false }
      if let key = NSApp.keyWindow, key !== window { return false }
      return true
    }

    fileprivate func retargetMainMenu() {
      guard composerIsKey else { return }
      retarget(menu: NSApp.mainMenu)
    }

    private func retarget(menu: NSMenu?) {
      guard composerIsKey, let menu else { return }
      for item in menu.items {
        hook(item)
        retarget(menu: item.submenu)
      }
    }

    private func hook(_ item: NSMenuItem) {
      let ours = #selector(Coordinator.pasteFromMenu(_:))
      if item.action == ours {
        if hasImage() { item.isEnabled = true }
        return
      }
      guard item.action == #selector(NSText.paste(_:)) else { return }
      hooks.append(PasteHook(
        item: item, target: item.target, action: item.action, enabled: item.isEnabled))
      item.target = self
      item.action = ours
      if hasImage() { item.isEnabled = true }
    }

    fileprivate func restorePasteItems() {
      for hook in hooks {
        guard let item = hook.item else { continue }
        item.target = hook.target
        item.action = hook.action
        item.isEnabled = hook.enabled
      }
      hooks.removeAll()
    }

    @objc func pasteFromMenu(_ sender: Any?) {
      if accept() { return }
      let editor = host?.window?.firstResponder
      NSApp.sendAction(#selector(NSText.paste(_:)), to: editor, from: sender)
    }

    @objc func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
      if hasImage() { return true }
      let pasteboard = NSPasteboard.general
      return pasteboard.availableType(from: [.string, .rtf, .rtfd]) != nil
    }

    private func claims(_ event: NSEvent) -> Bool {
      guard composerIsKey else { return false }
      // V. Shift, Option and Control stay with the field editor.
      guard event.keyCode == 9 else { return false }
      let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
      guard flags.contains(.command),
        !flags.contains(.shift), !flags.contains(.option), !flags.contains(.control)
      else { return false }
      if event.isARepeat { return true }
      return accept()
    }
  }
}

private struct PasteHook {
  weak var item: NSMenuItem?
  let target: AnyObject?
  let action: Selector?
  let enabled: Bool
}

extension URL {
  fileprivate var ioriIsImageFile: Bool {
    UTType(filenameExtension: pathExtension)?.conforms(to: .image) == true
  }
}
