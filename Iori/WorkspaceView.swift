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
  @State private var showConnections = false
  @State private var showRoom = false
  @State private var showNewBot = false
  @State private var newBotShowsTemplates = false
  @State private var newBotTemplate: BotTemplate?
  @State private var newBotName = ""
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
  @State private var searchOpen = false
  @FocusState private var searching: Bool
  /// How far an open search field stays from the leading edge so it clears
  /// the traffic lights. The resting circles sit on the trailing edge and do
  /// not use this inset. Measured from the window buttons; 80 until that arrives.
  @State private var trafficLightClearance: CGFloat = 80
  /// The reader's own colour, used for their message bubbles.
  ///
  /// Stored in the app's defaults rather than the model: it is a preference about
  /// this installation, not a fact about any conversation, and every thread reads
  /// the same value.
  @AppStorage("readerColor") private var readerColorName = "default"
  @State private var showReaderColor = false

  private var readerColor: AvatarColor? {
    AvatarColor(rawValue: readerColorName)
  }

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
      name: newBotName, runtime: .pi, workdir: FileManager.default.homeDirectoryForCurrentUser.path,
      shape: newBotShape, color: newBotColor, template: newBotTemplate) else { return }
    showNewBot = false
    newBotTemplate = nil
    if let thread = store.homeThread(for: bot) { selection = thread.id }
  }

  /// Keeps one live conversation per bot even if an older build archived it.
  private func repairBotHomes() {
    for bot in agents where home(bot) == nil { _ = store.homeThread(for: bot) }
  }

  private func startNewBot() {
    newBotTemplate = nil
    newBotName = ""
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

  /// Search stays a circle until it is wanted. Both circles sit on the trailing
  /// edge of the traffic-light row; a field only appears once search is opened,
  /// and it grows left until it meets the lights.
  private var rosterHeader: some View {
    HStack(spacing: 10) {
      Spacer(minLength: trafficLightClearance)
      if searchOpen {
        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.Palette.textTertiary)
          TextField("搜索", text: $search)
            .textFieldStyle(.plain).font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textPrimary)
            .focused($searching)
          .onSubmit { submitSearch() }
          .onExitCommand { closeSearch() }
          Button {
            closeSearch()
          } label: {
            Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
              .foregroundStyle(Theme.Palette.textTertiary)
              .frame(width: 16, height: 16)
          }
          .buttonStyle(PressableButtonStyle())
          .accessibilityLabel("关闭搜索")
          .help("关闭搜索")
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(Theme.Palette.surfaceRaised, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.Palette.hairline, lineWidth: 1))
        .transition(.opacity.combined(with: .move(edge: .trailing)))
      } else {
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
      .accessibilityLabel("新建 Bot")
      .help("新建 Bot (⌘N)")
    }
    .padding(.trailing, 16)
    .padding(.top, 10)
    .padding(.bottom, 8)
    .gAnimation(Theme.Motion.ease(Theme.Motion.standard), value: searchOpen)
  }

  private var newBotSheet: some View {
    VStack(alignment: .leading, spacing: 18) {
      HStack {
        Text("创建新 Bot").font(Theme.Typography.h2)
        Spacer()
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
      if let template = newBotTemplate {
        HStack(spacing: 8) {
          Text(template.name).font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
          Button("更换") { newBotShowsTemplates = true }
            .buttonStyle(.plain)
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
        }
      }
      // The face is the identity. The name sits under it, then the choices
      // that change the face, which is the order Grok's create dialog uses.
      AvatarView(style: AvatarStyle(shape: newBotShape, color: newBotColor), size: 96)
        .frame(maxWidth: .infinity)
        .accessibilityHidden(true)
      TextField("给你的 Bot 起个名字", text: $newBotName)
        .textFieldStyle(.plain).font(.system(size: 15))
        .focused($namingBot)
        .defaultFocus($namingBot, true)
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusRow))
        .gHairlineBorder(Theme.Metrics.radiusRow)
        .accessibilityLabel("Bot 名称")
        .onSubmit { createBot() }
      HStack {
        Spacer(minLength: 0)
        AvatarPicker(shape: $newBotShape, color: $newBotColor, previewSize: 0)
        Spacer(minLength: 0)
      }
      HStack(spacing: 12) {
        if newBotTemplate == nil {
          Button("模板") { newBotShowsTemplates = true }
            .buttonStyle(.plain)
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
        }
        Spacer(minLength: 0)
        Button("取消") { showNewBot = false }
          .keyboardShortcut(.cancelAction)
          .buttonStyle(.plain)
          .foregroundStyle(Theme.Palette.textSecondary)
        Button("创建") { createBot() }
          .keyboardShortcut(.defaultAction)
          .buttonStyle(PrimaryButtonStyle(compact: true))
          .disabled(newBotName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(24)
    .frame(width: 440)
    .onAppear { namingBot = true }
  }

  private func closeSearch() {
    search = ""
    searchedMessages = nil
    searching = false
    searchOpen = false
  }

  /// The foot of the roster: who is signed in, and how that workspace connects to apps.
  ///
  /// It is the one place in the window that is not a conversation, which is why
  /// it sits apart on its own hairline instead of flowing with the rows.
  private var rosterFooter: some View {
    VStack(spacing: 0) {
      Hairline()
      HStack(spacing: 9) {
        // The reader's own mark, in the colour their messages use. Clicking it
        // is how that colour changes: the choice belongs to the person, not to a
        // bot, so it does not live in the bot editor.
        Button {
          showReaderColor.toggle()
        } label: {
          Image(systemName: "person.fill")
            .font(.system(size: 11))
            .foregroundStyle(
              readerColor == nil ? Theme.Palette.textSecondary : Theme.Palette.readerBubble(readerColor)
            )
            .frame(width: 24, height: 24)
            .background(Theme.Palette.surfaceRaised, in: Circle())
            .overlay(
              Circle().strokeBorder(
                readerColor == nil
                  ? Theme.Palette.hairline
                  : Theme.Palette.readerBubble(readerColor).opacity(0.28),
                lineWidth: 1))
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("Your colour")
        .help("Your colour")
        .popover(isPresented: $showReaderColor, arrowEdge: .top) {
          readerColorPicker
        }
        VStack(alignment: .leading, spacing: 1) {
          Text(NSFullUserName()).font(Theme.Typography.metaMedium)
            .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
          Text("Local workspace").font(Theme.Typography.micro)
            .foregroundStyle(Theme.Palette.textTertiary).lineLimit(1)
        }
        Spacer(minLength: 4)
        Button {
          showConnections = true
        } label: {
          Image(systemName: "square.grid.2x2").font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.Palette.textSecondary)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("Connect apps")
        .help("Connect apps")
      }
      .padding(.horizontal, 12).padding(.vertical, 9)
    }
    .background(Theme.Palette.sidebar)
  }

  /// The orange default and custom hues, shown as the bubble they produce:
  /// picking a colour here is picking how your own messages look.
  private var readerColorPicker: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Your colour").font(Theme.Typography.metaMedium)
        .foregroundStyle(Theme.Palette.textPrimary)
      LazyVGrid(columns: Array(repeating: GridItem(.fixed(28), spacing: 8), count: 7), spacing: 8) {
        Button {
          readerColorName = "default"
        } label: {
          Circle()
            .fill(Theme.Palette.readerBubble(nil))
            .frame(width: 28, height: 28)
            .overlay(
              Circle()
                .strokeBorder(
                  readerColor == nil ? Theme.Palette.textPrimary : .clear, lineWidth: 2)
                .padding(-3)
            )
        }
        .buttonStyle(.plain)
        .help("Orange (Default)")
        .accessibilityLabel("Orange (Default)")
        .accessibilityAddTraits(readerColor == nil ? .isSelected : [])
        ForEach(AvatarColor.readerChoices, id: \.self) { option in
          Button {
            readerColorName = option.rawValue
          } label: {
            Circle()
              .fill(Theme.Palette.readerBubble(option))
              .frame(width: 28, height: 28)
              .overlay(
                Circle()
                  .strokeBorder(
                    option == readerColor ? Theme.Palette.textPrimary : .clear, lineWidth: 2)
                  .padding(-3)
              )
          }
          .buttonStyle(.plain)
          .help(option.label)
          .accessibilityLabel(option.label)
          .accessibilityAddTraits(option == readerColor ? .isSelected : [])
        }
      }
    }
    .padding(14)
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
            guard searchRequest.query.isEmpty, $0 != selection else { return }
            // Moving a selected row between sections does not close its chat.
            if $0 == nil, selectedThread?.archived == showArchived { return }
            selection = $0
            if let threadID = $0 { clearManualUnread(for: threadID) }
          }
        )) {
          if !request.query.isEmpty {
            searchRows(request, entries: entries, organization: organization)
          } else {
            organizedRows(entries, organization: organization)
          }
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
          Text(
            showArchived
              ? "没有已归档的会话" : "还没有会话"
          )
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary).padding()
        }
        Spacer(minLength: 0)
        rosterFooter
      }
      // Draw into the title-bar band. The circles stay on the trailing edge of
      // that row; only an open search field keeps clear of the lights.
      .background(Theme.Palette.sidebar)
      .ignoresSafeArea(edges: .top)
      .navigationSplitViewColumnWidth(min: 245, ideal: 270, max: 340)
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
          .help("Show the roster")
          .padding(.leading, 8)
        }
        if let thread = selectedThread {
          ConversationView(
            thread: thread, store: store, readerColor: readerColor,
            searchJump: messageJump?.threadID == thread.id ? messageJump?.jump : nil)
            .id(thread.id)
        } else {
          ContentUnavailableView {
            Label {
              Text("选择一个会话")
            } icon: {
              FeatureGlyph(symbol: "bubble.left.and.bubble.right.fill", size: 56)
            }
          } description: {
            Text("从菜单创建 Bot，或打开一个群聊。")
          }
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
    .sheet(isPresented: $showRoom) {
      VStack(alignment: .leading, spacing: 14) {
        Text("创建群聊").font(Theme.Typography.h2)
        Text("至少选两个 Bot。谁排在前面，谁先回答。@ 某个人就只问那一个。")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
        let verified = agents.filter { RuntimeCapabilities.isVerified($0.runtime) }
        if verified.isEmpty {
          Text("还没有可用的 Bot。先创建一个。")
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
          Button("创建") {
            if let room = store.createRoom(
              title: "群聊", agents: agents.filter { chosen.contains($0.id) })
            {
              selection = room.id
              chosen = []
              showRoom = false
            }
          }.disabled(chosen.count < 2)
        }
      }.padding(24).frame(width: 460)
    }
    .sheet(isPresented: $showConnections) {
      AppConnectionsSheet()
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
    // Leave colour to identities and content rather than system controls.
    .tint(Theme.Palette.accent)
    .background(WorkspaceNewBotShortcut(enabled: !showNewBot && !showRoom && !showConnections && groupEdit == nil,
      create: startNewBot).frame(width: 0, height: 0).accessibilityHidden(true))
    .frame(minWidth: 820, minHeight: 620)
    .onAppear {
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
        thread.messages.first { $0.id == id && !$0.hidden && !$0.isInFlightWorker }?.id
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
        Section("置顶") { rosterRows(pinned, organization: organization) }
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
      if let ungrouped = otherRows[nil], !ungrouped.isEmpty {
        if organization.groups.isEmpty {
          rosterRows(ungrouped, organization: organization)
        } else {
          Section("未分组") { rosterRows(ungrouped, organization: organization) }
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
        isPinned: isPinned, isManuallyUnread: manualUnread)
    case .thread(let thread):
      ThreadRow(thread: thread, store: store, isPinned: isPinned, isManuallyUnread: manualUnread)
    }
  }

  @ViewBuilder private func searchRows(
    _ request: MessageSearchRequest, entries: [RosterEntry], organization: RosterOrganization
  ) -> some View {
    let conversations = conversationMatches(request.query, in: entries)
    if !conversations.isEmpty {
      Section("会话") {
        ForEach(conversations) { entry in
          Button { openConversation(entry.id) } label: {
            rosterContent(entry, organization: organization)
          }
            .buttonStyle(.plain)
            .listRowSeparator(.hidden)
        }
      }
    }
    if let searchedMessages, searchedMessages.request == request {
      switch searchedMessages.result {
      case .matches(let matches) where !matches.isEmpty:
        Section("消息") {
          ForEach(matches) { match in
            Button { openConversation(match.threadID, at: match.id) } label: {
              VStack(alignment: .leading, spacing: 4) {
                Text(match.title).font(Theme.Typography.byline)
                  .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
                Text(match.excerpt).font(Theme.Typography.meta)
                  .foregroundStyle(Theme.Palette.textSecondary).lineLimit(2)
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.horizontal, 6).padding(.vertical, 7)
              .contentShape(Rectangle())
              .accessibilityElement(children: .combine)
            }
            .buttonStyle(.plain)
            .listRowSeparator(.hidden)
          }
        }
      case .matches:
        if conversations.isEmpty {
          searchStatus("没有匹配的会话或消息")
        }
      case .unavailable:
        searchStatus("本地搜不到消息")
      }
    } else {
      searchStatus("正在搜索…")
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
  @AppStorage("readerColor") private var readerColorName = "default"
  let store: SessionStore

  init(threadID: UUID, store: SessionStore) {
    self.store = store
    _threads = Query(filter: #Predicate<ChatThread> { $0.id == threadID })
  }

  var body: some View {
    Group {
      if let thread = threads.first {
        ConversationView(thread: thread, store: store, readerColor: AvatarColor(rawValue: readerColorName))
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
private struct BotRow: View {
  let bot: Agent
  let thread: ChatThread
  let store: SessionStore
  let isMainBot: Bool
  let isPinned: Bool
  let isManuallyUnread: Bool
  var body: some View {
    RosterRow(
      title: bot.name,
      preview: thread.preview,
      activity: store.activity(for: thread),
      isMainBot: isMainBot,
      isPinned: isPinned,
      hasUnreadReply: isManuallyUnread || store.hasUnreadReply(in: thread),
      hasUnreadTask: thread.hasUnreadTaskUpdate == true,
      hasFailure: thread.hasUnreadTaskFailure == true,
      mark: { AvatarView(style: bot.avatarStyle, size: 28) }
    )
  }
}

private struct ThreadRow: View {
  let thread: ChatThread
  let store: SessionStore
  let isPinned: Bool
  let isManuallyUnread: Bool
  var body: some View {
    RosterRow(
      title: thread.title,
      preview: thread.preview,
      activity: store.activity(for: thread),
      isPinned: isPinned,
      hasUnreadReply: isManuallyUnread || store.hasUnreadReply(in: thread),
      hasUnreadTask: thread.hasUnreadTaskUpdate == true,
      hasFailure: thread.hasUnreadTaskFailure == true,
      mark: {
        if thread.kind == .group {
          RoomMark(members: thread.members, size: 28)
        } else if let agent = thread.agent {
          AvatarView(style: agent.avatarStyle, size: 28)
        } else {
          Image(systemName: "bubble.left.fill").font(.system(size: 11.5))
            .foregroundStyle(Theme.Palette.textSecondary)
            .frame(width: 28, height: 28)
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
  let activity: LiveActivity?
  var isMainBot = false
  var isPinned = false
  var hasUnreadReply = false
  var hasUnreadTask = false
  var hasFailure = false
  @ViewBuilder let mark: () -> Mark

  var body: some View {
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
            .accessibilityLabel("Main Bot")
        }
      }
      // A name and its last line are two thoughts, not one paragraph: the gap
      // between them is what lets the eye stop at the name first.
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(title).font(Theme.Typography.byline)
            .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
          Spacer(minLength: 4)
          if isPinned {
            Image(systemName: "pin.fill")
              .font(Theme.Typography.micro)
              .foregroundStyle(Theme.Palette.textTertiary)
              .accessibilityLabel("已置顶")
          }
          if hasUnreadReply || hasUnreadTask || hasFailure {
            Circle()
              .fill(hasFailure ? Theme.Palette.danger : Theme.Palette.textPrimary)
              .frame(width: 7, height: 7)
              .accessibilityLabel(hasFailure ? "Background task failed"
                : hasUnreadReply ? "Unread activity" : "New task result")
          }
        }
        if let activity {
          LiveStatusLine(activity: activity)
        } else {
          Text(preview).font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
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
    .padding(.vertical, 7)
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
      Text("电脑").font(.title2)
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          if let agent = thread.agent, thread.kind == .direct {
            BotRuntimeOptions(agent: agent)
            Divider()
          } else if thread.kind == .group {
            TextField("群聊名称", text: $roomTitle)
          }
          TextField("工作目录", text: $thread.workingDirectory)
          TextField("CLI 路径（留空则自动）", text: $thread.binaryPath)
          if let agent = thread.agent, thread.kind == .direct {
            RuntimeSettingsView(
              agent: agent, override: thread.binaryPath, directory: thread.workingDirectory
            )
          }
        }
        .padding(1)
        .disabled(busy)
      }
      if busy {
        Text("这轮结束之后才能改。")
          .font(.caption).foregroundStyle(.secondary)
      }
      HStack {
        Spacer()
        Button("完成") {
          if thread.kind == .group && !busy && roomTitle != thread.title {
            store.rename(thread, to: roomTitle)
          }
          if store.save() { dismiss() }
        }
        .keyboardShortcut(.defaultAction)
      }
    }
    .padding(24).frame(width: 540, height: 490)
    .onDisappear { store.save() }
  }
}

private struct BotRuntimeOptions: View {
  @Bindable var agent: Agent
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      TextField("领域关键词（general 接收全部）", text: $agent.domain)
      Text("灵魂和记忆在右侧设置里。").font(.caption).foregroundStyle(.secondary)
      TextField("默认工作目录", text: $agent.defaultWorkdir)
      HStack(spacing: 8) {
        Text("主动开口").font(.system(size: 12)).foregroundStyle(.secondary)
        Picker("主动开口", selection: $agent.proactiveMinutes) {
          Text("从不").tag(0)
          Text("安静 15 分钟").tag(15)
          Text("安静 1 小时").tag(60)
          Text("安静 1 天").tag(1440)
        }
        .labelsHidden().fixedSize()
        Spacer()
      }
      Text(
        "默认关闭。打开后，对话安静够久，Bot 可以自己开口，但只在有话说的时候。主动发的消息会在对话里标出来。"
      )
      .font(.caption).foregroundStyle(.secondary)
    }
  }
}

/// CLI diagnostics live here. The everyday Harness and Model controls are in Computer.
private struct RuntimeSettingsView: View {
  let agent: Agent
  var override = ""
  let directory: String
  @State private var inspector = RuntimeInspector()
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(RuntimeCapabilities.verification(agent.runtime)).font(.caption)
      HStack {
        Text(inspector.status).font(.caption).foregroundStyle(.secondary)
        Spacer()
        if inspector.checking {
          Button("Cancel check") { inspector.cancel() }
        } else {
          Button("Refresh availability") {
            inspector.refresh(runtime: agent.runtime, override: override, directory: directory)
          }
        }
      }
      if let binary = inspector.binary {
        Text(binary).font(.caption.monospaced()).textSelection(.enabled)
      }
      Text(RuntimeCapabilities.controlReason(agent.runtime, available: inspector.binary != nil))
        .font(.caption).foregroundStyle(.secondary)
      if agent.runtime == .claude {
        if inspector.claude?.supportsAppendSystemPrompt == true {
          Text("Saved instructions append to Claude's default system prompt on each turn, including resume. Changing instructions starts a fresh CLI session with local conversation context.")
            .font(.caption).foregroundStyle(.secondary)
        } else {
          Text("Instruction support not confirmed. Refresh to check --append-system-prompt. Nonempty instructions block sending if the selected CLI does not advertise support.")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
    }
    .onChange(of: agent.runtime) { _, _ in inspector.reset() }
    .onChange(of: override) { _, _ in inspector.reset() }
    .onChange(of: directory) { _, _ in inspector.reset() }
    .onDisappear { inspector.cancel() }
  }
}
