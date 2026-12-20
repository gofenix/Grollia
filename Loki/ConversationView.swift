import AppKit
import AVFoundation
import LokiCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct ConversationView: View {
  let threadID: UUID
  let store: SessionStore
  var searchJump: SearchMessageJump? = nil
  private var workspace: WorkspaceClient { store.workspaceClient }
  private var thread: WorkspaceThread {
    workspace.conversation(threadID)?.thread ?? workspace.thread(threadID) ?? WorkspaceThread(
      id: threadID, title: "", kind: .direct, createdAt: .now, updatedAt: .now, archived: true,
      hasUnreadTaskUpdate: nil, hasUnreadTaskFailure: nil, firstUnreadReplySequence: nil,
      savedTasks: [], members: [], draft: "", workingDirectory: "", binaryPath: "", agentID: nil,
      preview: "", harnessBinaries: [:], messageCount: 0)
  }
  private var agents: [WorkspaceAgent] { workspace.catalog.agents }
  private var messages: [WorkspaceMessage] { workspace.messages(in: threadID) }
  @State private var showMembers = false
  @State private var showDetails = false
  @AppStorage("iori.conversationDetailsWidth") private var savedDetailsWidth = 320.0
  @GestureState private var detailsDrag: CGFloat = 0
  @State private var detailsTab = ConversationDetails.Tab.activity
  @State private var previewedArtifact: ConversationArtifact?
  @State private var follow = true
  @State private var transcriptOrder: [WorkspaceMessage] = []
  @State private var seenFinishedWorkerIDs: Set<UUID> = []
  @State private var readReplySequence = -1
  @State private var unreadDividerSequence: Int?
  @State private var transcriptJump: TranscriptJump?
  @State private var highlightedMessageID: UUID?
  @State private var requestedWorkerID: UUID?
  @State private var recallError: String?
  @State private var highlightTask: Task<Void, Never>?
  @State private var scrolled = false
  @State private var composerDockHeight: CGFloat = 0
  @State private var quote: QuoteSelection?
  @FocusState private var composing: Bool

  private var bot: WorkspaceAgent? { workspace.bot(of: thread) }
  private var composerDraft: ComposerDraftContent { workspace.composerDraft(in: threadID) }

  private func avatar(for message: WorkspaceMessage) -> AvatarStyle? {
    if let id = message.senderAgentID, let agent = agents.first(where: { $0.id == id }) {
      return agent.avatarStyle
    }
    return bot?.avatarStyle
  }

  private func byline(for message: WorkspaceMessage) -> String {
    guard let sender = message.senderName, !sender.isEmpty else {
      return bot?.name ?? "Bot"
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

  // Retry appends a fresh turn because the CLI session has already advanced.
  private func retryAction(
    for message: WorkspaceMessage, at index: Int, in visible: [WorkspaceMessage], newest: UUID?, busy: Bool
  ) -> (() -> Void)? {
    guard message.role == .assistant, !thread.archived else { return nil }
    if message.isWorkerTask {
      guard store.workspaceCanRetryWorker(message.id) else { return nil }
      return { follow = true; _ = workspace.apply(.retryWorker(messageID: message.id)) }
    }
    guard !busy, index > 0 else { return nil }
    let status = message.run?.status
    if message.sourceMessageIDs != nil,
      (status == .failed || status == .cancelled)
    {
      return { follow = true; _ = workspace.apply(.retryReply(threadID: threadID, messageID: message.id)) }
    }
    let retryable = status == .failed || status == .cancelled || message.id == newest
    guard retryable,
      let prompt = visible[..<index].last(where: { $0.role == .user })?.text,
      !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    return {
      follow = true
      _ = workspace.apply(.send(threadID: threadID, prompt: prompt, attachments: [], replyTo: nil, preservingDraft: true))
    }
  }

  var body: some View {
    GeometryReader { geometry in
      let availableDetailsWidth = max(212, geometry.size.width - 318)
      let detailsWidth = min(availableDetailsWidth, max(212, savedDetailsWidth - detailsDrag))
      HStack(spacing: 0) {
        chatColumn.frame(maxWidth: .infinity, maxHeight: .infinity)
        if showDetails {
          InspectorResizeHandle(dragging: detailsDrag != 0)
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
          ConversationDetails(threadID: threadID, store: store, tab: $detailsTab,
            close: { showDetails = false }, jumpTo: jumpTo,
            editMembers: { showMembers = true },
            openArtifact: { previewedArtifact = $0 })
            .frame(width: detailsWidth)
        }
      }
    }
    .background(Theme.Palette.canvas)
    // Reorder on structural edits, not while a reply streams or a row is hovered.
    .onChange(of: messageOrderKey, initial: true) { _, _ in
      transcriptOrder = messages.sorted { $0.sequence < $1.sequence }
    }
    .onChange(of: searchJump, initial: true) { _, request in
      guard let request else { return }
      if store.workspaceActiveWorkerIDs(in: threadID).contains(request.messageID) {
        requestedWorkerID = request.messageID
      } else {
        requestedWorkerID = nil
        jumpTo(request.messageID)
      }
    }
    .background(
      Button("引用选中内容") { quoteSelection() }
        .keyboardShortcut("l", modifiers: .command).opacity(0)
        .accessibilityHidden(true).frame(width: 0, height: 0)
    )
    .sheet(isPresented: $showMembers) { RoomMembersEditor(threadID: threadID, store: store) }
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
    .onChange(of: composerDraft.text) { _, _ in
      workspace.persistDraft(in: threadID)
    }
    .onChange(of: composerDraft.attachments.map(\.id)) { _, _ in
      workspace.persistDraft(in: threadID)
    }
    .onChange(of: composerDraft.replyToID) { _, _ in
      workspace.persistDraft(in: threadID)
    }
    .onDisappear {
      workspace.syncDraft(in: threadID)
    }
  }

  private var chatColumn: some View {
    VStack(spacing: 0) {
      if let adapter = store.active[thread.id], let request = adapter.permissions.first {
        PermissionRequestCard(
          request: request, stopLabel: thread.kind == .group ? "停止这轮回复" : "停止这次回复",
          answer: { adapter.answer(request, approve: $0) }, stop: { _ = workspace.apply(.cancelReply(threadID: threadID)) }
        ) {
          Text("允许 \(bot?.name ?? "它") 继续？").font(Theme.Typography.h3)
            .foregroundStyle(Theme.Palette.textPrimary)
        }
        .padding(.horizontal, 20).padding(.bottom, 10)
      }
      let activeWorkers = messages.filter { store.workspaceActiveWorkerIDs(in: threadID).contains($0.id) }
      let visible = transcriptOrder.filter {
        !$0.hidden && !$0.isInFlightWorker
      }
      if thread.kind == .group, !visible.isEmpty {
        HStack(alignment: .top) {
          ScrollView(.horizontal) {
            HStack {
              ForEach(thread.members.sorted { $0.position < $1.position }) { member in
                if let agent = member.agentID.flatMap({ workspace.agent($0) }) {
                  Button("@" + agent.name) {
                    composerDraft.text +=
                      store.workspaceReadableMention(agentID: agent.id, inThread: threadID) + " "
                  }
                  .buttonStyle(QuietChipStyle()).help("插入提及 · " + agent.domain)
                }
              }
            }
          }
        }.padding(.horizontal, 20).padding(.bottom, 8)
      }
      let finishedWorkers = visible.filter {
        $0.isWorkerTask && ($0.run?.status == .completed || $0.run?.status == .failed)
      }
      let finishedWorkerIDs = finishedWorkers.map(\.id)
      let unseenUpdates = finishedWorkers
        .filter { !seenFinishedWorkerIDs.contains($0.id) }
      let newest = visible.last?.id
      let latestReply = visible.last(where: \.isTranscriptReply)?.sequence ?? -1
      let unreadDividerID = unreadDividerSequence.flatMap { unread in
        visible.first { $0.sequence >= unread && $0.isTranscriptReply }?.id
      }
      let newReplies = follow || latestReply <= readReplySequence ? 0 : visible.reversed()
        .prefix { $0.sequence > readReplySequence }.count(where: \.isTranscriptReply)
      let newReplyLabel = newReplies == 1 ? "新消息" : "\(newReplies) 条新消息"
      let busy = store.workspaceIsBusy(threadID)
      let queuedIDs = store.workspaceQueuedMessageIDs(in: threadID)
      ZStack(alignment: .bottom) {
        TranscriptScroll(
          messages: visible, jump: transcriptJump, follow: $follow, scrolled: $scrolled,
          bottomClearance: max(60, composerDockHeight + 12),
          onSelectionChange: { quote = $0 }
        ) { index, message in
          let retry = retryAction(for: message, at: index, in: visible, newest: newest, busy: busy)
          VStack(alignment: .leading, spacing: Theme.Metrics.turnSpacing) {
            if showsDaySeparator(before: index, in: visible) {
              DaySeparator(date: message.createdAt)
            }
            if message.id == unreadDividerID {
              HStack(spacing: 10) {
                unreadRule
                Text("新消息").font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.unread)
                  .padding(.horizontal, 9).padding(.vertical, 3)
                  .glassEffect(.regular.tint(Theme.Palette.glassTint), in: .capsule)
                  .gHairlineBorder(999, color: Theme.Palette.unread.opacity(0.28))
                unreadRule
              }
              .padding(.horizontal, Theme.Metrics.gutter)
              .accessibilityElement(children: .combine)
            }
            MessageView(
              message: message,
              agentName: byline(for: message),
              showSpeakerIdentity: thread.kind == .group || message.isWorkerTask
                || message.run?.isDemo == true
                || (message.senderAgentID != nil
                  && message.senderAgentID != thread.agentID),
              avatar: message.role == .user ? nil : avatar(for: message),
              activity: store.workspaceActivity(forMessage: message.id),
              retry: retry,
              isHighlighted: highlightedMessageID == message.id,
              jumpTo: jumpTo,
              reply: thread.archived ? nil : {
                composerDraft.replyToID = message.id
                composing = true
              },
              recallQueued: queuedIDs.contains(message.id) ? {
                if workspace.apply(.recallQueued(threadID: threadID, messageID: message.id)).succeeded {
                  composing = true
                } else {
                  recallError = store.errorMessage ?? "这条消息没有收回。"
                  store.errorMessage = nil
                }
              } : nil,
              openArtifact: { previewedArtifact = $0 },
              react: { emoji in
                _ = workspace.apply(.setReaction(messageID: message.id, reaction: message.reaction == emoji ? nil : emoji))
              }
            )
            .gEntrance(isNew: Date.now.timeIntervalSince(message.createdAt) < 2)
          }
          .padding(.bottom, spacingAfter(index: index, in: visible))
        }
        .onAppear {
          unreadDividerSequence = thread.firstUnreadReplySequence
          if follow && searchJump == nil {
            seenFinishedWorkerIDs.formUnion(finishedWorkerIDs)
            _ = workspace.apply(.markTaskUpdatesRead(threadID: threadID))
            _ = workspace.apply(.markRepliesRead(threadID: threadID, through: latestReply))
          }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LokiScrollToLatest"))) { note in
          if note.object as? UUID == thread.id { follow = true }
        }
        .onDisappear { highlightTask?.cancel() }
        .onChange(of: latestReply, initial: true) { _, latest in
          if follow {
            readReplySequence = max(readReplySequence, latest)
            if searchJump == nil { _ = workspace.apply(.markRepliesRead(threadID: threadID, through: latest)) }
          }
        }
        .onChange(of: thread.firstUnreadReplySequence) { _, first in
          guard let first else { return }
          if follow { _ = workspace.apply(.markRepliesRead(threadID: threadID, through: latestReply)) }
          else if (unreadDividerSequence ?? -1) <= readReplySequence { unreadDividerSequence = first }
        }
        .onChange(of: finishedWorkerIDs, initial: true) { _, ids in
          if follow {
            seenFinishedWorkerIDs.formUnion(ids)
            _ = workspace.apply(.markTaskUpdatesRead(threadID: threadID))
          }
        }
        .onChange(of: follow) { _, following in
          if following {
            readReplySequence = max(readReplySequence, latestReply)
            seenFinishedWorkerIDs.formUnion(finishedWorkerIDs)
            _ = workspace.apply(.markTaskUpdatesRead(threadID: threadID))
            _ = workspace.apply(.markRepliesRead(threadID: threadID, through: latestReply))
          }
        }
        .onChange(of: thread.hasUnreadTaskUpdate) { _, unread in
          if follow, unread == true {
            seenFinishedWorkerIDs.formUnion(finishedWorkerIDs)
            _ = workspace.apply(.markTaskUpdatesRead(threadID: threadID))
          }
        }
        .overlay {
          if visible.isEmpty && (messages.isEmpty || !transcriptOrder.isEmpty) {
            ViewThatFits(in: .vertical) {
              welcomeHero.fixedSize(horizontal: false, vertical: true)
              ScrollView { welcomeHero.frame(maxWidth: .infinity) }
            }
            .padding(.top, 44).padding(.bottom, composerDockHeight)
          }
        }
        .overlay(alignment: .bottom) {
          transcriptFade(top: false).opacity(!follow && !visible.isEmpty ? 1 : 0)
            .gAnimation(Theme.Motion.pill, value: follow)
        }
        .overlay(alignment: .bottom) {
          GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
              if !follow, let first = unseenUpdates.first {
                let labelText: String = {
                  if unseenUpdates.count > 1 { return "\(unseenUpdates.count) 条新任务动态" }
                  return first.run?.status == .failed
                    ? "任务失败" : "新任务结果"
                }()
                Button {
                  seenFinishedWorkerIDs.insert(first.id)
                  jumpTo(first.id)
                  if unseenUpdates.count <= 1 { _ = workspace.apply(.markTaskUpdatesRead(threadID: threadID)) }
                } label: {
                  Label(labelText, systemImage: "arrow.down").font(Theme.Typography.meta)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .padding(.horizontal, 10).frame(height: 32)
                    .contentShape(Capsule())
                    .glassEffect(.regular.tint(Theme.Palette.glassTint).interactive(), in: .capsule)
                    .shadow(color: Theme.Palette.composerShadow, radius: 6, y: 2)
                }
                .buttonStyle(PressableButtonStyle())
                .transition(.scale(scale: 0.86).combined(with: .opacity))
              }
              if !follow && !visible.isEmpty {
                Button {
                  follow = true
                } label: {
                  if newReplies > 0 {
                    HStack(spacing: 6) {
                      Circle().fill(Theme.Palette.unread).frame(width: 6, height: 6)
                      Text(newReplyLabel).font(Theme.Typography.meta)
                    }
                      .padding(.horizontal, 10).frame(height: 32)
                      .foregroundStyle(Theme.Palette.textPrimary).contentShape(Capsule())
                      .glassEffect(.regular.tint(Theme.Palette.glassTint).interactive(), in: .capsule)
                      .shadow(color: Theme.Palette.composerShadow, radius: 6, y: 2)
                  } else {
                    Image(systemName: "arrow.down").font(.system(size: 12, weight: .semibold))
                      .foregroundStyle(Theme.Palette.textPrimary).frame(width: 32, height: 32)
                      .contentShape(Circle())
                      .glassEffect(.regular.tint(Theme.Palette.glassTint).interactive(), in: .circle)
                      .shadow(color: Theme.Palette.composerShadow, radius: 6, y: 2)
                  }
                }
                .buttonStyle(PressableButtonStyle()).accessibilityLabel(newReplies > 0 ? newReplyLabel : "回到底部")
                .help("跳到最新消息")
                .transition(.scale(scale: 0.86).combined(with: .opacity))
              }
            }
          }
          .padding(.bottom, composerDockHeight + 8)
          .gAnimation(Theme.Motion.pop, value: follow)
          .gAnimation(Theme.Motion.pop, value: newReplies > 0)
          .gAnimation(Theme.Motion.pop, value: unseenUpdates.isEmpty)
        }
        .overlay(alignment: .topLeading) {
          if let quote, quote.rect.intersects(CGRect(origin: .zero, size: quote.container)) {
            AddToChatPill { quoteIntoDraft(quote) }
              .offset(x: pillOffset(for: quote), y: max(44, quote.rect.minY - 42))
              .transition(.scale(scale: 0.86).combined(with: .opacity))
          }
        }
        .gAnimation(Theme.Motion.pop, value: quote != nil)
        .overlay(alignment: .top) {
          transcriptFade(top: true).opacity(scrolled ? 1 : 0)
            .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: scrolled)
        }
        .overlay(alignment: .top) { floatingHeader }

        GlassEffectContainer(spacing: 0) {
          ComposerView(threadID: threadID, store: store, draft: composerDraft,
            queued: queuedIDs.count, composing: $composing) {
            if !activeWorkers.isEmpty {
              LiveWorkersCapsule(workers: activeWorkers, threadID: threadID, store: store,
                requestedWorkerID: requestedWorkerID)
            }
          }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { composerDockHeight = $0 }
      }
    }
  }

  private var unreadRule: some View {
    Rectangle().fill(Theme.Palette.unread.opacity(0.28)).frame(height: 0.5)
  }

  private var messageOrderKey: [UUID: Int] {
    messages.reduce(into: [:]) { $0[$1.id] = $1.sequence }
  }

  private var floatingHeader: some View {
    Button { showDetails.toggle() } label: {
      HStack(spacing: 8) {
        if let bot {
          AvatarView(style: bot.avatarStyle, size: 22)
        } else {
          RoomMark(members: thread.members, agents: agents, size: 22)
        }
        Text(thread.title).font(Theme.Typography.headerTitle)
          .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
      }
      .padding(.leading, 6).padding(.trailing, 11).padding(.vertical, 5)
    }
    .buttonStyle(QuietHoverStyle(radius: 999))
    .glassEffect(.regular.tint(Theme.Palette.glassTint).interactive(), in: .capsule)
    .shadow(color: Theme.Palette.composerShadow, radius: 8, y: 2)
    .accessibilityLabel(showDetails ? "收起会话详情" : "查看会话详情")
    .accessibilityValue(thread.title).help(showDetails ? "收起会话详情" : "查看会话详情")
    .padding(.horizontal, 62).padding(.top, 7)
    .frame(maxWidth: .infinity)
    .overlay(alignment: .trailing) { statusBadge.padding(.trailing, 20).padding(.top, 7) }
  }

  private var welcomeHero: some View {
    let wash = bot.map { Theme.Palette.avatar($0.avatarStyle.color).opacity(0.065) }
      ?? Theme.Palette.textPrimary.opacity(0.025)
    let about = bot?.about.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return VStack(spacing: 11) {
      if let bot {
        AvatarView(style: bot.avatarStyle, size: 68)
      } else {
        RoomMark(members: thread.members, agents: agents, size: 68)
      }
      Text(bot?.name ?? thread.title).font(Theme.Typography.h1)
        .foregroundStyle(Theme.Palette.textPrimary).accessibilityAddTraits(.isHeader)
      Text(about.isEmpty
        ? (bot == nil ? "在这里和房间里的 Bot 一起聊点什么。" : "从一个问题、一段文字，或一个新点子开始。")
        : about)
        .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
        .multilineTextAlignment(.center).lineLimit(4)
      if let bot {
        Label(bot.runtime.chooserLabel, systemImage: "bolt")
          .font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textTertiary)
          .padding(.horizontal, 8).padding(.vertical, 4)
          .gSurface(999).gHairlineBorder(999)
      }
      if !thread.archived {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 6) { starterPrompts }
          VStack(spacing: 6) { starterPrompts }
        }
        .padding(.top, 4)
      }
    }
    .padding(22).frame(maxWidth: 500)
    .background {
      RadialGradient(stops: [
        .init(color: wash, location: 0),
        .init(color: wash.opacity(0.45), location: 0.45),
        .init(color: .clear, location: 1)
      ], center: .center, startRadius: 4, endRadius: 155)
        .frame(width: 480, height: 340)
        .allowsHitTesting(false).accessibilityHidden(true)
    }
  }

  private struct StarterPrompt: Identifiable {
    let title: String
    let symbol: String
    let text: String
    var id: String { title }
  }

  private static let prompts = [
    StarterPrompt(title: "聊聊点子", symbol: "sparkle", text: "我们一起发散几个点子吧。"),
    StarterPrompt(title: "理清思路", symbol: "list.bullet", text: "帮我把这个想法梳理成清晰的步骤："),
    StarterPrompt(title: "认识一下", symbol: "person.wave.2", text: "介绍一下你擅长什么，我可以怎么和你协作？"),
  ]

  private var starterPrompts: some View {
    ForEach(Self.prompts) { prompt in
      Button(prompt.title, systemImage: prompt.symbol) {
        let draft = composerDraft
        if draft.text.isEmpty { draft.text = prompt.text }
        else { draft.text += "\n" + prompt.text }
        composing = true
      }
      .buttonStyle(QuietChipStyle())
    }
  }

  private func transcriptFade(top: Bool) -> some View {
    LinearGradient(
      stops: [.init(color: Theme.Palette.canvas, location: 0),
        .init(color: Theme.Palette.canvas, location: 0.35),
        .init(color: Theme.Palette.canvas.opacity(0), location: 1)],
      startPoint: top ? .top : .bottom, endPoint: top ? .bottom : .top
    )
    .frame(height: top ? 44 : 34)
    .allowsHitTesting(false)
  }

  private func spacingAfter(index: Int, in visible: [WorkspaceMessage]) -> CGFloat {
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

  // The caller supplies the index so checking a date break stays constant time.
  private func showsDaySeparator(before index: Int, in visible: [WorkspaceMessage]) -> Bool {
    guard index > 0 else { return true }
    let previous = visible[index - 1].createdAt
    let date = visible[index].createdAt
    return !Calendar.current.isDate(previous, inSameDayAs: date)
      || date.timeIntervalSince(previous) >= 60 * 60
  }

  private func pillOffset(for selection: QuoteSelection) -> CGFloat {
    let halfPill: CGFloat = 58
    let width = max(selection.container.width, 240)
    let centred = selection.rect.midX - halfPill
    return min(max(centred, 0), width - halfPill * 2)
  }

  // Fall back to AppKit copy when the watcher has yet to report the selection.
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

  private func quoteIntoDraft(_ selection: QuoteSelection) {
    let quoted = QuotedText.blockquote(selection.text)
    guard !quoted.isEmpty else { return }
    let draft = composerDraft
    draft.text = quoted + draft.text
    workspace.syncDraft(in: threadID)
    quote = nil
    composing = true
  }

  @ViewBuilder private var statusBadge: some View {
    if !store.workspaceIsBusy(threadID), let runtime = bot?.runtime,
      !RuntimeCapabilities.isVerified(runtime)
    {
      Text("未验证").font(Theme.Typography.micro).foregroundStyle(Theme.Palette.warning)
        .padding(.horizontal, 7).padding(.vertical, 3).gSurface(999)
        .help("\(runtime.chooserLabel) 尚未完成兼容验证。")
    }
  }
}

private struct InspectorResizeHandle: View {
  let dragging: Bool
  @State private var hovered = false

  var body: some View {
    let active = hovered || dragging
    Rectangle().fill(.clear).frame(width: 8)
      .overlay {
        Rectangle().fill(active ? Theme.Palette.hairlineStrong : Theme.Palette.hairline)
          .frame(width: active ? 2 : 1).allowsHitTesting(false)
      }
      .contentShape(Rectangle())
      .pointerStyle(.frameResize(position: .leading))
      .onHover { hovered = $0 }
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: active)
  }
}

private struct PermissionRequestCard<Header: View>: View {
  let request: PermissionRequest
  var compact = false
  let stopLabel: String
  let answer: (Bool) -> Void
  let stop: () -> Void
  @ViewBuilder let header: () -> Header

  var body: some View {
    VStack(alignment: .leading, spacing: compact ? 6 : 8) {
      header()
      if !compact && !request.canApprove {
        Text("这一步要在命令行里确认。先停止这次运行。")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      }
      if let line = permissionLine(request.detail) {
        Text(line).font(Theme.Typography.meta)
          .foregroundStyle(compact ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
          .lineLimit(compact ? 2 : nil)
      }
      if !compact {
        DisclosureGroup("请求详情") {
          ScrollView {
            Text(request.method + "\n\n" + request.detail)
              .textSelection(.enabled).font(Theme.Typography.monoSmall)
          }.frame(maxHeight: 140)
        }.font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      }
      HStack(spacing: 8) {
        Button("拒绝") { answer(false) }.buttonStyle(QuietChipStyle())
        if request.canApprove {
          Button("允许一次") { answer(true) }.buttonStyle(PrimaryButtonStyle(compact: compact))
        }
        Button(stopLabel, action: stop).buttonStyle(QuietChipStyle())
      }
    }
    .insetCard(padding: compact ? 12 : 16)
  }
}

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

private struct TranscriptScroll<Row: View>: View {
  let messages: [WorkspaceMessage]
  let jump: TranscriptJump?
  @Binding var follow: Bool
  @Binding var scrolled: Bool
  let bottomClearance: CGFloat
  let onSelectionChange: (QuoteSelection?) -> Void
  @ViewBuilder let row: (Int, WorkspaceMessage) -> Row

  @State private var position = ScrollPosition()
  private enum Target: Hashable { case bottom }
  @State private var phase = ScrollPhase.idle

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(messages.enumerated(), id: \.element.id) { index, message in
          row(index, message)
        }
        Color.clear.frame(height: bottomClearance).accessibilityHidden(true).id(Target.bottom)
      }
      // Message rows include both action gutters in their hit area.
      .scrollTargetLayout().frame(maxWidth: Theme.Metrics.readingWidth + 2 * Theme.Metrics.gutter)
      .frame(maxWidth: .infinity, alignment: .top)
      .background(TranscriptSelectionProbe(onChange: onSelectionChange))
    }
    .contentMargins(.top, 54, for: .scrollContent)
    .defaultScrollAnchor(.bottom)
    .defaultScrollAnchor(.top, for: .alignment)
    .defaultScrollAnchor(follow ? .bottom : nil, for: .sizeChanges)
    .scrollPosition($position)
    .onScrollGeometryChange(for: ScrollEdges.self, of: ScrollEdges.init) { old, edges in
      if scrolled != edges.offTop { scrolled = edges.offTop }
      // Only user scrolling changes whether the transcript follows new content.
      if isUserScroll || (position.isPositionedByUser && old.height == edges.height
        && old.viewport == edges.viewport && old.offset != edges.offset) {
        if follow != edges.atBottom { follow = edges.atBottom }
      }
    }
    .onScrollPhaseChange { _, next, context in
      if isUserScroll && next == .idle {
        follow = ScrollEdges(context.geometry).atBottom
      }
      phase = next
    }
    .onChange(of: follow) { _, following in
      if following && !isUserScroll { position.scrollTo(id: Target.bottom, anchor: .bottom) }
    }
    .onChange(of: resolvedJump, initial: true) { _, request in
      if let request { position.scrollTo(id: request.messageID, anchor: .top) }
    }
  }

  private var resolvedJump: TranscriptJump? {
    guard let jump, messages.contains(where: { $0.id == jump.messageID }) else { return nil }
    return jump
  }

  private var isUserScroll: Bool { phase == .interacting || phase == .decelerating }

  private struct ScrollEdges: Equatable {
    let offset: CGFloat
    let height: CGFloat
    let viewport: CGFloat
    let atBottom: Bool

    init(_ geometry: ScrollGeometry) {
      offset = geometry.contentOffset.y + geometry.contentInsets.top
      height = geometry.contentSize.height
      viewport = geometry.containerSize.height
      atBottom = geometry.contentSize.height + geometry.contentInsets.bottom
        - geometry.visibleRect.maxY <= 24
    }

    var offTop: Bool { offset > 1 }
  }
}

private struct RoomMembersEditor: View {
  let threadID: UUID
  let store: SessionStore
  private var workspace: WorkspaceClient { store.workspaceClient }
  private var agents: [WorkspaceAgent] {
    workspace.catalog.agents.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }
  private var room: WorkspaceThread {
    workspace.thread(threadID) ?? WorkspaceThread(
      id: threadID, title: "", kind: .group, createdAt: .now, updatedAt: .now, archived: true,
      hasUnreadTaskUpdate: nil, hasUnreadTaskFailure: nil, firstUnreadReplySequence: nil,
      savedTasks: [], members: [], draft: "", workingDirectory: "", binaryPath: "", agentID: nil,
      preview: "", harnessBinaries: [:], messageCount: 0)
  }
  @Environment(\.dismiss) private var dismiss
  @State private var selection: [UUID]
  @State private var originalMemberships: [UUID]
  @State private var saveError: String?

  init(threadID: UUID, store: SessionStore) {
    self.threadID = threadID
    self.store = store
    let members = (store.workspaceClient.thread(threadID)?.members ?? [])
      .sorted { $0.position < $1.position }
    _originalMemberships = State(initialValue: members.map(\.id))
    _selection = State(initialValue: members.compactMap(\.agentID))
  }

  private var chosen: [WorkspaceAgent] { selection.compactMap { id in agents.first { $0.id == id } } }
  private var valid: Bool {
    chosen.count == selection.count && chosen.count >= 2
      && chosen.allSatisfy { RuntimeCapabilities.isVerified($0.runtime) }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("管理成员").font(Theme.Typography.h2)
      Text("顺序决定先问谁。@ 某个人就只问那一个。").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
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
          .buttonStyle(QuietChipStyle()).keyboardShortcut(.cancelAction)
        Spacer()
        Button("保存") {
          let result = workspace.apply(.updateRoomMembers(
            threadID: threadID, agentIDs: chosen.map(\.id), expectedMemberIDs: originalMemberships))
          if result.succeeded {
            dismiss()
          } else {
            saveError = result.errorMessage ?? store.errorMessage
            store.errorMessage = nil
          }
        }
        .buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.defaultAction)
        .disabled(!valid || store.workspaceIsBusy(threadID) || room.archived)
      }
    }
    .padding(22).frame(width: 600, height: 560)
    .background(Theme.Palette.canvas)
  }

  private var membersCard: some View {
    memberCard("成员 · \(selection.count)") {
      ForEach(selection.enumerated(), id: \.element) { index, id in
        if index > 0 { Hairline().padding(.vertical, 8) }
        HStack(spacing: 10) {
          VStack(alignment: .leading, spacing: 3) {
            Text(agents.first { $0.id == id }?.name ?? "缺少这个 Bot").font(Theme.Typography.metaMedium)
              .foregroundStyle(Theme.Palette.textPrimary)
            if let agent = agents.first(where: { $0.id == id }) {
              Text(agent.runtime.rawValue + " · " + agent.domain).font(Theme.Typography.meta)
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
          .buttonStyle(QuietChipStyle()).disabled(index == 0).accessibilityLabel("上移")
          Button { selection.swapAt(index, index + 1) } label: {
            Image(systemName: "arrow.down")
          }
          .buttonStyle(QuietChipStyle()).disabled(index == selection.count - 1).accessibilityLabel("下移")
          Button("移出") { selection.removeAll { $0 == id } }
            .buttonStyle(QuietChipStyle())
        }
      }
    }
  }

  private var addCard: some View {
    let available = agents.filter {
      RuntimeCapabilities.isVerified($0.runtime) && !selection.contains($0.id)
    }
    return memberCard("添加") {
      if available.isEmpty {
        Text("没有更多可用的 Bot。").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      }
      ForEach(available.enumerated(), id: \.element.id) { index, agent in
        if index > 0 { Hairline().padding(.vertical, 8) }
        HStack(spacing: 10) {
          Text(agent.name + " · " + agent.domain).font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textPrimary)
          Spacer(minLength: 8)
          Button("添加") { selection.append(agent.id) }
            .buttonStyle(QuietChipStyle())
        }
      }
    }
  }

  private func memberCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textSecondary)
      VStack(alignment: .leading, spacing: 0, content: content).insetCard()
    }
  }
}

private enum MentionCandidate: Identifiable {
  case member(WorkspaceMember, WorkspaceAgent?)
  case agent(WorkspaceAgent)
  case group(WorkspaceThread)

  var id: UUID {
    switch self {
    case .member(let member, _): return member.id
    case .agent(let agent): return agent.id
    case .group(let room): return room.id
    }
  }

  var title: String {
    switch self {
    case .member(_, let agent): return agent?.name ?? "Bot"
    case .agent(let agent): return agent.name
    case .group(let room): return room.title
    }
  }

  var avatarStyle: AvatarStyle? {
    switch self {
    case .member(_, let agent): return agent?.avatarStyle
    case .agent(let agent): return agent.avatarStyle
    case .group: return nil
    }
  }

  var groupMembers: [WorkspaceMember]? {
    if case .group(let room) = self { return room.members }
    return nil
  }

  var kindLabel: String {
    switch self {
    case .member, .agent: return "Bot"
    case .group: return "群聊"
    }
  }

  var kindDetail: String? {
    if case .group(let room) = self {
      let n = room.members.count
      return n == 1 ? "1 Bot" : "\(n) Bots"
    }
    return nil
  }
}

private struct ComposerView<Accessory: View>: View {
  let threadID: UUID
  let store: SessionStore
  @Bindable var draft: ComposerDraftContent
  let queued: Int
  @FocusState.Binding var composing: Bool
  @ViewBuilder let accessory: () -> Accessory
  private var workspace: WorkspaceClient { store.workspaceClient }
  private var thread: WorkspaceThread {
    workspace.conversation(threadID)?.thread ?? workspace.thread(threadID) ?? WorkspaceThread(
      id: threadID, title: "", kind: .direct, createdAt: .now, updatedAt: .now, archived: true,
      hasUnreadTaskUpdate: nil, hasUnreadTaskFailure: nil, firstUnreadReplySequence: nil,
      savedTasks: [], members: [], draft: "", workingDirectory: "", binaryPath: "", agentID: nil,
      preview: "", harnessBinaries: [:], messageCount: 0)
  }
  private var bot: WorkspaceAgent? { workspace.bot(of: thread) }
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
  @State private var appeared = false
  @State private var teachingRoutine = false
  @State private var showComposerActions = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var canSend: Bool {
    let hasText = !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    return (hasText || !pending.isEmpty) && !thread.archived
  }

  private var composerPlaceholder: String {
    if !pending.isEmpty { return "输入消息，或直接发送" }
    if thread.kind == .group { return "给群聊发消息" }
    return "给 \(bot?.name ?? thread.title) 发消息"
  }

  private func sendDraft() {
    guard canSend else { return }
    // Preserve staged files when the turn is refused.
    workspace.persistDraft(in: threadID)
    let commandID = store.workspaceDraft(threadID)?.pendingCommandID ?? UUID()
    let attachments = pending.map(WorkspacePendingAttachment.init)
    guard workspace.apply(.send(
      threadID: threadID, prompt: draft.text, attachments: attachments, replyTo: replyingTo,
      preservingDraft: false), id: commandID).succeeded
    else { return }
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

  private func chooseAttachments(imagesOnly: Bool) {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.message = imagesOnly ? "添加图片" : "添加文件"
    if imagesOnly { panel.allowedContentTypes = [.image] }
    if panel.runModal() == .OK { addFiles(panel.urls) }
  }

  var body: some View {
    let mention = mentionTarget
    let offered = mention.map { suggestions(for: $0.prefix) } ?? []
    VStack(spacing: 0) {
      accessory()
      composerCard(offered: offered)
        .padding(.top, 4).padding(.bottom, 16)
    }
    .overlay(alignment: .topLeading) {
      if let mention, !offered.isEmpty {
        MentionSuggestions(candidates: offered, agents: workspace.catalog.agents,
          selected: min(selectedMention, offered.count - 1),
          highlight: { selectedMention = $0 }
        ) { candidate in
          complete(candidate, replacing: mention.range)
        }
        .fixedSize(horizontal: true, vertical: true)
        .padding(.leading, 8).padding(.bottom, 8)
        // Anchor above the dock without depending on the height of either view.
        .alignmentGuide(.top) { $0[.bottom] }
        .transition(reduceMotion ? .identity : .opacity)
      }
    }
    .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: offered.map(\.id))
    .frame(maxWidth: Theme.Metrics.composerWidth).frame(maxWidth: .infinity)
    .padding(.horizontal, Theme.Metrics.gutter)
    .onChange(of: mention?.prefix) { _, _ in selectedMention = 0 }
  }

  private func composerCard(offered: [MentionCandidate]) -> some View {
    let isBusy = store.workspaceIsBusy(threadID)
    let shape = RoundedRectangle(cornerRadius: Theme.Metrics.radiusComposer, style: .continuous)
    return VStack(alignment: .leading, spacing: 8) {
      if let replyingTo, let quoted = workspace.messages(in: threadID).first(where: { $0.id == replyingTo }) {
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
          .buttonStyle(PressableButtonStyle()).help("取消引用")
        }
        .padding(.horizontal, 10).padding(.vertical, 5).gSurface(Theme.Metrics.radiusRow)
        .gHairlineBorder(Theme.Metrics.radiusRow)
        .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
        .gAnimation(Theme.Motion.ease(Theme.Motion.standard), value: replyingTo)
      }
      if !pending.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          pendingStrip(pending.filter(\.isImage), spacing: 8) { item in
            PendingImageThumb(file: item) { pending.removeAll { $0.id == item.id } }
          }
          pendingStrip(pending.filter { !$0.isImage }, spacing: 6) { item in
            PendingAttachmentChip(file: item) { pending.removeAll { $0.id == item.id } }
          }
        }
        .gAnimation(Theme.Motion.ease(Theme.Motion.standard), value: pending.count)
      }
      HStack(alignment: .bottom, spacing: 8) {
        Button {
          showComposerActions.toggle()
        } label: {
          Image(systemName: "plus").font(.system(size: 13, weight: .medium))
            .foregroundStyle(Theme.Palette.textPrimary).frame(width: 30, height: 30)
            .contentShape(Circle())
        }
        .buttonStyle(QuietHoverStyle(radius: 999))
        .background(Theme.Palette.composerControl, in: Circle()).help("输入框操作")
        .accessibilityLabel("输入框操作").disabled(thread.archived)
        .popover(isPresented: $showComposerActions, arrowEdge: .top) {
          ComposerActionsMenu(
            canTeach: thread.kind == .direct && bot != nil,
            canSteer: isBusy && store.workspaceCanSteer(threadID)
              && canSend && pending.isEmpty && replyingTo == nil,
            canPaste: pasteboardHasImage(),
            paste: {
              showComposerActions = false
              _ = acceptPastedImages()
            },
            chooseImages: {
              showComposerActions = false
              chooseAttachments(imagesOnly: true)
            },
            chooseFiles: {
              showComposerActions = false
              chooseAttachments(imagesOnly: false)
            },
            teach: {
              showComposerActions = false
              teachingRoutine = true
            },
            steer: {
              showComposerActions = false
              workspace.persistDraft(in: threadID)
              let commandID = store.workspaceDraft(threadID)?.pendingCommandID ?? UUID()
              _ = workspace.apply(.steer(threadID: threadID, prompt: draft.text), id: commandID)
            })
        }
        TextField(
          composerPlaceholder,
          text: $draft.text, selection: $selection, axis: .vertical
        )
        .textFieldStyle(.plain).lineLimit(1...10).font(Theme.Typography.body).padding(.vertical, 5)
        .frame(minHeight: 30, alignment: .bottomLeading).foregroundStyle(Theme.Palette.textPrimary)
        .focused($composing)
        .onKeyPress(.upArrow) { moveMention(by: -1, count: offered.count) }
        .onKeyPress(.downArrow) { moveMention(by: 1, count: offered.count) }
        .onKeyPress(.tab) { acceptMention() ? .handled : .ignored }
        .background {
          LocalKeyMonitor(
            paste: composing ? .init(accept: acceptPastedImages, hasImage: pasteboardHasImage) : nil
          ) { event, window in
            composing && composerKey(event, in: window)
          }
        }
        .accessibilityLabel("消息")
        if thread.kind == .direct, let agent = bot {
          HarnessPickerButton(agent: agent, thread: thread, store: store, compact: !draft.text.isEmpty)
        }
        if isBusy {
          Button { _ = workspace.apply(.cancelReply(threadID: threadID)) } label: {
            Image(systemName: "stop.fill").font(.system(size: 11, weight: .semibold))
              .foregroundStyle(Theme.Palette.actionGlyph).frame(width: 30, height: 30)
          }
          .buttonStyle(PressableButtonStyle())
          .background(Theme.Palette.actionFill, in: Circle())
          .help("停止这次回复").accessibilityLabel("停止这次回复")
        }
        Button {
          sendDraft()
        } label: {
          SendGlyph(canSend: canSend)
        }
        .buttonStyle(PressableButtonStyle()).disabled(!canSend)
        .keyboardShortcut(.return, modifiers: .command).accessibilityLabel("发送")
        .help("发送（Return，⇧Return 换行）")
      }
      if queued > 0 {
        Text(queued == 1 ? "1 条消息在排队" : "\(queued) 条消息在排队")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary).padding(.leading, 38)
      }
      if isBusy && thread.kind == .group {
        Text(store.nextRoomResponder[threadID].map { "下一位 · \($0)" } ?? "等待本轮群聊结束")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary).padding(.leading, 38)
      }
      if let attachmentError {
        Label(attachmentError, systemImage: "exclamationmark.circle")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.danger).padding(.leading, 38)
      }
    }
    .padding(6)
    .glassEffect(.regular.tint(Theme.Palette.glassTint), in: shape)
    .background(Theme.Palette.composer, in: shape)
    .overlay { shape.strokeBorder(Theme.Palette.composerRestingBorder, lineWidth: 0.5).allowsHitTesting(false) }
    .shadow(color: Theme.Palette.composerShadow, radius: 8, y: 2)
    .overlay {
      if dropping {
        shape.fill(Theme.Palette.unreadSoft)
          .overlay {
            shape.strokeBorder(Theme.Palette.unread.opacity(0.55),
              style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
          }
          .overlay {
            Label("拖放文件以添加到聊天", systemImage: "arrow.down.doc.fill")
              .font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textPrimary)
              .padding(.horizontal, 12).padding(.vertical, 6)
              .background(Theme.Palette.surfaceRaised, in: Capsule())
              .gHairlineBorder(999)
          }
          .allowsHitTesting(false)
          .transition(.opacity)
      }
    }
    .sheet(isPresented: $teachingRoutine) {
      RoutineEditorSheet(threadID: threadID, store: store, initialPrompt: draft.text)
    }
    .opacity(reduceMotion || appeared ? 1 : 0)
    .scaleEffect(reduceMotion || appeared ? 1 : Theme.Motion.composerScale)
    .gAnimation(Theme.Motion.snappy, value: composing)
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
  }

  @ViewBuilder private func pendingStrip<Item: View>(_ items: [AttachmentStore.Pending], spacing: CGFloat,
    @ViewBuilder item: @escaping (AttachmentStore.Pending) -> Item
  ) -> some View {
    if !items.isEmpty {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: spacing) { ForEach(items, content: item) }
      }
    }
  }

  private func composerKey(_ event: NSEvent, in window: NSWindow) -> Bool {
    let flags = event.modifierFlags
    if event.keyCode == 9,
      flags.intersection([.command, .shift, .control, .option]) == .command {
      return event.isARepeat || acceptPastedImages()
    }
    guard event.keyCode == 36 || event.keyCode == 76,
      flags.intersection([.command, .option]).isEmpty else { return false }
    if hasMarkedText(in: window) { return false }
    if !event.isARepeat {
      if flags.contains(.shift) { insertLineBreak() }
      else if !acceptMention(), canSend { sendDraft() }
    }
    return true
  }

  private func hasMarkedText(in window: NSWindow? = NSApp.keyWindow) -> Bool {
    guard let input = window?.firstResponder as? NSTextInputClient else { return false }
    let markedRange = input.markedRange()
    return input.hasMarkedText() || (markedRange.location != NSNotFound && markedRange.length > 0)
  }

  private func moveMention(by step: Int, count: Int) -> KeyPress.Result {
    guard count > 0, !hasMarkedText() else { return .ignored }
    selectedMention = (min(selectedMention, count - 1) + count + step) % count
    return .handled
  }

  private func acceptMention() -> Bool {
    guard !hasMarkedText(), let target = mentionTarget else { return false }
    let matches = suggestions(for: target.prefix)
    guard !matches.isEmpty else { return false }
    complete(matches[min(selectedMention, matches.count - 1)], replacing: target.range)
    return true
  }

  private func pasteboardImageFiles() -> [URL] {
    let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self],
      options: [.urlReadingFileURLsOnly: true]) as? [URL]
    return urls?.filter(\.lokiIsImageFile) ?? []
  }

  private func pasteboardHasImage() -> Bool {
    !pasteboardImageFiles().isEmpty ||
      (NSPasteboard.general.pasteboardItems ?? []).contains { pastedImagePayload($0) != nil }
  }

  private func acceptPastedImages() -> Bool {
    let files = pasteboardImageFiles()
    if !files.isEmpty {
      addFiles(files)
      return true
    }
    var found = false
    for item in NSPasteboard.general.pasteboardItems ?? [] {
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
    draft.text += "\n"
    selection = TextSelection(insertionPoint: draft.text.endIndex)
  }

  // Work from the draft suffix. AppKit selection indices can trap on CJK text.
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
          guard let name = member.agentID.flatMap({ workspace.agent($0)?.name.lowercased() })
          else { return false }
          return typed.isEmpty || name.hasPrefix(typed)
        }
        .sorted { $0.position < $1.position }
        .map { .member($0, $0.agentID.flatMap(workspace.agent)) }
    }
    let roster = store.workspaceMentionCandidates(excluding: bot?.id)
    let bots = roster.agents
      .filter { typed.isEmpty || $0.name.lowercased().hasPrefix(typed) }
      .map { MentionCandidate.agent($0) }
    let rooms = roster.groups
      .filter { typed.isEmpty || $0.title.lowercased().hasPrefix(typed) }
      .map { MentionCandidate.group($0) }
    return bots + rooms
  }

  private func complete(_ candidate: MentionCandidate, replacing target: Range<String.Index>) {
    guard mentionTarget?.range == target else { return }
    let atEnd = target.upperBound == draft.text.endIndex
    let token: String
    switch candidate {
    case .member(let member, _):
      guard let agentID = member.agentID else { return }
      token = store.workspaceReadableMention(agentID: agentID, inThread: threadID)
    case .agent(let agent):
      token = store.workspaceReadableMention(agentID: agent.id, inThread: threadID)
    case .group(let room):
      token = store.workspaceReadableGroupMention(threadID: room.id)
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
  func pastedPNG() -> Data? {
    guard let tiff = tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else {
      return nil
    }
    return bitmap.representation(using: .png, properties: [:])
  }
}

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

private struct DaySeparator: View {
  let date: Date

  private var label: String {
    let calendar = Calendar.current
    let time = date.formatted(date: .omitted, time: .shortened)
    if calendar.isDateInToday(date) { return "今天 \(time)" }
    if calendar.isDateInYesterday(date) { return "昨天 \(time)" }
    return date.formatted(.dateTime.month(.wide).day().hour().minute())
  }

  var body: some View {
    Text(label).font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textTertiary)
      .frame(maxWidth: .infinity).padding(.vertical, 4)
  }
}

@MainActor enum AttachmentThumbnailCache {
  enum Source: Sendable { case staged(Data), file(URL), video(URL), audio(URL) }
  private static let images: NSCache<NSString, NSImage> = {
    let cache = NSCache<NSString, NSImage>()
    cache.countLimit = 256
    cache.totalCostLimit = 32 * 1024 * 1024
    return cache
  }()
  private static var inFlight: [UUID: Task<CGImage?, Never>] = [:]

  static func cached(_ id: UUID) -> NSImage? { images.object(forKey: id.uuidString as NSString) }

  static func load(_ id: UUID, source: Source) async -> NSImage? {
    if let image = cached(id) { return image }
    let task: Task<CGImage?, Never>
    if let current = inFlight[id] {
      task = current
    } else {
      task = Task.detached(priority: .utility) { await decode(source) }
      inFlight[id] = task
    }
    let decoded = await task.value
    if let image = cached(id) { return image }
    inFlight[id] = nil
    guard let decoded else { return nil }
    let image = NSImage(cgImage: decoded, size: .zero)
    images.setObject(image, forKey: id.uuidString as NSString, cost: decoded.bytesPerRow * decoded.height)
    return image
  }

  private nonisolated static func decode(_ input: Source) async -> CGImage? {
    let source: CGImageSource?
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    switch input {
    case .staged(let data): source = CGImageSourceCreateWithData(data as CFData, options)
    case .file(let url): source = CGImageSourceCreateWithURL(url as CFURL, options)
    case .video(let url):
      let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
      generator.appliesPreferredTrackTransform = true
      generator.maximumSize = CGSize(width: 240, height: 240)
      return try? await generator.image(at: .zero).image
    case .audio(let url):
      let asset = AVURLAsset(url: url)
      guard let metadata = try? await asset.load(.commonMetadata),
        let artwork = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtwork).first,
        let bytes = try? await artwork.load(.dataValue) else { return nil }
      source = CGImageSourceCreateWithData(bytes as CFData, options)
    }
    guard let source else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(source, 0, [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 240,
      kCGImageSourceShouldCacheImmediately: true,
    ] as CFDictionary)
  }
}

struct AttachmentThumbnail<Placeholder: View>: View {
  let id: UUID
  let source: AttachmentThumbnailCache.Source
  let size: CGFloat
  let radius: CGFloat
  @ViewBuilder var placeholder: () -> Placeholder
  @State private var loaded: NSImage?

  var body: some View {
    Group {
      if let image = loaded ?? AttachmentThumbnailCache.cached(id) {
        Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).frame(width: size, height: size)
          .clipShape(RoundedRectangle(cornerRadius: radius))
      } else {
        placeholder()
      }
    }
    .task(id: id) {
      let image = await AttachmentThumbnailCache.load(id, source: source)
      if !Task.isCancelled { loaded = image }
    }
  }
}

private struct PendingImageThumb: View {
  let file: AttachmentStore.Pending
  let remove: () -> Void
  @State private var hovering = false

  var body: some View {
    ZStack(alignment: .topTrailing) {
      AttachmentThumbnail(id: file.id, source: .staged(file.data), size: 72, radius: 12) {
        RoundedRectangle(cornerRadius: 12).fill(Theme.Palette.surface).frame(width: 72, height: 72)
      }
      .gHairlineBorder(12)
      Button(action: remove) {
        Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
          .frame(width: 16, height: 16)
          .background(Color.black.opacity(0.55), in: Circle())
      }
      .buttonStyle(.plain).padding(4).opacity(hovering ? 1 : 0)
      .scaleEffect(hovering ? 1 : 0.8, anchor: .topTrailing)
      .gAnimation(Theme.Motion.snappy, value: hovering)
      .allowsHitTesting(hovering).accessibilityLabel("移除 \(file.filename)").help("移除 \(file.filename)")
    }
    .onHover { hovering = $0 }
  }
}

private struct PendingAttachmentChip: View {
  let file: AttachmentStore.Pending
  let remove: () -> Void

  private var glyph: FeatureGlyph {
    if file.mimeType.hasPrefix("audio/") { return FeatureGlyph(symbol: "waveform", color: .violet, size: 18) }
    if file.mimeType.hasPrefix("video/") { return FeatureGlyph(symbol: "film.fill", color: .violet, size: 18) }
    if file.mimeType == "application/pdf" {
      return FeatureGlyph(symbol: "doc.richtext.fill", color: .coral, size: 18)
    }
    return FeatureGlyph(symbol: "doc.fill", color: .sky, size: 18)
  }

  var body: some View {
    HStack(spacing: 5) {
      glyph
      Text(file.filename).font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
      Button(action: remove) {
        Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
          .foregroundStyle(Theme.Palette.textTertiary)
      }
      .buttonStyle(PressableButtonStyle()).help("移除 \(file.filename)")
    }
    .padding(.horizontal, 8).padding(.vertical, 4).gSurface(Theme.Metrics.radiusChip)
    .gHairlineBorder(Theme.Metrics.radiusChip)
  }
}

private struct MentionSuggestions: View {
  let candidates: [MentionCandidate]
  let agents: [WorkspaceAgent]
  let selected: Int
  let highlight: (Int) -> Void
  let pick: (MentionCandidate) -> Void

  private var rowShape: RoundedRectangle {
    RoundedRectangle(cornerRadius: 8, style: .continuous)
  }

  private var list: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(candidates.enumerated(), id: \.element.id) { index, candidate in
        Button {
          pick(candidate)
        } label: {
          HStack(spacing: 10) {
            if let members = candidate.groupMembers {
              RoomMark(members: members, agents: agents, size: 22)
            } else if let style = candidate.avatarStyle {
              AvatarView(style: style, size: 22)
            } else {
              Image(systemName: "person.3").font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.Palette.textSecondary).frame(width: 22, height: 22)
                .background(Theme.Palette.surface.opacity(0.8), in: Circle())
            }
            HStack(spacing: 6) {
              Text(candidate.title).font(.system(size: 14, weight: .regular))
                .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
              if let detail = candidate.kindDetail {
                Text(detail).font(.system(size: 12, weight: .regular))
                  .foregroundStyle(Theme.Palette.textTertiary).lineLimit(1)
              }
            }
            Spacer(minLength: 8)
            Text(candidate.kindLabel).font(.system(size: 12, weight: .regular))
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
        .onHover { if $0 { highlight(index) } }
        .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: index == selected)
        .accessibilityAddTraits(index == selected ? .isSelected : [])
        .accessibilityLabel("\(candidate.title)，\(candidate.kindLabel)")
      }
    }
  }

  var body: some View {
    Group {
      if candidates.count > 8 {
        ScrollView(.vertical, showsIndicators: false) { list }
        .frame(maxHeight: 288)
      } else {
        list
      }
    }
    .padding(.horizontal, 4).padding(.top, 4).padding(.bottom, 4)
    .frame(width: candidates.contains { $0.kindDetail != nil } ? 280 : 220, alignment: .leading)
    .popoverPlate()
  }
}

struct QuotedMessageBlock: View {
  let text: String
  let sender: String

  var body: some View {
    HStack(alignment: .top, spacing: 8) {
      Rectangle().fill(Theme.Palette.hairlineStrong).frame(width: 2)
      VStack(alignment: .leading, spacing: 2) {
        Text(sender).font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textTertiary)
        Text(text.replacingOccurrences(of: "\n", with: " ")).font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary).lineLimit(2)
      }
    }
    .padding(.vertical, 2).padding(.horizontal, 6)
  }
}

struct AttachmentStrip: View {
  let attachments: [WorkspaceAttachment]
  var trailing = false

  var body: some View {
    HStack(spacing: 8) {
      if trailing { Spacer(minLength: 0) }
      ForEach(attachments) { attachment in
        if attachment.isImage {
          AttachmentThumbnail(id: attachment.id, source: .file(attachment.url), size: 108, radius: 10) {
            AttachmentCard(attachment: attachment)
          }
          .help(attachment.filename)
        } else {
          AttachmentCard(attachment: attachment)
        }
      }
    }
  }
}

private struct AttachmentCard: View {
  let attachment: WorkspaceAttachment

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
    .padding(.horizontal, 10).padding(.vertical, 8).frame(width: 232, alignment: .leading)
    .background(
      Theme.Palette.surfaceRaised,
      in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard))
    .gHairlineBorder(Theme.Metrics.radiusCard).help(attachment.url.path)
  }
}

private struct MessageView: View {
  let message: WorkspaceMessage
  let agentName: String
  let showSpeakerIdentity: Bool
  let avatar: AvatarStyle?
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
  let activity: LiveActivity?
  let retry: (() -> Void)?
  let isHighlighted: Bool
  let jumpTo: (UUID) -> Void
  let reply: (() -> Void)?
  let recallQueued: (() -> Void)?
  let openArtifact: (ConversationArtifact) -> Void
  let react: (String) -> Void

  @State private var hovering = false
  @State private var showingActions = false
  @State private var bubbleWidth: CGFloat = 0

  private var isUser: Bool { message.role == .user }
  private var stage: RunStage? { activity?.stage }
  private var cleanWorkerReplyText: String {
    let text = message.displayReplyText
    return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? "忙完了，没什么可写的。" : text
  }
  private var copyText: String {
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
        VStack(alignment: .trailing, spacing: 4) {
          if let quoted = message.quotedMessage { quoteJump(quoted) }
          if !message.attachments.isEmpty {
            AttachmentStrip(attachments: message.orderedAttachments, trailing: true)
          }
          if !message.text.isEmpty {
            let parts = QuotedText.splitLeadingQuote(message.text)
            VStack(alignment: .leading, spacing: 7) {
              if let quote = parts.quote {
                HStack(alignment: .top, spacing: 6) {
                  RoundedRectangle(cornerRadius: 1)
                    .fill(Theme.Palette.onBubble.opacity(0.45)).frame(width: 2)
                  Text(quote).font(Theme.Typography.meta)
                    .lineSpacing(3).foregroundStyle(Theme.Palette.onBubble.opacity(0.84)).lineLimit(4)
                    .textSelection(.enabled)
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(
                  Theme.Palette.onBubble.opacity(0.12),
                  in: RoundedRectangle(cornerRadius: 8))
              }
              if !parts.body.isEmpty {
                Text(parts.body).font(Theme.Typography.body)
                  .lineSpacing(Theme.Typography.bodyLineSpacing).foregroundStyle(Theme.Palette.onBubble)
                  .textSelection(.enabled)
              }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(Theme.Palette.bubbleUser, in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusBubble))
            .measureBubble()
            .frame(maxWidth: Theme.Metrics.bubbleMax, alignment: .trailing)
          }
          if showSpeakerIdentity { announcedTimestamp }
          if let recallQueued {
            HStack(spacing: 8) {
              Label("已排队", systemImage: "clock").foregroundStyle(Theme.Palette.textSecondary)
              Button("收回成草稿", action: recallQueued).buttonStyle(.borderless)
            }
            .font(Theme.Typography.meta)
          }
        }
      } else {
        let running = message.run?.status == .running
        let separateWorkerBody = message.isWorkerTask
        // Keep trace-only stretches in chronological order with spoken bubbles.
        let turns = separateWorkerBody ? [] : message.liveBubbles
        let lastSpokenID = turns.last(where: { $0.text.contains { !$0.isWhitespace } })?.id
        let hasSpoken = lastSpokenID != nil || (separateWorkerBody &&
          (message.run?.status == .completed || message.text.contains { !$0.isWhitespace }))
        VStack(alignment: .leading, spacing: 4) {
          if message.isProactive {
            Text("自己说的").font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textSecondary)
              .padding(.horizontal, 7).padding(.vertical, 2).gSurface(999)
              .help("\(agentName) 自己找话开口的，不是你点的。")
          }
          if message.isWorkerTask, let quoted = message.quotedMessage { quoteJump(quoted) }
          if message.isWorkerTask {
            if message.run?.status == .failed, let error = message.run?.errorMessage {
              Text(error).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
                .textSelection(.enabled).padding(.horizontal, 12).padding(.vertical, 9)
                .gSurface(Theme.Metrics.radiusBlock).gHairlineBorder(Theme.Metrics.radiusBlock)
            }
            let text = message.run?.status == .completed ? cleanWorkerReplyText : message.text
            if text.contains(where: { !$0.isWhitespace }) {
              ReplyMarkdownView(source: text, isStreaming: false).assistantBubble()
            }
          } else {
            if let error = message.run?.errorMessage {
              Text(error).font(Theme.Typography.meta)
                .foregroundStyle(Theme.Palette.textSecondary).textSelection(.enabled)
            }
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
                    let streaming = running && bubble.id == lastSpokenID
                    ReplyMarkdownView(source: bubble.text, isStreaming: streaming)
                      .assistantBubble()
                  } else if running && !hasSpoken && bubble.id == turns.last?.id {
                    PendingReplyStatus()
                      .assistantBubble()
                  }
                }
              }
            } else if running {
              PendingReplyStatus()
                .assistantBubble()
            }
          }
          if hasSpoken && showSpeakerIdentity {
            speakerFooter(running: running)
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
          if (message.isWorkerTask || (message.run != nil && message.run?.status != .completed))
            && (!running || !hasSpoken || !showSpeakerIdentity) {
            HStack(spacing: 8) {
              if running, !hasSpoken, !separateWorkerBody, let activity,
                activity.stage == .starting || activity.stage == .thinking {
                ElapsedLabel(startedAt: activity.startedAt, size: 10.5, minimumSeconds: 4)
              } else {
                statusCaption
              }
              if message.isWorkerTask, message.run?.status == .failed, let retry {
                Button("重试", action: retry).buttonStyle(.borderless).font(Theme.Typography.meta)
              }
            }
            .frame(minHeight: hasSpoken && showSpeakerIdentity ? 0 : 18)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      if let reaction = message.reaction {
        Button(reaction) { react(reaction) }
          .buttonStyle(QuietChipStyle()).help("移除回应").accessibilityLabel("移除 \(reaction) 回应")
      }
      if voiceOver { actions }
    }
    .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    .overlay {
      if isHighlighted {
        RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard, style: .continuous)
          .fill(Theme.Palette.selection)
          .overlay {
            RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard, style: .continuous)
              .strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1)
          }
          .allowsHitTesting(false).accessibilityHidden(true)
          .transition(.opacity)
      }
    }
    .onPreferenceChange(BubbleWidth.self) { bubbleWidth = $0 }
    // Include the transcript gutter in the hover and hit-test region.
    .padding(.horizontal, Theme.Metrics.gutter)
    .overlay {
      if !voiceOver && (hovering || showingActions) { hoverActions }
    }
    .gAnimation(Theme.Motion.ease(isHighlighted ? 0.20 : 0.45), value: isHighlighted)
    .contentShape(Rectangle())
    .onHover { hovering = $0 }
  }

  private func quoteJump(_ quoted: WorkspaceQuotedMessage) -> some View {
    Button { jumpTo(quoted.id) } label: {
      HStack(spacing: 4) {
        QuotedMessageBlock(text: quoted.quotePreviewText,
          sender: quoted.senderName ?? (isUser && quoted.isWorkerTask ? "后台任务" : "你"))
        if !isUser {
          Image(systemName: "arrow.up.left").font(Theme.Typography.micro)
            .foregroundStyle(Theme.Palette.textSecondary)
        }
      }.contentShape(Rectangle())
    }.buttonStyle(.plain).help(isUser ? "跳到引用消息" : "跳到你的消息")
  }

  private var timestamp: some View {
    Text(message.createdAt.formatted(date: .omitted, time: .shortened))
      .font(Theme.Typography.micro).monospacedDigit().foregroundStyle(Theme.Palette.textTertiary)
  }

  private var announcedTimestamp: some View {
    timestamp.accessibilityLabel("发送于 \(message.createdAt.formatted(date: .abbreviated, time: .shortened))")
  }

  private func speakerFooter(running: Bool) -> some View {
    HStack(alignment: .center, spacing: 8) {
      if showSpeakerIdentity, let avatar {
        AvatarView(style: avatar, size: Theme.Metrics.avatar)
      }
      HStack(spacing: 6) {
        if showSpeakerIdentity {
          Text(agentName).font(Theme.Typography.byline).foregroundStyle(Theme.Palette.textSecondary)
        }
        if message.run?.isDemo == true {
          Text("静态示例").font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textTertiary)
        }
        if running, let activity {
          LiveStatusLine(activity: activity)
        } else {
          announcedTimestamp
        }
      }
    }
    .frame(minHeight: 18)
  }

  private var actions: some View {
    MessageActions(
      message: message,
      showTime: !showSpeakerIdentity,
      retry: message.isWorkerTask && message.run?.status == .failed ? nil : retry,
      reply: reply,
      copyText: copyText,
      react: message.run?.status == .running ? nil : react
    )
  }

  private var hoverActions: some View {
    GeometryReader { proxy in
      let alignment: Alignment = isUser ? .bottomLeading : .bottomTrailing
      let gutter = Theme.Metrics.gutter
      let remaining = proxy.size.width - 2 * gutter - bubbleWidth - 4
      let hasFooter = message.isWorkerTask || message.reaction != nil || !message.attachments.isEmpty
        || message.run?.status == .failed || message.run?.status == .unavailable
      let space = showingActions || hasFooter || bubbleWidth == 0 ? 0 : max(0, remaining)
      ViewThatFits(in: .horizontal) {
        actions.fixedSize().padding(isUser ? .leading : .trailing, gutter)
        Button {
          showingActions = true
        } label: {
          Image(systemName: "ellipsis").font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.Palette.textSecondary)
            .frame(width: gutter, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(QuietHoverStyle(radius: 6))
        .accessibilityLabel("消息操作").help("消息操作")
        .popover(isPresented: $showingActions) { actions.padding(4) }
      }
      .frame(width: gutter + space, alignment: alignment)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
    }
  }

  private func caption(prefix: String) -> String {
    guard let run = message.run else { return prefix }
    return run.duration < 0.5 ? prefix : "\(prefix) · \(formatElapsed(run.duration))"
  }

  @ViewBuilder private var statusCaption: some View {
    if message.dispatchedTask != nil, message.run == nil {
      Text("开始").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
    } else if let run = message.run, !run.isDemo {
      switch run.status {
      case .running:
        if message.dispatchedTask != nil {
          HStack(spacing: 5) {
            Image(systemName: "gearshape.2").font(.system(size: 9))
              .foregroundStyle(Theme.Palette.textTertiary)
            Text(activity?.stage == .waitingForBackgroundCommand
              ? "等后台命令" : "还在忙")
              .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
            if let activity { ElapsedLabel(startedAt: activity.startedAt, size: 10.5) }
          }
        } else if let activity {
          LiveStatusLine(activity: activity)
        } else {
          EmptyView()
        }
      case .completed:
        if message.isWorkerTask {
          Text(caption(prefix: "忙完了"))
            .font(Theme.Typography.meta).monospacedDigit().foregroundStyle(Theme.Palette.textSecondary)
        }
      case .failed:
        Text(message.dispatchedTask == nil ? "失败" : "后台任务失败")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.danger)
          .contentTransition(.opacity)
      case .cancelled:
        let interrupted = run.errorMessage.map {
          $0.hasPrefix("Loki 在此轮运行期间关闭") || $0.hasPrefix("Iori 在此轮运行期间关闭")
            || $0.hasPrefix("Interrupted when Iori closed.") || $0.hasPrefix("Interrupted when Grollia closed.")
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
}

private struct BubbleWidth: PreferenceKey {
  static let defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
    value = max(value, nextValue())
  }
}

private extension View {
  func measureBubble() -> some View {
    background {
      GeometryReader { proxy in
        Color.clear.preference(key: BubbleWidth.self, value: proxy.size.width)
      }
    }
  }

  func assistantBubble() -> some View {
    replyBubble().measureBubble()
  }
}

private struct ComposerActionsMenu: View {
  let canTeach: Bool
  let canSteer: Bool
  let canPaste: Bool
  let paste: () -> Void
  let chooseImages: () -> Void
  let chooseFiles: () -> Void
  let teach: () -> Void
  let steer: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text("添加到消息").font(Theme.Typography.metaMedium)
        .foregroundStyle(Theme.Palette.textTertiary).accessibilityAddTraits(.isHeader)
        .padding(.horizontal, 8).padding(.vertical, 4)
      row("添加图片", symbol: "photo", action: chooseImages)
      row("添加文件", symbol: "paperclip", action: chooseFiles)
      row("粘贴图片", symbol: "clipboard", shortcut: "⌘V", action: paste).disabled(!canPaste)
      if canTeach || canSteer { Hairline().padding(.vertical, 3) }
      if canTeach { row("添加常用任务", symbol: "record.circle", action: teach) }
      if canSteer { row("补充到当前回复", symbol: "arrow.turn.down.right", action: steer) }
    }
    .padding(8).frame(width: 260)
  }

  private func row(_ title: String, symbol: String, shortcut: String? = nil, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 9) {
        Image(systemName: symbol).frame(width: 18).foregroundStyle(Theme.Palette.textSecondary)
          .accessibilityHidden(true)
        Text(title)
        Spacer(minLength: 8)
        if let shortcut {
          Text(shortcut).font(Theme.Typography.micro.monospaced()).foregroundStyle(Theme.Palette.textTertiary)
        }
      }
      .font(Theme.Typography.metaMedium).padding(.horizontal, 8).padding(.vertical, 7)
    }
    .buttonStyle(QuietHoverStyle(radius: 7))
  }
}

private struct SendGlyph: View {
  let canSend: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold))
      .symbolEffect(.bounce, value: canSend)
      .symbolEffectsRemoved(reduceMotion || !canSend)
      .foregroundStyle(canSend ? Theme.Palette.actionGlyph : Theme.Palette.textTertiary)
      .frame(width: 30, height: 30)
      .background(canSend ? Theme.Palette.actionFill : Theme.Palette.composerControl, in: Circle()).contentShape(Circle())
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: canSend)
  }
}

private struct LiveWorkersCapsule: View {
  let workers: [WorkspaceMessage]
  let threadID: UUID
  let store: SessionStore
  let requestedWorkerID: UUID?
  @State private var expanded = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @AccessibilityFocusState private var focusedPermission: UUID?

  private var permissionWorkers: [WorkspaceMessage] {
    let pending = workers.filter { store.workspaceWorkerPermission(for: $0.id) != nil }
    guard let requestedWorkerID,
      let requested = pending.first(where: { $0.id == requestedWorkerID }) else { return pending }
    return [requested] + pending.filter { $0.id != requestedWorkerID }
  }
  private var runningWorkers: [WorkspaceMessage] {
    workers.filter { store.workspaceWorkerPermission(for: $0.id) == nil }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(permissionWorkers) { worker in
        if let request = store.workspaceWorkerPermission(for: worker.id) {
          PermissionRequestCard(
            request: request, compact: true, stopLabel: "停止",
            answer: { store.workspaceAnswerWorkerPermission(request, for: worker.id, approve: $0) },
            stop: { _ = store.workspaceClient.apply(.stopWorker(messageID: worker.id)) }
          ) {
            Label {
              Text("后台任务需要批准").font(Theme.Typography.metaMedium)
                .foregroundStyle(Theme.Palette.textPrimary)
                .accessibilityFocused($focusedPermission, equals: worker.id)
            } icon: {
              Image(systemName: "hand.raised.fill").font(.system(size: 10)).foregroundStyle(Theme.Palette.warning)
            }.labelStyle(.titleAndIcon)
            Text(store.workspaceOriginPrompt(for: worker.id, in: threadID))
              .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
          }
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
          progressHeader(runningWorkers)
        }
        .gHairlineBorder(16)
        .glassEffect(.regular.tint(Theme.Palette.glassTint), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Theme.Palette.composerShadow, radius: 6, y: 1)
      }
    }
    .frame(maxWidth: Theme.Metrics.composerWidth - 28, alignment: .leading).frame(maxWidth: .infinity)
    .padding(.top, 6)
    .onChange(of: requestedWorkerID, initial: true) { _, id in focusedPermission = id }
  }

  private var workerProgress: some View {
    let workers = runningWorkers
    let multiple = workers.count > 1
    return VStack(alignment: .leading, spacing: 10) {
      ForEach(workers) { worker in
        let activity = store.workspaceActivity(forMessage: worker.id)
        let trace = worker.liveTraceRows
        VStack(alignment: .leading, spacing: 6) {
          if multiple {
            HStack(spacing: 6) {
              progressLabel(store.workspaceOriginPrompt(for: worker.id, in: threadID), worker: worker)
              stopButton(worker)
            }
          }
          if trace.isEmpty {
            Text("开始…").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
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

  private func progressHeader(_ workers: [WorkspaceMessage]) -> some View {
    let worker = workers.count == 1 ? workers.first : nil
    return HStack(spacing: 8) {
      Button { withAnimation(reduceMotion ? nil : Theme.Motion.snappy) { expanded.toggle() } } label: {
        HStack(spacing: 7) {
          if workers.contains(where: { $0.run?.status == .running }) {
            BreathingDot()
          } else if worker != nil {
            Image(systemName: "clock").font(.system(size: 10)).foregroundStyle(Theme.Palette.textTertiary)
          }
          progressLabel(worker.map { store.workspaceOriginPrompt(for: $0.id, in: threadID) }
            ?? "\(workers.count) 个后台任务进行中", worker: worker, count: workers.count)
          Image(systemName: expanded ? "chevron.down" : "chevron.up")
            .font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Theme.Palette.textTertiary)
        }.contentShape(Rectangle())
      }.buttonStyle(.plain).help(expanded ? "收起进度" : "展开进度")
      if let worker { stopButton(worker) }
    }
    .padding(.horizontal, 12).padding(.vertical, 7)
  }

  @ViewBuilder private func progressLabel(_ title: String, worker: WorkspaceMessage?, count: Int = 1) -> some View {
    Text(title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
      .contentTransition(.numericText())
      .gAnimation(Theme.Motion.snappy, value: count)
    Spacer(minLength: 4)
    if let worker {
      if let activity = store.workspaceActivity(forMessage: worker.id) {
        let stage = activity.stage == .waitingForBackgroundCommand ? "等待命令" : activity.stage.label
        let steps = worker.run?.steps.count ?? 0
        Text(steps > 1 ? "\(stage) · \(steps) 步" : stage)
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
          .contentTransition(.numericText())
          .gAnimation(Theme.Motion.snappy, value: steps)
        ElapsedLabel(startedAt: activity.startedAt, size: 10.5)
      } else if worker.run == nil {
        Text("开始").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      }
    }
  }

  private func stopButton(_ worker: WorkspaceMessage) -> some View {
    Button("停止") { _ = store.workspaceClient.apply(.stopWorker(messageID: worker.id)) }.buttonStyle(.borderless)
      .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
  }
}

// Constrain measurement without forcing short progress panels to fill the height budget.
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

extension URL {
  fileprivate var lokiIsImageFile: Bool {
    UTType(filenameExtension: pathExtension)?.conforms(to: .image) == true
  }
}
