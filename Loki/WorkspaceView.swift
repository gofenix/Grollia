import AppKit
import LokiCore
import SwiftUI

struct SearchMessageJump: Equatable {
  let messageID: UUID
  let requestID = UUID()
}

private struct MessageSearchRequest: Equatable {
  let query: String
  let archived: Bool
}

private struct MessageSearchMatch: Identifiable {
  let id: UUID
  let threadID: UUID
  let title: String
  let excerpt: String
}

private enum MessageSearchResult {
  case matches([MessageSearchMatch])
  case unavailable
}

private struct RosterOrganization: Codable, Equatable {
  struct Group: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
  }

  var pinned: Set<UUID> = []
  var groups: [Group] = []
  var groupByThread: [UUID: UUID] = [:]
  // Manual unread survives at the tail until explicitly cleared.
  var manualUnread: Set<UUID> = []
}

private final class RosterOrganizationCache {
  var data: Data?
  var value = RosterOrganization()
}

private struct RosterGroupEdit: Identifiable {
  let id = UUID()
  var groupID: UUID?
  var threadID: UUID?
}

struct WorkspaceView: View {
  @Environment(\.scenePhase) private var scenePhase
  @State private var store: SessionStore
  private var workspace: WorkspaceClient { store.workspaceClient }
  let navigation: LokiNavigation
  @State private var selection: UUID?
  @State private var search = ""
  @State private var searchedMessages: (request: MessageSearchRequest, result: MessageSearchResult)?
  @State private var messageJump: (threadID: UUID, jump: SearchMessageJump)?
  @AppStorage("mainBotID") private var mainBotID = ""
  @AppStorage("rosterOrganization") private var rosterOrganizationData = Data()
  @State private var rosterOrganizationCache = RosterOrganizationCache()
  @State private var groupEdit: RosterGroupEdit?
  @State private var showArchived = false
  @State private var showRoom = false
  @State private var showConnections = false
  @State private var showNewBot = false
  // Track split visibility so our custom toggle can always reopen the sidebar.
  @State private var columnVisibility: NavigationSplitViewVisibility = .all
  @AppStorage("rosterCompact") private var rosterCompact = false
  @State private var searchOpen = false
  @State private var restoreSearchFocus: (() -> Void)?
  @FocusState private var searching: Bool
  @State private var trafficLightClearance: CGFloat = 80
  @State private var chromeTopInset: CGFloat = 5

  init(store: SessionStore, navigation: LokiNavigation) {
    _store = State(initialValue: store)
    self.navigation = navigation
  }

  private var threads: [WorkspaceThread] { workspace.catalog.threads }
  private var agents: [WorkspaceAgent] { workspace.catalog.agents }
  private var selectedThread: WorkspaceThread? { threads.first { $0.id == selection } }

  private func home(_ bot: WorkspaceAgent) -> WorkspaceThread? {
    bot.botThreadID.flatMap { id in threads.first { $0.id == id } }
  }

  private func createBot(name: String, avatar: AvatarStyle) {
    let defaults = NewBotDefaults.resolve(selected: selectedThread, recent: threads, agents: agents)
    let created = workspace.apply(.createBot(
      name: name, runtime: defaults.runtime,
      workdir: FileManager.default.homeDirectoryForCurrentUser.path,
      shape: avatar.shape.rawValue, color: avatar.color.rawValue,
      model: defaults.selection.model, effort: defaults.selection.effort))
    guard created.succeeded, let botID = created.createdID, let bot = workspace.agent(botID) else { return }
    showNewBot = false
    if let thread = home(bot) { selection = thread.id }
  }

  private func repairBotHomes() {
    for bot in agents where home(bot) == nil { _ = workspace.apply(.ensureHomeThread(agentID: bot.id)) }
  }

  private func startNewBot() {
    showNewBot = true
  }

  private var roster: [WorkspaceRosterEntry] {
    let entries = workspace.roster(archived: showArchived)
    guard !showArchived else { return entries }
    return entries.filter { entry in
      guard let runtime = entry.bot?.runtime else { return true }
      return !runtime.isTemporarilyHidden
    }
  }

  private func isTemporarilyHiddenThread(_ threadID: UUID) -> Bool {
    guard let thread = threads.first(where: { $0.id == threadID }), thread.kind == .direct else {
      return false
    }
    if let bot = workspace.bot(of: thread) { return bot.runtime.isTemporarilyHidden }
    if let agentID = thread.agentID, let agent = workspace.agent(agentID) {
      return agent.runtime.isTemporarilyHidden
    }
    return false
  }

  private func restoreVisibleSelectionIfNeeded() {
    let entries = roster
    let hiddenSelection = !showArchived && (selection.map(isTemporarilyHiddenThread) ?? false)
    guard selection == nil || hiddenSelection else { return }
    if selection == nil,
      let main = entries.first(where: { $0.bot?.id.uuidString == mainBotID })
    {
      selection = main.id
      return
    }
    selection = entries.first(where: { $0.bot?.runtime == .pi })?.id ?? entries.first?.id
  }

  private var rosterOrganization: RosterOrganization {
    if rosterOrganizationCache.data == rosterOrganizationData {
      return rosterOrganizationCache.value
    }
    let decoded = (try? JSONDecoder().decode(RosterOrganization.self, from: rosterOrganizationData)) ?? .init()
    rosterOrganizationCache.data = rosterOrganizationData
    rosterOrganizationCache.value = decoded
    return decoded
  }

  private func updateRoster(_ change: (inout RosterOrganization) -> Void) {
    let current = rosterOrganization
    var updated = current
    change(&updated)
    guard current != updated, let data = try? JSONEncoder().encode(updated) else { return }
    rosterOrganizationData = data
  }

  private func openGroupEditor(group: RosterOrganization.Group? = nil, threadID: UUID? = nil) {
    groupEdit = RosterGroupEdit(groupID: group?.id, threadID: threadID)
  }

  private func clearManualUnread(for threadID: UUID) {
    updateRoster { $0.manualUnread.remove(threadID) }
  }

  private func openNextUnread() {
    guard let entry = nextUnreadEntry else { return }
    openConversation(entry.thread.id)
  }

  private var nextUnreadEntry: WorkspaceRosterEntry? {
    nextUnreadEntry(in: roster, organization: rosterOrganization)
  }

  private func nextUnreadEntry(
    in entries: [WorkspaceRosterEntry], organization: RosterOrganization
  ) -> WorkspaceRosterEntry? {
    entries.first { entry in
      let thread = entry.thread
      return organization.manualUnread.contains(thread.id)
        || thread.firstUnreadReplySequence != nil
        || thread.hasUnreadTaskUpdate == true || thread.hasUnreadTaskFailure == true
    }
  }

  private var searchRequest: MessageSearchRequest {
    MessageSearchRequest(
      query: search.trimmingCharacters(in: .whitespacesAndNewlines), archived: showArchived)
  }

  private func searchMessages(_ request: MessageSearchRequest) -> MessageSearchResult {
    let query = request.query
    let archived = request.archived
    guard let matches = workspace.search(query: query, archived: archived) else { return .unavailable }
    return .matches(matches.compactMap { match in
      guard archived || !isTemporarilyHiddenThread(match.threadID) else { return nil }
      return MessageSearchMatch(id: match.id, threadID: match.threadID, title: match.title, excerpt: match.excerpt)
    })
  }

  private func searchExcerpt(_ text: String, query: String) -> String {
    guard let match = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
      locale: .current) else {
      return String(text.prefix(120))
    }
    let start = text.index(match.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
    let end = text.index(match.upperBound, offsetBy: 64, limitedBy: text.endIndex) ?? text.endIndex
    let excerpt = String(text[start..<end].prefix(180))
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return (start > text.startIndex ? "…" : "") + excerpt + (end < text.endIndex ? "…" : "")
  }

  private func openConversation(_ threadID: UUID, at messageID: UUID? = nil) {
    clearManualUnread(for: threadID)
    messageJump = messageID.map { (threadID, SearchMessageJump(messageID: $0)) }
    selection = threadID
    closeSearch()
  }

  private func submitSearch() {
    let request = searchRequest
    guard !request.query.isEmpty else { return }
    if let conversation = roster.first(where: {
      $0.thread.title.localizedStandardContains(request.query)
        || $0.bot?.name.localizedStandardContains(request.query) == true
    }) {
      openConversation(conversation.id)
    } else {
      let result = searchedMessages.flatMap { $0.request == request ? $0.result : nil }
        ?? searchMessages(request)
      if case .matches(let matches) = result, let message = matches.first {
        openConversation(message.threadID, at: message.id)
      } else {
        searchedMessages = (request, result)
      }
    }
  }

  private func rosterHeader(hasUnread: Bool) -> some View {
    GlassEffectContainer(spacing: 5) {
      if rosterCompact {
        VStack(spacing: 6) {
          ForEach(0..<4, id: \.self) { index in
            railControl(index, hasUnread: hasUnread)
          }
        }
        .frame(maxWidth: .infinity)
        // The rail is narrower than the titlebar controls, so clear them vertically.
        .padding(.top, chromeTopInset + 36)
      } else {
        HStack(spacing: 10) {
          Spacer(minLength: trafficLightClearance)
          searchButton
          newMenu(hasUnread: hasUnread)
        }
        .padding(.trailing, 16).frame(height: 54)
      }
    }
    .padding(.bottom, rosterCompact ? 8 : 0)
  }

  private var sidebarToggle: some View {
    let collapsed = columnVisibility == .detailOnly
    return chromeButton("sidebar.left", label: collapsed ? "显示侧栏" : "折叠侧栏") {
      columnVisibility = collapsed ? .all : .detailOnly
    }
  }

  private var searchButton: some View {
    chromeButton("magnifyingglass", label: "搜索") {
      if let window = NSApp.keyWindow { openSearch(in: window) }
    }
  }

  private func chromeButton(_ symbol: String, label: String, help: String? = nil,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) { RosterChromeGlyph(symbol: symbol) }
      .buttonStyle(.plain)
      .glassEffect(.regular.interactive(), in: .circle)
      .accessibilityLabel(label).help(help ?? label)
  }

  @ViewBuilder private func railControl(_ index: Int, hasUnread: Bool) -> some View {
    switch index {
    case 0: sidebarToggle
    case 1: newMenu(hasUnread: hasUnread)
    case 2: searchButton
    default: archiveButton
    }
  }

  private var archiveLabel: String { showArchived ? "隐藏已归档" : "显示已归档" }

  private var archiveButton: some View {
    chromeButton(showArchived ? "archivebox.fill" : "archivebox", label: archiveLabel) {
      showArchived.toggle()
    }
  }

  private func newMenu(hasUnread: Bool) -> some View {
    Menu {
      Button("创建 Bot", systemImage: "sparkles") { startNewBot() }
      Button("创建群聊", systemImage: "person.2.badge.plus") { showRoom = true }
      if !showArchived { Button("新建分组…", systemImage: "folder.badge.plus") { openGroupEditor() } }
      Divider()
      Button(archiveLabel, systemImage: "archivebox") { showArchived.toggle() }
      Button("查看未读", systemImage: "circle.fill") { openNextUnread() }
        .disabled(!hasUnread)
      Divider()
      if !rosterCompact {
        Button("隐藏侧栏", systemImage: "sidebar.left") { columnVisibility = .detailOnly }
      }
      Button(rosterCompact ? "展开侧栏" : "紧凑侧栏", systemImage: "sidebar.left") {
        rosterCompact.toggle()
      }
      Divider()
      Button("应用连接…", systemImage: "link") { showConnections = true }
    } label: {
      RosterChromeGlyph(symbol: "plus")
    }
    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 28, height: 28)
    .glassEffect(.regular.interactive(), in: .circle).accessibilityLabel("新建与更多")
    .help("新建 Bot、群聊或分组")
  }

  private func openSearch(in window: NSWindow) {
    guard !searchOpen else { return }
    if let editor = window.firstResponder as? NSTextView {
      let target = editor.isFieldEditor ? editor.delegate as? NSView : editor
      let range = editor.selectedRange()
      restoreSearchFocus = { [weak window, weak target] in
        guard let window, let target, target.window === window, window.isKeyWindow,
          window.attachedSheet == nil, window.makeFirstResponder(target) else { return }
        if let text = window.firstResponder as? NSTextView, NSMaxRange(range) <= text.string.utf16.count {
          text.setSelectedRange(range)
        }
      }
    }
    searchOpen = true
    searching = true
  }

  private func closeSearch() {
    restoreSearchFocus = nil
    search = ""
    searchedMessages = nil
    searching = false
    searchOpen = false
  }

  var body: some View {
    let entries = roster
    let organization = rosterOrganization
    let request = searchRequest
    let hasUnread = nextUnreadEntry(in: entries, organization: organization) != nil
    NavigationSplitView(columnVisibility: $columnVisibility) {
      VStack(spacing: 0) {
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(spacing: 4) {
              organizedRows(entries, organization: organization)
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
          }
          .focusable()
          .focusEffectDisabled()
          .onMoveCommand { direction in
            guard direction == .up || direction == .down else { return }
            let ids = rosterOrder(entries, organization: organization)
            guard !ids.isEmpty else { return }
            let offset = direction == .up ? -1 : 1
            let current = selection.flatMap { ids.firstIndex(of: $0) }
            let next = current.map { min(max($0 + offset, 0), ids.count - 1) }
              ?? (direction == .up ? ids.count - 1 : 0)
            selectRosterThread(ids[next])
            proxy.scrollTo(ids[next])
          }
          .gAnimation(Theme.Motion.rosterFade, value: entries.map(\.id))
          .safeAreaBar(edge: .top) { rosterHeader(hasUnread: hasUnread) }
        }
        if request.query.isEmpty, entries.isEmpty {
          VStack(spacing: 8) {
            if !rosterCompact || !showArchived { LokiMark(size: 26).accessibilityHidden(true) }
            if !rosterCompact {
              Text(showArchived ? "没有已归档的会话" : "还没有 Bot").font(Theme.Typography.metaMedium)
                .foregroundStyle(Theme.Palette.textPrimary)
            }
            if !showArchived {
              if rosterCompact {
                GlassEffectContainer { chromeButton("plus", label: "新建 Bot", action: startNewBot) }
              } else {
                Button("新建 Bot", systemImage: "plus", action: startNewBot)
                  .buttonStyle(PrimaryButtonStyle(compact: true))
              }
            }
          }
          .padding(.horizontal, rosterCompact ? 4 : 18).padding(.vertical, 12)
        }
        Spacer(minLength: 0)
        Group {
          if rosterCompact {
            LokiMark(size: 21).padding(.vertical, 10).accessibilityLabel("Loki")
          } else {
            GlassEffectContainer(spacing: 5) {
              HStack(spacing: 10) {
                HStack(spacing: 8) {
                  LokiMark(size: 21).frame(width: 26, height: 26)
                  Text("Loki").font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textPrimary)
                }
                Spacer(minLength: 0)
                archiveButton
              }
              .padding(.horizontal, 16).frame(height: 54)
            }
          }
        }
        .frame(maxWidth: .infinity)
      }
      .ignoresSafeArea(edges: .top)
      // The sidebar owns this item. Removing it at the split level leaves it over the + menu.
      .toolbar(removing: .sidebarToggle)
      .navigationSplitViewColumnWidth(
        min: rosterCompact ? Theme.Metrics.rosterCompactWidth : 245,
        ideal: rosterCompact ? Theme.Metrics.rosterCompactWidth : 292,
        max: rosterCompact ? Theme.Metrics.rosterCompactWidth : 340)
    } detail: {
      Group {
        if let thread = selectedThread {
          ConversationView(
            threadID: thread.id, store: store,
            searchJump: messageJump?.threadID == thread.id ? messageJump?.jump : nil,
            leadingClearance: columnVisibility == .detailOnly ? trafficLightClearance + 42 : 0)
            .id(thread.id)
        } else {
          VStack(spacing: 10) {
            Spacer(minLength: 0)
            LokiMark(size: 42)
            Text("选择一个会话").font(Theme.Typography.h3).foregroundStyle(Theme.Palette.textPrimary)
            Button("新建 Bot", systemImage: "plus", action: startNewBot)
              .buttonStyle(PrimaryButtonStyle(compact: true))
            Spacer(minLength: 0)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
      .background(Theme.Palette.canvas)
      .overlay(alignment: .topLeading) {
        if columnVisibility == .detailOnly {
          GlassEffectContainer { sidebarToggle }
            .padding(.leading, trafficLightClearance).padding(.top, chromeTopInset)
        }
      }
      .ignoresSafeArea(edges: .top)
    }
    .gAnimation(Theme.Motion.smooth, value: rosterCompact)
    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    .background(SidebarToggleRemover(trafficLightClearance: $trafficLightClearance, chromeTopInset: $chromeTopInset))
    .onChange(of: scenePhase) { _, phase in
      guard phase != .active else { return }
      workspace.syncAllDrafts()
    }
    .sheet(isPresented: $showRoom) {
      NewRoomSheetView(
        agents: agents.filter {
          RuntimeCapabilities.supportsWorker($0.runtime) && !$0.runtime.isTemporarilyHidden
        },
        onCancel: { showRoom = false },
        onCreate: { chosenIDs in
          let created = workspace.apply(.createRoom(
            title: "群聊", agentIDs: agents.filter { chosenIDs.contains($0.id) }.map(\.id)))
          if created.succeeded, let roomID = created.createdID {
            selection = roomID
            showRoom = false
          }
        })
    }
    .sheet(item: $groupEdit) { edit in
      let initial = edit.groupID.flatMap { id in rosterOrganization.groups.first { $0.id == id }?.name } ?? ""
      GroupEditorSheetView(
        edit: edit,
        initialName: initial,
        existingGroups: rosterOrganization.groups,
        onCancel: { groupEdit = nil },
        onSave: { name in
          updateRoster {
            if let groupID = edit.groupID {
              guard let index = $0.groups.firstIndex(where: { $0.id == groupID }) else { return }
              $0.groups[index].name = name
            } else {
              let group = RosterOrganization.Group(id: UUID(), name: name)
              $0.groups.append(group)
              if let id = edit.threadID { $0.groupByThread[id] = group.id }
            }
          }
          groupEdit = nil
        })
    }
    .sheet(isPresented: $showNewBot) {
      NewBotSheetView(
        onCancel: { showNewBot = false },
        onCreate: { name, avatar in createBot(name: name, avatar: avatar) })
    }
    .overlay {
      if searchOpen {
        SearchCommandPalette(
          query: $search,
          searching: $searching,
          entries: entries,
          request: request,
          searchedMessages: searchedMessages,
          selectedThreadID: selection,
          onSubmit: submitSearch,
          onClose: {
            let restore = restoreSearchFocus
            closeSearch()
            DispatchQueue.main.async { if !searchOpen { restore?() } }
          },
          openConversation: { id in openConversation(id) },
          openMessage: { threadID, messageID in openConversation(threadID, at: messageID) },
          newBot: {
            closeSearch()
            startNewBot()
          },
          newGroup: {
            closeSearch()
            showRoom = true
          },
          markUnread: {
            if let id = selection {
              updateRoster { $0.manualUnread.insert(id) }
            }
            closeSearch()
          },
          openConnections: {
            closeSearch()
            showConnections = true
          },
          rosterContent: { entry, highlighted in
            AnyView(rosterContent(entry, organization: organization, inPalette: true, highlighted: highlighted))
          }
        )
        .transition(.asymmetric(
          insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .top)), removal: .opacity))
      }
    }
    .gAnimation(Theme.Motion.snappy, value: searchOpen)
    .sheet(isPresented: $showConnections) { AppConnectionsSheet() }
    .tint(Theme.Palette.accent)
    .frame(minWidth: 820, minHeight: 620)
    .onAppear {
      repairBotHomes()
      restoreVisibleSelectionIfNeeded()
    }
    .onChange(of: selection) { _, active in
      if messageJump?.threadID != active { messageJump = nil }
      restoreVisibleSelectionIfNeeded()
    }
    .onChange(of: showArchived) { _, _ in
      restoreVisibleSelectionIfNeeded()
    }
    .onChange(of: navigation.pending, initial: true) { _, request in
      guard let request else { return }
      navigation.pending = nil
      let target = request.destination
      guard let thread = threads.first(where: { $0.id == target.threadID }) else { return }
      showArchived = thread.archived
      let messageID = target.messageID.flatMap { id in
        workspace.messages(in: thread.id).first { $0.id == id && !$0.hidden }?.id
      }
      openConversation(thread.id, at: messageID)
    }
    .task(id: request) {
      guard !request.query.isEmpty else {
        searchedMessages = nil
        return
      }
      do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
      guard !Task.isCancelled else { return }
      searchedMessages = (request, searchMessages(request))
    }
    .alert(
      "未能完成操作",
      isPresented: Binding(
        get: { store.errorMessage != nil },
        set: { if !$0 { store.errorMessage = nil } })
    ) {
      Button("好") { store.errorMessage = nil }
    } message: {
      Text(store.errorMessage ?? "")
    }
  }

  @ViewBuilder private func organizedRows(
    _ entries: [WorkspaceRosterEntry], organization: RosterOrganization
  ) -> some View {
    if showArchived {
      rosterRows(entries, organization: organization)
    } else {
      let pinned = entries.filter { organization.pinned.contains($0.id) }
      let otherRows = Dictionary(grouping: entries.lazy.filter { !organization.pinned.contains($0.id) }) {
        organization.groupByThread[$0.id]
      }
      if !pinned.isEmpty {
        Section {
          rosterRows(pinned, organization: organization)
        } header: {
          if rosterCompact { EmptyView() } else { rosterSectionTitle("置顶") }
        }
      }
      ForEach(organization.groups) { group in
        Section {
          let grouped = otherRows[group.id] ?? []
          if grouped.isEmpty {
            searchStatus("暂无会话")
          } else {
            rosterRows(grouped, organization: organization)
          }
        } header: {
          if rosterCompact { EmptyView() } else {
            rosterSectionTitle(group.name).contentShape(Rectangle())
              .contextMenu {
                Button("重命名分组…", systemImage: "pencil") { openGroupEditor(group: group) }
                Button("移除分组（保留会话）", systemImage: "folder.badge.minus") {
                  updateRoster {
                    $0.groups.removeAll { $0.id == group.id }
                    $0.groupByThread = $0.groupByThread.filter { $0.value != group.id }
                  }
                }
              }
          }
        }
      }
      if let ungrouped = otherRows[nil], !ungrouped.isEmpty {
        if organization.groups.isEmpty {
          rosterRows(ungrouped, organization: organization)
        } else {
          Section {
            rosterRows(ungrouped, organization: organization)
          } header: {
            if rosterCompact { EmptyView() } else { rosterSectionTitle("未分组") }
          }
        }
      }
    }
  }

  private func rosterOrder(_ entries: [WorkspaceRosterEntry], organization: RosterOrganization) -> [UUID] {
    guard !showArchived else { return entries.map(\.id) }
    let pinned = entries.filter { organization.pinned.contains($0.id) }
    let other = Dictionary(grouping: entries.filter { !organization.pinned.contains($0.id) }) {
      organization.groupByThread[$0.id]
    }
    return (pinned + organization.groups.flatMap { other[$0.id] ?? [] } + (other[nil] ?? [])).map(\.id)
  }

  private func selectRosterThread(_ id: UUID) {
    selection = id
    clearManualUnread(for: id)
  }

  private func rosterRows(
    _ entries: [WorkspaceRosterEntry], organization: RosterOrganization
  ) -> some View {
    ForEach(entries) { entry in
      WorkspaceRosterEntryButton(selected: selection == entry.id, compact: rosterCompact) {
        if selection == entry.id, let event = NSApp.currentEvent,
          event.type == .leftMouseUp, event.clickCount == 2 {
          NotificationCenter.default.post(name: .init("LokiScrollToLatest"), object: entry.thread.id)
        } else {
          selectRosterThread(entry.id)
        }
      } label: {
        rosterContent(entry, organization: organization)
      } actions: {
        conversationActions(for: entry, organization: organization)
      }
      .transition(.opacity)
    }
  }

  private func rosterContent(_ entry: WorkspaceRosterEntry, organization: RosterOrganization,
    inPalette: Bool = false, highlighted: Bool = false
  ) -> some View {
    RosterRow(entry: entry, store: store, isMainBot: entry.bot?.id.uuidString == mainBotID,
      isPinned: !showArchived && organization.pinned.contains(entry.id),
      isManuallyUnread: organization.manualUnread.contains(entry.id), compact: rosterCompact && !inPalette,
      highlighted: inPalette && highlighted)
  }

  private func rosterSectionTitle(_ title: String) -> some View {
    Text(title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textTertiary)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 6).padding(.vertical, 4)
  }

  private func searchStatus(_ label: String) -> some View {
    Text(label).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      .padding(.horizontal, 6).padding(.vertical, 7)
  }

  @ViewBuilder private func conversationActions(
    for entry: WorkspaceRosterEntry, organization: RosterOrganization
  ) -> some View {
    let thread = entry.thread
    let isPinned = organization.pinned.contains(thread.id)
    let isUnread = organization.manualUnread.contains(thread.id)
      || thread.firstUnreadReplySequence != nil
      || thread.hasUnreadTaskUpdate == true || thread.hasUnreadTaskFailure == true
    if !thread.archived {
      Button(isPinned ? "取消置顶" : "置顶会话", systemImage: isPinned ? "pin.slash" : "pin") {
        updateRoster {
          if isPinned { $0.pinned.remove(thread.id) } else { $0.pinned.insert(thread.id) }
        }
      }
      Menu("移到分组", systemImage: "folder") {
        ForEach(organization.groups) { group in
          Button {
            updateRoster { $0.groupByThread[thread.id] = group.id }
          } label: {
            if organization.groupByThread[thread.id] == group.id {
              Label(group.name, systemImage: "checkmark")
            } else {
              Text(group.name)
            }
          }
        }
        if organization.groupByThread[thread.id] != nil {
          Button("移出分组") {
            updateRoster { $0.groupByThread[thread.id] = nil }
          }
        }
        if !organization.groups.isEmpty { Divider() }
        Button("新建分组…", systemImage: "folder.badge.plus") { openGroupEditor(threadID: thread.id) }
      }
    }
    Button(isUnread ? "标记为已读" : "标记为未读", systemImage: isUnread ? "envelope.open" : "envelope") {
      if isUnread {
        clearManualUnread(for: thread.id)
        _ = workspace.apply(.markRepliesRead(threadID: thread.id, through: .max))
        _ = workspace.apply(.markTaskUpdatesRead(threadID: thread.id))
      } else {
        updateRoster { $0.manualUnread.insert(thread.id) }
      }
    }
    Divider()
    if let bot = entry.bot, !thread.archived {
      let isMainBot = bot.id.uuidString == mainBotID
      Button(isMainBot ? "取消主 Bot" : "设为主 Bot", systemImage: "star") {
        mainBotID = isMainBot ? "" : bot.id.uuidString
      }
      Divider()
    }
    Button(thread.archived ? "恢复会话" : "归档会话") {
      let archived = !thread.archived
      _ = workspace.apply(.archive(threadID: thread.id, archived: archived))
      if archived, entry.bot?.id.uuidString == mainBotID { mainBotID = "" }
    }
  }
}

private struct NewBotSheetView: View {
  let onCancel: () -> Void
  let onCreate: (String, AvatarStyle) -> Void
  @State private var name = ""
  @State private var avatar = AvatarStyle(
    shape: AvatarShape.characterChoices.randomElement() ?? .blob,
    color: AvatarColor.characterChoices.randomElement() ?? .orange)
  @FocusState private var namingBot: Bool

  var body: some View {
    let canCreate = !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    VStack(alignment: .leading, spacing: 20) {
      ZStack {
        Text("创建 Bot").font(Theme.Typography.h2).tracking(-0.2).frame(maxWidth: .infinity)
        CloseCircleButton(action: onCancel).frame(maxWidth: .infinity, alignment: .trailing)
      }
      AvatarPickerPreview(shape: $avatar.shape, color: $avatar.color, size: 96)
      TextField("给你的 Bot 起个名字", text: $name).textFieldStyle(.plain).font(.system(size: 15))
        .multilineTextAlignment(.center)
        .focused($namingBot)
        .defaultFocus($namingBot, true).padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Theme.Palette.hairline, lineWidth: 0.5)
            .allowsHitTesting(false)
        }
        .accessibilityLabel("Bot 名称")
        .onSubmit { if canCreate { onCreate(name, avatar) } }
      AvatarPicker(shape: $avatar.shape, color: $avatar.color, previewSize: 0)
        .frame(maxWidth: .infinity)
      HStack(spacing: 12) {
        Spacer(minLength: 0)
        Button("取消", action: onCancel)
          .keyboardShortcut(.cancelAction).buttonStyle(QuietChipStyle())
        Button("创建") { onCreate(name, avatar) }
          .keyboardShortcut(.defaultAction).buttonStyle(NewBotCreateButtonStyle())
          .disabled(!canCreate)
      }
    }
    .padding(26).frame(width: 440)
    .background(Theme.Palette.canvas)
    .onAppear { namingBot = true }
  }
}

private struct NewBotCreateButtonStyle: ButtonStyle {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: 13, weight: .bold))
      .foregroundStyle(isEnabled ? Theme.Palette.canvas : Theme.Palette.textTertiary)
      .padding(.horizontal, 16).padding(.vertical, 7)
      .background(isEnabled ? Theme.Palette.textPrimary : Theme.Palette.composerControl, in: Capsule())
      .overlay {
        Capsule().strokeBorder(isEnabled ? Color.clear : Theme.Palette.hairline, lineWidth: 0.5)
          .allowsHitTesting(false)
      }
      .opacity(configuration.isPressed ? 0.82 : 1)
      .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? 0.98 : 1))
      .animation(Theme.Motion.ease(Theme.Motion.press), value: configuration.isPressed)
  }
}

private struct NewRoomSheetView: View {
  let agents: [WorkspaceAgent]
  let onCancel: () -> Void
  let onCreate: (Set<UUID>) -> Void
  @State private var chosen: Set<UUID> = []

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("创建群聊").font(Theme.Typography.h2)
      Text("至少选两个 Bot。创建后可在详情「成员」中调整回答顺序；对话中 @ 某个 Bot 可单独提问。")
        .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      if agents.isEmpty {
        Text("还没有可用于群聊的 Bot（请先创建 Pi Bot）。")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      }
      if !agents.isEmpty {
        ScrollView {
          LazyVStack(spacing: 4) {
            ForEach(agents) { agent in
              let checked = chosen.contains(agent.id)
              Button {
                if checked { chosen.remove(agent.id) } else { chosen.insert(agent.id) }
              } label: {
                HStack(spacing: 10) {
                  AvatarView(style: agent.avatarStyle, size: 28).accessibilityHidden(true)
                  VStack(alignment: .leading, spacing: 2) {
                    Text(agent.name).font(Theme.Typography.metaMedium)
                    Text(agent.domain).font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textSecondary)
                  }
                  .lineLimit(1)
                  Spacer()
                  Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(checked ? Theme.Palette.textPrimary : Theme.Palette.textTertiary)
                    .accessibilityHidden(true)
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(checked ? Theme.Palette.selection : .clear, in: RoundedRectangle(cornerRadius: 8))
              }
              .buttonStyle(QuietHoverStyle(radius: 8))
              .accessibilityAddTraits(checked ? .isSelected : [])
            }
          }
        }
        .frame(maxHeight: 270)
      }
      HStack {
        Button("取消", action: onCancel)
          .buttonStyle(QuietChipStyle())
        Spacer()
        Button("创建") { onCreate(chosen) }
          .buttonStyle(PrimaryButtonStyle()).disabled(chosen.count < 2)
      }
    }
    .padding(24).frame(width: 460)
    .background(Theme.Palette.canvas)
  }
}

private struct GroupEditorSheetView: View {
  let edit: RosterGroupEdit
  let existingGroups: [RosterOrganization.Group]
  let onCancel: () -> Void
  let onSave: (String) -> Void
  @State private var groupName: String
  @FocusState private var namingGroup: Bool

  init(
    edit: RosterGroupEdit, initialName: String, existingGroups: [RosterOrganization.Group],
    onCancel: @escaping () -> Void, onSave: @escaping (String) -> Void
  ) {
    self.edit = edit
    self.existingGroups = existingGroups
    self.onCancel = onCancel
    self.onSave = onSave
    _groupName = State(initialValue: initialName)
  }

  var body: some View {
    let name = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
    let duplicateName = existingGroups.contains {
      $0.id != edit.groupID && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
    }
    VStack(alignment: .leading, spacing: 14) {
      Text(edit.groupID == nil ? "新建分组" : "重命名分组").font(Theme.Typography.h2)
      TextField("分组名称", text: $groupName).textFieldStyle(.plain).font(Theme.Typography.body)
        .padding(.horizontal, 12).padding(.vertical, 9)
        .gSurface(Theme.Metrics.radiusRow).gHairlineBorder(Theme.Metrics.radiusRow)
        .focused($namingGroup)
      if duplicateName {
        Text("已有同名分组").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      }
      HStack {
        Spacer()
        Button("取消", action: onCancel).keyboardShortcut(.cancelAction).buttonStyle(QuietChipStyle())
        Button("保存") { onSave(name) }
          .keyboardShortcut(.defaultAction).buttonStyle(PrimaryButtonStyle(compact: true))
          .disabled(name.isEmpty || duplicateName)
      }
    }
    .padding(24).frame(width: 340).background(Theme.Palette.canvas)
    .defaultFocus($namingGroup, true)
  }
}

private struct SearchCommandPalette: View {
  @Binding var query: String
  var searching: FocusState<Bool>.Binding
  let entries: [WorkspaceRosterEntry]
  let request: MessageSearchRequest
  let searchedMessages: (request: MessageSearchRequest, result: MessageSearchResult)?
  let selectedThreadID: UUID?
  let onSubmit: () -> Void
  let onClose: () -> Void
  let openConversation: (UUID) -> Void
  let openMessage: (UUID, UUID) -> Void
  let newBot: () -> Void
  let newGroup: () -> Void
  let markUnread: () -> Void
  let openConnections: () -> Void
  let rosterContent: (WorkspaceRosterEntry, Bool) -> AnyView
  // A cursor of -1 leaves Return with the search field.
  @State private var cursor = -1

  private enum Row: Identifiable {
    case conversation(WorkspaceRosterEntry)
    case message(threadID: UUID, messageID: UUID)
    case action(id: String, run: () -> Void)

    var id: String {
      switch self {
      case .conversation(let entry): return "c:\(entry.id)"
      case .message(_, let messageID): return "m:\(messageID)"
      case .action(let id, _): return "a:\(id)"
      }
    }
  }

  private var messageMatches: [MessageSearchMatch] {
    guard let searchedMessages, searchedMessages.request == request,
      case .matches(let matches) = searchedMessages.result
    else { return [] }
    return Array(matches.prefix(12))
  }

  private struct SearchAction: Identifiable {
    let id: String
    let title: String
    let symbol: String
    var detail: String? = nil
    let run: () -> Void
  }

  private var actions: [SearchAction] {
    guard request.query.isEmpty else { return [] }
    return [
      .init(id: "newBot", title: "新建 Bot", symbol: "plus", run: newBot),
      .init(id: "newGroup", title: "新建群聊", symbol: "person.badge.plus", run: newGroup),
      .init(id: "markUnread", title: "标为未读", symbol: "bell", detail: "当前会话", run: markUnread),
      .init(id: "connections", title: "应用连接", symbol: "link", detail: "MCP 连接器", run: openConnections),
    ]
  }

  private func move(_ step: Int, count: Int) -> KeyPress.Result {
    guard count > 0 else { return .ignored }
    cursor = cursor < 0
      ? (step > 0 ? 0 : count - 1)
      : (cursor + step + count) % count
    return .handled
  }

  private func open(_ row: Row) {
    switch row {
    case .conversation(let entry): openConversation(entry.id)
    case .message(let threadID, let messageID): openMessage(threadID, messageID)
    case .action(_, let run): run()
    }
  }

  private var filteredEntries: [WorkspaceRosterEntry] {
    let q = request.query
    guard !q.isEmpty else { return Array(entries.prefix(8)) }
    return entries.filter { entry in
      entry.thread.title.localizedCaseInsensitiveContains(q)
        || entry.bot?.name.localizedCaseInsensitiveContains(q) == true
        || entry.thread.preview.localizedCaseInsensitiveContains(q)
    }
  }

  var body: some View {
    let entries = filteredEntries
    let matches = messageMatches
    let actions = actions
    let rows = entries.map(Row.conversation)
      + matches.map { Row.message(threadID: $0.threadID, messageID: $0.id) }
      + actions.map { Row.action(id: $0.id, run: $0.run) }
    ZStack {
      Theme.Palette.scrim
        .ignoresSafeArea().contentShape(Rectangle())
        .onTapGesture(perform: onClose)

      VStack(spacing: 0) {
        SearchField(spacing: 10, iconFont: .system(size: 14, weight: .medium)) {
          TextField("搜索 Bot、会话、设置…", text: $query).textFieldStyle(.plain).font(.system(size: 15))
            .foregroundStyle(Theme.Palette.textPrimary)
            .focused(searching)
            .onSubmit {
              if rows.indices.contains(cursor) { open(rows[cursor]) } else { onSubmit() }
            }
            .onExitCommand(perform: onClose)
            .onKeyPress(.downArrow) { move(1, count: rows.count) }
            .onKeyPress(.upArrow) { move(-1, count: rows.count) }
          if !query.isEmpty {
            Button("清除搜索", systemImage: "xmark.circle.fill") {
              query = ""
              searching.wrappedValue = true
            }
            .labelStyle(.iconOnly).buttonStyle(.plain)
            .foregroundStyle(Theme.Palette.textTertiary)
          }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)

        Hairline()

        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0) {
            sectionLabel("Bot")
            if entries.isEmpty {
              Text(request.query.isEmpty ? "暂无会话" : "没有匹配的会话").font(Theme.Typography.meta)
                .foregroundStyle(Theme.Palette.textSecondary).padding(.horizontal, 14)
                .padding(.vertical, 10)
            } else {
              ForEach(entries.enumerated(), id: \.element.id) { index, entry in
                searchRow(index, action: { openConversation(entry.id) }) {
                  rosterContent(entry, index == cursor).padding(.horizontal, 8).padding(.vertical, 2)
                }
              }
            }

            if !matches.isEmpty {
              sectionLabel("消息")
              ForEach(matches.enumerated(), id: \.element.id) { index, match in
                searchRow(entries.count + index, action: { openMessage(match.threadID, match.id) }) {
                  VStack(alignment: .leading, spacing: 3) {
                    Text(match.title).font(Theme.Typography.byline)
                      .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
                    Text(match.excerpt).font(Theme.Typography.meta)
                      .foregroundStyle(Theme.Palette.textSecondary).lineLimit(2)
                  }
                  .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14)
                  .padding(.vertical, 8)
                }
              }
            } else if let searchedMessages, searchedMessages.request == request,
              case .unavailable = searchedMessages.result {
              Text("本地搜不到消息").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
                .padding(.horizontal, 14).padding(.vertical, 8)
            }

            if !actions.isEmpty {
              sectionLabel("操作")
              ForEach(actions.enumerated(), id: \.element.id) { index, action in
                actionRow(action.title, symbol: action.symbol, detail: action.detail,
                  index: entries.count + matches.count + index, action: action.run)
              }
            }
          }
          .padding(.bottom, 8)
        }
        .frame(maxHeight: 420)
        Hairline()
        Text("↑↓ 选择 · ↵ 打开 · Esc 关闭")
          .font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textSecondary)
          .frame(maxWidth: .infinity, alignment: .trailing)
          .padding(.horizontal, 16).padding(.vertical, 8)
      }
      .frame(width: 520)
      .glassEffect(.regular.tint(Theme.Palette.glassTint), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
      .padding(.top, 72)
      .frame(maxHeight: .infinity, alignment: .top)
    }
    .accessibilityElement(children: .contain).accessibilityLabel("搜索")
    .onChange(of: request.query) { _, _ in cursor = -1 }
  }

  private func sectionLabel(_ title: String) -> some View {
    Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.Palette.textTertiary)
      .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 4)
  }

  private func searchRow<Content: View>(_ index: Int, action: @escaping () -> Void,
    @ViewBuilder label: () -> Content
  ) -> some View {
    Button(action: action) {
      label()
        .background(index == cursor ? Theme.Palette.menuSelection : .clear,
          in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(index == cursor ? .isSelected : [])
    .onHover { if $0 { cursor = index } }
    .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: index == cursor)
  }

  private func actionRow(
    _ title: String, symbol: String, detail: String?, index: Int,
    action: @escaping () -> Void
  ) -> some View {
    searchRow(index, action: action) {
      HStack(spacing: 12) {
        Image(systemName: symbol).font(.system(size: 13, weight: .medium))
          .foregroundStyle(Theme.Palette.textSecondary).frame(width: 22)
        VStack(alignment: .leading, spacing: 1) {
          Text(title).font(Theme.Typography.body).foregroundStyle(Theme.Palette.textPrimary)
          if let detail {
            Text(detail).font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textTertiary)
          }
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 14).padding(.vertical, 9)
    }
  }
}

// Read the persisted draft so typing does not invalidate roster rows.
@MainActor
private func rosterDraftPreview(thread: WorkspaceThread) -> String? {
  let draft = thread.draft.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !draft.isEmpty else { return nil }
  let clipped = draft.count > 36 ? String(draft.prefix(36)) + "…" : draft
  return "草稿：\(clipped)"
}

private struct RosterRow: View {
  let entry: WorkspaceRosterEntry
  let store: SessionStore
  let isMainBot: Bool
  let isPinned: Bool
  let isManuallyUnread: Bool
  let compact: Bool
  let highlighted: Bool

  private var thread: WorkspaceThread { entry.thread }
  private var title: String { entry.bot?.name ?? thread.title }
  private var unreadLabel: String? {
    if thread.hasUnreadTaskFailure == true { return "后台任务失败" }
    if isManuallyUnread || thread.firstUnreadReplySequence != nil { return "有未读回复" }
    return thread.hasUnreadTaskUpdate == true ? "有新的任务结果" : nil
  }

  @ViewBuilder private var mark: some View {
    let size: CGFloat = compact ? Theme.Metrics.rosterCompactAvatar : 32
    if let bot = entry.bot {
      AvatarView(style: bot.avatarStyle, size: size)
    } else if thread.kind == .group {
      RoomMark(members: thread.members, agents: store.workspaceClient.catalog.agents, size: size)
    } else if let agent = thread.agentID.flatMap({ store.workspaceClient.agent($0) }) {
      AvatarView(style: agent.avatarStyle, size: size)
    } else {
      Image(systemName: "bubble.left.fill").font(.system(size: 11.5))
        .foregroundStyle(Theme.Palette.textSecondary).frame(width: size, height: size)
        .background(Theme.Palette.surfaceRaised, in: Circle())
        .overlay(Circle().strokeBorder(Theme.Palette.hairline))
    }
  }

  private var unreadColor: Color {
    thread.hasUnreadTaskFailure == true ? Theme.Palette.danger : Theme.Palette.unread
  }

  private func unreadDot(_ size: CGFloat) -> some View {
    Circle().fill(unreadColor).frame(width: size, height: size)
  }

  // Punch through just the avatar, so the cutout always shows the actual row fill.
  @ViewBuilder private func badgedMark(unread: String? = nil) -> some View {
    if isMainBot || unread != nil {
      mark.mask {
        Rectangle().fill(.white)
          .overlay(alignment: .bottomTrailing) {
            if isMainBot {
              Circle().frame(width: 14, height: 14).offset(x: 3, y: 2).blendMode(.destinationOut)
            }
          }
          .overlay(alignment: .topTrailing) {
            if unread != nil {
              Circle().frame(width: 11, height: 11).offset(x: 3.5, y: -3.5).blendMode(.destinationOut)
            }
          }
          .compositingGroup()
      }
      .overlay(alignment: .bottomTrailing) {
        if isMainBot {
          Image(systemName: "star.fill").font(.system(size: 6, weight: .bold))
            .foregroundStyle(Theme.Palette.actionGlyph).frame(width: 12, height: 12)
            .background(Theme.Palette.actionFill, in: Circle())
            .overlay(Circle().strokeBorder(Theme.Palette.canvas.opacity(0.85), lineWidth: 1))
            .offset(x: 2, y: 1).accessibilityLabel("主 Bot")
        }
      }
      .overlay(alignment: .topTrailing) {
        if let unread {
          unreadDot(8)
            .overlay(Circle().strokeBorder(Theme.Palette.canvas.opacity(0.85), lineWidth: 1))
            .offset(x: 2, y: -2).accessibilityLabel(unread)
        }
      }
    } else {
      mark
    }
  }

  var body: some View {
    if compact {
      let unread = unreadLabel
      badgedMark(unread: unread)
        .accessibilityElement(children: .combine)
        .accessibilityLabel([title, isPinned ? "已置顶" : nil, isMainBot ? "主 Bot" : nil, unread]
          .compactMap { $0 }.joined(separator: "，"))
        .frame(maxWidth: .infinity).padding(.vertical, Theme.Metrics.rosterCompactRowPadding)
    } else {
      fullBody
    }
  }

  private var fullBody: some View {
    HStack(spacing: 10) {
      badgedMark()
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 5) {
          Text(title).font(.system(size: 13.5, weight: highlighted ? .semibold : .medium))
            .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
          Spacer(minLength: 4)
          if isPinned {
            Image(systemName: "pin.fill").font(.system(size: 8, weight: .semibold))
              .foregroundStyle(Theme.Palette.textTertiary).accessibilityLabel("已置顶")
          }
        }
        if let unreadLabel {
          HStack(spacing: 5) {
            unreadDot(6)
            Text(unreadLabel).font(Theme.Typography.micro)
              .foregroundStyle(unreadColor).lineLimit(1)
          }.accessibilityElement(children: .combine)
        } else if let draft = rosterDraftPreview(thread: thread) {
          preview(draft, color: Theme.Palette.warning)
        } else if let activity = store.workspaceActivity(forThread: thread.id) {
          LiveStatusLine(activity: activity, compact: true)
        } else {
          let text = thread.preview
          if !text.isEmpty { preview(text, color: Theme.Palette.textSecondary) }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).frame(height: 52)
    .accessibilityElement(children: .combine)
  }

  private func preview(_ title: String, color: Color) -> some View {
    Text(title).font(.system(size: 12)).foregroundStyle(color).lineLimit(1)
  }
}

private struct WorkspaceRosterEntryButton<Label: View, Actions: View>: View {
  let selected: Bool
  let compact: Bool
  let activate: () -> Void
  @ViewBuilder var label: () -> Label
  @ViewBuilder var actions: () -> Actions
  @State private var hovering = false
  @Environment(\.colorScheme) private var scheme

  private var selectedFill: Color {
    scheme == .dark ? Color.white.opacity(0.085) : Theme.Palette.surfaceRaised
  }

  private var selectedBorder: Color {
    scheme == .dark ? Color.white.opacity(0.10) : Theme.Palette.sidebarSelectedBorder
  }

  private var fill: Color {
    if selected { return selectedFill }
    return hovering ? Theme.Palette.rowHover : Color.clear
  }

  var body: some View {
    Button(action: activate) {
      label()
        .mask {
          if hovering && !compact {
            HStack(spacing: 0) {
              Rectangle()
              LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 10)
              Color.clear.frame(width: 31)
            }
          } else { Rectangle() }
        }
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .contextMenu(menuItems: actions)
    .overlay(alignment: .trailing) {
      if hovering && !compact {
        Menu(content: actions) {
          RosterChromeGlyph(symbol: "ellipsis", size: 24)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .frame(width: 24, height: 24)
        .accessibilityLabel("会话操作").help("会话操作")
        .padding(.trailing, 6)
      }
    }
    .background(fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(selected ? selectedBorder : .clear, lineWidth: 0.5)
        .allowsHitTesting(false)
    }
    .shadow(color: selected && scheme != .dark ? Color.black.opacity(0.04) : .clear, radius: 4, y: 1)
    .onHover { hovering = $0 }
    .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovering)
    .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: selected)
  }
}

private struct RosterChromeGlyph: View {
  let symbol: String
  var size: CGFloat = 28
  @Environment(\.colorScheme) private var scheme
  @State private var hovering = false

  var body: some View {
    let dark = scheme == .dark
    Image(systemName: symbol).font(.system(size: size >= 28 ? 13 : 12, weight: .medium))
      .foregroundStyle(Theme.Palette.textPrimary.opacity(0.86))
      .frame(width: size, height: size)
      .background((dark ? Color.white : .black).opacity(hovering ? 0.05 : 0), in: Circle())
      .background(Theme.Palette.surfaceRaised.opacity(0.85), in: Circle())
      .overlay(Circle().strokeBorder(Theme.Palette.hairline, lineWidth: 0.5))
      .shadow(color: Color.black.opacity(dark ? 0.22 : 0.06), radius: 3, y: 1)
      .contentShape(Circle())
      .onHover { hovering = $0 }
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovering)
  }
}

private struct SidebarToggleRemover: NSViewRepresentable {
  var trafficLightClearance: Binding<CGFloat>? = nil
  var chromeTopInset: Binding<CGFloat>? = nil

  func makeNSView(context: Context) -> NSView {
    SidebarToggleHostingView(frame: .zero, clearance: trafficLightClearance, topInset: chromeTopInset)
  }

  func updateNSView(_ view: NSView, context: Context) {
    guard let view = view as? SidebarToggleHostingView else { return }
    view.clearance = trafficLightClearance
    view.topInset = chromeTopInset
    if view.needsTitlebarConfiguration {
      DispatchQueue.main.async { view.updateTitlebar() }
    }
  }
}

private final class SidebarToggleHostingView: NSView {
  var clearance: Binding<CGFloat>?
  var topInset: Binding<CGFloat>?
  private var lastConfiguredWindowID: ObjectIdentifier?
  private var lastWindowSize: CGSize = .zero
  private var lastStyleMaskRaw: UInt = 0

  var needsTitlebarConfiguration: Bool {
    guard let window else { return false }
    return lastConfiguredWindowID != ObjectIdentifier(window)
      || lastWindowSize != window.frame.size
      || lastStyleMaskRaw != window.styleMask.rawValue
  }

  init(frame: NSRect, clearance: Binding<CGFloat>?, topInset: Binding<CGFloat>?) {
    self.clearance = clearance
    self.topInset = topInset
    super.init(frame: frame)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { return nil }

  override func layout() {
    super.layout()
    if needsTitlebarConfiguration { updateTitlebar() }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    lastConfiguredWindowID = nil
    updateTitlebar()
  }

  func updateTitlebar() {
    guard let window else { return }
    let windowID = ObjectIdentifier(window)
    let size = window.frame.size
    let styleRaw = window.styleMask.rawValue
    guard lastConfiguredWindowID != windowID || lastWindowSize != size || lastStyleMaskRaw != styleRaw
    else { return }
    if !window.styleMask.contains(.fullSizeContentView) {
      window.styleMask.insert(.fullSizeContentView)
    }
    if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
    if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
    if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
    if window.toolbar != nil { window.toolbar = nil }
    lastConfiguredWindowID = windowID
    lastWindowSize = window.frame.size
    lastStyleMaskRaw = window.styleMask.rawValue
    guard let clearance else { return }
    let next = trafficLightClearance(of: window)
    let inset: CGFloat
    if !window.styleMask.contains(.fullScreen), let close = window.standardWindowButton(.closeButton) {
      inset = max(3, window.frame.height - close.convert(close.bounds, to: nil).midY - 15)
    } else {
      inset = 5
    }
    if abs(clearance.wrappedValue - next) > 0.5 || (topInset.map { abs($0.wrappedValue - inset) > 0.5 } ?? false) {
      DispatchQueue.main.async { [topInset] in
        if abs(clearance.wrappedValue - next) > 0.5 { clearance.wrappedValue = next }
        if let topInset, abs(topInset.wrappedValue - inset) > 0.5 { topInset.wrappedValue = inset }
      }
    }
  }

  private func trafficLightClearance(of window: NSWindow) -> CGFloat {
    if window.styleMask.contains(.fullScreen) { return 12 }
    let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    let edge = buttons.compactMap { kind -> CGFloat? in
      guard let button = window.standardWindowButton(kind) else { return nil }
      return button.convert(button.bounds, to: nil).maxX
    }.max()
    guard let edge, edge > 0 else { return 80 }
    return edge + 12
  }
}

struct ConversationAdvancedSettings: View {
  let threadID: UUID
  let store: SessionStore
  @Environment(\.dismiss) private var dismiss
  @State private var roomTitle: String
  @State private var workdir: String
  @State private var binaryPath: String
  @FocusState private var focusedField: Field?
  private enum Field: Hashable { case title, workdir, binary }

  init(thread: WorkspaceThread, store: SessionStore) {
    self.threadID = thread.id
    self.store = store
    _roomTitle = State(initialValue: thread.title)
    _workdir = State(initialValue: thread.workingDirectory)
    _binaryPath = State(initialValue: thread.binaryPath)
  }

  private var thread: WorkspaceThread {
    store.workspaceClient.thread(threadID) ?? WorkspaceThread(
      id: threadID, title: roomTitle, kind: .direct, createdAt: .now, updatedAt: .now,
      archived: true, hasUnreadTaskUpdate: nil, hasUnreadTaskFailure: nil,
      firstUnreadReplySequence: nil, savedTasks: [], members: [], draft: "",
      workingDirectory: workdir, binaryPath: binaryPath, agentID: nil, preview: "",
      harnessBinaries: [:], messageCount: 0)
  }
  private var busy: Bool {
    store.workspaceIsBusy(threadID) || !store.workspaceActiveWorkerIDs(in: threadID).isEmpty
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("电脑").font(Theme.Typography.h2)
      let local = store.workspaceClient.bot(of: thread)?.runtime == .local
      Text(local ? "本地模型不调用 CLI，也不读取工作目录。" : "只改本会话的工作目录与 CLI。").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          if thread.kind == .group {
            settingsCard("群聊") { sheetField("群聊名称", text: $roomTitle, placeholder: "名称", field: .title) }
          }
          settingsCard("本会话") {
            sheetField("工作目录", text: $workdir, placeholder: "绝对路径", field: .workdir)
            Text("只影响本会话。新会话默认用 Bot 设置里的默认目录。").font(Theme.Typography.meta)
              .foregroundStyle(Theme.Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
            if !local { sheetField("CLI 路径", text: $binaryPath, placeholder: "留空则自动查找", field: .binary) }
            if let agent = thread.agentID.flatMap({ store.workspaceClient.agent($0) }), thread.kind == .direct {
              Hairline().padding(.vertical, 2)
              if local {
                LocalModelControls()
              } else {
                RuntimeSettingsView(
                  agent: agent, override: thread.binaryPath, directory: thread.workingDirectory)
              }
            }
          }
        }
        .disabled(busy)
      }
      if busy {
        Text("这轮结束之后才能改。").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      }
      HStack {
        Spacer()
        Button("完成") {
          if commit(includingTitle: true) { dismiss() }
        }
        .buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.defaultAction)
      }
    }
    .padding(22).frame(width: 520, height: 420)
    .background(Theme.Palette.canvas)
    .onChange(of: focusedField) { old, _ in
      if old == .workdir || old == .binary { commit() }
    }
    .onDisappear { commit() }
  }

  @discardableResult
  private func commit(includingTitle: Bool = false) -> Bool {
    guard !busy else { return true }
    if thread.workingDirectory != workdir || thread.binaryPath != binaryPath {
      _ = store.workspaceClient.apply(.updateThreadComputer(
        threadID: threadID, workingDirectory: workdir, binaryPath: binaryPath))
    }
    if includingTitle, thread.kind == .group, roomTitle != thread.title {
      _ = store.workspaceClient.apply(.renameThread(threadID: threadID, title: roomTitle))
    }
    return store.errorMessage == nil
  }

  private func settingsCard<Content: View>(
    _ title: String, @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textSecondary)
      VStack(alignment: .leading, spacing: 10) { content() }
        .insetCard()
    }
  }

  private func sheetField(_ title: String, text: Binding<String>, placeholder: String, field: Field) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      HStack(spacing: 6) {
        TextField(placeholder, text: text)
          .focused($focusedField, equals: field)
          .onSubmit { commit() }
          .textFieldStyle(.plain).font(Theme.Typography.meta).padding(.horizontal, 8).padding(.vertical, 6)
          .background(Theme.Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 7))
          .gHairlineBorder(7)
        if field != .title {
          PathBrowseButton(path: text, directories: field == .workdir, label: title) {
            commit()
          }
        }
      }
    }
  }
}

struct PathBrowseButton: View {
  @Binding var path: String
  let directories: Bool
  let label: String
  let onPick: () -> Void

  var body: some View {
    Button("浏览…", action: browse)
      .buttonStyle(QuietChipStyle()).fixedSize()
      .accessibilityLabel("浏览" + label)
  }

  private func browse() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = directories
    panel.canChooseFiles = !directories
    panel.prompt = "选择"
    panel.message = label
    if path.hasPrefix("/") {
      let url = URL(fileURLWithPath: path, isDirectory: directories)
      panel.directoryURL = directories ? url : url.deletingLastPathComponent()
    }
    guard panel.runModal() == .OK, let url = panel.url else { return }
    path = url.path
    onPick()
  }
}

private struct RuntimeSettingsView: View {
  let agent: WorkspaceAgent
  var override = ""
  let directory: String
  @State private var inspector = RuntimeInspector()
  @State private var expanded = false

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        note(summaryLine)
        Spacer(minLength: 8)
        if inspector.checking {
          Button("取消") { inspector.cancel() }
            .buttonStyle(QuietChipStyle())
        } else {
          Button(expanded ? "收起" : "诊断") { expanded.toggle() }
            .buttonStyle(QuietChipStyle())
        }
      }
      if expanded {
        note(RuntimeCapabilities.verification(agent.runtime), color: Theme.Palette.textPrimary)
        HStack {
          note(inspector.status)
          Spacer(minLength: 8)
          Button("刷新") { inspector.refresh(runtime: agent.runtime, override: override, directory: directory) }
          .buttonStyle(QuietChipStyle()).disabled(inspector.checking)
        }
        if let binary = inspector.binary {
          Text(binary).font(Theme.Typography.monoSmall)
            .textSelection(.enabled).foregroundStyle(Theme.Palette.textSecondary)
        }
        note(RuntimeCapabilities.controlReason(agent.runtime, available: inspector.binary != nil))
        if agent.runtime == .claude { note(claudeNote) }
      }
    }
    .onAppear {
      guard inspector.binary == nil, !inspector.checking else { return }
      inspector.refresh(runtime: agent.runtime, override: override, directory: directory, force: false)
    }
    .onChange(of: agent.runtime) { _, _ in inspector.reset(); expanded = false }
    .onChange(of: override) { _, _ in inspector.reset() }
    .onChange(of: directory) { _, _ in inspector.reset() }
    .onDisappear { inspector.cancel() }
  }

  private func note(_ text: String, color: Color = Theme.Palette.textSecondary) -> some View {
    Text(text).font(Theme.Typography.meta).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
  }

  private var summaryLine: String {
    let label = agent.runtime.chooserLabel
    if inspector.checking { return "\(label) · 正在检查…" }
    if let binary = inspector.binary {
      return "\(label) · 已找到 \(URL(filePath: binary).lastPathComponent)"
    }
    if inspector.status.contains("尚未") { return "\(label) · 未检查 CLI" }
    return "\(label) · 未找到 CLI"
  }

  private var claudeNote: String {
    if inspector.claude?.supportsAppendSystemPrompt == true {
      return "已保存的说明会在每轮（含续聊）追加到 Claude 默认系统提示。修改说明会用本地对话上下文新建 CLI 会话。"
    }
    return "尚未确认说明支持。请刷新以检查 --append-system-prompt。若所选 CLI 未声明支持，非空说明会阻止发送。"
  }
}
