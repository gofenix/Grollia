import AppKit
import IoriCore
import SwiftData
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
  // A manual reminder stays unread even if the conversation is already open
  // at the tail. Normal incoming replies still use SessionStore's read marker.
  var manualUnread: Set<UUID> = []
}

private struct RosterGroupEdit: Identifiable {
  let id = UUID()
  var groupID: UUID?
  var threadID: UUID?
}

struct WorkspaceView: View {
  @Environment(\.modelContext) private var modelContext
  @Environment(\.openWindow) private var openWindow
  @Environment(\.scenePhase) private var scenePhase
  @Query(sort: \ChatThread.updatedAt, order: .reverse) private var threads: [ChatThread]
  @Query(sort: \Agent.name) private var agents: [Agent]
  @State private var store: SessionStore
  let navigation: IoriNavigation
  @State private var selection: UUID?
  @State private var search = ""
  @State private var searchedMessages: (request: MessageSearchRequest, result: MessageSearchResult)?
  @State private var messageJump: (threadID: UUID, jump: SearchMessageJump)?
  @AppStorage("mainBotID") private var mainBotID = ""
  @AppStorage("rosterOrganization") private var rosterOrganizationData = Data()
  @State private var groupEdit: RosterGroupEdit?
  @State private var groupName = ""
  @FocusState private var namingGroup: Bool
  @State private var showArchived = false
  @State private var showRoom = false
  @State private var showConnections = false
  @State private var showNewBot = false
  @State private var newBotShowsTemplates = false
  @State private var newBotTemplate: BotTemplate?
  @State private var newBotName = ""
  @State private var newBotRuntime: RuntimeKind = .claude
  @State private var newBotShape: AvatarShape = .blob
  @State private var newBotColor: AvatarColor = .orange
  @FocusState private var namingBot: Bool
  @State private var chosen: Set<UUID> = []
  /// The roster's visibility, owned here rather than left to SwiftUI.
  ///
  /// The window drops the system's sidebar toggle (see `SidebarToggleRemover`),
  /// so without an explicit binding a collapsed roster would have no way back:
  /// the split view remembers the collapse and nothing on screen reopens it.
  @State private var columnVisibility: NavigationSplitViewVisibility = .all
  /// Grok Bot's compact sidebar: marks only, no names or previews. A toggle,
  /// not a shortcut — the roster's own button switches between the two widths.
  @AppStorage("rosterCompact") private var rosterCompact = false
  @State private var searchOpen = false
  @State private var showKeyboardShortcuts = false
  @FocusState private var searching: Bool
  /// How far an open search field stays from the leading edge so it clears
  /// the traffic lights. The resting circles sit on the trailing edge and do
  /// not use this inset. Measured from the window buttons; 80 until that arrives.
  @State private var trafficLightClearance: CGFloat = 80

  init(store: SessionStore, navigation: IoriNavigation) {
    _store = State(initialValue: store)
    self.navigation = navigation
  }

  private var selectedThread: ChatThread? { threads.first { $0.id == selection } }

  private func home(_ bot: Agent) -> ChatThread? {
    bot.botThreadID.flatMap { id in threads.first { $0.id == id } }
  }

  private func createBot() {
    guard let bot = store.createBot(
      name: newBotName, runtime: newBotRuntime,
      workdir: FileManager.default.homeDirectoryForCurrentUser.path,
      shape: newBotShape, color: newBotColor, template: newBotTemplate) else { return }
    showNewBot = false
    newBotTemplate = nil
    if let thread = store.homeThread(for: bot) { selection = thread.id }
  }

  /// Prefer a CLI that is actually on this Mac; fall back to Claude.
  private static func preferredRuntime() -> RuntimeKind {
    for kind in [RuntimeKind.claude, .codex, .pi] where RuntimeDiscovery.find(kind) != nil {
      return kind
    }
    return .claude
  }

  /// Keeps one live conversation per bot even if an older build archived it.
  private func repairBotHomes() {
    for bot in agents where home(bot) == nil { _ = store.homeThread(for: bot) }
  }

  private func startNewBot() {
    newBotTemplate = nil
    newBotName = ""
    newBotRuntime = Self.preferredRuntime()
    // Grok rolls a character for each new Bot instead of opening on one fixed mark.
    newBotShape = AvatarShape.characterChoices.randomElement() ?? .blob
    newBotColor = AvatarColor.characterChoices.randomElement() ?? .orange
    newBotShowsTemplates = false
    showNewBot = true
  }

  /// A template only prefills this sheet. The bot itself is created when the
  /// owner presses 创建, so opening the gallery never leaves a row behind.
  private func startNewBot(from template: BotTemplate) {
    newBotTemplate = template
    newBotName = template.id == BotTemplates.blankID ? "" : template.name
    if let avatar = template.avatar {
      newBotShape = avatar.shape
      newBotColor = avatar.color
    }
    newBotShowsTemplates = false
    showNewBot = true
  }

  private var roster: [RosterEntry] {
    store.roster(threads, bots: agents, query: "", archived: showArchived)
  }

  private var rosterOrganization: RosterOrganization {
    (try? JSONDecoder().decode(RosterOrganization.self, from: rosterOrganizationData)) ?? .init()
  }

  private func updateRoster(_ change: (inout RosterOrganization) -> Void) {
    let current = rosterOrganization
    var updated = current
    change(&updated)
    guard current != updated, let data = try? JSONEncoder().encode(updated) else { return }
    rosterOrganizationData = data
  }

  private func openGroupEditor(group: RosterOrganization.Group? = nil, threadID: UUID? = nil) {
    groupName = group?.name ?? ""
    groupEdit = RosterGroupEdit(groupID: group?.id, threadID: threadID)
  }

  private func clearManualUnread(for threadID: UUID) {
    updateRoster { $0.manualUnread.remove(threadID) }
  }

  /// Grok Bot's "View Unread": open the next conversation with something
  /// waiting. The list is already in recency order, so the first unread row is
  /// the newest one; opening it clears the mark, and a second pass moves on.
  private func openNextUnread() {
    guard let entry = nextUnreadEntry else { return }
    openConversation(entry.thread.id)
  }

  private var nextUnreadEntry: RosterEntry? {
    let organization = rosterOrganization
    return roster.first { entry in
      let thread = entry.thread
      return organization.manualUnread.contains(thread.id)
        || store.hasUnreadReply(in: thread)
        || thread.hasUnreadTaskUpdate == true || thread.hasUnreadTaskFailure == true
    }
  }

  private var hasUnreadConversations: Bool { nextUnreadEntry != nil }

  private var searchRequest: MessageSearchRequest {
    MessageSearchRequest(
      query: search.trimmingCharacters(in: .whitespacesAndNewlines), archived: showArchived)
  }

  private func conversationMatches(_ query: String, in entries: [RosterEntry]) -> [RosterEntry] {
    entries.filter { entry in
      entry.thread.title.localizedStandardContains(query)
        || entry.bot?.name.localizedStandardContains(query) == true
    }
  }

  private func searchMessages(_ request: MessageSearchRequest) -> MessageSearchResult {
    let query = request.query
    let archived = request.archived
    var descriptor = FetchDescriptor<Message>(
      predicate: #Predicate<Message> {
        !$0.hidden && $0.thread?.archived == archived && $0.text.localizedStandardContains(query)
      },
      sortBy: [SortDescriptor(\Message.createdAt, order: .reverse)]
    )
    // The store finds candidates without loading every thread's history into the
    // sidebar. Leave room to discard in-flight task cards, which aren't in chat.
    descriptor.fetchLimit = 80
    guard let messages = try? modelContext.fetch(descriptor) else { return .unavailable }
    return .matches(Array(messages.lazy.compactMap { message -> MessageSearchMatch? in
      guard let thread = message.thread, !message.isInFlightWorker else { return nil }
      return MessageSearchMatch(
        id: message.id, threadID: thread.id, title: thread.title,
        excerpt: searchExcerpt(message.text, query: query))
    }.prefix(40)))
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
    if let conversation = conversationMatches(request.query, in: roster).first {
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

  /// Search stays a circle. Opening it raises a Grok-style command palette
  /// over the workspace instead of stretching an inline field into the roster.
  /// Leading order matches Grok: traffic lights · sidebar toggle · search · +.
  /// The compact rail has no header at all: its marks start under the traffic
  /// lights and every control sits at the bottom, as in Grok Bot.
  @ViewBuilder private var rosterHeader: some View {
    if rosterCompact {
      EmptyView()
    } else {
      HStack(spacing: 10) {
        Spacer(minLength: trafficLightClearance)
        sidebarToggle
        searchButton
        newMenu
      }
      .padding(.trailing, 16)
      .padding(.top, 10)
      .padding(.bottom, 8)
      .gAnimation(Theme.Motion.ease(Theme.Motion.standard), value: searchOpen)
    }
  }

  private var sidebarToggle: some View {
    Button {
      columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
    } label: {
      RosterChromeGlyph(symbol: "sidebar.left")
    }
    .buttonStyle(.plain)
    .accessibilityLabel(columnVisibility == .detailOnly ? "显示侧栏" : "折叠侧栏")
    .help(columnVisibility == .detailOnly ? "显示侧栏" : "折叠侧栏")
  }

  private var searchButton: some View {
    Button {
      searchOpen = true
      searching = true
    } label: {
      RosterChromeGlyph(symbol: "magnifyingglass")
    }
    .buttonStyle(.plain)
    .accessibilityLabel("搜索")
    .keyboardShortcut("f", modifiers: .command)
    .help("搜索 (⌘F)")
  }

  /// The compact rail's controls, top to bottom: sidebar toggle, new, search,
  /// archive. Grok Bot keeps the same four at the foot of its rail.
  @ViewBuilder private func railControl(_ index: Int) -> some View {
    switch index {
    case 0: sidebarToggle
    case 1: newMenu
    case 2: searchButton
    default: archiveButton
    }
  }

  private var archiveButton: some View {
    Button { showArchived.toggle() } label: {
      RosterChromeGlyph(symbol: showArchived ? "archivebox.fill" : "archivebox")
    }
    .buttonStyle(.plain)
    .accessibilityLabel(showArchived ? "隐藏已归档" : "显示已归档")
    .help(showArchived ? "隐藏已归档" : "显示已归档")
  }

  private var newMenu: some View {
    Menu {
        Button("创建 Bot", systemImage: "sparkles") { startNewBot() }
        Button("创建群聊", systemImage: "person.2.badge.plus") { showRoom = true }
        if !showArchived {
          Button("新建分组…", systemImage: "folder.badge.plus") { openGroupEditor() }
        }
        Divider()
        Button(showArchived ? "隐藏已归档" : "显示已归档", systemImage: "archivebox") {
          showArchived.toggle()
        }
        Button("查看未读", systemImage: "circle.fill") { openNextUnread() }
          .disabled(!hasUnreadConversations)
        Divider()
        Button(rosterCompact ? "展开侧栏" : "紧凑侧栏", systemImage: "sidebar.left") {
          rosterCompact.toggle()
        }
        Divider()
        Button("应用连接…", systemImage: "link") { showConnections = true }
      } label: {
        // A borderless menu drops the label's own plate, so the circle is the
        // control's background and the glyph stays a plain image inside it.
        Image(systemName: "plus")
          .font(.system(size: 15, weight: .medium))
          .foregroundStyle(Theme.Palette.textSecondary)
          .frame(width: 36, height: 36)
          .contentShape(Rectangle())
      }
      .menuStyle(.borderlessButton).menuIndicator(.hidden)
      .fixedSize()
      .frame(width: 36, height: 36)
      .background(Theme.Palette.surfaceRaised, in: Circle())
      .overlay(Circle().strokeBorder(Theme.Palette.hairline, lineWidth: 1))
      .accessibilityLabel("新建与更多")
      .help("新建 Bot、群聊或分组（⌘N 新建 Bot）")
  }

  private var newBotSheet: some View {
    let canCreate = !newBotName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    return VStack(alignment: .leading, spacing: 18) {
      // Grok: centred title + trailing close, face, name, icon/color grid, Cancel/Create.
      ZStack {
        Text("创建 Bot")
          .font(Theme.Typography.h2)
          .frame(maxWidth: .infinity)
        HStack {
          Spacer(minLength: 0)
          Button {
            showNewBot = false
          } label: {
            Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
              .frame(width: 22, height: 22)
              .background(Theme.Palette.surface, in: Circle())
              .foregroundStyle(Theme.Palette.textSecondary)
          }
          .buttonStyle(PressableButtonStyle())
          .keyboardShortcut(.cancelAction)
          .accessibilityLabel("关闭")
          .help("关闭")
        }
      }
      if let template = newBotTemplate {
        HStack(spacing: 8) {
          Text(template.name).font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
          Button("更换") { newBotShowsTemplates = true }
            .buttonStyle(.plain)
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
        }
        .frame(maxWidth: .infinity)
      }
      AvatarView(style: AvatarStyle(shape: newBotShape, color: newBotColor), size: 96)
        .frame(maxWidth: .infinity)
        .accessibilityHidden(true)
      TextField("给你的 Bot 起个名字", text: $newBotName)
        .textFieldStyle(.plain).font(.system(size: 15))
        .multilineTextAlignment(.center)
        .focused($namingBot)
        .defaultFocus($namingBot, true)
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusRow))
        .gHairlineBorder(Theme.Metrics.radiusRow)
        .accessibilityLabel("Bot 名称")
        .onSubmit { createBot() }
      HStack(spacing: 8) {
        Text("运行时").font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary)
        Picker("运行时", selection: $newBotRuntime) {
          ForEach(RuntimeKind.chooserOrder.filter(RuntimeCapabilities.isVerified), id: \.self) { kind in
            Text(kind.chooserLabel).tag(kind)
          }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        Spacer(minLength: 0)
      }
      HStack {
        Spacer(minLength: 0)
        AvatarPicker(shape: $newBotShape, color: $newBotColor, previewSize: 0)
        Spacer(minLength: 0)
      }
      HStack(spacing: 12) {
        if newBotTemplate == nil {
          Button("从模板开始") { newBotShowsTemplates = true }
            .buttonStyle(QuietChipStyle())
        }
        Spacer(minLength: 0)
        Button("取消") { showNewBot = false }
          .keyboardShortcut(.cancelAction)
          .buttonStyle(QuietChipStyle())
        Button("创建") { createBot() }
          .keyboardShortcut(.defaultAction)
          .buttonStyle(PrimaryButtonStyle(compact: true))
          .disabled(!canCreate)
          .opacity(canCreate ? 1 : 0.45)
      }
    }
    .padding(24)
    .frame(width: 440)
    .background(Theme.Palette.canvas)
    .onAppear {
      namingBot = true
      if RuntimeDiscovery.find(newBotRuntime) == nil {
        newBotRuntime = Self.preferredRuntime()
      }
    }
  }

  private func closeSearch() {
    search = ""
    searchedMessages = nil
    searching = false
    searchOpen = false
  }

  private var keyboardShortcutsSheet: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("键盘快捷键").font(Theme.Typography.h2)
        Spacer()
        Button("完成") { showKeyboardShortcuts = false }
          .keyboardShortcut(.cancelAction)
          .buttonStyle(QuietChipStyle())
      }
      VStack(alignment: .leading, spacing: 8) {
        shortcutRow("搜索", keys: "⌘F")
        shortcutRow("新建 Bot", keys: "⌘N")
        shortcutRow("发送", keys: "Return")
        shortcutRow("换行", keys: "⇧Return")
        shortcutRow("关闭面板", keys: "Esc")
      }
    }
    .padding(24)
    .frame(width: 360)
    .background(Theme.Palette.canvas)
    // The button's own cancel shortcut only fires while it is focused; the
    // sheet opens with focus nowhere, so Esc has to be caught at the root.
    .onExitCommand { showKeyboardShortcuts = false }
  }

  private func shortcutRow(_ title: String, keys: String) -> some View {
    HStack {
      Text(title).font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textPrimary)
      Spacer()
      Text(keys).font(Theme.Typography.metaMedium)
        .foregroundStyle(Theme.Palette.textSecondary)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: 6))
    }
  }

  var body: some View {
    let entries = roster
    let organization = rosterOrganization
    let request = searchRequest
    NavigationSplitView(columnVisibility: $columnVisibility) {
      VStack(spacing: 0) {
        List(selection: Binding(
          get: { selection },
          set: {
            guard $0 != selection else { return }
            // Moving a selected row between sections does not close its chat.
            if $0 == nil, selectedThread?.archived == showArchived { return }
            selection = $0
            if let threadID = $0 { clearManualUnread(for: threadID) }
          }
        )) {
          // Search lives in the command palette overlay; the roster stays intact.
          organizedRows(entries, organization: organization)
        }
        .listStyle(.sidebar)
        .gAnimation(Theme.Motion.rosterFade, value: entries.map(\.id))
        // The roster is its own quiet plane, not the system's translucent
        // sidebar: on a near-black canvas the material reads as a smudge.
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.sidebar)
        .environment(\.defaultMinListRowHeight, 0)
        .listRowSeparator(.hidden)
        .listRowInsets(
          EdgeInsets(
            top: 2, leading: Theme.Metrics.rosterInset, bottom: 2,
            trailing: Theme.Metrics.rosterInset))
        // The list's own top inset is the traffic-light row. A bar there keeps
        // the search on that row; an inset above the list left the row empty
        // and pushed the conversations down by the same amount again.
        .safeAreaBar(edge: .top) {
          rosterHeader.background(Theme.Palette.sidebar)
        }
        if request.query.isEmpty, entries.isEmpty {
          VStack(alignment: .leading, spacing: 6) {
            Text(showArchived ? "没有已归档的会话" : "还没有 Bot")
              .font(Theme.Typography.metaMedium)
              .foregroundStyle(Theme.Palette.textPrimary)
            if !showArchived {
              Text("点右上角 + 创建第一个。")
                .font(Theme.Typography.micro)
                .foregroundStyle(Theme.Palette.textSecondary)
            }
          }
          .padding(.horizontal, 18)
          .padding(.vertical, 12)
        }
        Spacer(minLength: 0)
        // Grok: a quiet account bar closes the roster. Iori has no account, so
        // the leading mark is the app's own and the circles are existing actions.
        // The compact rail has no header, so every control sits here instead,
        // stacked and centred the way Grok Bot's rail stacks them.
        Group {
          if rosterCompact {
            VStack(spacing: 0) {
              ForEach(0..<4, id: \.self) { index in
                railControl(index)
                  .frame(height: Theme.Metrics.rosterCompactControlPitch)
              }
            }
            .padding(.top, 6)
            .padding(.bottom, 4)
          } else {
            HStack(spacing: 10) {
              HStack(spacing: 8) {
                Image(systemName: "circle.hexagongrid.fill")
                  .font(.system(size: 15, weight: .medium))
                  .foregroundStyle(Theme.Palette.textSecondary)
                  .frame(width: 26, height: 26)
                Text("Iori")
                  .font(Theme.Typography.metaMedium)
                  .foregroundStyle(Theme.Palette.textPrimary)
              }
              Spacer(minLength: 0)
              Button { showKeyboardShortcuts = true } label: {
                RosterChromeGlyph(symbol: "command.square")
              }
              .buttonStyle(.plain)
              .accessibilityLabel("键盘快捷键")
              .help("键盘快捷键")
              Button { showArchived.toggle() } label: {
                RosterChromeGlyph(symbol: showArchived ? "archivebox.fill" : "archivebox")
              }
              .buttonStyle(.plain)
              .accessibilityLabel(showArchived ? "隐藏已归档" : "显示已归档")
              .help(showArchived ? "隐藏已归档" : "显示已归档")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
          }
        }
        .frame(maxWidth: .infinity)
        .background(Theme.Palette.sidebar)
      }
      // Draw into the title-bar band. The circles stay on the trailing edge of
      // that row; only an open search field keeps clear of the lights.
      .background(Theme.Palette.sidebar)
      .ignoresSafeArea(edges: .top)
      .navigationSplitViewColumnWidth(
        min: rosterCompact ? Theme.Metrics.rosterCompactWidth : 245,
        ideal: rosterCompact ? Theme.Metrics.rosterCompactWidth : 270,
        max: rosterCompact ? Theme.Metrics.rosterCompactWidth : 340)
    } detail: {
      // With the system toggle removed, a hidden roster needs its own way back.
      // The control only exists while the column is collapsed, so it never adds
      // chrome to the ordinary window.
      HStack(spacing: 0) {
        if columnVisibility == .detailOnly {
          Button {
            columnVisibility = .all
          } label: {
            Image(systemName: "sidebar.left")
              .font(.system(size: 13, weight: .medium))
              .foregroundStyle(Theme.Palette.textSecondary)
              .frame(width: 34, height: 30)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help("显示侧栏")
          .accessibilityLabel("显示侧栏")
          .padding(.leading, 8)
        }
        if let thread = selectedThread {
          ConversationView(
            thread: thread, store: store,
            searchJump: messageJump?.threadID == thread.id ? messageJump?.jump : nil)
            .id(thread.id)
        } else {
          // Grok leaves the pane quiet — invitation lives in the empty roster /
          // create affordances, not a hero illustration.
          VStack(spacing: 10) {
            Spacer(minLength: 0)
            Text("选择一个会话")
              .font(Theme.Typography.h3)
              .foregroundStyle(Theme.Palette.textPrimary)
            Text("或点侧栏「+」创建 Bot / 群聊")
              .font(Theme.Typography.meta)
              .foregroundStyle(Theme.Palette.textSecondary)
            Spacer(minLength: 0)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .accessibilityElement(children: .combine)
        }
      }
      .background(Theme.Palette.canvas)
      .ignoresSafeArea(edges: .top)
    }
    // The empty toolbar's material was a taller, lighter plate than the roster.
    // Hiding that plate lets the column fill show through the traffic-light row.
    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    // With the title bar hidden the sidebar toggle floats over the roster as an
    // unlabelled square. SwiftUI will not remove that default item, so drop it
    // through AppKit; the traffic lights stay where they are.
    .modifier(HideSidebarToggleModifier())
    .background(SidebarToggleRemover(trafficLightClearance: $trafficLightClearance))
    .onChange(of: scenePhase) { _, phase in
      guard phase != .active else { return }
      for thread in threads {
        store.syncComposerDraft(in: thread)
      }
      _ = store.save()
    }
    .sheet(isPresented: $showRoom) {
      VStack(alignment: .leading, spacing: 14) {
        Text("创建群聊").font(Theme.Typography.h2)
        Text("至少选两个 Bot。创建后可在详情「成员」中调整回答顺序；对话中 @ 某个 Bot 可单独提问。")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
        let verified = agents.filter { RuntimeCapabilities.isVerified($0.runtime) }
        if verified.isEmpty {
          Text("还没有可用于群聊的 Bot（需先创建 Pi、Claude Code 或 Codex Bot）。")
            .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
        }
        ForEach(verified) { agent in
          Toggle(
            agent.name + " · " + agent.domain,
            isOn: Binding(
              get: { chosen.contains(agent.id) },
              set: { value in
                if value { chosen.insert(agent.id) } else { chosen.remove(agent.id) }
              }))
        }
        HStack {
          Button("取消") { showRoom = false }
            .buttonStyle(QuietChipStyle())
          Spacer()
          Button("创建") {
            if let room = store.createRoom(
              title: "群聊", agents: agents.filter { chosen.contains($0.id) })
            {
              selection = room.id
              chosen = []
              showRoom = false
            }
          }
          .buttonStyle(PrimaryButtonStyle())
          .disabled(chosen.count < 2)
        }
      }
      .padding(24).frame(width: 460)
      .background(Theme.Palette.canvas)
    }
    .sheet(item: $groupEdit) { edit in
      groupEditor(edit)
    }
    .sheet(isPresented: $showNewBot) {
      if newBotShowsTemplates {
        BotTemplateGallery { template in
          startNewBot(from: template)
        }
      } else {
        newBotSheet
      }
    }
    .overlay {
      if searchOpen {
        SearchCommandPalette(
          query: $search,
          searching: $searching,
          entries: entries,
          organization: organization,
          request: request,
          searchedMessages: searchedMessages,
          selectedThreadID: selection,
          onSubmit: submitSearch,
          onClose: closeSearch,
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
          showShortcuts: {
            closeSearch()
            showKeyboardShortcuts = true
          },
          openConnections: {
            closeSearch()
            showConnections = true
          },
          rosterContent: { entry in
            AnyView(rosterContent(entry, organization: organization))
          }
        )
        .transition(.opacity)
      }
    }
    .gAnimation(Theme.Motion.ease(Theme.Motion.standard), value: searchOpen)
    .sheet(isPresented: $showKeyboardShortcuts) {
      keyboardShortcutsSheet
    }
    .sheet(isPresented: $showConnections) {
      AppConnectionsSheet()
    }
    // Leave colour to identities and content rather than system controls.
    .tint(Theme.Palette.accent)
    // ⌘N stays inert while the search palette is up: the palette owns the keyboard.
    .background(WorkspaceNewBotShortcut(
      enabled: !showNewBot && !showRoom && groupEdit == nil && !searchOpen,
      create: startNewBot).frame(width: 0, height: 0).accessibilityHidden(true))
    .frame(minWidth: 820, minHeight: 620)
    .onAppear {
      let showWorkspace = openWindow
      navigation.openWorkspace = { showWorkspace(id: "workspace") }
      repairBotHomes()
      if selection == nil {
        selection = entries.first(where: { $0.bot?.id.uuidString == mainBotID })?.id
          ?? entries.first?.id
      }
    }
    .onChange(of: selection) { _, active in
      if messageJump?.threadID != active { messageJump = nil }
    }
    .onChange(of: navigation.pending, initial: true) { _, request in
      guard let request else { return }
      navigation.pending = nil
      let target = request.destination
      guard let thread = threads.first(where: { $0.id == target.threadID }) else { return }
      showArchived = thread.archived
      let messageID = target.messageID.flatMap { id in
        thread.messages.first { $0.id == id && !$0.hidden }?.id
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
    _ entries: [RosterEntry], organization: RosterOrganization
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
          // A 68 pt rail has no room for a section title; the order still holds.
          if rosterCompact { EmptyView() } else { Text("置顶") }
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
            Text(group.name)
              .frame(maxWidth: .infinity, alignment: .leading)
              .contentShape(Rectangle())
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
            if rosterCompact { EmptyView() } else { Text("未分组") }
          }
        }
      }
    }
  }

  private func rosterRows(
    _ entries: [RosterEntry], organization: RosterOrganization
  ) -> some View {
    ForEach(entries) { entry in
      rosterContent(entry, organization: organization)
        .tag(entry.id)
        .listRowSeparator(.hidden)
        .rosterRow(selected: selection == entry.id)
        .simultaneousGesture(TapGesture().onEnded { clearManualUnread(for: entry.id) })
        .contextMenu { conversationActions(for: entry, organization: organization) }
        .transition(.opacity)
    }
  }

  @ViewBuilder private func rosterContent(
    _ entry: RosterEntry, organization: RosterOrganization
  ) -> some View {
    let manualUnread = organization.manualUnread.contains(entry.id)
    let isPinned = !showArchived && organization.pinned.contains(entry.id)
    switch entry {
    case .bot(let bot, let thread):
      BotRow(bot: bot, thread: thread, store: store, isMainBot: bot.id.uuidString == mainBotID,
        isPinned: isPinned, isManuallyUnread: manualUnread, compact: rosterCompact)
    case .thread(let thread):
      ThreadRow(thread: thread, store: store, isPinned: isPinned, isManuallyUnread: manualUnread,
        compact: rosterCompact)
    }
  }

  private func searchStatus(_ label: String) -> some View {
    Text(label).font(Theme.Typography.meta)
      .foregroundStyle(Theme.Palette.textSecondary)
      .padding(.horizontal, 6).padding(.vertical, 7)
      .listRowSeparator(.hidden)
  }

  private func groupEditor(_ edit: RosterGroupEdit) -> some View {
    let name = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
    let duplicateName = rosterOrganization.groups.contains {
      $0.id != edit.groupID && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
    }
    return VStack(alignment: .leading, spacing: 14) {
      Text(edit.groupID == nil ? "新建分组" : "重命名分组").font(Theme.Typography.h2)
      TextField("分组名称", text: $groupName)
        .textFieldStyle(.roundedBorder)
        .focused($namingGroup)
      if duplicateName {
        Text("已有同名分组").font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary)
      }
      HStack {
        Spacer()
        Button("取消") { groupEdit = nil }.keyboardShortcut(.cancelAction)
        Button("保存") {
          updateRoster {
            if let groupID = edit.groupID {
              if let index = $0.groups.firstIndex(where: { $0.id == groupID }) {
                $0.groups[index].name = name
              }
            } else {
              let newGroup = RosterOrganization.Group(id: UUID(), name: name)
              $0.groups.append(newGroup)
              if let threadID = edit.threadID { $0.groupByThread[threadID] = newGroup.id }
            }
          }
          groupEdit = nil
        }
        .keyboardShortcut(.defaultAction)
        .disabled(name.isEmpty || duplicateName)
      }
    }
    .padding(22)
    .frame(width: 340)
    .defaultFocus($namingGroup, true)
  }

  @ViewBuilder private func conversationActions(
    for entry: RosterEntry, organization: RosterOrganization
  ) -> some View {
    let thread = entry.thread
    let isPinned = organization.pinned.contains(thread.id)
    let isUnread = organization.manualUnread.contains(thread.id)
      || store.hasUnreadReply(in: thread)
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
        Button("新建分组…", systemImage: "folder.badge.plus") {
          openGroupEditor(threadID: thread.id)
        }
      }
    }
    Button(isUnread ? "标记为已读" : "标记为未读", systemImage: isUnread ? "envelope.open" : "envelope") {
      if isUnread {
        clearManualUnread(for: thread.id)
        store.markRepliesRead(in: thread, through: .max)
        store.markTaskUpdatesRead(in: thread)
      } else {
        updateRoster { $0.manualUnread.insert(thread.id) }
      }
    }
    Button("在新窗口打开", systemImage: "macwindow") {
      clearManualUnread(for: thread.id)
      openWindow(id: DetachedConversationWindow.sceneID, value: thread.id)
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
      store.archive(thread, archived: !thread.archived)
      if thread.archived, entry.bot?.id.uuidString == mainBotID { mainBotID = "" }
    }
  }
}

/// A data-driven window UUID reuses an existing pop-out for that conversation.
/// Both scenes receive the same model container and SessionStore from IoriApp.
struct DetachedConversationWindow: View {
  static let sceneID = "conversation"
  @Query private var threads: [ChatThread]
  let store: SessionStore

  init(threadID: UUID, store: SessionStore) {
    self.store = store
    _threads = Query(filter: #Predicate<ChatThread> { $0.id == threadID })
  }

  var body: some View {
    Group {
      if let thread = threads.first {
        ConversationView(thread: thread, store: store)
          .navigationTitle("会话 · \(thread.title)")
          .id(thread.id)
      } else {
        ContentUnavailableView("会话已不存在", systemImage: "bubble.left")
      }
    }
    .frame(minWidth: 520, minHeight: 460)
    .background(Theme.Palette.canvas)
    .tint(Theme.Palette.accent)
  }
}

/// Catch ⌘N in the workspace instead of removing SwiftUI's New Window
/// command, which is also used when macOS opens the first WindowGroup scene.
private struct WorkspaceNewBotShortcut: NSViewRepresentable {
  var enabled: Bool
  let create: () -> Void

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSView {
    let view = NSView(frame: .zero)
    context.coordinator.windowHost = view
    context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
      [weak coordinator = context.coordinator] event in
      MainActor.assumeIsolated { coordinator?.handle(event) == true } ? nil : event
    }
    return view
  }

  func updateNSView(_ view: NSView, context: Context) {
    context.coordinator.enabled = enabled
    context.coordinator.create = create
  }

  static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
    if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    coordinator.monitor = nil
  }

  @MainActor final class Coordinator {
    weak var windowHost: NSView?
    var monitor: Any?
    var enabled = false
    var create: () -> Void = {}

    func handle(_ event: NSEvent) -> Bool {
      guard let window = windowHost?.window, event.window === window,
        event.modifierFlags.intersection([.command, .control, .shift, .option]) == .command,
        event.charactersIgnoringModifiers?.lowercased() == "n"
      else { return false }
      if enabled, window.attachedSheet == nil, !event.isARepeat { create() }
      return true
    }
  }
}

/// One conversation in the roster: who, what was said, and when.
///
/// A chat list, not a dashboard: the title and the last line are the whole row,
/// because that is what tells two conversations apart. Anything else — a
/// runtime badge, a count, a second status line — is noise at this size.
/// Grok-style ⌘F palette: Bots / chats up top, then Actions.
private struct SearchCommandPalette: View {
  @Binding var query: String
  var searching: FocusState<Bool>.Binding
  let entries: [RosterEntry]
  let organization: RosterOrganization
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
  let showShortcuts: () -> Void
  let openConnections: () -> Void
  let rosterContent: (RosterEntry) -> AnyView
  /// Which row ↑ / ↓ have moved to. -1 is the field itself, so Return there
  /// still submits the search.
  @State private var cursor = -1

  /// Every row the pointer keys can reach, in the order they are drawn.
  private enum Row: Identifiable {
    case conversation(RosterEntry)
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

  private var rows: [Row] {
    var rows: [Row] = filteredEntries.map { .conversation($0) }
    rows += messageMatches.map { .message(threadID: $0.threadID, messageID: $0.id) }
    if request.query.isEmpty {
      rows += [
        .action(id: "newBot", run: newBot),
        .action(id: "newGroup", run: newGroup),
        .action(id: "markUnread", run: markUnread),
        .action(id: "shortcuts", run: showShortcuts),
        .action(id: "connections", run: openConnections),
      ]
    }
    return rows
  }

  private func move(_ step: Int) -> KeyPress.Result {
    guard !rows.isEmpty else { return .ignored }
    cursor = cursor < 0
      ? (step > 0 ? 0 : rows.count - 1)
      : (cursor + step + rows.count) % rows.count
    return .handled
  }

  private func open(_ row: Row) {
    switch row {
    case .conversation(let entry): openConversation(entry.id)
    case .message(let threadID, let messageID): openMessage(threadID, messageID)
    case .action(_, let run): run()
    }
  }

  private var filteredEntries: [RosterEntry] {
    let q = request.query
    guard !q.isEmpty else { return Array(entries.prefix(8)) }
    return entries.filter { entry in
      entry.thread.title.localizedCaseInsensitiveContains(q)
        || entry.bot?.name.localizedCaseInsensitiveContains(q) == true
        || entry.thread.preview.localizedCaseInsensitiveContains(q)
    }
  }

  private var panelShape: RoundedRectangle {
    RoundedRectangle(cornerRadius: 16, style: .continuous)
  }

  var body: some View {
    ZStack {
      Theme.Palette.textPrimary.opacity(0.18)
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture(perform: onClose)

      VStack(spacing: 0) {
        HStack(spacing: 10) {
          Image(systemName: "magnifyingglass")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(Theme.Palette.textTertiary)
          TextField("搜索 Bot、会话、设置…", text: $query)
            .textFieldStyle(.plain)
            .font(.system(size: 15))
            .foregroundStyle(Theme.Palette.textPrimary)
            .focused(searching)
            .onSubmit {
              // Return on a highlighted row opens it; otherwise it searches.
              if rows.indices.contains(cursor) { open(rows[cursor]) } else { onSubmit() }
            }
            .onExitCommand(perform: onClose)
            .onKeyPress(.downArrow) { move(1) }
            .onKeyPress(.upArrow) { move(-1) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)

        Hairline()

        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0) {
            sectionLabel("Bot")
            if filteredEntries.isEmpty {
              Text(request.query.isEmpty ? "暂无会话" : "没有匹配的会话")
                .font(Theme.Typography.meta)
                .foregroundStyle(Theme.Palette.textSecondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            } else {
              ForEach(filteredEntries) { entry in
                Button { openConversation(entry.id) } label: {
                  rosterContent(entry)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(
                      highlighted(Row.conversation(entry).id),
                      in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .onHover { inside in if inside { cursor = -1 } }
              }
            }

            if let searchedMessages, searchedMessages.request == request {
              switch searchedMessages.result {
              case .matches(let matches) where !matches.isEmpty:
                sectionLabel("消息")
                ForEach(messageMatches) { match in
                  let id = Row.message(threadID: match.threadID, messageID: match.id).id
                  Button { openMessage(match.threadID, match.id) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                      Text(match.title).font(Theme.Typography.byline)
                        .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
                      Text(match.excerpt).font(Theme.Typography.meta)
                        .foregroundStyle(Theme.Palette.textSecondary).lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                      highlighted(id), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(Rectangle())
                  }
                  .buttonStyle(.plain)
                  .onHover { inside in if inside { cursor = -1 } }
                }
              case .unavailable:
                Text("本地搜不到消息")
                  .font(Theme.Typography.meta)
                  .foregroundStyle(Theme.Palette.textSecondary)
                  .padding(.horizontal, 14)
                  .padding(.vertical, 8)
              case .matches:
                EmptyView()
              }
            }

            if request.query.isEmpty {
              sectionLabel("操作")
              actionRow("新建 Bot", symbol: "plus", detail: nil, id: "newBot", action: newBot)
              actionRow(
                "新建群聊", symbol: "person.badge.plus", detail: nil, id: "newGroup",
                action: newGroup)
              actionRow(
                "标为未读", symbol: "bell", detail: "当前会话", id: "markUnread",
                action: markUnread)
              actionRow(
                "键盘快捷键", symbol: "keyboard", detail: "帮助", id: "shortcuts",
                action: showShortcuts)
              actionRow(
                "应用连接", symbol: "link", detail: "MCP 连接器", id: "connections",
                action: openConnections)
            }
          }
          .padding(.bottom, 8)
        }
        .frame(maxHeight: 420)
      }
      .frame(width: 520)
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
      .shadow(color: Theme.Palette.menuShadowAmbient, radius: 28, y: 16)
      .shadow(color: Theme.Palette.menuShadowContact, radius: 2, y: 1)
      .padding(.top, 72)
      .frame(maxHeight: .infinity, alignment: .top)
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("搜索")
    .onChange(of: request.query) { _, _ in cursor = -1 }
  }

  private func sectionLabel(_ title: String) -> some View {
    Text(title)
      .font(.system(size: 11, weight: .medium))
      .foregroundStyle(Theme.Palette.textTertiary)
      .padding(.horizontal, 14)
      .padding(.top, 12)
      .padding(.bottom, 4)
  }

  private func highlighted(_ id: String) -> Color {
    cursor >= 0 && rows.indices.contains(cursor) && rows[cursor].id == id
      ? Theme.Palette.menuSelection.opacity(0.92) : Color.clear
  }

  private func actionRow(
    _ title: String, symbol: String, detail: String?, id: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 12) {
        Image(systemName: symbol)
          .font(.system(size: 13, weight: .medium))
          .foregroundStyle(Theme.Palette.textSecondary)
          .frame(width: 22)
        VStack(alignment: .leading, spacing: 1) {
          Text(title).font(Theme.Typography.body)
            .foregroundStyle(Theme.Palette.textPrimary)
          if let detail {
            Text(detail).font(Theme.Typography.micro)
              .foregroundStyle(Theme.Palette.textTertiary)
          }
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 9)
      .background(highlighted(id), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { inside in if inside { cursor = -1 } }
  }
}

/// Grok shows `Draft: …` in the roster when the composer still holds text.
///
/// Reads the persisted `thread.draft`, not the in-memory composer. The in-memory
/// draft changes on every keystroke, and a roster row that observed it would
/// re-evaluate the whole list per key — the stutter this app already fixed once.
/// The field is written when the reader leaves the chat, sends, or leaves the
/// scene, so the preview lags a little and typing stays cheap.
@MainActor
private func rosterDraftPreview(thread: ChatThread) -> String? {
  let draft = thread.draft.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !draft.isEmpty else { return nil }
  let clipped = draft.count > 36 ? String(draft.prefix(36)) + "…" : draft
  return "Draft: \(clipped)"
}

private struct BotRow: View {
  let bot: Agent
  let thread: ChatThread
  let store: SessionStore
  let isMainBot: Bool
  let isPinned: Bool
  let isManuallyUnread: Bool
  var compact = false
  var body: some View {
    RosterRow(
      title: bot.name,
      preview: rosterDraftPreview(thread: thread) ?? thread.preview,
      draftPreview: rosterDraftPreview(thread: thread) != nil,
      activity: store.activity(for: thread),
      isMainBot: isMainBot,
      isPinned: isPinned,
      hasUnreadReply: isManuallyUnread || store.hasUnreadReply(in: thread),
      hasUnreadTask: thread.hasUnreadTaskUpdate == true,
      hasFailure: thread.hasUnreadTaskFailure == true,
      compact: compact,
      mark: {
        AvatarView(style: bot.avatarStyle, size: compact ? Theme.Metrics.rosterCompactAvatar : Theme.Metrics.rosterAvatar)
      }
    )
  }
}

private struct ThreadRow: View {
  let thread: ChatThread
  let store: SessionStore
  let isPinned: Bool
  let isManuallyUnread: Bool
  var compact = false
  var body: some View {
    RosterRow(
      title: thread.title,
      preview: rosterDraftPreview(thread: thread) ?? thread.preview,
      draftPreview: rosterDraftPreview(thread: thread) != nil,
      activity: store.activity(for: thread),
      isPinned: isPinned,
      hasUnreadReply: isManuallyUnread || store.hasUnreadReply(in: thread),
      hasUnreadTask: thread.hasUnreadTaskUpdate == true,
      hasFailure: thread.hasUnreadTaskFailure == true,
      compact: compact,
      mark: {
        let markSize = compact ? Theme.Metrics.rosterCompactAvatar : Theme.Metrics.rosterAvatar
        if thread.kind == .group {
          RoomMark(members: thread.members, size: markSize)
        } else if let agent = thread.agent {
          AvatarView(style: agent.avatarStyle, size: markSize)
        } else {
          Image(systemName: "bubble.left.fill").font(.system(size: 11.5))
            .foregroundStyle(Theme.Palette.textSecondary)
            .frame(width: markSize, height: markSize)
            .background(Theme.Palette.surfaceRaised, in: Circle())
            .overlay(Circle().strokeBorder(Theme.Palette.hairline, lineWidth: 1))
        }
      }
    )
  }
}

/// One row of the roster: a mark, the name and the last thing said.
///
/// Bots and rooms render through this so they sit in one visual column instead
/// of two dialects of the same row. The row carries no clock: the list is
/// already ordered by recency, and a column of times down the sidebar competes
/// with the names for the eye.
struct RosterRow<Mark: View>: View {
  let title: String
  let preview: String
  var draftPreview = false
  let activity: LiveActivity?
  var isMainBot = false
  var isPinned = false
  var hasUnreadReply = false
  var hasUnreadTask = false
  var hasFailure = false
  /// Marks only: the compact rail has no room for a name or a preview.
  var compact = false
  @ViewBuilder let mark: () -> Mark

  private var isUnread: Bool { hasUnreadReply || hasUnreadTask || hasFailure }

  var body: some View {
    if compact {
      mark()
        .overlay(alignment: .topTrailing) {
          if isUnread {
            Circle()
              .fill(hasFailure ? Theme.Palette.danger : Theme.Palette.unread)
              .frame(width: 8, height: 8)
              .overlay(Circle().strokeBorder(Theme.Palette.sidebar, lineWidth: 1.5))
              .offset(x: 2, y: -2)
              .accessibilityLabel(hasFailure ? "后台任务失败"
                : hasUnreadReply ? "有未读回复" : "有新的任务结果")
          }
        }
        .overlay(alignment: .bottomTrailing) {
          if isMainBot {
            Image(systemName: "star.fill")
              .font(.system(size: 6, weight: .bold))
              .foregroundStyle(.white)
              .frame(width: 12, height: 12)
              .background(Theme.Palette.readerBubble(.amber), in: Circle())
              .overlay(Circle().strokeBorder(Theme.Palette.sidebar, lineWidth: 1))
              .offset(x: 2, y: 1)
              .accessibilityLabel("主 Bot")
          }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityTitle)
        // Same cell fill as a full row, centred: the mark sits in the middle of
        // the rail and the selection plate still covers the whole cell.
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, Theme.Metrics.rosterCompactRowPadding)
    } else {
      fullBody
    }
  }

  private var accessibilityTitle: String {
    [title, isPinned ? "已置顶" : nil, isMainBot ? "主 Bot" : nil,
     hasFailure ? "后台任务失败" : hasUnreadReply ? "有未读回复"
      : hasUnreadTask ? "有新的任务结果" : nil].compactMap { $0 }.joined(separator: "，")
  }

  private var fullBody: some View {
    HStack(alignment: .center, spacing: 10) {
      ZStack(alignment: .bottomTrailing) {
        mark()
        if isMainBot {
          Image(systemName: "star.fill")
            .font(.system(size: 6, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 12, height: 12)
            .background(Theme.Palette.readerBubble(.amber), in: Circle())
            .overlay(Circle().strokeBorder(Theme.Palette.sidebar, lineWidth: 1))
            .offset(x: 2, y: 1)
            .accessibilityLabel("主 Bot")
        }
      }
      // A name and its last line are two thoughts, not one paragraph: the gap
      // between them is what lets the eye stop at the name first.
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 5) {
          Text(title).font(Theme.Typography.byline)
            .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
          Spacer(minLength: 4)
          if isPinned {
            Image(systemName: "pin.fill")
              .font(.system(size: 8, weight: .semibold))
              .foregroundStyle(Theme.Palette.textTertiary)
              .accessibilityLabel("已置顶")
          }
        }
        if isUnread {
          // Grok Bot's "Unread activity": the row says so in words, not only
          // with a dot, and the old preview gives way to it.
          HStack(spacing: 5) {
            Circle()
              .fill(hasFailure ? Theme.Palette.danger : Theme.Palette.unread)
              .frame(width: 6, height: 6)
            Text(hasFailure ? "后台任务失败" : hasUnreadReply ? "有未读回复" : "有新的任务结果")
              .font(Theme.Typography.micro)
              .foregroundStyle(Theme.Palette.unread)
              .lineLimit(1)
          }
          .accessibilityElement(children: .combine)
        } else if let activity, !draftPreview {
          LiveStatusLine(activity: activity)
        } else if !preview.isEmpty {
          Text(preview).font(Theme.Typography.micro)
            .foregroundStyle(
              draftPreview ? Theme.Palette.warning : Theme.Palette.textTertiary
            )
            .lineLimit(1)
        }
      }
    }
    // The row fills its cell: the selection cover is painted behind the content,
    // so content that hugs its text would leave the list's own highlight showing
    // in the strip beside it.
    .frame(maxWidth: .infinity, alignment: .leading)
    // The plate behind this row is inset by 6, so the content carries the same
    // inset: without it the avatar would sit on the plate's edge.
    .padding(.horizontal, 6)
    .padding(.vertical, 8)
    .accessibilityElement(children: .combine)
  }
}

/// A filled circle for the roster's traffic-light row. The plate is always
/// there: these two controls are the row, and a glyph with no plate disappears
/// into the sidebar.
private struct RosterChromeGlyph: View {
  let symbol: String
  @State private var hovering = false

  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: 15, weight: .medium))
      .foregroundStyle(Theme.Palette.textSecondary)
      .frame(width: 36, height: 36)
      .background(Theme.Palette.surfaceRaised, in: Circle())
      .overlay(
        Circle().strokeBorder(
          hovering ? Theme.Palette.hairlineStrong : Theme.Palette.hairline, lineWidth: 1)
      )
      .contentShape(Circle())
      .onHover { hovering = $0 }
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovering)
  }
}

private struct HideSidebarToggleModifier: ViewModifier {
  func body(content: Content) -> some View {
    if #available(macOS 15.0, *) {
      content.toolbar(removing: .sidebarToggle)
    } else {
      content
    }
  }
}

/// Drops the automatic sidebar toggle from the window toolbar.
///
/// SwiftUI keeps injecting that item for a `NavigationSplitView`, and
/// `.toolbar(removing: .sidebarToggle)` does not reach it once the title bar is
/// hidden. Hiding the whole toolbar is worse: it also hides the traffic lights.
/// Removing the item directly does not stick either, because the toolbar asks
/// its delegate for the default identifiers again on the next validation pass.
/// So this wraps the delegate and filters that one identifier out.
private struct SidebarToggleRemover: NSViewRepresentable {
  @Binding var trafficLightClearance: CGFloat

  func makeNSView(context: Context) -> NSView {
    // `layout()` re-installs the filter, so it survives the toolbar being rebuilt
    // when a sheet opens or the split view reconfigures.
    SidebarToggleHostingView(frame: .zero, clearance: $trafficLightClearance)
  }

  func updateNSView(_ view: NSView, context: Context) {
    (view as? SidebarToggleHostingView)?.clearance = $trafficLightClearance
    DispatchQueue.main.async {
      SidebarToggleFilteringDelegate.install(on: view.window)
      (view as? SidebarToggleHostingView)?.publishClearance()
    }
  }
}

private final class SidebarToggleHostingView: NSView {
  var clearance: Binding<CGFloat>

  init(frame: NSRect, clearance: Binding<CGFloat>) {
    self.clearance = clearance
    super.init(frame: frame)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { return nil }

  override func layout() {
    super.layout()
    SidebarToggleFilteringDelegate.install(on: window)
    publishClearance()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    SidebarToggleFilteringDelegate.install(on: window)
    publishClearance()
  }

  /// Full screen hides the buttons, so an open search field can use the
  /// leading edge. While the lights are showing, the field stops past zoom.
  func publishClearance() {
    guard let window else { return }
    let next = SidebarToggleFilteringDelegate.trafficLightClearance(of: window)
    let binding = clearance
    DispatchQueue.main.async {
      guard abs(binding.wrappedValue - next) > 0.5 else { return }
      binding.wrappedValue = next
    }
  }
}

private final class SidebarToggleFilteringDelegate: NSObject, NSToolbarDelegate {
  /// The identifier SwiftUI used before macOS 27.
  private static let swiftUIToggle = "com.apple.SwiftUI.navigationSplitView.toggleSidebar"
  private weak var wrapped: NSToolbarDelegate?

  /// Whether an item is the sidebar toggle, whichever name it goes by now.
  ///
  /// macOS 27 reintroduced the item under a new identifier, and an identifier
  /// list is easy to fall behind on. The action is the durable fact: whatever the
  /// item is called, it exists to toggle the split view's sidebar.
  @MainActor static func isSidebarToggle(_ item: NSToolbarItem) -> Bool {
    if isSidebarToggle(item.itemIdentifier) { return true }
    if item.action == #selector(NSSplitViewController.toggleSidebar(_:)) { return true }
    return item.isNavigational
  }

  static func isSidebarToggle(_ identifier: NSToolbarItem.Identifier) -> Bool {
    if identifier == .sidebarTrackingSeparator { return false }
    return identifier == .toggleSidebar
      || identifier.rawValue == swiftUIToggle
      || identifier.rawValue.localizedCaseInsensitiveContains("toggleSidebar")
      || identifier.rawValue.localizedCaseInsensitiveContains("sidebar")
  }

  init?(wrapping delegate: NSToolbarDelegate?) {
    guard let delegate, !(delegate is SidebarToggleFilteringDelegate) else { return nil }
    wrapped = delegate
  }

  /// Leading inset that keeps the roster's glyphs to the right of the lights.
  @MainActor static func trafficLightClearance(of window: NSWindow) -> CGFloat {
    if window.styleMask.contains(.fullScreen) { return 12 }
    let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    let edge = buttons.compactMap { kind -> CGFloat? in
      guard let button = window.standardWindowButton(kind) else { return nil }
      return button.convert(button.bounds, to: nil).maxX
    }.max()
    guard let edge, edge > 0 else { return 80 }
    return edge + 12
  }

  @MainActor static func install(on window: NSWindow?) {
    guard let window else { return }
    // Content draws in the traffic-light row. `toolbarVisibility(.hidden)` takes
    // the lights with the toolbar; clearing the toolbar after the content
    // already extends under it does not.
    window.styleMask.insert(.fullSizeContentView)
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.titlebarSeparatorStyle = .none
    // The empty toolbar is the dead band under the lights. Taking it away keeps
    // the buttons; `toolbarVisibility(.hidden)` does not, so this only runs
    // after the content already extends under them.
    guard let toolbar = window.toolbar else { return }
    // Drop it after the style above is in place. `defer` covers the early
    // return in the delegate wrap, so a failed wrap still removes the band.
    defer { window.toolbar = nil }
    toolbar.showsBaselineSeparator = false
    if !(toolbar.delegate is SidebarToggleFilteringDelegate) {
      guard let proxy = SidebarToggleFilteringDelegate(wrapping: toolbar.delegate) else { return }
      objc_setAssociatedObject(
        toolbar, Unmanaged.passUnretained(toolbar).toOpaque(), proxy, .OBJC_ASSOCIATION_RETAIN)
      toolbar.delegate = proxy
    }
    removeHiddenItems(from: toolbar)
    // Hiding the identifiers is not enough on its own: SwiftUI rebuilds the
    // toolbar on some layout changes and puts its toggle back, so watch for the
    // item returning instead of relying on the next layout pass.
    SidebarToggleItemWatcher.install(on: toolbar)
  }

  @MainActor static func removeHiddenItems(from toolbar: NSToolbar) {
    for index in toolbar.items.indices.reversed()
    where isSidebarToggle(toolbar.items[index]) {
      toolbar.items[index].isHidden = true
      toolbar.removeItem(at: index)
    }
  }

  private func keep(_ ids: [NSToolbarItem.Identifier]?) -> [NSToolbarItem.Identifier] {
    (ids ?? []).filter { !Self.isSidebarToggle($0) }
  }

  @MainActor func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    keep(wrapped?.toolbarDefaultItemIdentifiers?(toolbar))
  }

  @MainActor func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    keep(wrapped?.toolbarAllowedItemIdentifiers?(toolbar))
  }

  @MainActor func toolbar(
    _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
    willBeInsertedIntoToolbar flag: Bool
  ) -> NSToolbarItem? {
    if Self.isSidebarToggle(identifier) { return nil }
    return wrapped?.toolbar?(toolbar, itemForItemIdentifier: identifier, willBeInsertedIntoToolbar: flag)
  }

  override func responds(to selector: Selector!) -> Bool {
    super.responds(to: selector) || (wrapped?.responds(to: selector) ?? false)
  }

  override func forwardingTarget(for selector: Selector!) -> Any? {
    wrapped?.responds(to: selector) == true ? wrapped : super.forwardingTarget(for: selector)
  }
}

/// Removes SwiftUI's sidebar toggle again whenever the toolbar re-adds it.
@MainActor private final class SidebarToggleItemWatcher: NSObject {
  private let toolbar: NSToolbar

  static func install(on toolbar: NSToolbar) {
    guard objc_getAssociatedObject(toolbar, &watcherKey) == nil else { return }
    guard let watcher = SidebarToggleItemWatcher(toolbar: toolbar) else { return }
    objc_setAssociatedObject(toolbar, &watcherKey, watcher, .OBJC_ASSOCIATION_RETAIN)
  }

  private init?(toolbar: NSToolbar) {
    self.toolbar = toolbar
    super.init()
    NotificationCenter.default.addObserver(
      self, selector: #selector(itemWillBeAdded(_:)), name: NSToolbar.willAddItemNotification,
      object: toolbar)
  }

  @objc private func itemWillBeAdded(_ notification: Notification) {
    MainActor.assumeIsolated {
      SidebarToggleFilteringDelegate.removeHiddenItems(from: toolbar)
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        SidebarToggleFilteringDelegate.removeHiddenItems(from: self.toolbar)
      }
    }
  }
}

private nonisolated(unsafe) var watcherKey: UInt8 = 0

struct ConversationAdvancedSettings: View {
  @Bindable var thread: ChatThread
  let store: SessionStore
  @Environment(\.dismiss) private var dismiss
  @State private var roomTitle: String

  init(thread: ChatThread, store: SessionStore) {
    self.thread = thread
    self.store = store
    _roomTitle = State(initialValue: thread.title)
  }

  private var busy: Bool { store.isBusy(thread) || !store.activeWorkers(in: thread).isEmpty }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("电脑").font(Theme.Typography.h2)
      Text("只改本会话的工作目录与 CLI。")
        .font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textSecondary)
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          if thread.kind == .group {
            settingsCard("群聊") {
              sheetField("群聊名称", text: $roomTitle, placeholder: "名称")
            }
          }
          settingsCard("本会话") {
            sheetField("工作目录", text: $thread.workingDirectory, placeholder: "绝对路径")
            Text("只影响本会话。新会话默认用 Bot 设置里的默认目录。")
              .font(Theme.Typography.meta)
              .foregroundStyle(Theme.Palette.textSecondary)
              .fixedSize(horizontal: false, vertical: true)
            sheetField("CLI 路径", text: $thread.binaryPath, placeholder: "留空则自动查找")
            if let agent = thread.agent, thread.kind == .direct {
              Hairline().padding(.vertical, 2)
              RuntimeSettingsView(
                agent: agent, override: thread.binaryPath, directory: thread.workingDirectory)
            }
          }
        }
        .disabled(busy)
      }
      if busy {
        Text("这轮结束之后才能改。")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      }
      HStack {
        Spacer()
        Button("完成") {
          if thread.kind == .group && !busy && roomTitle != thread.title {
            store.rename(thread, to: roomTitle)
          }
          if store.save() { dismiss() }
        }
        .buttonStyle(PrimaryButtonStyle())
        .keyboardShortcut(.defaultAction)
      }
    }
    .padding(22).frame(width: 520, height: 420)
    .background(Theme.Palette.canvas)
    .onDisappear { store.save() }
  }

  private func settingsCard<Content: View>(
    _ title: String, @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title).font(Theme.Typography.metaMedium)
        .foregroundStyle(Theme.Palette.textSecondary)
      VStack(alignment: .leading, spacing: 10) { content() }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .gSurface(Theme.Metrics.radiusCard)
        .gHairlineBorder(Theme.Metrics.radiusCard)
    }
  }

  private func sheetField(_ title: String, text: Binding<String>, placeholder: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
      TextField(placeholder, text: text)
        .textFieldStyle(.plain)
        .font(Theme.Typography.meta)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(Theme.Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.Palette.hairline, lineWidth: 1))
    }
  }
}

/// CLI readiness summary; diagnostics stay folded until asked.
private struct RuntimeSettingsView: View {
  let agent: Agent
  var override = ""
  let directory: String
  @State private var inspector = RuntimeInspector()
  @State private var expanded = false

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(summaryLine)
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary)
          .fixedSize(horizontal: false, vertical: true)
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
        Text(RuntimeCapabilities.verification(agent.runtime))
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textPrimary)
          .fixedSize(horizontal: false, vertical: true)
        HStack {
          Text(inspector.status)
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 8)
          Button("刷新") {
            inspector.refresh(runtime: agent.runtime, override: override, directory: directory)
          }
          .buttonStyle(QuietChipStyle())
          .disabled(inspector.checking)
        }
        if let binary = inspector.binary {
          Text(binary)
            .font(Theme.Typography.monoSmall)
            .textSelection(.enabled)
            .foregroundStyle(Theme.Palette.textSecondary)
        }
        Text(RuntimeCapabilities.controlReason(agent.runtime, available: inspector.binary != nil))
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary)
          .fixedSize(horizontal: false, vertical: true)
        if agent.runtime == .claude {
          Text(claudeNote)
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .onAppear {
      guard inspector.binary == nil, !inspector.checking else { return }
      inspector.refresh(runtime: agent.runtime, override: override, directory: directory)
    }
    .onChange(of: agent.runtime) { _, _ in inspector.reset(); expanded = false }
    .onChange(of: override) { _, _ in inspector.reset() }
    .onChange(of: directory) { _, _ in inspector.reset() }
    .onDisappear { inspector.cancel() }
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
