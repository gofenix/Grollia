import AppKit
import AVFoundation
import LokiCore
import ImageIO
import Observation
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

struct ConversationView: View {
  let threadID: UUID
  let store: SessionStore
  var searchJump: SearchMessageJump? = nil
  var leadingClearance: CGFloat = 0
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
  private var orderedMessages: [WorkspaceMessage] {
    let list = messages
    guard list.count > 1 else { return list }
    var previous = list[0].sequence
    for message in list.dropFirst() {
      if message.sequence < previous { return list.sorted { $0.sequence < $1.sequence } }
      previous = message.sequence
    }
    return list
  }
  @State private var showMembers = false
  @AppStorage("loki.rightInspectorOpen") private var showDetails = true
  @AppStorage("loki.rightInspectorWidth") private var savedDetailsWidth = 288.0
  @State private var inspectorTab = T3InspectorTab.overview
  @State private var previewedArtifact: ConversationArtifact?
  @State private var previewedFile: LocalFilePreviewItem?
  @State private var previewedImage: ImageLightboxItem?
  @State private var follow = true
  @State private var scrollToBottomNonce = 0
  @State private var seenFinishedWorkerIDs: Set<UUID> = []
  @State private var readReplySequence = -1
  @State private var unreadDividerSequence: Int?
  @State private var transcriptJump: TranscriptJump?
  @State private var highlightedMessageID: UUID?
  @State private var requestedWorkerID: UUID?
  @State private var actionError: String?
  @State private var highlightTask: Task<Void, Never>?
  @State private var scrolled = false
  @State private var composerDockHeight: CGFloat = 0
  @State private var quote: QuoteSelection?
  @State private var composerFocused = false
  @State private var openModelPicker = false
  @State private var openEffortPicker = false
  @State private var teachingRoutine = false
  @State private var routineInitialPrompt = ""
  @State private var configuringComputer = false
  @State private var personalAgentTab: PersonalAgentSettingsTab?
  @State private var gitSnapshot = GitWorkspaceSnapshot.nonRepo(directory: "")
  @State private var gitRefreshNonce = 0
  @State private var pendingGitRefresh: Task<Void, Never>?

  private var runningMessageIDs: Set<UUID> {
    Set(messages.compactMap { $0.run?.status == .running ? $0.id : nil })
  }
  @State private var computerCheckStatus: (label: String, tone: StatusTone) = ("就绪", .ready)
  @State private var fileIndex = WorkspaceFileIndex()
  @State private var editorController = T3ComposerEditorController()
  @State private var voiceController = T3VoiceDictationController()
  @State private var derivedCache = TranscriptDerivedCache()
  @State private var rowActions = MessageRowActionSink()

  private var bot: WorkspaceAgent? { workspace.bot(of: thread) }
  private var composerDraft: ComposerDraftContent { workspace.composerDraft(in: threadID) }

  private func byline(for message: WorkspaceMessage, in thread: WorkspaceThread, bot: WorkspaceAgent?) -> String {
    guard let sender = message.senderName, !sender.isEmpty else {
      return bot?.name ?? "Bot"
    }
    guard thread.kind == .group else { return sender }
    guard let runtime = message.senderRuntime, !runtime.isEmpty else { return sender }
    return "\(sender) · \(runtime)"
  }

  private func scrollToBottom() {
    // Enabling `follow` already snaps the table to the bottom. Bumping the nonce as well
    // would schedule a second back-to-back scroll/layout pass.
    if follow {
      scrollToBottomNonce &+= 1
    } else {
      follow = true
    }
  }

  private func followLatestAfterSend() {
    unreadDividerSequence = nil
    // Appending a row keeps an already-following transcript pinned.
    if !follow { follow = true }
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
    for message: WorkspaceMessage, at index: Int, prompt: String?, newest: UUID?, busy: Bool
  ) -> (() -> Void)? {
    guard message.role == .assistant, !thread.archived else { return nil }
    if message.isWorkerTask {
      guard message.run != nil, message.run?.status != .running,
        store.workspaceCanRetryWorker(message.id) else { return nil }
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
      let prompt,
      !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    return {
      follow = true
      _ = workspace.apply(.send(threadID: threadID, prompt: prompt, attachments: [], replyTo: nil, preservingDraft: true))
    }
  }

  var body: some View {
    ConversationColumnSplit(
      showDetails: showDetails,
      savedDetailsWidth: $savedDetailsWidth,
      chat: chatColumn,
      inspector: { inspectorHost }
    )
    .background(Theme.Palette.canvas)
    .onChange(of: searchJump, initial: true) { _, request in
      guard let request else { return }
      if store.workspaceActiveWorkerIDs(in: threadID).contains(request.messageID) {
        requestedWorkerID = request.messageID
      } else {
        requestedWorkerID = nil
        jumpTo(request.messageID)
      }
    }
    .onChange(of: runningMessageIDs) { previous, current in
      let ended = previous.subtracting(current)
      guard !ended.isEmpty, messages.contains(where: { message in
        guard ended.contains(message.id), let run = message.run,
          [.completed, .failed, .cancelled].contains(run.status) else { return false }
        return run.steps.contains { ToolActivity.classify(name: $0.name, summary: $0.summary).mayMutate }
      }) else { return }
      pendingGitRefresh?.cancel()
      pendingGitRefresh = Task {
        try? await Task.sleep(for: .milliseconds(1500))
        guard !Task.isCancelled else { return }
        gitRefreshNonce &+= 1
      }
    }
    .onDisappear { pendingGitRefresh?.cancel() }
    .task(id: gitPollKey) {
      pendingGitRefresh?.cancel()
      let directory = thread.workingDirectory
      guard !directory.isEmpty else {
        gitSnapshot = .nonRepo(directory: "")
        return
      }
      let snapshot = await GitWorkspaceInspector.inspect(directory: directory)
      guard !Task.isCancelled else { return }
      gitSnapshot = snapshot
    }
    .task(id: inspectorStatusKey) {
      let key = inspectorStatusKey
      let result = await Task.detached(priority: .utility) { () -> (String, StatusTone) in
        var isDirectory: ObjCBool = false
        if !key.directory.hasPrefix("/")
          || !FileManager.default.fileExists(atPath: key.directory, isDirectory: &isDirectory)
          || !isDirectory.boolValue
        {
          return ("目录不可用", .danger)
        }
        if key.runtimes.isEmpty { return ("无成员", .danger) }
        if Set(key.runtimes).contains(where: { $0 != .local && RuntimeDiscovery.find($0, override: key.binary) == nil }) {
          return ("缺少 CLI", .danger)
        }
        if key.runtimes.contains(where: { !RuntimeCapabilities.isVerified($0) }) {
          return ("未验证", .warning)
        }
        return ("就绪", .ready)
      }.value
      guard !Task.isCancelled else { return }
      computerCheckStatus = result
    }
    .sheet(isPresented: $showMembers) { RoomMembersEditor(threadID: threadID, store: store) }
    .sheet(isPresented: $teachingRoutine) {
      RoutineEditorSheet(threadID: threadID, store: store, initialPrompt: routineInitialPrompt)
    }
    .sheet(isPresented: $configuringComputer, onDismiss: { gitRefreshNonce &+= 1 }) {
      ConversationAdvancedSettings(thread: thread, store: store)
    }
    .sheet(item: $personalAgentTab) { initialTab in
      if let bot {
        PersonalAgentSettingsSheet(
          agentID: bot.id, threadID: threadID, store: store, initialTab: initialTab)
      }
    }
    .sheet(item: $previewedArtifact) { artifact in
      if let directory = store.artifactStore?.directory(for: artifact) {
        ArtifactPreview(item: artifact, directory: directory)
      }
    }
    .sheet(item: $previewedFile) { item in
      LocalFilePreviewSheet(target: item.target, workspaceRoot: thread.workingDirectory)
    }
    .sheet(item: $previewedImage) { ImageLightboxSheet(item: $0) }
    .alert("未完成操作", isPresented: Binding(get: { actionError != nil },
      set: { if !$0 { actionError = nil } })) {
      Button("好") { actionError = nil }
    } message: {
      Text(actionError ?? "")
    }
    .onDisappear {
      voiceController.cancel()
      let draft = composerDraft
      if draft.text != thread.draft || !draft.attachments.isEmpty || draft.replyToID != nil {
        workspace.syncDraft(in: threadID)
      }
      workspace.unwatch(threadID)
    }
  }

  private struct InspectorStatusKey: Equatable {
    let directory: String
    let binary: String
    let runtimes: [RuntimeKind]
  }

  private var inspectorStatusKey: InspectorStatusKey {
    let runtimes = bot.map { [$0.runtime] }
      ?? thread.members.sorted { $0.position < $1.position }.compactMap { $0.agentID.flatMap { workspace.agent($0)?.runtime } }
    return InspectorStatusKey(directory: thread.workingDirectory, binary: thread.binaryPath, runtimes: runtimes)
  }

  private var gitPollKey: String {
    "\(threadID.uuidString)|\(thread.workingDirectory)|\(gitRefreshNonce)"
  }

  private var inspectorHost: some View {
    let workerIDs = Set(store.workspaceActiveWorkerIDs(in: threadID))
    let isBusy = store.workspaceIsBusy(threadID)
    let activeWorkers = messages.filter { workerIDs.contains($0.id) }.map { worker in
      let activity = store.workspaceActivity(forMessage: worker.id)
      return T3InspectorWorkerItem(
        id: worker.id,
        title: store.workspaceOriginPrompt(for: worker.id, in: threadID),
        statusLabel: worker.run == nil ? "排队中" : (activity?.stage.label ?? "进行中"),
        startedAt: activity?.startedAt,
        isRunning: worker.run?.status == .running,
        canStop: store.workspaceCanStopWorker(worker.id))
    }
    let pastWorkers = orderedMessages.reversed()
      .filter { $0.isWorkerTask && !workerIDs.contains($0.id) && ($0.run?.status == .completed || $0.run?.status == .failed || $0.run?.status == .cancelled) }
      .prefix(12)
      .map { worker in
        let status: String = switch worker.run?.status {
        case .completed: "已完成"
        case .failed: "失败"
        case .cancelled: "已停止"
        default: "已结束"
        }
        return T3InspectorWorkerItem(
          id: worker.id,
          title: store.workspaceOriginPrompt(for: worker.id, in: threadID),
          statusLabel: status,
          startedAt: nil,
          isRunning: false,
          canStop: false)
      }
    let working = isBusy || !activeWorkers.isEmpty
    let status: (label: String, tone: StatusTone) = {
      if thread.archived { return ("已归档", .idle) }
      if working { return ("工作中", .warning) }
      return computerCheckStatus
    }()
    let modelSummary: String = {
      if let bot {
        let model = bot.model.isEmpty ? "CLI 默认" : bot.model
        return "\(bot.runtime.chooserLabel) · \(model)"
      }
      return "\(thread.members.count) 位成员"
    }()
    let usage = store.workspaceContextUsage(for: threadID).map { value in
      T3InspectorContextUsage(
        usedTokens: value.usedTokens,
        maxTokens: value.maxTokens,
        inputTokens: value.inputTokens,
        cachedInputTokens: value.cachedInputTokens,
        outputTokens: value.outputTokens,
        isEstimated: value.isEstimated,
        summaryText: value.formattedSummary,
        fraction: value.usedPercentage.map { $0 / 100 })
    }
    let gitInfo = T3InspectorGitInfo(
      isGitRepo: gitSnapshot.isGitRepo,
      branch: gitSnapshot.branch,
      upstream: gitSnapshot.upstream,
      addedLines: gitSnapshot.addedLines,
      deletedLines: gitSnapshot.deletedLines,
      changedFiles: gitSnapshot.changedFiles.map {
        T3InspectorGitChangedFile(path: $0.path, status: $0.status, added: $0.added, deleted: $0.deleted)
      },
      localBranches: gitSnapshot.localBranches)
    let members = thread.members.sorted { $0.position < $1.position }.compactMap { $0.agentID.flatMap(workspace.agent) }
    return ConversationInspectorHost(
      threadID: threadID,
      store: store,
      tabValue: inspectorTab,
      inspectorTab: $inspectorTab,
      isGroup: thread.kind == .group,
      runtime: bot?.runtime,
      modelSummary: modelSummary,
      harnessStatusLabel: status.label,
      statusTone: status.tone,
      workingDirectory: thread.workingDirectory,
      savedTasks: thread.savedTasks,
      gitInfo: gitInfo,
      activeWorkers: activeWorkers,
      pastWorkers: Array(pastWorkers),
      groupMembers: members,
      contextUsage: usage,
      onClose: { showDetails = false },
      jumpTo: jumpTo,
      openArtifact: { previewedArtifact = $0 },
      editMembers: { showMembers = true },
      onOpenComputerSettings: { configuringComputer = true },
      onChooseWorkdir: chooseWorkingDirectory,
      onAddRoutine: {
        routineInitialPrompt = composerDraft.text
        teachingRoutine = true
      },
      onSwitchBranch: switchGitBranch,
      onRefreshGit: { gitRefreshNonce &+= 1 },
      onStopWorker: { workerID in _ = workspace.apply(.stopWorker(messageID: workerID)) },
      onRunRoutine: { taskID in _ = workspace.apply(.runTask(threadID: threadID, taskID: taskID)) },
      onToggleRoutinePause: { taskID, paused in
        _ = workspace.apply(.pauseTask(threadID: threadID, taskID: taskID, paused: paused))
      },
      onOpenPersonalAgent: { if bot != nil { personalAgentTab = .subscriptions } },
      onOpenSettingsTab: { inspectorTab = .settings }
    )
    .equatable()
  }

  private func chooseWorkingDirectory() {
    guard !thread.archived else { return }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.message = "选择工作目录"
    if !thread.workingDirectory.isEmpty {
      panel.directoryURL = URL(fileURLWithPath: (thread.workingDirectory as NSString).expandingTildeInPath, isDirectory: true)
    }
    guard panel.runModal() == .OK, let url = panel.url else { return }
    let result = workspace.apply(.updateThreadComputer(
      threadID: threadID, workingDirectory: url.path, binaryPath: nil))
    if result.succeeded {
      Task { await fileIndex.invalidate() }
      gitRefreshNonce &+= 1
    } else {
      actionError = result.errorMessage ?? store.errorMessage ?? "无法更新工作目录。"
      store.errorMessage = nil
    }
  }

  private func switchGitBranch(_ branch: String) {
    let dir = thread.workingDirectory
    guard !dir.isEmpty else { return }
    Task {
      do {
        try await GitWorkspaceInspector.switchBranch(branch, in: dir)
        await fileIndex.invalidate(directory: dir)
        gitRefreshNonce &+= 1
      } catch {
        actionError = error.localizedDescription
      }
    }
  }

  private func toggleInspector(_ tab: T3InspectorTab) {
    showDetails = !showDetails || inspectorTab != tab
    inspectorTab = tab
  }

  private var chatColumn: some View {
    VStack(spacing: 0) {
      ConversationChatHeader(
        store: store, threadID: threadID, supportsVoice: bot != nil && thread.kind == .direct && !thread.archived,
        title: thread.title,
        botName: bot?.name,
        avatar: bot?.avatarStyle,
        groupMembers: thread.members,
        agents: agents,
        runtimeLabel: bot?.runtime.chooserLabel,
        isUnverified: bot.map { !RuntimeCapabilities.isVerified($0.runtime) } ?? false,
        isInspectorOpen: showDetails,
        activeInspectorTab: inspectorTab,
        leadingClearance: leadingClearance,
        scrolled: scrolled,
        onSelectTab: toggleInspector,
        onToggleInspector: { toggleInspector(.overview) })
      if let adapter = store.active[thread.id], let request = adapter.permissions.first {
        PermissionRequestCard(
          request: request, stopLabel: thread.kind == .group ? "停止这轮回复" : "停止这次回复",
          answer: { adapter.answer(request, approve: $0) }, stop: { _ = workspace.apply(.cancelReply(threadID: threadID)) }
        ) {
          Text("允许 \(bot?.name ?? "它") 继续？").font(Theme.Typography.h3)
            .foregroundStyle(Theme.Palette.textPrimary)
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
      }
      let current = messages
      let derived = derivedCache.derived(
        from: current, queuedIDs: store.workspaceQueuedMessageIDs(in: threadID))
      let activeWorkers = derived.activeWorkerIndices.map { current[$0] }
      let queuedMessages = derived.queuedIndices.map { current[$0] }
      let visible = derived.visible(in: current)
      if thread.kind == .group, !visible.isEmpty {
        HStack(alignment: .top) {
          ScrollView(.horizontal) {
            HStack {
              ForEach(thread.members.sorted { $0.position < $1.position }) { member in
                if let agent = member.agentID.flatMap({ workspace.agent($0) }),
                  agent.runtime != .local && !agent.runtime.isTemporarilyHidden
                {
                  Button("@" + agent.name) {
                    composerDraft.text +=
                      store.workspaceReadableMention(agentID: agent.id, inThread: threadID) + " "
                    editorController.setTextAndMoveCursorToEnd(composerDraft.text)
                  }
                  .buttonStyle(QuietChipStyle()).help("插入提及 · " + agent.domain)
                }
              }
            }
          }
        }.padding(.horizontal, 20).padding(.vertical, 6)
      }
      let finishedWorkerIDs = derived.finishedWorkerIDs
      let unseenUpdates = derived.finishedWorkers
        .filter { !seenFinishedWorkerIDs.contains($0.id) }
      let newest = visible.last?.id
      let latestReply = visible.last(where: \.isTranscriptReply)?.sequence ?? -1
      let unreadDividerID = unreadDividerSequence.flatMap { unread in
        visible.first { $0.sequence >= unread && $0.isTranscriptReply }?.id
      }
      let newReplies = follow || latestReply <= readReplySequence ? 0 : visible.reversed()
        .prefix { $0.sequence > readReplySequence }.count(where: \.isTranscriptReply)
      let busy = store.workspaceIsBusy(threadID)
      let _ = refreshRowActions(visible: visible, derived: derived, newest: newest, busy: busy)
      ConversationEquatableStage(token: ConversationTranscriptStageToken(
        messages: visible,
        follow: follow,
        scrolled: scrolled,
        scrollToBottomNonce: scrollToBottomNonce,
        highlightedMessageID: highlightedMessageID,
        transcriptJump: transcriptJump,
        composerDockHeight: composerDockHeight,
        quote: quote,
        unreadDividerSequence: unreadDividerSequence,
        readReplySequence: readReplySequence,
        seenFinishedWorkerIDs: seenFinishedWorkerIDs,
        requestedWorkerID: requestedWorkerID,
        queuedIDs: queuedMessages.map(\.id),
        gitSnapshot: gitSnapshot,
        workingDirectory: thread.workingDirectory,
        archived: thread.archived,
        busy: busy,
        composerFocused: composerFocused
      )) {
      ZStack(alignment: .bottom) {
        TranscriptScroll(
          threadID: threadID, messages: visible, jump: transcriptJump, follow: $follow, scrolled: $scrolled,
          scrollToBottomNonce: scrollToBottomNonce,
          userTurns: derived.userTurns, highlightedMessageID: highlightedMessageID,
          composerDockHeight: composerDockHeight, jumpTo: jumpTo,
          bottomClearance: max(80, composerDockHeight + 16),
          onSelectionChange: { quote = $0 }
        ) { [thread, bot, workspace, rowActions, highlightedMessageID] index, message in
          let context = derived.rows[index]
          let sender = message.senderAgentID.flatMap(workspace.agent) ?? bot
          return EquatableTranscriptRow(
            message: message,
            isHighlighted: highlightedMessageID == message.id,
            dateDivider: context.showsDaySeparator,
            showUnreadDivider: message.id == unreadDividerID,
            avatar: message.role == .user ? nil : sender?.avatarStyle,
            byline: byline(for: message, in: thread, bot: bot),
            canRetry: rowActions.retries[message.id] != nil,
            workingDirectory: thread.workingDirectory,
            isDirect: thread.kind == .direct,
            isArchived: thread.archived,
            showSpeakerIdentity: thread.kind == .group || message.isWorkerTask
              || message.run?.isDemo == true
              || (message.senderAgentID != nil
                && message.senderAgentID != thread.agentID),
            activity: message.run?.status == .running ? store.workspaceActivity(forMessage: message.id) : nil,
            handoff: context.handoff,
            spacingAfter: context.spacingAfter,
            actions: rowActions,
            workspace: workspace
          )
        }
        .onAppear {
          unreadDividerSequence = thread.firstUnreadReplySequence
          if follow && searchJump == nil {
            seenFinishedWorkerIDs.formUnion(finishedWorkerIDs)
            if thread.hasUnreadTaskUpdate == true || thread.hasUnreadTaskFailure == true {
              _ = workspace.apply(.markTaskUpdatesRead(threadID: threadID))
            }
            if let first = thread.firstUnreadReplySequence, first <= latestReply {
              _ = workspace.apply(.markRepliesRead(threadID: threadID, through: latestReply))
            }
          }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LokiScrollToLatest"))) { note in
          if note.object as? UUID == thread.id { scrollToBottom() }
        }
        .onDisappear { highlightTask?.cancel() }
        .onChange(of: latestReply, initial: true) { _, latest in
          if follow {
            readReplySequence = max(readReplySequence, latest)
            if searchJump == nil, let first = thread.firstUnreadReplySequence, first <= latest {
              _ = workspace.apply(.markRepliesRead(threadID: threadID, through: latest))
            }
          }
        }
        .onChange(of: thread.firstUnreadReplySequence) { _, first in
          guard let first else { return }
          if follow { _ = workspace.apply(.markRepliesRead(threadID: threadID, through: max(latestReply, first))) }
          else if (unreadDividerSequence ?? -1) <= readReplySequence { unreadDividerSequence = first }
        }
        .onChange(of: finishedWorkerIDs, initial: true) { _, ids in
          if follow {
            seenFinishedWorkerIDs.formUnion(ids)
            if thread.hasUnreadTaskUpdate == true || thread.hasUnreadTaskFailure == true {
              _ = workspace.apply(.markTaskUpdatesRead(threadID: threadID))
            }
          }
        }
        .onChange(of: follow) { _, following in
          if following {
            readReplySequence = max(readReplySequence, latestReply)
            seenFinishedWorkerIDs.formUnion(finishedWorkerIDs)
            if thread.hasUnreadTaskUpdate == true || thread.hasUnreadTaskFailure == true {
              _ = workspace.apply(.markTaskUpdatesRead(threadID: threadID))
            }
            if let first = thread.firstUnreadReplySequence, first <= latestReply {
              _ = workspace.apply(.markRepliesRead(threadID: threadID, through: latestReply))
            }
          }
        }
        .onChange(of: thread.hasUnreadTaskUpdate) { _, unread in
          if follow, unread == true {
            seenFinishedWorkerIDs.formUnion(finishedWorkerIDs)
            _ = workspace.apply(.markTaskUpdatesRead(threadID: threadID))
          }
        }
        .overlay {
          if visible.isEmpty {
            ViewThatFits(in: .vertical) {
              welcomeHero.fixedSize(horizontal: false, vertical: true)
              ScrollView { welcomeHero.frame(maxWidth: .infinity) }
            }
            .padding(.top, 24).padding(.bottom, composerDockHeight)
          }
        }
        .overlay(alignment: .bottom) {
          transcriptFade(top: false).opacity(!follow && !visible.isEmpty ? 1 : 0)
            .gAnimation(Theme.Motion.pill, value: follow)
        }
        .overlay(alignment: .bottom) {
          transcriptControls(unseenUpdates: unseenUpdates, newReplies: newReplies, hasMessages: !visible.isEmpty)
        }
        .overlay(alignment: .topLeading) {
          if let quote, quote.rect.intersects(CGRect(origin: .zero, size: quote.container)) {
            AddToChatPill { quoteIntoDraft(quote) }
              .offset(x: pillOffset(for: quote), y: max(12, quote.rect.minY - 42))
              .transition(.scale(scale: 0.86).combined(with: .opacity))
          }
        }
        .gAnimation(Theme.Motion.pop, value: quote != nil)
        .overlay(alignment: .top) {
          transcriptFade(top: true).opacity(scrolled ? 1 : 0)
            .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: scrolled)
        }

        T3ConversationComposer(
          threadID: threadID,
          store: store,
          draft: composerDraft,
          queuedMessages: queuedMessages,
          gitSnapshot: gitSnapshot,
          fileIndex: fileIndex,
          editorController: editorController,
          voiceController: voiceController,
          isFocused: $composerFocused,
          openModelPicker: $openModelPicker,
          openEffortPicker: $openEffortPicker,
          onTeachRoutine: {
            routineInitialPrompt = composerDraft.text
            teachingRoutine = true
          },
          onOpenPersonalAgent: { tab in if bot != nil { personalAgentTab = tab } },
          onChooseWorkdir: chooseWorkingDirectory,
          onSwitchBranch: switchGitBranch,
          onRefreshGit: { gitRefreshNonce &+= 1 },
          onError: { actionError = $0 },
          onFollowLatest: followLatestAfterSend) {
          if !activeWorkers.isEmpty {
            LiveWorkersCapsule(workers: activeWorkers, threadID: threadID, store: store,
              requestedWorkerID: requestedWorkerID)
          }
        }
        .padding(.bottom, 8)
        .background(alignment: .top) {
          VStack(spacing: 0) {
            LinearGradient(
              stops: [
                .init(color: Theme.Palette.canvas.opacity(0), location: 0),
                .init(color: Theme.Palette.canvas.opacity(0.88), location: 0.62),
                .init(color: Theme.Palette.canvas.opacity(0.96), location: 1)
              ],
              startPoint: .top,
              endPoint: .bottom
            )
            .frame(height: 32)
            Theme.Palette.canvas.opacity(0.96)
          }
          .padding(.top, -32)
          .allowsHitTesting(false)
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
          if abs(composerDockHeight - height) > 0.5 { composerDockHeight = height }
        }
      }
      }
      .equatable()
    }
  }

  private func transcriptControls(
    unseenUpdates: [FinishedWorker], newReplies: Int, hasMessages: Bool
  ) -> some View {
    let newReplyLabel = newReplies == 1 ? "新消息" : "\(newReplies) 条新消息"
    return GlassEffectContainer(spacing: 8) {
      HStack(spacing: 8) {
        if !follow, let first = unseenUpdates.first {
          let labelText: String = {
            if unseenUpdates.count > 1 { return "\(unseenUpdates.count) 条新任务动态" }
            return first.failed ? "任务失败" : "新任务结果"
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
        if !follow && hasMessages {
          Button {
            scrollToBottom()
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

  private func refreshRowActions(
    visible: [WorkspaceMessage], derived: TranscriptDerivedCache.Derived, newest: UUID?, busy: Bool
  ) {
    rowActions.jumpTo = jumpTo
    rowActions.openArtifact = { previewedArtifact = $0 }
    rowActions.openImage = { previewedImage = $0 }
    rowActions.openFile = { previewedFile = $0 }
    rowActions.reply = { messageID in
      guard !thread.archived else { return }
      composerDraft.replyToID = messageID
      composerFocused = true
      editorController.focus()
    }
    rowActions.react = { message, emoji in
      _ = workspace.apply(.setReaction(
        messageID: message.id, reaction: message.reaction == emoji ? nil : emoji))
    }
    var retries: [UUID: () -> Void] = [:]
    for (index, message) in visible.enumerated() {
      let prompt = derived.rows.indices.contains(index) ? derived.rows[index].prompt : nil
      if let retry = retryAction(for: message, at: index, prompt: prompt, newest: newest, busy: busy) {
        retries[message.id] = retry
      }
    }
    rowActions.retries = retries
  }

  private var welcomeHero: some View {
    let about = bot?.about.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return VStack(spacing: 14) {
      if let bot {
        AvatarView(style: bot.avatarStyle, size: 48)
      } else {
        RoomMark(members: thread.members, agents: agents, size: 48)
      }
      Text(bot?.name ?? thread.title)
        .font(.system(size: 21, weight: .semibold))
        .tracking(-0.3)
        .foregroundStyle(Theme.Palette.textPrimary).accessibilityAddTraits(.isHeader)
      Text(about.isEmpty
        ? (bot == nil ? "在这里和房间里的 Bot 一起聊点什么。" : "从一个问题、一段文字，或一个新点子开始。")
        : about)
        .font(.system(size: 13.5)).foregroundStyle(Theme.Palette.textSecondary)
        .multilineTextAlignment(.center).lineLimit(4)
      if let bot {
        Label(bot.runtime.chooserLabel, systemImage: "bolt")
          .font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textTertiary)
          .padding(.horizontal, 8).padding(.vertical, 4)
          .background(Theme.Palette.surface.opacity(0.65), in: Capsule())
          .overlay {
            Capsule().strokeBorder(Theme.Palette.hairline, lineWidth: 0.5).allowsHitTesting(false)
          }
      }
      if !thread.archived {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 8) { starterPrompts }
          VStack(spacing: 8) { starterPrompts }
        }
        .padding(.top, 6)
      }
    }
    .padding(.horizontal, 28).padding(.vertical, 36).frame(maxWidth: 500)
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
        editorController.setTextAndMoveCursorToEnd(draft.text)
        composerFocused = true
        editorController.focus()
      }
      .buttonStyle(StarterPromptChipStyle())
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

  private func pillOffset(for selection: QuoteSelection) -> CGFloat {
    let halfPill: CGFloat = 58
    let width = max(selection.container.width, 240)
    let centred = selection.rect.midX - halfPill
    return min(max(centred, 0), width - halfPill * 2)
  }

  private func quoteIntoDraft(_ selection: QuoteSelection) {
    let quoted = QuotedText.blockquote(selection.text)
    guard !quoted.isEmpty else { return }
    let draft = composerDraft
    draft.text = quoted + draft.text
    workspace.syncDraft(in: threadID)
    quote = nil
    editorController.setTextAndMoveCursorToEnd(draft.text)
    composerFocused = true
    editorController.focus()
  }
}

private struct StarterPromptChipStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    HoverStarterChip { hovering in
      configuration.label
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(Theme.Palette.textSecondary)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(
          hovering ? Theme.Palette.rowHover : Theme.Palette.surface.opacity(0.65),
          in: Capsule())
        .overlay {
          Capsule().strokeBorder(Theme.Palette.hairline, lineWidth: 0.5).allowsHitTesting(false)
        }
        .opacity(configuration.isPressed ? 0.82 : 1)
        .contentShape(Capsule())
    }
  }
}

private struct HoverStarterChip<Label: View>: View {
  @State private var hovering = false
  @ViewBuilder let label: (Bool) -> Label

  var body: some View {
    label(hovering).onHover { hovering = $0 }
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovering)
  }
}

/// Conversation chrome header: seamless at rest, frosted glass once the transcript scrolls.
private struct ConversationChatHeader: View {
  let store: SessionStore
  let threadID: UUID
  let supportsVoice: Bool
  @State private var showVoiceHint = false
  let title: String
  var botName: String? = nil
  let avatar: AvatarStyle?
  var groupMembers: [WorkspaceMember] = []
  var agents: [WorkspaceAgent] = []
  var runtimeLabel: String? = nil
  var isUnverified = false
  let isInspectorOpen: Bool
  let activeInspectorTab: T3InspectorTab
  var leadingClearance: CGFloat = 0
  var scrolled = false
  let onSelectTab: (T3InspectorTab) -> Void
  let onToggleInspector: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      if let avatar {
        AvatarView(style: avatar, size: 20)
      } else {
        RoomMark(members: groupMembers, agents: agents, size: 20)
      }
      HStack(spacing: 6) {
        if let botName, !botName.isEmpty, botName != title {
          Text(botName).foregroundStyle(Theme.Palette.textSecondary)
          Text("/").foregroundStyle(Theme.Palette.textTertiary)
        }
        Text(title).foregroundStyle(Theme.Palette.textPrimary).help(title)
      }
      .font(Theme.Typography.headerTitle).lineLimit(1)
      if let runtimeLabel, !runtimeLabel.isEmpty {
        ViewThatFits(in: .horizontal) {
          pill(runtimeLabel, color: Theme.Palette.textSecondary)
          Color.clear.frame(width: 0, height: 0)
        }.layoutPriority(-1)
      }
      if isUnverified {
        pill("未验证", color: Theme.Palette.warning)
      }
      Spacer(minLength: 0)
      HStack(spacing: 2) {
        let voice = SkydiveAppBridge.shared
        icon("waveform.circle", voice.model.isSessionActive ? "结束实时语音" : "实时语音",
          active: voice.model.isSessionActive) {
          if supportsVoice || voice.model.isSessionActive {
            voice.toggle(store: store, threadID: threadID)
          } else {
            showVoiceHint = true
          }
        }
        .onChange(of: threadID, initial: true) { _, id in
          voice.bind(store: store, threadID: id, available: supportsVoice)
        }
        .onChange(of: supportsVoice) { _, available in
          voice.bind(store: store, threadID: threadID, available: available)
        }
        .onDisappear { voice.unbind(threadID: threadID) }
        .popover(isPresented: $showVoiceHint, arrowEdge: .bottom) {
          Text("请在未归档的单聊中启动实时语音。")
            .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            .frame(width: 224, alignment: .leading).padding(14)
        }
        icon("books.vertical", "资料库", active: isInspectorOpen && activeInspectorTab == .library) {
          onSelectTab(.library)
        }
        icon("slider.horizontal.3", "Bot 设置", active: isInspectorOpen && activeInspectorTab == .settings) {
          onSelectTab(.settings)
        }
        icon("sidebar.right", "切换详情栏", active: isInspectorOpen, action: onToggleInspector)
      }.fixedSize()
    }
    .monospacedDigit()
    .padding(.leading, 12 + leadingClearance).padding(.trailing, 12)
    .frame(maxWidth: .infinity).frame(height: 44)
    .background {
      ZStack {
        Theme.Palette.canvas.opacity(scrolled ? 0 : 1)
        Rectangle().fill(.ultraThinMaterial).opacity(scrolled ? 1 : 0)
        Theme.Palette.canvas.opacity(scrolled ? 0.76 : 0)
      }
      .allowsHitTesting(false)
    }
    .overlay(alignment: .bottom) {
      Rectangle()
        .fill(Theme.Palette.hairline)
        .frame(height: 0.5)
        .opacity(scrolled ? 1 : 0)
        .allowsHitTesting(false)
    }
    .gAnimation(Theme.Motion.ease(0.16), value: scrolled)
  }

  private func pill(_ text: String, color: Color) -> some View {
    Text(text).font(Theme.Typography.micro).foregroundStyle(color)
      .padding(.horizontal, 7).padding(.vertical, 3)
      .background(Theme.Palette.surface.opacity(0.65), in: Capsule())
      .overlay { Capsule().strokeBorder(Theme.Palette.hairline, lineWidth: 0.5).allowsHitTesting(false) }
      .fixedSize()
  }

  private func icon(_ symbol: String, _ label: String, active: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: 13.5, weight: .medium))
        .foregroundStyle(active ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
        .frame(width: 28, height: 28)
        .background(active ? Theme.Palette.rowHover : .clear, in: Circle())
        .contentShape(Circle())
    }
    .buttonStyle(QuietHoverStyle(radius: 999, fill: Theme.Palette.rowHover))
    .accessibilityLabel(label).accessibilityAddTraits(active ? .isSelected : []).help(label)
  }
}

private struct GrokThinkingStatus: View {
  var label: String

  var body: some View {
    HStack(alignment: .center, spacing: 8) {
      GrokThinkingPulse()
      Text(label == RunStage.thinking.label ? "正在思考" : label)
        .font(.system(size: 13))
        .foregroundStyle(Theme.Palette.textSecondary)
        .lineLimit(1)
    }
    .frame(minHeight: 22, alignment: .leading)
    .accessibilityElement(children: .combine)
    .accessibilityLabel(label == RunStage.thinking.label ? "正在思考" : label)
  }
}

private struct GrokThinkingPulse: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var bright = false

  var body: some View {
    Circle()
      .fill(Theme.Palette.textPrimary)
      .frame(width: 7, height: 7)
      .opacity(reduceMotion ? 0.56 : (bright ? 0.86 : 0.26))
      .onAppear {
        guard !reduceMotion else { return }
        withAnimation(.easeInOut(duration: Theme.Motion.dot / 2).repeatForever(autoreverses: true)) {
          bright = true
        }
      }
      .accessibilityHidden(true)
  }
}

private struct ConversationTranscriptStageToken: Equatable {
  var messages: [WorkspaceMessage]
  var follow: Bool
  var scrolled: Bool
  var scrollToBottomNonce: Int
  var highlightedMessageID: UUID?
  var transcriptJump: TranscriptJump?
  var composerDockHeight: CGFloat
  var quote: QuoteSelection?
  var unreadDividerSequence: Int?
  var readReplySequence: Int
  var seenFinishedWorkerIDs: Set<UUID>
  var requestedWorkerID: UUID?
  var queuedIDs: [UUID]
  var gitSnapshot: GitWorkspaceSnapshot
  var workingDirectory: String
  var archived: Bool
  var busy: Bool
  var composerFocused: Bool
}

private struct ConversationEquatableStage<Content: View>: View, Equatable {
  let token: ConversationTranscriptStageToken
  @ViewBuilder var content: () -> Content

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.token == rhs.token
  }

  var body: some View { content() }
}

/// Owns inspector width, divider drag, and container measurement so those
/// invalidations never wrap `TranscriptScroll` in a GeometryReader.
private struct ConversationColumnSplit<Chat: View, Inspector: View>: View {
  let showDetails: Bool
  @Binding var savedDetailsWidth: Double
  let chat: Chat
  let inspector: () -> Inspector
  @State private var inspectorReady = false
  @State private var containerWidth: CGFloat = 0
  @GestureState private var detailsDrag: CGFloat = 0

  var body: some View {
    let layoutWidth = containerWidth > 1 ? containerWidth : max(680, savedDetailsWidth + 340)
    let inspectorVisible = showDetails && (containerWidth <= 1 || containerWidth >= 680)
    let maxDetailsWidth = max(244, min(400, layoutWidth - 340))
    let detailsWidth = min(maxDetailsWidth, max(244, savedDetailsWidth - detailsDrag))
    HStack(spacing: 0) {
      chat.frame(maxWidth: .infinity, maxHeight: .infinity)
      if inspectorVisible {
        InspectorResizeHandle(dragging: detailsDrag != 0)
          .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($detailsDrag) { value, state, _ in state = value.translation.width }
            .onEnded { value in
              savedDetailsWidth = min(maxDetailsWidth, max(244, savedDetailsWidth - value.translation.width))
            })
          .accessibilityLabel("调整详情栏宽度")
          .accessibilityValue("\(Int(detailsWidth)) 点")
          .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: savedDetailsWidth = min(maxDetailsWidth, detailsWidth + 16)
            case .decrement: savedDetailsWidth = max(244, detailsWidth - 16)
            @unknown default: break
            }
          }
        Group {
          if inspectorReady {
            inspector()
          } else {
            Color.clear.accessibilityHidden(true)
              .task {
                await Task.yield()
                if !Task.isCancelled { inspectorReady = true }
              }
          }
        }
        .frame(width: detailsWidth)
      }
    }
    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
      if abs(containerWidth - width) > 0.5 { containerWidth = width }
    }
  }
}

private struct ConversationInspectorHost: View, Equatable {
  let threadID: UUID
  let store: SessionStore
  let tabValue: T3InspectorTab
  @Binding var inspectorTab: T3InspectorTab
  let isGroup: Bool
  let runtime: RuntimeKind?
  let modelSummary: String
  let harnessStatusLabel: String
  let statusTone: StatusTone
  let workingDirectory: String
  let savedTasks: [BotTask]
  let gitInfo: T3InspectorGitInfo
  let activeWorkers: [T3InspectorWorkerItem]
  let pastWorkers: [T3InspectorWorkerItem]
  let groupMembers: [WorkspaceAgent]
  let contextUsage: T3InspectorContextUsage?
  let onClose: () -> Void
  let jumpTo: (UUID) -> Void
  let openArtifact: (ConversationArtifact) -> Void
  let editMembers: () -> Void
  let onOpenComputerSettings: () -> Void
  let onChooseWorkdir: () -> Void
  let onAddRoutine: () -> Void
  let onSwitchBranch: (String) -> Void
  let onRefreshGit: () -> Void
  let onStopWorker: (UUID) -> Void
  let onRunRoutine: (UUID) -> Void
  let onToggleRoutinePause: (UUID, Bool) -> Void
  let onOpenPersonalAgent: () -> Void
  let onOpenSettingsTab: () -> Void

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.threadID == rhs.threadID
      && ObjectIdentifier(lhs.store) == ObjectIdentifier(rhs.store)
      && lhs.tabValue == rhs.tabValue
      && lhs.isGroup == rhs.isGroup
      && lhs.runtime == rhs.runtime
      && lhs.modelSummary == rhs.modelSummary
      && lhs.harnessStatusLabel == rhs.harnessStatusLabel
      && toneKey(lhs.statusTone) == toneKey(rhs.statusTone)
      && lhs.workingDirectory == rhs.workingDirectory
      && lhs.savedTasks == rhs.savedTasks
      && lhs.gitInfo == rhs.gitInfo
      && lhs.activeWorkers == rhs.activeWorkers
      && lhs.pastWorkers == rhs.pastWorkers
      && lhs.groupMembers == rhs.groupMembers
      && lhs.contextUsage == rhs.contextUsage
  }

  var body: some View {
    T3RightInspector(
      tab: $inspectorTab,
      isGroup: isGroup,
      runtime: runtime,
      modelSummary: modelSummary,
      harnessStatusLabel: harnessStatusLabel,
      statusTone: statusTone,
      workingDirectory: workingDirectory,
      savedTasks: savedTasks,
      gitInfo: gitInfo,
      activeWorkers: activeWorkers,
      pastWorkers: pastWorkers,
      groupMembers: groupMembers,
      contextUsage: contextUsage,
      machineLoad: nil,
      callbacks: inspectorCallbacks,
      onClose: onClose,
      libraryContent: {
        ConversationLibraryPane(
          threadID: threadID, store: store, jumpTo: jumpTo, openArtifact: openArtifact)
      },
      settingsContent: {
        ConversationSettingsPane(
          threadID: threadID, store: store, editMembers: editMembers, jumpTo: jumpTo)
      })
  }

  private var inspectorCallbacks: T3InspectorCallbacks {
    T3InspectorCallbacks(
      onOpenComputerSettings: onOpenComputerSettings,
      onChooseWorkdir: onChooseWorkdir,
      onOpenInFinder: {
        guard !workingDirectory.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: (workingDirectory as NSString).expandingTildeInPath, isDirectory: true))
      },
      onOpenInApp: { appURL in
        guard !workingDirectory.isEmpty else { return }
        let dirURL = URL(fileURLWithPath: (workingDirectory as NSString).expandingTildeInPath, isDirectory: true)
        NSWorkspace.shared.open([dirURL], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
      },
      onCopyPath: {
        guard !workingDirectory.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(workingDirectory, forType: .string)
      },
      onAddRoutine: onAddRoutine,
      onRunRoutine: onRunRoutine,
      onToggleRoutinePause: onToggleRoutinePause,
      onSwitchBranch: onSwitchBranch,
      onRefreshGit: onRefreshGit,
      onStopWorker: onStopWorker,
      onJumpToMessage: jumpTo,
      onOpenPersonalAgent: onOpenPersonalAgent,
      onEditMembers: editMembers,
      onOpenSettingsTab: onOpenSettingsTab)
  }

  nonisolated private static func toneKey(_ tone: StatusTone) -> Int {
    switch tone {
    case .ready: 0
    case .warning: 1
    case .danger: 2
    case .idle: 3
    }
  }
}

private struct ConversationModelControlLeaf: View, Equatable {
  let agent: WorkspaceAgent
  let thread: WorkspaceThread
  let store: SessionStore
  @Binding var openModelPicker: Bool
  @Binding var openEffortPicker: Bool

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.agent == rhs.agent
      && lhs.thread.id == rhs.thread.id
      && lhs.thread.kind == rhs.thread.kind
      && lhs.thread.archived == rhs.thread.archived
      && ObjectIdentifier(lhs.store) == ObjectIdentifier(rhs.store)
  }

  var body: some View {
    T3ModelAndEffortTrigger(
      agent: agent, thread: thread, store: store,
      openModelPicker: $openModelPicker,
      openEffortPicker: $openEffortPicker)
  }
}

private struct InspectorResizeHandle: View {
  let dragging: Bool
  @State private var hovered = false

  var body: some View {
    let active = hovered || dragging
    Rectangle().fill(.clear).frame(width: 8)
      .overlay {
        Capsule().fill(Theme.Palette.hairlineStrong)
          .frame(width: 2, height: 44).opacity(active ? 1 : 0).allowsHitTesting(false)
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

private struct ConversationTurnRail: View {
  let turns: [WorkspaceMessage]
  let highlightedMessageID: UUID?
  let visibleSequence: Int?
  let activeIndex: Int
  let jumpTo: (UUID) -> Void
  @State private var hoveredID: UUID?

  private var sampled: [WorkspaceMessage] {
    guard turns.count > 28 else { return turns }
    return (0..<28).map { turns[($0 * (turns.count - 1) + 13) / 27] }
  }

  var body: some View {
    let ticks = sampled
    let current = visibleSequence.flatMap { sequence in
      ticks.last(where: { $0.sequence <= sequence }) ?? ticks.first
    }
    let activeID = ticks.first(where: { $0.id == highlightedMessageID })?.id
      ?? current?.id ?? ticks[max(0, min(activeIndex, ticks.count - 1))].id
    VStack(alignment: .leading, spacing: 0) {
      ForEach(ticks) { turn in
        let active = turn.id == activeID || hoveredID == turn.id
        let preview = String((turn.text.isEmpty ? turn.orderedAttachments.first?.filename ?? "附件" : turn.text).prefix(60))
        Button { jumpTo(turn.id) } label: {
          Capsule()
            .fill(active ? Theme.Palette.textPrimary.opacity(0.85) : Theme.Palette.textTertiary.opacity(0.32))
            .frame(width: active ? 10 : 6, height: 2)
            .padding(.leading, 2)
            .frame(width: Theme.Metrics.gutter, height: 10, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoveredID = $0 ? turn.id : nil }
        .help(preview).accessibilityLabel(preview)
      }
    }
  }
}

@MainActor @Observable private final class TranscriptScrollTracker {
  var visibleIDs: Set<UUID> = []
  var visibleSequence: Int?
  var activeTick = 0
}

/// The only view that reads the scroll tracker, so scrolling re-evaluates the rail alone.
private struct TrackedTurnRail: View {
  let tracker: TranscriptScrollTracker
  let turns: [WorkspaceMessage]
  let highlightedMessageID: UUID?
  let follow: Bool
  let jumpTo: (UUID) -> Void

  var body: some View {
    ConversationTurnRail(turns: turns, highlightedMessageID: highlightedMessageID,
      visibleSequence: follow ? nil : tracker.visibleSequence,
      activeIndex: follow ? 27 : tracker.activeTick, jumpTo: jumpTo)
  }
}

private struct TranscriptHandoff: Equatable {
  struct Side: Equatable {
    let runtime: RuntimeKind
    let model: String
    let label: String
  }
  let from: Side
  let to: Side

  /// Nil unless the runtime or a known model changed between two replies.
  init?(from previous: WorkspaceMessage, to message: WorkspaceMessage) {
    guard let from = Self.side(previous), let to = Self.side(message),
      from.runtime != to.runtime || (!from.model.isEmpty && !to.model.isEmpty && from.model != to.model)
    else { return nil }
    self.from = from
    self.to = to
  }

  private static func side(_ message: WorkspaceMessage) -> Side? {
    guard let raw = message.senderRuntime, let runtime = RuntimeKind(rawValue: raw) else { return nil }
    let model = message.senderModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let name = T3PickerModelName(model, id: model, runtime: runtime).compact
    return Side(runtime: runtime, model: model,
      label: runtime.chooserLabel + (model.isEmpty ? "" : " · " + name))
  }
}

/// What a transcript row needs to know about its neighbors.
private struct TranscriptRowContext {
  /// The user message this row answers.
  var prompt: String?
  var handoff: TranscriptHandoff?
  var showsDaySeparator = true
  var spacingAfter: CGFloat = 0
}

private struct FinishedWorker {
  let id: UUID
  let failed: Bool
}

/// Reuses everything derived from the transcript's structure while a reply is streaming.
/// Streaming content must stay out of the cache, so messages that can still change are kept as
/// indices and read from the current array.
@MainActor private final class TranscriptDerivedCache {
  struct Derived {
    /// Nil when every message is visible and already in order.
    var visibleIndices: [Int]?
    var activeWorkerIndices: [Int] = []
    var queuedIndices: [Int] = []
    var userTurns: [WorkspaceMessage] = []
    var finishedWorkers: [FinishedWorker] = []
    var finishedWorkerIDs: [UUID] = []
    /// One entry per visible message.
    var rows: [TranscriptRowContext] = []

    func visible(in messages: [WorkspaceMessage]) -> [WorkspaceMessage] {
      visibleIndices.map { $0.map { messages[$0] } } ?? messages
    }
  }

  /// Every message field that `derive` reads. A field added there belongs here too.
  private struct Key {
    let id: UUID
    let role: MessageRole
    let kind: MessageKind
    let sequence: Int
    let createdAt: Date
    let hidden: Bool
    let isActiveBackgroundJob: Bool
    let workerStatus: RunStatus?
    let senderAgentID: UUID?
    let senderName: String?
    let senderRuntime: String?
    let senderModel: String?
    let userText: String?
    let userAttachments: [WorkspaceAttachment]

    init(_ message: WorkspaceMessage) {
      id = message.id
      role = message.role
      kind = message.kind
      sequence = message.sequence
      createdAt = message.createdAt
      hidden = message.hidden
      isActiveBackgroundJob = message.isActiveBackgroundJob
      workerStatus = message.isWorkerTask ? message.run?.status : nil
      senderAgentID = message.senderAgentID
      senderName = message.senderName
      senderRuntime = message.senderRuntime
      senderModel = message.senderModel
      userText = message.role == .user ? message.text : nil
      userAttachments = message.role == .user ? message.attachments : []
    }

    /// Compares in place so an unchanged transcript is confirmed without building new keys.
    func matches(_ message: WorkspaceMessage) -> Bool {
      guard id == message.id, role == message.role, kind == message.kind,
        sequence == message.sequence, createdAt == message.createdAt, hidden == message.hidden,
        isActiveBackgroundJob == message.isActiveBackgroundJob,
        senderAgentID == message.senderAgentID, senderName == message.senderName,
        senderRuntime == message.senderRuntime, senderModel == message.senderModel
      else { return false }
      if kind == .workerTask, workerStatus != message.run?.status { return false }
      if role == .user, userText != message.text || userAttachments != message.attachments { return false }
      return true
    }
  }

  private var keys: [Key] = []
  private var queuedIDs: Set<UUID> = []
  private var calendar: Calendar?
  private var cached = Derived()

  func derived(
    from messages: [WorkspaceMessage], queuedIDs: Set<UUID>, calendar: Calendar = .current
  ) -> Derived {
    if self.calendar == calendar, self.queuedIDs == queuedIDs, keys.count == messages.count,
      messages.indices.allSatisfy({ keys[$0].matches(messages[$0]) }) {
      return cached
    }
    keys = messages.map { Key($0) }
    self.queuedIDs = queuedIDs
    self.calendar = calendar
    cached = Self.derive(from: messages, queuedIDs: queuedIDs, calendar: calendar)
    return cached
  }

  private static func derive(
    from messages: [WorkspaceMessage], queuedIDs: Set<UUID>, calendar: Calendar
  ) -> Derived {
    var order = Array(messages.indices)
    let inOrder = order.dropFirst().allSatisfy { messages[$0 - 1].sequence <= messages[$0].sequence }
    if !inOrder { order.sort { messages[$0].sequence < messages[$1].sequence } }

    var result = Derived()
    result.activeWorkerIndices = messages.indices.filter { messages[$0].isActiveBackgroundJob }
    result.queuedIndices = order.filter { queuedIDs.contains(messages[$0].id) }
    let visible = order.filter {
      let message = messages[$0]
      return !message.hidden && !message.isActiveBackgroundJob && !queuedIDs.contains(message.id)
    }
    result.visibleIndices = inOrder && visible.count == messages.count ? nil : visible
    result.rows.reserveCapacity(visible.count)

    var previous: WorkspaceMessage?
    var previousAssistant: WorkspaceMessage?
    var prompt: String?
    for index in visible {
      let message = messages[index]
      var row = TranscriptRowContext()
      if let previous {
        row.showsDaySeparator = !calendar.isDate(previous.createdAt, inSameDayAs: message.createdAt)
          || message.createdAt.timeIntervalSince(previous.createdAt) >= 60 * 60
        let sameSender = previous.role == message.role && previous.senderAgentID == message.senderAgentID
          && previous.senderName == message.senderName && !row.showsDaySeparator
        result.rows[result.rows.count - 1].spacingAfter = sameSender ? 0 : 8
      }
      if message.role == .assistant {
        row.prompt = prompt
        row.handoff = previousAssistant.flatMap { TranscriptHandoff(from: $0, to: message) }
        previousAssistant = message
      } else if message.role == .user {
        prompt = message.text
        result.userTurns.append(message)
      }
      if message.isWorkerTask, let status = message.run?.status, status == .completed || status == .failed {
        result.finishedWorkers.append(FinishedWorker(id: message.id, failed: status == .failed))
      }
      result.rows.append(row)
      previous = message
    }
    result.finishedWorkerIDs = result.finishedWorkers.map(\.id)
    return result
  }
}

private struct TranscriptScroll: View {
  let threadID: UUID
  let messages: [WorkspaceMessage]
  let jump: TranscriptJump?
  @Binding var follow: Bool
  @Binding var scrolled: Bool
  let scrollToBottomNonce: Int
  let userTurns: [WorkspaceMessage]
  let highlightedMessageID: UUID?
  let composerDockHeight: CGFloat
  let jumpTo: (UUID) -> Void
  let bottomClearance: CGFloat
  let onSelectionChange: (QuoteSelection?) -> Void
  let row: (Int, WorkspaceMessage) -> EquatableTranscriptRow

  @State private var scrollTracker = TranscriptScrollTracker()

  var body: some View {
    AppKitTranscriptScrollView(
      threadID: threadID, rows: messages.enumerated().map { row($0.offset, $0.element) },
      jump: jump, follow: $follow, scrolled: $scrolled, scrollToBottomNonce: scrollToBottomNonce,
      turnCount: userTurns.count, tracker: scrollTracker, bottomClearance: bottomClearance,
      onSelectionChange: onSelectionChange
    )
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .clipped()
    .overlay(alignment: .leading) {
      if userTurns.count >= 4 {
        GeometryReader { geometry in
          if geometry.size.width >= 720 {
            TrackedTurnRail(tracker: scrollTracker, turns: userTurns,
              highlightedMessageID: highlightedMessageID, follow: follow, jumpTo: jumpTo)
              .frame(maxHeight: .infinity)
              .padding(.bottom, composerDockHeight)
          }
        }
      }
    }
  }
}

@MainActor private final class TranscriptTableView: NSTableView {
  override var canBecomeKeyView: Bool { false }
  override func accessibilityRole() -> NSAccessibility.Role? { .group }
  override func accessibilitySubrole() -> NSAccessibility.Subrole? { nil }

  // Expose the messages themselves without asking AppKit for virtual table rows.
  private var visibleMessages: [Any] {
    let range = rows(in: visibleRect)
    guard range.length > 0 else { return [] }
    let cells = (range.location..<NSMaxRange(range)).compactMap {
      view(atColumn: 0, row: $0, makeIfNecessary: false)
    }
    return NSAccessibility.unignoredChildren(from: cells)
  }

  override func accessibilityChildren() -> [Any]? { visibleMessages }
  override func accessibilityVisibleChildren() -> [Any]? { visibleMessages }

  override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool {
    if let view = responder as? NSView, view.isDescendant(of: self) { return true }
    return super.validateProposedFirstResponder(responder, for: event)
  }
}

private enum TranscriptMetrics {
  static let actionHeight: CGFloat = 22
  static let actionGap: CGFloat = 4

  static func contentWidth(_ width: CGFloat) -> CGFloat {
    max(1, min(Theme.Metrics.readingWidth, width - 2 * Theme.Metrics.gutter))
  }
}

/// A stream owns no hosting view. Its one-shot observation captures only a weak
/// view reference and a generation, so detaching a recycled cell ends the loop.
@MainActor private final class TranscriptLiveReply: NSView {
  private let label = NSTextField(wrappingLabelWithString: "")
  private let dot = CALayer()
  private let workspace: WorkspaceClient
  private let messageID: UUID
  private let fallback: String
  private let contentWidth: CGFloat
  private let spacingAfter: CGFloat
  private let pendingLabel: String
  private let heightChanged: @MainActor (CGFloat) -> Void
  private var generation = 0
  private var displayedText: String?
  private var textHeight: CGFloat = 0

  override var isFlipped: Bool { true }

  init(row: EquatableTranscriptRow, width: CGFloat, heightChanged: @escaping @MainActor (CGFloat) -> Void) {
    workspace = row.workspace
    messageID = row.message.id
    fallback = row.message.bubbles.last?.text ?? row.message.text
    contentWidth = TranscriptMetrics.contentWidth(width)
    spacingAfter = row.spacingAfter
    let stage = row.activity?.stage
    pendingLabel = stage == .thinking ? "正在思考" : stage?.label ?? "正在思考"
    self.heightChanged = heightChanged
    super.init(frame: .zero)
    autoresizingMask = [.width, .height]
    label.isEditable = false
    label.isSelectable = true
    label.isBordered = false
    label.drawsBackground = false
    label.lineBreakMode = .byWordWrapping
    label.maximumNumberOfLines = 0
    label.cell?.wraps = true
    label.setAccessibilityRole(.staticText)
    addSubview(label)
    wantsLayer = true
    dot.actions = ["hidden": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
    dot.bounds.size = CGSize(width: 7, height: 7)
    dot.cornerRadius = 3.5
    dot.opacity = 0.56
    dot.isHidden = true
    layer?.addSublayer(dot)
  }

  required init?(coder: NSCoder) { nil }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    updateDotColor()
  }

  private func updateDotColor() {
    effectiveAppearance.performAsCurrentDrawingAppearance {
      dot.backgroundColor = NSColor(Theme.Palette.textPrimary).cgColor
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    generation &+= 1
    dot.removeAllAnimations()
    guard window != nil else { return }
    displayedText = nil
    observeText(generation)
  }

  private func observeText(_ version: Int) {
    guard generation == version, window != nil else { return }
    let source = withObservationTracking {
      workspace.liveStreamingText(for: messageID, fallback: fallback)
    } onChange: { [weak self] in
      // Observation fires on willSet. Read and re-arm after the mutation.
      Task { @MainActor [weak self] in self?.observeText(version) }
    }
    let clean = assistantDisplayText(source)
    let text = clean.contains(where: { !$0.isWhitespace }) ? clean : ""
    guard displayedText != text else { return }
    let wasPending = displayedText?.isEmpty
    displayedText = text
    if text.isEmpty {
      updateDotColor()
      label.attributedStringValue = NSAttributedString(string: pendingLabel, attributes: [
        .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor(Theme.Palette.textSecondary),
      ])
      dot.isHidden = false
      if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.26
        pulse.toValue = 0.86
        pulse.duration = Theme.Motion.dot / 2
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        dot.add(pulse, forKey: "pulse")
      }
    } else {
      if wasPending == true {
        dot.removeAllAnimations()
        dot.isHidden = true
      }
      label.attributedStringValue = Self.styled(text)
    }
    let labelWidth = text.isEmpty ? max(1, contentWidth - 15) : contentWidth
    let measured = ceil(label.sizeThatFits(NSSize(width: labelWidth, height: .greatestFiniteMagnitude)).height)
    if wasPending != text.isEmpty || abs(textHeight - measured) > 0.5 {
      textHeight = measured
      needsLayout = true
      let bodyHeight = text.isEmpty ? max(22, measured) : measured
      heightChanged(bodyHeight + TranscriptMetrics.actionGap + TranscriptMetrics.actionHeight + spacingAfter)
    }
  }

  override func layout() {
    super.layout()
    let x = (bounds.width - contentWidth) / 2
    let pending = displayedText?.isEmpty == true
    let indent: CGFloat = pending ? 15 : 0
    label.frame = NSRect(x: x + indent, y: pending ? max(0, (22 - textHeight) / 2) : 0,
      width: max(1, contentWidth - indent), height: textHeight)
    if pending { dot.position = CGPoint(x: x + 3.5, y: 11) }
  }

  private static let bodyFont = NSFont.systemFont(ofSize: Theme.Typography.bodySize)
  private static let paragraph: NSParagraphStyle = {
    let style = NSMutableParagraphStyle()
    style.lineSpacing = Theme.Typography.bodyLineSpacing
    style.lineBreakMode = .byWordWrapping
    return style
  }()

  private static func styled(_ text: String) -> NSAttributedString {
    let base: [NSAttributedString.Key: Any] = [
      .font: bodyFont, .paragraphStyle: paragraph, .foregroundColor: NSColor(Theme.Palette.textPrimary),
    ]
    // Leave fenced blocks intact until the full Markdown renderer takes over.
    guard text.utf8.contains(where: {
      $0 == UInt8(ascii: "*") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "`")
    }),
      !text.contains("```"),
      let inline = try? AttributedString(markdown: text,
        options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    else { return NSAttributedString(string: text, attributes: base) }
    let result = NSMutableAttributedString()
    for run in inline.runs {
      var attributes = base
      let intent = run.inlinePresentationIntent ?? []
      if intent.contains(.code) {
        attributes[.font] = NSFont.monospacedSystemFont(ofSize: Theme.Typography.inlineCodeSize, weight: .regular)
        attributes[.foregroundColor] = NSColor(Theme.Palette.inlineCodeText)
        attributes[.backgroundColor] = NSColor(Theme.Palette.inlineCodeFill)
      } else {
        var font = intent.contains(.stronglyEmphasized)
          ? NSFont.systemFont(ofSize: Theme.Typography.bodySize, weight: .semibold) : bodyFont
        if intent.contains(.emphasized) {
          font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }
        attributes[.font] = font
      }
      result.append(NSAttributedString(string: String(inline[run.range].characters), attributes: attributes))
    }
    return result
  }
}

@MainActor private final class TranscriptRowCellView: NSTableCellView {
  override var canBecomeKeyView: Bool { false }
  static let reuseID = NSUserInterfaceItemIdentifier("TranscriptRow")
  private struct Measurement: Equatable {
    let fingerprint: Int
    let size: CGSize
  }
  private var host: NSHostingView<AnyView>?
  private var live: TranscriptLiveReply?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    identifier = Self.reuseID
    setAccessibilityElement(false)
  }

  required init?(coder: NSCoder) { nil }

  override func prepareForReuse() {
    live?.removeFromSuperview()
    live = nil
    super.prepareForReuse()
  }

  func update(_ row: EquatableTranscriptRow, width: CGFloat, fingerprint: Int, isNewest: Bool,
    heightChanged: @escaping @MainActor (CGFloat) -> Void) {
    let wasLive = live != nil
    live?.removeFromSuperview()
    live = nil
    if row.usesLiveLabel {
      host?.removeFromSuperview()
      host = nil
      let reply = TranscriptLiveReply(row: row, width: width, heightChanged: heightChanged)
      reply.frame = bounds
      live = reply
      addSubview(reply)
      return
    }

    let isNew = !wasLive && isNewest && Date.now.timeIntervalSince(row.message.createdAt) < 2
    let content = AnyView(
      row.equatable().frame(width: width).fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: Measurement.self, of: {
          Measurement(fingerprint: fingerprint, size: $0.size)
        }) { heightChanged($0.size.height) }
        .gEntrance(isNew: isNew)
        .id(row.message.id)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    )
    if let host {
      host.rootView = content
    } else {
      let host = NSHostingView(rootView: content)
      host.safeAreaRegions = []
      host.sizingOptions = []
      host.frame = bounds
      host.autoresizingMask = [.width, .height]
      self.host = host
      addSubview(host)
    }
  }
}

private extension EquatableTranscriptRow {
  // Keep the full view for rows with their own chrome or a structured timeline.
  var usesLiveLabel: Bool {
    message.role == .assistant && message.run?.status == .running
      && message.run?.steps.isEmpty == true && message.run?.errorMessage == nil
      && !message.isWorkerTask && message.artifacts.isEmpty && message.attachments.isEmpty
      && !message.isProactive && message.reaction == nil && message.bubbles.count <= 1
      && message.bubbles.first?.rows.isEmpty != false
      && !showSpeakerIdentity && !dateDivider && !showUnreadDivider && handoff == nil && !isHighlighted
  }
}

private struct AppKitTranscriptScrollView: NSViewRepresentable {
  let threadID: UUID
  let rows: [EquatableTranscriptRow]
  let jump: TranscriptJump?
  @Binding var follow: Bool
  @Binding var scrolled: Bool
  let scrollToBottomNonce: Int
  let turnCount: Int
  let tracker: TranscriptScrollTracker
  let bottomClearance: CGFloat
  let onSelectionChange: (QuoteSelection?) -> Void

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = false
    scroll.autohidesScrollers = true
    scroll.automaticallyAdjustsContentInsets = false
    scroll.contentInsets = NSEdgeInsets(top: 14, left: 0, bottom: bottomClearance, right: 0)
    scroll.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)

    let table = TranscriptTableView()
    table.style = .plain
    table.rowSizeStyle = .custom
    table.headerView = nil
    table.backgroundColor = .clear
    table.selectionHighlightStyle = .none
    table.focusRingType = .none
    table.intercellSpacing = .zero
    table.usesAutomaticRowHeights = false
    table.gridStyleMask = []
    table.floatsGroupRows = false
    table.autoresizingMask = [.width]
    table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Transcript"))
    column.minWidth = 0
    column.resizingMask = .autoresizingMask
    table.addTableColumn(column)
    scroll.documentView = table
    context.coordinator.attach(scroll, table: table)
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    context.coordinator.update(self)
  }

  static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
    coordinator.detach()
  }

  @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private struct CachedHeightEntry {
      let width: CGFloat
      let contentFingerprint: Int
      var height: CGFloat
      var measured = false
    }

    private weak var scroll: NSScrollView?
    private weak var table: NSTableView?
    private let probe = TranscriptSelectionProbe.Probe()
    private var parent: AppKitTranscriptScrollView
    private var rows: [EquatableTranscriptRow] = []
    private var indexes: [UUID: Int] = [:]
    private var fingerprints: [Int] = []
    private var heightCache: [UUID: CachedHeightEntry] = [:]
    private var pendingHeights: [UUID: CGFloat] = [:]
    private var revision = 0
    private var width: CGFloat = 0
    private var viewport = CGSize.zero
    private var appliedJump: TranscriptJump?
    private var following = false
    private var isLiveScrolling = false
    private var changingLayout = false
    private var initialPositionPending = false
    private var viewportUpdateQueued = false
    private var refreshRail = false

    init(_ parent: AppKitTranscriptScrollView) {
      self.parent = parent
      super.init()
    }

    func attach(_ scroll: NSScrollView, table: NSTableView) {
      self.scroll = scroll
      self.table = table
      table.delegate = self
      table.dataSource = self
      // A zero-size sibling of the rows always has the correct enclosing scroll
      // view, even when the first and last cells have both been recycled.
      table.addSubview(probe)
      probe.onChange = parent.onSelectionChange
      let clip = scroll.contentView
      clip.postsBoundsChangedNotifications = true
      clip.postsFrameChangedNotifications = true
      let center = NotificationCenter.default
      center.addObserver(self, selector: #selector(boundsChanged),
        name: NSView.boundsDidChangeNotification, object: clip)
      center.addObserver(self, selector: #selector(viewportResized),
        name: NSView.frameDidChangeNotification, object: clip)
      center.addObserver(self, selector: #selector(startScrolling),
        name: NSScrollView.willStartLiveScrollNotification, object: scroll)
      center.addObserver(self, selector: #selector(endScrolling),
        name: NSScrollView.didEndLiveScrollNotification, object: scroll)
    }

    func detach() {
      NotificationCenter.default.removeObserver(self)
      probe.disconnect()
      probe.onChange = nil
      table?.delegate = nil
      table?.dataSource = nil
      scroll = nil
      table = nil
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
      let cell = tableView.makeView(withIdentifier: TranscriptRowCellView.reuseID, owner: nil)
        as? TranscriptRowCellView ?? TranscriptRowCellView(frame: .zero)
      configure(cell, at: row)
      return cell
    }

    private func configure(_ cell: TranscriptRowCellView, at index: Int) {
      let row = rows[index]
      let id = row.message.id, fingerprint = fingerprints[index], measuredWidth = width
      // A mounted AppKit label may report its size synchronously, before
      // NSTableView has associated the view with a row.
      _ = rowHeight(at: index)
      let live = row.usesLiveLabel
      cell.update(row, width: width, fingerprint: fingerprint, isNewest: index == rows.count - 1) {
        [weak self] height in
        guard let self, self.width == measuredWidth, self.indexes[id] == index,
          self.fingerprints[index] == fingerprint, let cached = self.heightCache[id],
          height.isFinite, height > 0 else { return }
        let height = max(24, height)
        let tolerance: CGFloat = live || cached.measured ? 0.5 : 1.5
        guard abs(height - cached.height) > tolerance else {
          self.pendingHeights.removeValue(forKey: id)
          self.heightCache[id]?.height = height
          self.heightCache[id]?.measured = true
          return
        }
        self.rowHeightDidChange(messageID: id, height: height)
      }
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
      rowHeight(at: row)
    }

    private func rowHeight(at row: Int) -> CGFloat {
      let model = rows[row]
      let id = model.message.id, fingerprint = fingerprints[row]
      if let cached = heightCache[id], cached.width == width,
        cached.contentFingerprint == fingerprint { return cached.height }

      let height = estimatedHeight(for: model, width: TranscriptMetrics.contentWidth(width))
      heightCache[id] = CachedHeightEntry(width: width, contentFingerprint: fingerprint, height: height)
      return height
    }

    // Sample at most 256 bytes. Counting graphemes or scanning the whole
    // Markdown document here makes opening a thread scale with its byte size.
    private func estimatedHeight(for row: EquatableTranscriptRow, width: CGFloat) -> CGFloat {
      let message = row.message
      let user = message.role == .user
      let bytes = message.text.utf8
      let sample = bytes.prefix(256)
      var breaks = 0, pipes = 0, ticks = 0, fences = 0, nonASCII = 0
      for byte in sample {
        if byte == 10 { breaks += 1 }
        if byte == 124 { pipes += 1 }
        if byte >= 128 { nonASCII += 1 }
        ticks = byte == 96 ? ticks + 1 : 0
        if ticks == 3 { fences += 1 }
      }
      let scale = CGFloat(bytes.count) / CGFloat(max(1, sample.count))
      let available = max(40, user ? min(width, Theme.Metrics.bubbleMax) - 28 : width)
      // A CJK glyph typically occupies three UTF-8 bytes and one em.
      let units = CGFloat(sample.count - nonASCII) * 0.5 + CGFloat(nonASCII) / 3
      let wrapped = units * scale * Theme.Typography.bodySize / available
      let lines = max(1, ceil(max(wrapped, 1 + CGFloat(breaks) * scale)))
      var height = 18 + (lines - 1) * (18 + Theme.Typography.bodyLineSpacing)
      if user { height += 18 }
      if !user {
        height += CGFloat((fences + 1) / 2) * 40
        if pipes >= 4 { height += CGFloat(breaks + 1) * 9 }
        if !message.traceRows.isEmpty { height += 32 }
      }
      if row.dateDivider { height += 21 + Theme.Metrics.turnSpacing }
      if row.showUnreadDivider { height += 20 + Theme.Metrics.turnSpacing }
      if row.handoff != nil { height += 22 + Theme.Metrics.turnSpacing }
      if row.showSpeakerIdentity { height += user ? 17 : 30 }
      if !message.attachments.isEmpty { height += 112 }
      if message.quotedMessage != nil { height += 44 }
      return height + TranscriptMetrics.actionGap + TranscriptMetrics.actionHeight + row.spacingAfter
    }

    func update(_ next: AppKitTranscriptScrollView) {
      guard let scroll, let table else { return }
      changingLayout = true
      defer { changingLayout = false }
      let previous = parent
      parent = next
      probe.onChange = next.onSelectionChange
      let insetChanged = scroll.contentInsets.bottom != next.bottomClearance
      if insetChanged {
        scroll.contentInsets = NSEdgeInsets(top: 14, left: 0, bottom: next.bottomClearance, right: 0)
      }
      let size = scroll.contentView.bounds.size
      // Don't measure history at the zero width proposed during installation.
      guard size.width > 1, size.height > 1 else { return }
      let firstLayout = width == 0
      let resized = size != viewport
      viewport = size
      let targetWidth = min(size.width, Theme.Metrics.readingWidth + 2 * Theme.Metrics.gutter)
      let reflow = abs(width - targetWidth) > 0.5
      if reflow {
        width = targetWidth
        pendingHeights.removeAll()
      }
      if abs(table.tableColumns[0].width - size.width) > 0.5 {
        table.tableColumns[0].width = size.width
      }

      let oldCount = rows.count
      let reset = firstLayout || previous.threadID != next.threadID || next.rows.count < oldCount
        || rows.indices.contains { rows[$0].message.id != next.rows[$0].message.id }
      let appended = next.rows.count > oldCount
      var heightChanged = false
      revision &+= 1
      if reset {
        rows = next.rows
        indexes = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1.message.id, $0) })
        fingerprints = Array(repeating: revision, count: rows.count)
        heightCache.removeAll(keepingCapacity: true)
        pendingHeights.removeAll()
        table.reloadData()
      } else {
        // Equality covers the whole presentation (including neighbor spacing,
        // retry state and highlights). Version only changed content so cache
        // lookups never hash long Markdown strings or attachment data.
        var changed: [(index: Int, oldHeight: CGFloat?)] = []
        for index in rows.indices where rows[index] != next.rows[index] {
          let id = rows[index].message.id
          let cached = heightCache[id]
          changed.append((index, cached?.height))
          fingerprints[index] = revision
          pendingHeights.removeValue(forKey: id)
          // Keep the last measured size until the replacement content reports
          // its own. A temporary estimate here would bounce the bottom twice.
          if let cached, cached.width == width, cached.measured,
            table.view(atColumn: 0, row: index, makeIfNecessary: false) != nil {
            heightCache[id] = CachedHeightEntry(width: width, contentFingerprint: revision, height: cached.height)
          }
        }
        rows = next.rows
        if appended {
          let additions = oldCount..<rows.count
          for index in additions {
            indexes[rows[index].message.id] = index
            fingerprints.append(revision)
          }
          table.insertRows(at: IndexSet(integersIn: additions), withAnimation: [])
        }
        if reflow {
          let range = table.rows(in: table.visibleRect)
          for index in range.location..<NSMaxRange(range) {
            updateVisibleCell(at: index)
          }
          noteHeights(IndexSet(integersIn: rows.indices))
        } else if !changed.isEmpty {
          var resizedRows = IndexSet()
          for (index, old) in changed {
            updateVisibleCell(at: index)
            let height = tableView(table, heightOfRow: index)
            if let old, abs(height - old) <= 0.5 { continue }
            resizedRows.insert(index)
          }
          heightChanged = !resizedRows.isEmpty
          noteHeights(resizedRows)
        }
      }

      let snap = next.follow && (!following || reset || appended || resized || insetChanged
        || previous.scrollToBottomNonce != next.scrollToBottomNonce || heightChanged)
      following = next.follow
      let jump = next.jump.flatMap { indexes[$0.messageID] == nil ? nil : $0 }
      let shouldJump = jump != nil && jump != appliedJump
      appliedJump = jump
      if shouldJump, let jump, let index = indexes[jump.messageID] {
        scrollToRow(index, animated: !firstLayout)
      } else if snap {
        scrollToBottom()
      }
      // AppKit can restore the clip origin while installing its document view.
      // Recheck the initial position once after that first layout finishes.
      if firstLayout { initialPositionPending = true }
      queueViewportUpdate(rail: reset || appended || resized || shouldJump || snap)
    }

    private func updateVisibleCell(at index: Int) {
      if let cell = table?.view(atColumn: 0, row: index, makeIfNecessary: false) as? TranscriptRowCellView {
        configure(cell, at: index)
      }
    }

    private func rowHeightDidChange(messageID: UUID, height: CGFloat) {
      let wasEmpty = pendingHeights.isEmpty
      pendingHeights[messageID] = height
      // Never enter NSTableView layout recursively from a SwiftUI layout callback.
      if wasEmpty {
        DispatchQueue.main.async { [weak self] in self?.flushHeights() }
      }
    }

    private func flushHeights() {
      guard !pendingHeights.isEmpty, table != nil else { return }
      var changed = IndexSet()
      for (id, height) in pendingHeights {
        guard let index = indexes[id], let cached = heightCache[id],
          cached.contentFingerprint == fingerprints[index], cached.width == width,
          abs(cached.height - height) > 0.5 else { continue }
        heightCache[id]?.height = height
        heightCache[id]?.measured = true
        changed.insert(index)
      }
      pendingHeights.removeAll(keepingCapacity: true)
      guard !changed.isEmpty else { return }
      changingLayout = true
      noteHeights(changed)
      if parent.follow { scrollToBottom() }
      changingLayout = false
      queueViewportUpdate(rail: true)
    }

    private func noteHeights(_ changed: IndexSet) {
      guard let table, let scroll, !changed.isEmpty else { return }
      let clip = scroll.contentView
      // Preserve the first visible row's screen position when estimates above
      // it are corrected. Followers are pinned to the new bottom by the caller.
      let first = parent.follow ? -1 : table.row(at: NSPoint(x: 0, y: max(0, clip.bounds.minY)))
      let anchor = first >= 0 ? table.rect(ofRow: first).minY - clip.bounds.minY : nil
      NSAnimationContext.runAnimationGroup { context in
        context.duration = 0
        table.noteHeightOfRows(withIndexesChanged: changed)
        if let anchor {
          var target = clip.bounds
          target.origin.y = table.rect(ofRow: first).minY - anchor
          let point = clip.constrainBoundsRect(target).origin
          if abs(point.y - clip.bounds.minY) > 0.5 {
            clip.scroll(to: point)
            scroll.reflectScrolledClipView(clip)
          }
        }
      }
    }

    private var documentHeight: CGFloat {
      guard let table, !rows.isEmpty else { return 0 }
      return table.rect(ofRow: rows.count - 1).maxY
    }

    private func scrollToBottom() {
      guard let scroll else { return }
      let clip = scroll.contentView
      let bottom = documentHeight + scroll.contentInsets.bottom - clip.bounds.height
      let y = max(-scroll.contentInsets.top, bottom)
      guard abs(clip.bounds.minY - y) > 0.5 else { return }
      clip.scroll(to: NSPoint(x: 0, y: y))
      scroll.reflectScrolledClipView(clip)
    }

    private func scrollToRow(_ index: Int, animated: Bool) {
      guard let scroll, let table else { return }
      let clip = scroll.contentView
      var target = clip.bounds
      target.origin.y = table.rect(ofRow: index).minY - scroll.contentInsets.top
      let point = clip.constrainBoundsRect(target).origin
      if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        NSAnimationContext.runAnimationGroup { context in
          context.duration = 0.18
          clip.animator().setBoundsOrigin(point)
        } completionHandler: { [weak self] in
          DispatchQueue.main.async { self?.queueViewportUpdate(rail: true) }
        }
      } else {
        clip.scroll(to: point)
        scroll.reflectScrolledClipView(clip)
      }
    }

    @objc private func viewportResized() {
      guard !changingLayout, let scroll, scroll.contentView.bounds.size != viewport else { return }
      update(parent)
    }

    @objc private func startScrolling() {
      initialPositionPending = false
      isLiveScrolling = true
    }

    @objc private func endScrolling() {
      isLiveScrolling = false
      queueViewportUpdate(rail: true)
    }

    @objc private func boundsChanged() {
      guard !changingLayout, let scroll else { return }
      let clip = scroll.contentView
      guard viewport == clip.bounds.size else {
        viewportResized()
        return
      }
      let event = NSApp.currentEvent
      let user = isLiveScrolling || (event?.window === scroll.window
        && (event?.type == .scrollWheel || event?.type == .leftMouseDragged))
      if user {
        initialPositionPending = false
        let atBottom = documentHeight + scroll.contentInsets.bottom - clip.bounds.maxY <= 28
        if parent.follow != atBottom { parent.follow = atBottom }
      }
      queueViewportUpdate(rail: user)
    }

    // SwiftUI bindings must not be written inside updateNSView. Coalesce
    // AppKit's bounds notifications and publish only actual viewport changes.
    private func queueViewportUpdate(rail: Bool) {
      refreshRail = refreshRail || rail
      guard !viewportUpdateQueued else { return }
      viewportUpdateQueued = true
      DispatchQueue.main.async { [weak self] in
        guard let self, let scroll, let table else { return }
        if initialPositionPending {
          initialPositionPending = false
          changingLayout = true
          if parent.follow { scrollToBottom() }
          else if let appliedJump, let index = indexes[appliedJump.messageID] {
            scrollToRow(index, animated: false)
          }
          changingLayout = false
        }
        viewportUpdateQueued = false
        let visible = scroll.contentView.bounds
        let offset = visible.minY + scroll.contentInsets.top
        let offTop = offset > 1
        if parent.scrolled != offTop { parent.scrolled = offTop }
        let tracker = parent.tracker
        defer { refreshRail = false }
        guard parent.turnCount >= 4, visible.width >= 720,
          refreshRail || tracker.visibleIDs.isEmpty else { return }
        let range = table.rows(in: table.visibleRect)
        let visibleRows = range.length > 0 ? rows[range.location..<NSMaxRange(range)] : rows[0..<0]
        let ids = Set(visibleRows.map { $0.message.id })
        if tracker.visibleIDs != ids { tracker.visibleIDs = ids }
        let sequence = visibleRows.last?.message.sequence
        if tracker.visibleSequence != sequence { tracker.visibleSequence = sequence }
        let extent = max(1, documentHeight + scroll.contentInsets.top
          + scroll.contentInsets.bottom - visible.height)
        let tick = Int((min(1, max(0, offset / extent)) * CGFloat(min(28, parent.turnCount) - 1)).rounded())
        if tracker.activeTick != tick { tracker.activeTick = tick }
      }
    }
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
      && chosen.allSatisfy { RuntimeCapabilities.supportsWorker($0.runtime) }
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
              if !RuntimeCapabilities.supportsWorker(agent.runtime) {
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
      RuntimeCapabilities.supportsWorker($0.runtime) && !selection.contains($0.id)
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

private struct ComposerDismissedTrigger: Equatable {
  let kind: ComposerTriggerKind
  let utf16Range: NSRange
  let text: String
}

/// Observes `draft.trigger` so normal keystrokes never rebuild `T3ConversationComposer`.
private struct T3ConversationTriggerChrome: View {
  let draft: ComposerDraftContent
  let archived: Bool
  let editingQueuedID: UUID?
  let localChat: Bool
  let dismissedTrigger: ComposerDismissedTrigger?
  let triggerLoading: Bool
  let selectedTriggerIndex: Int
  let indexedFiles: [WorkspaceFileEntry]
  let thread: WorkspaceThread
  let store: SessionStore
  let fileIndex: WorkspaceFileIndex
  let onHover: (Int) -> Void
  let onPick: (T3TriggerOption) -> Void
  let onResetSelection: () -> Void
  let onIndexedFiles: ([WorkspaceFileEntry], Bool) -> Void
  let optionsFor: (ComposerTriggerMatch) -> [T3TriggerOption]
  let headerFor: (ComposerTriggerKind) -> String
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var match: ComposerTriggerMatch? {
    guard !archived, editingQueuedID == nil, let match = draft.trigger else { return nil }
    if localChat && match.kind != .slash { return nil }
    if let dismissed = dismissedTrigger,
      dismissed.kind == match.kind,
      dismissed.utf16Range == match.utf16Range,
      dismissed.text == draft.text
    {
      return nil
    }
    return match
  }

  var body: some View {
    let match = match
    let options = match.map(optionsFor) ?? []
    let triggerOpen = match != nil && (triggerLoading || !options.isEmpty)
    let clampedIndex = options.isEmpty ? 0 : min(max(0, selectedTriggerIndex), options.count - 1)
    Group {
      if triggerOpen, let match {
        T3ComposerTriggerPopover(
          header: headerFor(match.kind),
          options: options,
          selectedIndex: clampedIndex,
          isLoading: triggerLoading,
          emptyMessage: "没有匹配项",
          agents: store.workspaceClient.catalog.agents,
          onHover: onHover,
          onPick: onPick
        )
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, 4)
        .transition(reduceMotion ? .identity : .opacity)
      }
    }
    .task(id: mentionQueryKey(match)) {
      guard let match, match.kind == .mention else {
        onIndexedFiles([], false)
        return
      }
      let dir = thread.workingDirectory
      guard !dir.isEmpty else {
        onIndexedFiles([], false)
        return
      }
      onIndexedFiles(indexedFiles, indexedFiles.isEmpty)
      let found = await fileIndex.files(in: dir, query: match.query, limit: 25)
      guard !Task.isCancelled else { return }
      onIndexedFiles(found, false)
    }
    .onChange(of: match?.query) { _, _ in onResetSelection() }
    .onChange(of: match?.kind) { _, _ in onResetSelection() }
  }

  private func mentionQueryKey(_ match: ComposerTriggerMatch?) -> String {
    guard let match, match.kind == .mention else { return "" }
    return "\(thread.workingDirectory)|\(match.query)"
  }
}

private struct T3ConversationComposer<Accessory: View>: View {
  let threadID: UUID
  let store: SessionStore
  let draft: ComposerDraftContent
  let queuedMessages: [WorkspaceMessage]
  let gitSnapshot: GitWorkspaceSnapshot
  let fileIndex: WorkspaceFileIndex
  let editorController: T3ComposerEditorController
  let voiceController: T3VoiceDictationController
  @Binding var isFocused: Bool
  @Binding var openModelPicker: Bool
  @Binding var openEffortPicker: Bool
  let onTeachRoutine: () -> Void
  let onOpenPersonalAgent: (PersonalAgentSettingsTab) -> Void
  let onChooseWorkdir: () -> Void
  let onSwitchBranch: (String) -> Void
  let onRefreshGit: () -> Void
  let onError: (String) -> Void
  let onFollowLatest: () -> Void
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


  private struct BuiltinSlashCommand: Equatable {
    let command: String
    let title: String
    let description: String
    let symbol: String
  }

  private static var builtinCommands: [BuiltinSlashCommand] {
    [
      .init(command: "model", title: "/model", description: "切换模型与 Harness", symbol: "cpu"),
      .init(command: "effort", title: "/effort", description: "调整思考深度", symbol: "slider.horizontal.3"),
      .init(command: "new", title: "/new", description: "开启新会话（保留历史记录）", symbol: "plus.bubble"),
      .init(command: "stop", title: "/stop", description: "停止当前回复", symbol: "stop.circle"),
      .init(command: "task", title: "/task", description: "添加常用任务", symbol: "record.circle"),
      .init(command: "wiki", title: "/wiki", description: "打开记忆与资料库", symbol: "book.closed"),
      .init(command: "sub", title: "/sub", description: "打开主动订阅设置", symbol: "bell.badge"),
      .init(command: "clear", title: "/clear", description: "清空输入框与附件", symbol: "trash"),
    ]
  }

  @State private var attachmentError: String?
  @State private var indexedFiles: [WorkspaceFileEntry] = []
  @State private var triggerLoading = false
  @State private var selectedTriggerIndex = 0
  @State private var dismissedTrigger: ComposerDismissedTrigger?
  @State private var editingQueuedID: UUID?
  @State private var stashedDraft: (text: String, attachments: [AttachmentStore.Pending], replyToID: UUID?)?
  @State private var historyIndex: Int?
  @State private var applyingHistory = false
  @State private var savedDraftBeforeHistory = ""

  private var pending: [AttachmentStore.Pending] {
    get { draft.attachments }
    nonmutating set { draft.attachments = newValue }
  }
  private var replyingTo: UUID? {
    get { draft.replyToID }
    nonmutating set { draft.replyToID = newValue }
  }
  private var isBusy: Bool { store.workspaceIsBusy(threadID) }

  // Enter must only consult the in-memory catalog. conversation(_:) can fetch a
  // SwiftData snapshot if the thread box has not been populated yet.
  private var localChat: Bool {
    guard let cached = workspace.thread(threadID) else { return false }
    return workspace.bot(of: cached)?.runtime == .local
  }

  private var canSend: Bool {
    guard workspace.thread(threadID)?.archived == false else { return false }
    let hasText = draft.hasNonEmptyText
    if let editingQueuedID,
      let queued = queuedMessages.first(where: { $0.id == editingQueuedID })
    {
      return hasText || !queued.attachments.isEmpty
    }
    return hasText || !pending.isEmpty
  }

  private var placeholder: String {
    if editingQueuedID != nil { return "修改这条排队消息…" }
    if localChat {
      if LocalModelManager.shared.status?.installed == false {
        return "点下方模型名称下载 Qwen3 4B，下载后可离线对话"
      }
      return "本地文字对话，不使用附件或工具"
    }
    if !pending.isEmpty { return "输入消息，或直接发送" }
    if thread.kind == .group { return "给群聊发消息。@ 提及 Bot 或引用文件，$ 使用技能，/ 输入命令" }
    return "想问什么都可以。@ 引用文件，$ 使用技能，/ 输入命令"
  }

  private var activeTrigger: ComposerTriggerMatch? {
    guard let match = draft.trigger, editingQueuedID == nil, !thread.archived
    else { return nil }
    if localChat && match.kind != .slash { return nil }
    if let dismissed = dismissedTrigger,
      dismissed.kind == match.kind,
      dismissed.utf16Range == match.utf16Range,
      dismissed.text == draft.text
    {
      return nil
    }
    return match
  }

  private func triggerHeader(for kind: ComposerTriggerKind) -> String {
    switch kind {
    case .mention: thread.kind == .group ? "提及成员与引用文件" : "引用文件与 Bot"
    case .skill: "使用技能"
    case .slash: "输入命令"
    }
  }

  private func triggerOptions(for match: ComposerTriggerMatch) -> [T3TriggerOption] {
    let query = match.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch match.kind {
    case .mention:
      var options: [T3TriggerOption] = []
      if thread.kind == .group {
        let members = thread.members.sorted { $0.position < $1.position }
        for member in members {
          guard let agent = member.agentID.flatMap(workspace.agent) else { continue }
          if agent.runtime != .local && !agent.runtime.isTemporarilyHidden,
            query.isEmpty || agent.name.lowercased().contains(query)
          {
            options.append(T3TriggerOption(
              id: "member:\(member.id)",
              kind: .bot,
              title: agent.name,
              subtitle: agent.domain,
              badge: "成员",
              symbol: "person.fill",
              avatarStyle: agent.avatarStyle,
              groupMembers: nil,
              payload: store.workspaceReadableMention(agentID: agent.id, inThread: threadID),
              section: "成员"))
          }
        }
      } else {
        let roster = store.workspaceMentionCandidates(excluding: bot?.id)
        for agent in roster.agents
        where agent.runtime != .local && !agent.runtime.isTemporarilyHidden
          && (query.isEmpty || agent.name.lowercased().contains(query))
        {
          options.append(T3TriggerOption(
            id: "bot:\(agent.id)",
            kind: .bot,
            title: agent.name,
            subtitle: agent.domain,
            badge: "Bot",
            symbol: "person.fill",
            avatarStyle: agent.avatarStyle,
            groupMembers: nil,
            payload: store.workspaceReadableMention(agentID: agent.id, inThread: threadID),
            section: "Bot"))
        }
        for room in roster.groups where query.isEmpty || room.title.lowercased().contains(query) {
          options.append(T3TriggerOption(
            id: "group:\(room.id)",
            kind: .group,
            title: room.title,
            subtitle: "\(room.members.count) Bots",
            badge: "群聊",
            symbol: "person.3",
            avatarStyle: nil,
            groupMembers: room.members,
            payload: store.workspaceReadableGroupMention(threadID: room.id),
            section: "群聊"))
        }
      }
      for entry in indexedFiles {
        options.append(T3TriggerOption(
          id: "file:\(entry.relativePath)",
          kind: entry.isDirectory ? .folder : .file,
          title: entry.name,
          subtitle: entry.parentPath.isEmpty ? entry.relativePath : entry.parentPath,
          badge: entry.isDirectory ? "目录" : nil,
          symbol: entry.isDirectory ? "folder" : "doc.text",
          avatarStyle: nil,
          groupMembers: nil,
          payload: entry.isDirectory ? ComposerMentionFormatting.formatFolder(entry.relativePath)
            : ComposerMentionFormatting.formatPath(entry.relativePath),
          section: "文件与目录"))
      }
      return options

    case .skill:
      return skillOptions(query: query)

    case .slash:
      var options: [T3TriggerOption] = Self.builtinCommands.compactMap { cmd in
        if localChat && !["model", "stop", "new", "clear"].contains(cmd.command) { return nil }
        let matches = query.isEmpty
          || cmd.command.contains(query)
          || cmd.description.localizedCaseInsensitiveContains(query)
        guard matches else { return nil }
        return T3TriggerOption(
          id: "cmd:\(cmd.command)",
          kind: .command,
          title: cmd.title,
          subtitle: cmd.description,
          badge: "命令",
          symbol: cmd.symbol,
          avatarStyle: nil,
          groupMembers: nil,
          payload: cmd.command)
      }
      if !localChat { options += skillOptions(query: query) }
      return options
    }
  }

  private func skillOptions(query: String) -> [T3TriggerOption] {
    store.workspaceComposerSkills(agentID: bot?.id, workingDirectory: thread.workingDirectory)
      .filter {
        query.isEmpty
          || $0.name.localizedCaseInsensitiveContains(query)
          || $0.description.localizedCaseInsensitiveContains(query)
      }
      .prefix(30)
      .map { skill in
        T3TriggerOption(
          id: "skill:\(skill.id)",
          kind: .skill,
          title: skill.name,
          subtitle: skill.description,
          badge: skill.source == "knowledge" ? "已验证" : "技能",
          symbol: "wand.and.stars",
          avatarStyle: nil,
          groupMembers: nil,
          payload: "$\(skill.name)")
      }
  }

  private var footerContext: T3ComposerFooterContext {
    let dir = thread.workingDirectory
    let label = dir.isEmpty ? "未选择目录" : URL(fileURLWithPath: dir).lastPathComponent
    return T3ComposerFooterContext(
      workdirPath: dir,
      workdirLabel: label.isEmpty ? dir : label,
      branchName: gitSnapshot.branch.isEmpty ? nil : gitSnapshot.branch,
      localBranches: gitSnapshot.localBranches,
      isGitRepo: gitSnapshot.isGitRepo)
  }

  private var queuedItems: [T3QueuedMessageItem] {
    queuedMessages.map { message in
      let ordered = message.orderedAttachments
      return T3QueuedMessageItem(
        id: message.id,
        text: message.text,
        imagePaths: ordered.filter(\.isImage).map(\.url),
        attachmentNames: ordered.filter { !$0.isImage }.map(\.filename),
        canPromote: !thread.archived,
        canEdit: !thread.archived,
        canSteerNow: store.workspaceCanSteerQueuedMessage(message.id, in: threadID),
        promoteHint: store.workspaceQueuedPromoteHint(message.id, in: threadID))
    }
  }

  private var pendingItems: [T3ComposerPendingItem] {
    pending.map { item in
      T3ComposerPendingItem(
        id: item.id,
        filename: item.filename,
        isImage: item.isImage,
        fileURL: nil,
        stagedData: item.isImage ? item.data : nil)
    }
  }

  private var replyQuote: T3ComposerReplyQuote? {
    guard editingQueuedID == nil,
      let replyingTo,
      let quoted = workspace.messages(in: threadID).first(where: { $0.id == replyingTo })
    else { return nil }
    return T3ComposerReplyQuote(
      sender: quoted.role == .user ? "你" : (quoted.senderName ?? thread.title),
      text: quoted.quotePreviewText)
  }

  private var statusHint: String? {
    if isBusy && thread.kind == .group {
      return store.nextRoomResponder[threadID].map { "下一位 · \($0)" } ?? "等待本轮群聊结束"
    }
    return nil
  }

  var body: some View {
    let canSteer = isBusy && store.workspaceCanSteer(threadID) && pending.isEmpty && replyingTo == nil && editingQueuedID == nil
    let editingQueuedHasAttachments = editingQueuedID.flatMap { id in
      queuedMessages.first(where: { $0.id == id })
    }.map { !$0.attachments.isEmpty } ?? false

    T3ComposerDock(
      draft: draft,
      externalRevision: draft.externalRevision,
      onNativeEdit: {
        if historyIndex != nil { historyIndex = nil }
        draftDidChange()
      },
      isFocused: $isFocused,
      placeholder: placeholder,
      isEditable: !thread.archived,
      isBusy: isBusy,
      isArchived: thread.archived,
      hasPendingAttachments: !pending.isEmpty,
      editingQueuedHasAttachments: editingQueuedHasAttachments,
      queued: queuedItems,
      editingQueuedID: editingQueuedID,
      replyQuote: replyQuote,
      pendingItems: editingQueuedID == nil ? pendingItems : [],
      statusHint: statusHint,
      attachmentError: attachmentError,
      footer: footerContext,
      voice: voiceController,
      editorController: editorController,
      checkCanPasteImages: pasteboardHasImage,
      textOnly: localChat,
      canTeach: thread.kind == .direct && bot != nil && !localChat,
      canSteer: canSteer,
      allowsConcurrentSend: store.workspaceAllowsConcurrentSend(threadID),
      onSubmit: submitOrSave,
      onStop: { _ = workspace.apply(.cancelReply(threadID: threadID)) },
      onSend: submitOrSave,
      onSteer: steerDraft,
      onTeachRoutine: onTeachRoutine,
      onAcceptMenu: acceptCurrentTrigger,
      onMoveMenu: moveCurrentTrigger,
      onHistoryNavigate: navigateHistory,
      onEscape: escapeComposer,
      onPasteImages: acceptPastedImages,
      onDropFileURLs: dropFiles,
      onChooseImages: { chooseAttachments(imagesOnly: true) },
      onChooseFiles: { chooseAttachments(imagesOnly: false) },
      onRemovePending: { id in pending.removeAll { $0.id == id } },
      onCancelReply: { replyingTo = nil },
      onPromoteQueued: promoteQueued,
      onMoveQueued: moveQueued,
      onEditQueued: beginQueuedEdit,
      onDeleteQueued: deleteQueued,
      onCancelQueuedEdit: cancelQueuedEdit,
      onOpenWorkdir: onChooseWorkdir,
      onSelectBranch: onSwitchBranch,
      onRefreshGit: onRefreshGit,
      isMenuOpen: { currentTriggerOpen() },
      modelControl: {
        if thread.kind == .direct, let agent = bot {
          ConversationModelControlLeaf(
            agent: agent, thread: thread, store: store,
            openModelPicker: $openModelPicker,
            openEffortPicker: $openEffortPicker
          )
          .equatable()
        }
      },
      accessory: accessory,
      triggerChrome: {
        T3ConversationTriggerChrome(
          draft: draft,
          archived: thread.archived,
          editingQueuedID: editingQueuedID,
          localChat: localChat,
          dismissedTrigger: dismissedTrigger,
          triggerLoading: triggerLoading,
          selectedTriggerIndex: selectedTriggerIndex,
          indexedFiles: indexedFiles,
          thread: thread,
          store: store,
          fileIndex: fileIndex,
          onHover: { selectedTriggerIndex = $0 },
          onPick: { option in
            guard let match = activeTrigger else { return }
            applyTrigger(option, match: match)
          },
          onResetSelection: { selectedTriggerIndex = 0 },
          onIndexedFiles: { files, loading in
            if indexedFiles != files { indexedFiles = files }
            if triggerLoading != loading { triggerLoading = loading }
          },
          optionsFor: triggerOptions(for:),
          headerFor: triggerHeader(for:)
        )
      })
    .task(id: localChat) {
      if localChat {
        voiceController.cancel()
        await LocalModelManager.shared.refresh()
        if LocalModelManager.shared.status?.installed == true {
          // Preload Qwen weights off MainActor after first paint so the first Enter feels instant.
          try? await Task.sleep(for: .milliseconds(250))
          guard !Task.isCancelled else { return }
          await LocalMLX.shared.prewarm()
          await LocalModelManager.shared.refresh()
        }
      }
    }
    .onChange(of: draft.externalRevision) { _, _ in
      if !applyingHistory && historyIndex != nil { historyIndex = nil }
      applyingHistory = false
      draftDidChange()
    }
    .onChange(of: draft.attachments.map(\.id)) { _, _ in
      workspace.persistDraft(in: threadID, debounced: true)
    }
    .onChange(of: draft.replyToID) { _, _ in
      workspace.persistDraft(in: threadID, debounced: true)
    }
  }

  private func draftDidChange() {
    if let dismissed = dismissedTrigger, dismissed.text != draft.text {
      dismissedTrigger = nil
    }
    workspace.persistDraft(in: threadID, debounced: true)
  }

  private func submitOrSave() {
    if editingQueuedID != nil {
      guard canSend else { return }
      saveQueuedEdit()
    } else {
      sendDraft()
    }
  }

  private func sendDraft() {
    guard canSend else { return }
    if localChat && LocalModelManager.shared.status?.installed == false {
      openModelPicker = true
      return
    }
    let prompt = draft.text
    let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    let attachments = pending
    let replyTo = replyingTo
    guard !text.isEmpty || !attachments.isEmpty else { return }
    historyIndex = nil
    savedDraftBeforeHistory = ""
    pending = []
    attachmentError = nil
    replyingTo = nil
    draft.updateFromEditor("", cursorUTF16: 0)
    editorController.clearAfterSend()
    onFollowLatest()

    @MainActor func restore(_ message: String) {
      // A rejection arrives on a later turn. Preserve any intervening edits.
      let current = draft.text
      let restored = current.isEmpty || current == text || current == prompt
        ? prompt : [prompt, current].filter { !$0.isEmpty }.joined(separator: "\n")
      draft.text = restored
      editorController.setText(restored, moveCursorToEnd: true, notify: false)
      let existing = Set(pending.map(\.id))
      pending = attachments.filter { !existing.contains($0.id) } + pending
      if replyingTo == nil { replyingTo = replyTo }
      workspace.persistDraft(in: threadID, debounced: true)
      onError(message)
      store.errorMessage = nil
    }
    let scheduled = workspace.sendOptimistic(
      threadID: threadID, prompt: text, attachments: attachments,
      replyTo: replyTo, preservingDraft: false, onError: restore)
    if !scheduled { restore("未能发送消息。") }
  }

  private func steerDraft() {
    guard canSend else { return }
    let prompt = draft.text
    let commandID = store.workspaceDraft(threadID)?.pendingCommandID ?? UUID()
    historyIndex = nil
    savedDraftBeforeHistory = ""
    draft.updateFromEditor("", cursorUTF16: 0)
    editorController.clearAfterSend()
    let result = workspace.apply(.steer(threadID: threadID, prompt: prompt), id: commandID)
    if !result.succeeded {
      draft.text = prompt
      editorController.setTextAndMoveCursorToEnd(prompt)
      onError(result.errorMessage ?? store.errorMessage ?? "未能补充到当前回复。")
      store.errorMessage = nil
    }
  }

  private func currentTriggerOpen() -> Bool {
    guard let match = activeTrigger else { return false }
    let options = triggerOptions(for: match)
    return triggerLoading || !options.isEmpty
  }

  private func acceptCurrentTrigger() -> Bool {
    guard let match = activeTrigger else { return false }
    let options = triggerOptions(for: match)
    let index = options.isEmpty ? 0 : min(max(0, selectedTriggerIndex), options.count - 1)
    return acceptTrigger(match: match, options: options, index: index)
  }

  private func moveCurrentTrigger(_ delta: Int) {
    guard let match = activeTrigger else { return }
    let options = triggerOptions(for: match)
    guard !options.isEmpty else { return }
    let index = min(max(0, selectedTriggerIndex), options.count - 1)
    selectedTriggerIndex = (index + delta + options.count) % options.count
  }

  private func escapeComposer() -> Bool {
    if let match = activeTrigger, currentTriggerOpen() {
      dismissedTrigger = ComposerDismissedTrigger(
        kind: match.kind, utf16Range: match.utf16Range, text: draft.text)
      return true
    }
    if editingQueuedID != nil {
      cancelQueuedEdit()
      return true
    }
    return false
  }

  private func acceptTrigger(match: ComposerTriggerMatch?, options: [T3TriggerOption], index: Int) -> Bool {
    guard let match, options.indices.contains(index) else { return false }
    applyTrigger(options[index], match: match)
    return true
  }

  private func applyTrigger(_ option: T3TriggerOption, match: ComposerTriggerMatch) {
    dismissedTrigger = nil
    if option.kind == .command {
      editorController.replaceUTF16Range(match.utf16Range, with: "")
      runSlashCommand(option.payload)
    } else {
      editorController.replaceUTF16Range(match.utf16Range, with: option.payload + " ")
      isFocused = true
      editorController.focus()
    }
  }

  private func runSlashCommand(_ command: String) {
    switch command {
    case "model":
      openModelPicker = true
    case "effort":
      openEffortPicker = true
    case "new":
      let result = workspace.apply(.freshSession(threadID: threadID))
      if !result.succeeded {
        onError(result.errorMessage ?? store.errorMessage ?? "无法开启新会话。")
        store.errorMessage = nil
      }
    case "stop":
      _ = workspace.apply(.cancelReply(threadID: threadID))
    case "task":
      onTeachRoutine()
    case "wiki":
      onOpenPersonalAgent(.memory)
    case "sub":
      onOpenPersonalAgent(.subscriptions)
    case "clear":
      draft.text = ""
      pending = []
      replyingTo = nil
      attachmentError = nil
      editorController.setTextAndMoveCursorToEnd("")
    default:
      break
    }
  }

  private func dropFiles(_ urls: [URL]) -> Bool {
    if localChat { onError("本地模型仅支持文字。"); return true }
    attachmentError = nil
    let root = URL(fileURLWithPath: thread.workingDirectory).standardizedFileURL.pathComponents
    var regularFiles: [URL] = []
    var insertion = ""
    for url in urls {
      guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
        regularFiles.append(url)
        continue
      }
      let parts = url.standardizedFileURL.pathComponents
      let nested = !thread.workingDirectory.isEmpty && parts.count > root.count && parts.starts(with: root)
      let path = nested ? parts.dropFirst(root.count).joined(separator: "/") : url.path
      insertion += ComposerMentionFormatting.formatFolder(path) + " "
    }
    if !insertion.isEmpty {
      let cursor = NSRange(location: editorController.currentCursorUTF16(), length: 0)
      editorController.replaceUTF16Range(cursor, with: insertion)
      editorController.focus()
    }
    if !regularFiles.isEmpty { addFiles(regularFiles) }
    return !urls.isEmpty
  }

  private func navigateHistory(_ delta: Int) -> Bool {
    guard editingQueuedID == nil, historyIndex != nil || (delta < 0 && draft.text.isEmpty) else { return false }
    let history = store.workspacePromptHistory(in: threadID, limit: 40)
    guard !history.isEmpty else { return false }
    if historyIndex == nil { savedDraftBeforeHistory = draft.text }
    let next = max(0, min(historyIndex ?? history.count, history.count) + delta)
    historyIndex = next < history.count ? next : nil
    let text = historyIndex.map { history[$0] } ?? savedDraftBeforeHistory
    applyingHistory = draft.text != text
    draft.text = text
    editorController.setText(text, moveCursorToEnd: delta > 0 || !text.contains("\n"))
    return true
  }

  private func promoteQueued(_ messageID: UUID) {
    let result = workspace.apply(.promoteQueued(threadID: threadID, messageID: messageID))
    if !result.succeeded {
      onError(result.errorMessage ?? store.errorMessage ?? "无法立即发送这条排队消息。")
      store.errorMessage = nil
    }
  }

  private func moveQueued(_ messageID: UUID, delta: Int) {
    let result = workspace.apply(.reorderQueued(threadID: threadID, messageID: messageID, moveUp: delta < 0))
    if !result.succeeded {
      onError(result.errorMessage ?? store.errorMessage ?? "无法调整排队顺序。")
      store.errorMessage = nil
    }
  }

  private func beginQueuedEdit(_ messageID: UUID) {
    guard let message = queuedMessages.first(where: { $0.id == messageID }) else { return }
    if editingQueuedID == nil {
      stashedDraft = (draft.text, pending, replyingTo)
    }
    editingQueuedID = messageID
    draft.text = message.text
    editorController.setTextAndMoveCursorToEnd(message.text)
    isFocused = true
    editorController.focus()
  }

  private func saveQueuedEdit() {
    guard let id = editingQueuedID else { return }
    let result = workspace.apply(.updateQueued(threadID: threadID, messageID: id, text: draft.text))
    guard result.succeeded else {
      onError(result.errorMessage ?? store.errorMessage ?? "未能更新排队消息。")
      store.errorMessage = nil
      return
    }
    restoreStashedDraft()
  }

  private func cancelQueuedEdit() {
    restoreStashedDraft()
  }

  private func restoreStashedDraft() {
    editingQueuedID = nil
    if let stashed = stashedDraft {
      draft.text = stashed.text
      pending = stashed.attachments
      replyingTo = stashed.replyToID
      editorController.setTextAndMoveCursorToEnd(stashed.text)
    } else {
      draft.text = ""
      editorController.setTextAndMoveCursorToEnd("")
    }
    stashedDraft = nil
  }

  private func deleteQueued(_ messageID: UUID) {
    if editingQueuedID == messageID { cancelQueuedEdit() }
    let result = workspace.apply(.deleteQueued(threadID: threadID, messageID: messageID))
    if !result.succeeded {
      onError(result.errorMessage ?? store.errorMessage ?? "未能删除排队消息。")
      store.errorMessage = nil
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
    if localChat {
      guard pasteboardHasImage() else { return false }
      onError("本地模型仅支持文字。")
      return true
    }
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
    .fixedSize(horizontal: false, vertical: true)
    .padding(.vertical, 2).padding(.horizontal, 6)
  }
}

struct ImageLightboxItem: Identifiable, Equatable {
  let id = UUID()
  let url: URL
  let title: String
  var workspaceRoot: String? = nil
}

struct ImageLightboxSheet: View {
  let item: ImageLightboxItem
  @Environment(\.dismiss) private var dismiss
  @State private var image: NSImage?

  var body: some View {
    VStack(spacing: 12) {
      HStack {
        Text(item.title).font(Theme.Typography.h3).lineLimit(1).truncationMode(.middle)
        Spacer()
        Button("关闭") { dismiss() }
      }
      ZStack {
        if let image {
          Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
            .accessibilityLabel(item.title)
        } else {
          ContentUnavailableView("无法打开图片", systemImage: "photo")
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      HStack {
        Spacer()
        Button("复制图片") {
          guard let image else { return }
          NSPasteboard.general.clearContents()
          NSPasteboard.general.writeObjects([image])
        }.disabled(image == nil)
        Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
      }
    }
    .padding(20)
    .frame(minWidth: 520, idealWidth: 800, minHeight: 400, idealHeight: 600)
    .task(id: item.id) {
      if let root = item.workspaceRoot {
        let data = await Task.detached(priority: .userInitiated) { [url = item.url] in
          LocalReplyLink.read(url, root: root, limit: 64 * 1024 * 1024)
        }.value
        if !Task.isCancelled, let data { image = NSImage(data: data) }
      } else {
        image = NSImage(contentsOf: item.url)
      }
    }
  }
}

struct AttachmentStrip: View {
  let attachments: [WorkspaceAttachment]
  var trailing = false
  var onOpenImage: ((URL, String) -> Void)? = nil

  var body: some View {
    HStack(spacing: 8) {
      if trailing { Spacer(minLength: 0) }
      ForEach(attachments) { attachment in
        if attachment.isImage {
          let thumbnail = AttachmentThumbnail(id: attachment.id, source: .file(attachment.url), size: 108, radius: 10) {
            AttachmentCard(attachment: attachment)
          }
          .help(attachment.filename)
          if let onOpenImage {
            Button { onOpenImage(attachment.url, attachment.filename) } label: { thumbnail }
              .buttonStyle(.plain).accessibilityLabel(attachment.filename)
          } else {
            thumbnail
          }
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

/// Holds transcript row callbacks for the current thread. Identity stays stable so
/// `EquatableTranscriptRow` can skip previous rows when a new message is appended.
@MainActor final class MessageRowActionSink {
  var jumpTo: (UUID) -> Void = { _ in }
  var reply: (UUID) -> Void = { _ in }
  var retries: [UUID: () -> Void] = [:]
  var openArtifact: (ConversationArtifact) -> Void = { _ in }
  var openImage: (ImageLightboxItem) -> Void = { _ in }
  var openFile: (LocalFilePreviewItem) -> Void = { _ in }
  var react: (WorkspaceMessage, String) -> Void = { _, _ in }

  func retry(_ message: WorkspaceMessage) { retries[message.id]?() }
}

private struct EquatableTranscriptRow: View, Equatable {
  let message: WorkspaceMessage
  let isHighlighted: Bool
  let dateDivider: Bool
  let showUnreadDivider: Bool
  let avatar: AvatarStyle?
  let byline: String
  let canRetry: Bool
  let workingDirectory: String
  let isDirect: Bool
  let isArchived: Bool
  let showSpeakerIdentity: Bool
  let activity: LiveActivity?
  let handoff: TranscriptHandoff?
  let spacingAfter: CGFloat
  let actions: MessageRowActionSink
  let workspace: WorkspaceClient

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.message == rhs.message
      && lhs.isHighlighted == rhs.isHighlighted
      && lhs.dateDivider == rhs.dateDivider
      && lhs.showUnreadDivider == rhs.showUnreadDivider
      && lhs.avatar == rhs.avatar
      && lhs.byline == rhs.byline
      && lhs.canRetry == rhs.canRetry
      && lhs.workingDirectory == rhs.workingDirectory
      && lhs.isDirect == rhs.isDirect
      && lhs.isArchived == rhs.isArchived
      && lhs.showSpeakerIdentity == rhs.showSpeakerIdentity
      && lhs.activity == rhs.activity
      && lhs.handoff == rhs.handoff
      && lhs.spacingAfter == rhs.spacingAfter
      && ObjectIdentifier(lhs.actions) == ObjectIdentifier(rhs.actions)
      && ObjectIdentifier(lhs.workspace) == ObjectIdentifier(rhs.workspace)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: Theme.Metrics.turnSpacing) {
      if dateDivider {
        DaySeparator(date: message.createdAt)
      }
      if showUnreadDivider {
        HStack(spacing: 10) {
          Rectangle().fill(Theme.Palette.unread.opacity(0.28)).frame(height: 0.5)
          Text("新消息").font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.unread)
            .padding(.horizontal, 9).padding(.vertical, 3)
            .glassEffect(.regular.tint(Theme.Palette.glassTint), in: .capsule)
            .gHairlineBorder(999, color: Theme.Palette.unread.opacity(0.28))
          Rectangle().fill(Theme.Palette.unread.opacity(0.28)).frame(height: 0.5)
        }
        .padding(.horizontal, Theme.Metrics.gutter)
        .accessibilityElement(children: .combine)
      }
      if let handoff {
        HStack(spacing: 6) {
          Image(systemName: "arrow.left.arrow.right").font(.system(size: 10, weight: .medium))
          Text("上下文交接")
          T3HarnessMark(runtime: handoff.from.runtime, size: 13)
          Text(handoff.from.label)
          Image(systemName: "arrow.right").font(.system(size: 9, weight: .medium))
          T3HarnessMark(runtime: handoff.to.runtime, size: 13)
          Text(handoff.to.label)
        }
        .lineLimit(1).truncationMode(.middle)
        .font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textSecondary)
        .padding(.horizontal, Theme.Metrics.gutter)
        .padding(.vertical, 4)
      }
      MessageView(
        workspace: workspace,
        workspaceRoot: workingDirectory,
        message: message,
        agentName: byline,
        showSpeakerIdentity: showSpeakerIdentity,
        avatar: avatar,
        activity: activity,
        retry: canRetry ? { actions.retry(message) } : nil,
        isHighlighted: isHighlighted,
        jumpTo: { actions.jumpTo($0) },
        reply: isArchived ? nil : { actions.reply(message.id) },
        recallQueued: nil,
        openArtifact: { actions.openArtifact($0) },
        openImage: { actions.openImage($0) },
        openFile: { actions.openFile($0) },
        react: { actions.react(message, $0) }
      )
    }
    .padding(.bottom, spacingAfter)
  }
}

struct LocalFilePreviewItem: Identifiable, Equatable {
  let id = UUID()
  let target: ReplyMarkdown.LocalFileTarget
}

/// Same spoken-text cleanup `MessageView` uses for settled replies, including think-tag stripping.
private func assistantDisplayText(_ source: String) -> String {
  guard source.utf8.contains(UInt8(ascii: "<")) else { return source }
  var text = source
  while let start = text.range(of: "<think>", options: [.caseInsensitive]),
    let end = text.range(of: "</think>", options: [.caseInsensitive], range: start.upperBound..<text.endIndex)
  {
    text.removeSubrange(start.lowerBound..<end.upperBound)
  }
  if let dangling = text.range(of: "<think>", options: [.caseInsensitive]) {
    text.removeSubrange(dangling.lowerBound..<text.endIndex)
  }
  return text
}

/// Observes only one running message's stream box. Settled rows never mount this leaf.
private struct LiveStreamingReplyLeaf: View {
  let workspace: WorkspaceClient
  let messageID: UUID
  let fallbackText: String
  let workspaceRoot: String
  var startedAt: Date? = nil
  var pendingLabel: String = "正在思考"
  var showsPendingWhenEmpty = false
  let onOpenImage: (ImageLightboxItem) -> Void
  let onOpenFile: (LocalFilePreviewItem) -> Void

  var body: some View {
    let liveText = assistantDisplayText(
      workspace.liveStreamingText(for: messageID, fallback: fallbackText))
    if liveText.contains(where: { !$0.isWhitespace }) {
      ReplyMarkdownView(
        source: liveText, isStreaming: true, workspaceRoot: workspaceRoot,
        onOpenImage: { onOpenImage(ImageLightboxItem(url: $0, title: $1, workspaceRoot: workspaceRoot)) },
        onOpenFile: { onOpenFile(LocalFilePreviewItem(target: $0)) })
    } else if showsPendingWhenEmpty {
      PendingReplyStatus(startedAt: startedAt, label: pendingLabel)
    }
  }
}

/// Footer / spoken chrome for a running reply, observing only that message's stream box.
private struct LiveStreamingSpokenGate<Content: View>: View {
  let workspace: WorkspaceClient
  let messageID: UUID
  let fallbackText: String
  let snapshotSpoken: Bool
  @ViewBuilder let content: (Bool) -> Content

  var body: some View {
    let liveText = assistantDisplayText(
      workspace.liveStreamingText(for: messageID, fallback: fallbackText))
    content(snapshotSpoken || liveText.contains(where: { !$0.isWhitespace }))
  }
}

private struct MessageView: View {
  let workspace: WorkspaceClient
  let workspaceRoot: String

  private func replyBody(_ source: String, streaming: Bool) -> some View {
    ReplyMarkdownView(
      source: source, isStreaming: streaming, workspaceRoot: workspaceRoot,
      onOpenImage: { openImage(ImageLightboxItem(url: $0, title: $1, workspaceRoot: workspaceRoot)) },
      onOpenFile: { openFile(LocalFilePreviewItem(target: $0)) })
  }

  @ViewBuilder
  private func streamingReplyOrThinking(fallbackText: String, showsPendingWhenEmpty: Bool) -> some View {
    let pendingLabel = activity?.stage.label ?? "正在思考"
    VStack(alignment: .leading, spacing: 0) {
      if showsPendingWhenEmpty {
        LiveStreamingSpokenGate(
          workspace: workspace, messageID: message.id, fallbackText: fallbackText,
          snapshotSpoken: fallbackText.contains { !$0.isWhitespace }
        ) { spoken in
          if !spoken {
            GrokThinkingStatus(label: pendingLabel)
          }
        }
      }
      LiveStreamingReplyLeaf(
        workspace: workspace, messageID: message.id, fallbackText: fallbackText,
        workspaceRoot: workspaceRoot, startedAt: activity?.startedAt,
        pendingLabel: pendingLabel, showsPendingWhenEmpty: false,
        onOpenImage: openImage, onOpenFile: openFile)
    }
  }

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
  let openImage: (ImageLightboxItem) -> Void
  let openFile: (LocalFilePreviewItem) -> Void
  let react: (String) -> Void

  @State private var hovering = false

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

  private var messageContent: some View {
    VStack(alignment: isUser ? .trailing : .leading, spacing: 8) {
      if isUser {
        VStack(alignment: .trailing, spacing: 4) {
          if let quoted = message.quotedMessage { quoteJump(quoted) }
          if !message.attachments.isEmpty {
            AttachmentStrip(attachments: message.orderedAttachments, trailing: true) { url, title in
              openImage(ImageLightboxItem(url: url, title: title))
            }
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
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(Theme.Palette.bubbleUser, in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusBubble, style: .continuous))
            .overlay {
              RoundedRectangle(cornerRadius: Theme.Metrics.radiusBubble, style: .continuous)
                .strokeBorder(Theme.Palette.bubbleUserBorder, lineWidth: 0.5)
                .allowsHitTesting(false)
            }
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
          if let error = message.run?.errorMessage, !message.isWorkerTask || message.run?.status == .failed {
            Text(error).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.danger)
              .textSelection(.enabled).padding(.horizontal, 12).padding(.vertical, 9)
              .background(Theme.Palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
              .gHairlineBorder(10, color: Theme.Palette.danger.opacity(0.25))
          }
          if message.isWorkerTask {
            if running {
              LiveStreamingReplyLeaf(
                workspace: workspace, messageID: message.id, fallbackText: message.text,
                workspaceRoot: workspaceRoot, onOpenImage: openImage, onOpenFile: openFile)
            } else {
              let text = message.run?.status == .completed ? cleanWorkerReplyText : message.text
              if text.contains(where: { !$0.isWhitespace }) {
                replyBody(assistantDisplayText(text), streaming: false)
              }
            }
          } else {
            if !turns.isEmpty {
              VStack(alignment: .leading, spacing: Theme.Metrics.bubbleSpacing) {
                ForEach(turns) { bubble in
                  let spoken = bubble.text.contains { !$0.isWhitespace }
                  if !bubble.rows.isEmpty {
                    TimelineView(
                      rows: bubble.rows,
                      isRunning: running && bubble.id == turns.last?.id,
                      stage: stage,
                      showsThinkingPreview: true, runDuration: message.run?.duration,
                      thinkingDuration: bubble.thinkingDuration,
                      thinkingStartedAt: running && bubble.id == turns.last?.id ? activity?.startedAt : nil)
                      .equatable()
                  }
                  if running && bubble.id == turns.last?.id {
                    streamingReplyOrThinking(
                      fallbackText: bubble.text, showsPendingWhenEmpty: !hasSpoken)
                  } else if spoken {
                    replyBody(assistantDisplayText(bubble.text), streaming: false)
                  }
                }
              }
            } else if running {
              streamingReplyOrThinking(fallbackText: message.text, showsPendingWhenEmpty: true)
            }
          }
          if running && !message.isWorkerTask {
            LiveStreamingSpokenGate(
              workspace: workspace, messageID: message.id, fallbackText: message.text,
              snapshotSpoken: hasSpoken
            ) { spoken in
              if spoken && showSpeakerIdentity {
                speakerFooter(running: true)
              }
            }
          } else if hasSpoken && showSpeakerIdentity {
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
          if running && !message.isWorkerTask {
            LiveStreamingSpokenGate(
              workspace: workspace, messageID: message.id, fallbackText: message.text,
              snapshotSpoken: hasSpoken
            ) { spoken in
              if spoken && !showSpeakerIdentity {
                HStack(spacing: 8) {
                  statusCaption
                }
                .frame(minHeight: 18)
              }
            }
          } else if (message.isWorkerTask || (message.run != nil && message.run?.status != .completed))
            && (!running || !hasSpoken || !showSpeakerIdentity)
            && !(running && !hasSpoken && !separateWorkerBody) {
            HStack(spacing: 8) {
              statusCaption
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
    }
  }

  var body: some View {
    // Keep a dedicated 22pt row even while unhovered so hovering never shifts or obscures text,
    // without building Menu/ShareLink subviews for every idle message in the transcript.
    VStack(alignment: isUser ? .trailing : .leading, spacing: TranscriptMetrics.actionGap) {
      messageContent
      Group {
        if hovering || voiceOver {
          actions
            .padding(.horizontal, 6).frame(height: TranscriptMetrics.actionHeight)
            .background(Theme.Palette.surfaceRaised.opacity(0.94), in: Capsule())
            .overlay { Capsule().strokeBorder(Theme.Palette.hairline, lineWidth: 0.5) }
            .transition(.opacity)
        } else {
          Color.clear.frame(height: TranscriptMetrics.actionHeight)
        }
      }
      .frame(height: TranscriptMetrics.actionHeight)
      .gAnimation(Theme.Motion.ease(Theme.Motion.hoverReveal), value: hovering)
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
    // Include the transcript gutter in the hover and hit-test region.
    .padding(.horizontal, Theme.Metrics.gutter)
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
  private static let statusOrder: [DelegationStatus] = [.running, .queued, .waiting, .paused]

  private var activeJobs: [WorkspaceMessage] {
    let jobs = workers.filter { store.workspaceWorkerPermission(for: $0.id) == nil }
    return Self.statusOrder.flatMap { status in jobs.filter { jobStatus($0) == status } }
  }

  /// Always one of `statusOrder`. A suspended job keeps its old run, so its own status wins.
  private func jobStatus(_ worker: WorkspaceMessage) -> DelegationStatus {
    if let status = worker.delegationStatus, status == .waiting || status == .paused { return status }
    return worker.run == nil ? .queued : .running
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
      let jobs = activeJobs
      if !jobs.isEmpty {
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
          progressHeader(jobs)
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
    let workers = activeJobs
    let multiple = workers.count > 1
    return VStack(alignment: .leading, spacing: 10) {
      ForEach(workers) { worker in
        let activity = store.workspaceActivity(forMessage: worker.id)
        let trace = worker.liveTraceRows
        let status = jobStatus(worker)
        VStack(alignment: .leading, spacing: 6) {
          if multiple {
            HStack(spacing: 6) {
              jobIndicator(status)
              progressLabel(store.workspaceOriginPrompt(for: worker.id, in: threadID), worker: worker)
              jobActions(worker)
            }
          }
          if worker.run == nil || (trace.isEmpty && status != .running) {
            if !multiple {
              Text(worker.run == nil ? "尚未开始" : "暂无进度").font(Theme.Typography.meta)
                .foregroundStyle(Theme.Palette.textSecondary)
            }
          } else if trace.isEmpty {
            Text("开始…").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
          } else {
            TimelineView(rows: trace, isRunning: worker.run?.status == .running, stage: activity?.stage,
              showsDisclosure: multiple)
              .equatable()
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
          jobIndicator(workers.first.map { jobStatus($0) } ?? .queued)
          progressLabel(worker.map { store.workspaceOriginPrompt(for: $0.id, in: threadID) }
            ?? summaryTitle(workers), worker: worker, count: workers.count)
          Image(systemName: expanded ? "chevron.down" : "chevron.up")
            .font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Theme.Palette.textTertiary)
        }.contentShape(Rectangle())
      }.buttonStyle(.plain).help(expanded ? "收起进度" : "展开进度")
      if let worker { jobActions(worker) }
    }
    .padding(.horizontal, 12).padding(.vertical, 7)
  }

  private func summaryTitle(_ workers: [WorkspaceMessage]) -> String {
    Self.statusOrder.compactMap { status -> String? in
      let count = workers.count { jobStatus($0) == status }
      guard count > 0 else { return nil }
      let label: String = switch status {
      case .queued: "排队中"
      case .waiting: "等待中"
      case .paused: "已暂停"
      default: "进行中"
      }
      return "\(count) 个\(label)"
    }.joined(separator: " · ")
  }

  @ViewBuilder private func jobIndicator(_ status: DelegationStatus) -> some View {
    switch status {
    case .queued: statusIcon("clock")
    case .waiting: statusIcon("hourglass")
    case .paused: statusIcon("pause.circle")
    default: BreathingDot()
    }
  }

  private func statusIcon(_ symbol: String) -> some View {
    Image(systemName: symbol).font(.system(size: 10)).foregroundStyle(Theme.Palette.textTertiary)
      .frame(width: 12, height: 12).accessibilityHidden(true)
  }

  @ViewBuilder private func progressLabel(_ title: String, worker: WorkspaceMessage?, count: Int = 1) -> some View {
    Text(title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
      .contentTransition(.numericText())
      .gAnimation(Theme.Motion.snappy, value: count)
    Spacer(minLength: 4)
    if let worker {
      let status = jobStatus(worker)
      if status != .running {
        Text(status == .queued ? "排队中" : status == .waiting ? "等待事件" : "已暂停")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textTertiary).lineLimit(1)
      } else if let activity = store.workspaceActivity(forMessage: worker.id) {
        let stage = activity.stage == .waitingForBackgroundCommand ? "等待命令" : activity.stage.label
        let steps = worker.run?.steps.count ?? 0
        Text(steps > 1 ? "\(stage) · \(steps) 步" : stage)
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
          .contentTransition(.numericText())
          .gAnimation(Theme.Motion.snappy, value: steps)
        ElapsedLabel(startedAt: activity.startedAt, size: 10.5)
      }
    }
  }

  private func jobActions(_ worker: WorkspaceMessage) -> some View {
    let status = jobStatus(worker)
    return HStack(spacing: 8) {
      if status == .running || status == .queued {
        jobButton("暂停", worker, .pauseWorker(messageID: worker.id))
      } else {
        jobButton("继续", worker, .resumeWorker(messageID: worker.id))
      }
      jobButton("停止", worker, .stopWorker(messageID: worker.id))
    }
  }

  private func jobButton(_ title: String, _ worker: WorkspaceMessage, _ command: WorkspaceCommandBody) -> some View {
    Button(title) { _ = store.workspaceClient.apply(command) }.buttonStyle(.borderless)
      .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      .accessibilityLabel("\(title) \(store.workspaceOriginPrompt(for: worker.id, in: threadID))")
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
