import AppKit
import LokiCore
import SwiftUI

struct ConversationLibraryPane: View {
  let threadID: UUID
  let store: SessionStore
  let jumpTo: (UUID) -> Void
  let openArtifact: (ConversationArtifact) -> Void

  var body: some View {
    ConversationDetails(
      threadID: threadID, store: store, tab: .constant(.library),
      close: {}, jumpTo: jumpTo, editMembers: {}, openArtifact: openArtifact, embedded: true)
  }
}

struct ConversationSettingsPane: View {
  let threadID: UUID
  let store: SessionStore
  let editMembers: () -> Void
  let jumpTo: (UUID) -> Void

  var body: some View {
    ConversationDetails(
      threadID: threadID, store: store, tab: .constant(.activity),
      close: {}, jumpTo: jumpTo, editMembers: editMembers, openArtifact: { _ in }, embedded: true)
  }
}

struct ConversationDetails: View {
  let threadID: UUID
  let store: SessionStore
  private var workspace: WorkspaceClient { store.workspaceClient }
  private var thread: WorkspaceThread {
    workspace.conversation(threadID)?.thread ?? workspace.thread(threadID) ?? WorkspaceThread(
      id: threadID, title: "", kind: .direct, createdAt: .now, updatedAt: .now, archived: true,
      hasUnreadTaskUpdate: nil, hasUnreadTaskFailure: nil, firstUnreadReplySequence: nil,
      savedTasks: [], members: [], draft: "", workingDirectory: "", binaryPath: "", agentID: nil,
      preview: "", harnessBinaries: [:], messageCount: 0)
  }
  private var bot: WorkspaceAgent? { workspace.bot(of: thread) }
  private var messages: [WorkspaceMessage] { workspace.messages(in: threadID) }
  @Binding var tab: Tab
  let close: () -> Void
  let jumpTo: (UUID) -> Void
  let editMembers: () -> Void
  let openArtifact: (ConversationArtifact) -> Void
  var embedded = false
  @State private var editingAvatar = false
  @State private var configuringComputer = false
  @State private var computerCheck = ComputerStatus.checking
  @Namespace private var tabSelection
  @State private var searchingLibrary = false
  @State private var libraryQuery = ""
  @State private var newestFirst = true
  @State private var libraryFilter = LibraryFilter.all
  @State private var favoritesOnly = false
  @State private var linksByMessage: [UUID: [ReplyMarkdown.LibraryLink]] = [:]
  @AppStorage("iori.library.favorites") private var libraryFavorites = Data()
  @State private var libraryError: String?
  @FocusState private var librarySearchFocused: Bool

  enum Tab: String, CaseIterable {
    case activity = "活动"
    case library = "资料库"
  }

  private enum LibraryFilter: String, CaseIterable {
    case all = "全部"
    case artifacts = "网页"
    case links = "链接"
    case files = "文件"
    case media = "媒体"
    case results = "任务结果"

    var includesLinks: Bool { self == .all || self == .links }
  }

  private struct LibraryEntry: Identifiable {
    enum Content {
      case artifact(ConversationArtifact)
      case result
      case file(WorkspaceAttachment)
      case link(ReplyMarkdown.LibraryLinkGroup)
    }

    let id: String
    let messageID: UUID
    let title: String
    let date: Date
    let content: Content

    var openLabel: String {
      switch content {
      case .link: "在浏览器中打开"
      case .file: "打开文件"
      case .artifact: "预览交付物"
      case .result: "在聊天中查看"
      }
    }

    func isFavorite(in keys: Set<String>) -> Bool {
      if keys.contains(id) { return true }
      if case .link(let group) = content {
        return !keys.isDisjoint(with: group.legacyFavoriteIDs)
      }
      return false
    }
  }

  private enum LibraryAge: String, CaseIterable {
    case today = "今天"
    case yesterday = "昨天"
    case recent = "最近 7 天"
    case older = "更早"

    init(date: Date, now: Date, calendar: Calendar = .current) {
      let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
        to: calendar.startOfDay(for: now)).day ?? 0
      switch days {
      case ...0: self = .today
      case 1: self = .yesterday
      case 2...6: self = .recent
      default: self = .older
      }
    }
  }

  var body: some View {
    VStack(spacing: embedded ? 8 : 14) {
      if !embedded {
        HStack {
          if tab == .library {
            CircleGlyphButton(symbol: "magnifyingglass", label: "搜索资料库") {
              searchingLibrary.toggle()
              if searchingLibrary {
                librarySearchFocused = true
              } else {
                libraryQuery = ""
              }
            }
          }
          Spacer()
          CloseCircleButton(label: "收起会话详情", action: close)
        }
        .padding(.horizontal, 14).padding(.top, 8)
      }

      if !embedded {
        identityHeader
        HStack(spacing: 4) {
          ForEach(Tab.allCases, id: \.self) { tab in
            let on = self.tab == tab
            Button { self.tab = tab } label: {
              Text(tab.rawValue).font(Theme.Typography.metaMedium)
                .foregroundStyle(on ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background {
                  if on {
                    Capsule().fill(Theme.Palette.surfaceRaised)
                      .shadow(color: Theme.Palette.composerShadow, radius: 3, y: 1)
                      .matchedGeometryEffect(id: "selectedTab", in: tabSelection)
                  }
                }
                .contentShape(Capsule())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityAddTraits(on ? .isSelected : [])
          }
        }
        .padding(3)
        .background(Theme.Palette.surface, in: Capsule()).gHairlineBorder(999)
        .gAnimation(Theme.Motion.snappy, value: tab)
        .frame(maxWidth: .infinity)
      }
      if tab == .library {
        if embedded {
          HStack(spacing: 6) {
            SearchField(spacing: 6) {
              TextField("搜索资料库", text: $libraryQuery).font(Theme.Typography.meta)
                .focused($librarySearchFocused)
              if !libraryQuery.isEmpty {
                Button("清除搜索", systemImage: "xmark.circle.fill") { libraryQuery = "" }
                  .labelStyle(.iconOnly).buttonStyle(.plain).font(Theme.Typography.meta)
                  .foregroundStyle(Theme.Palette.textTertiary)
              }
            }
            .padding(.horizontal, 10).frame(height: 30)
            .background(Theme.Palette.surfaceRaised, in: Capsule())
            .gHairlineBorder(999)
          }
          .padding(.horizontal, 12).padding(.top, 8)
        }
        libraryFilters
      }
      if !embedded && tab == .library && searchingLibrary {
        SearchField(spacing: 6) {
          TextField("搜索资料库", text: $libraryQuery).font(Theme.Typography.meta)
            .focused($librarySearchFocused)
          if !libraryQuery.isEmpty {
            Button("清除搜索", systemImage: "xmark.circle.fill") { libraryQuery = "" }
              .labelStyle(.iconOnly).buttonStyle(.plain).font(Theme.Typography.meta)
              .foregroundStyle(Theme.Palette.textTertiary)
          }
        }
        .padding(.horizontal, 10).frame(height: 32)
        .background(Theme.Palette.surfaceRaised, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.Palette.hairline, lineWidth: 1)).padding(.horizontal, 14)
      }

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          switch tab {
          case .activity:
            if embedded {
              identityHeader
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
            }
            activity
          case .library: library
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, embedded ? 12 : 14).padding(.bottom, 16)
      }
      .frame(maxHeight: .infinity)
    }
    .background(embedded ? Color.clear : Theme.Palette.inspector)
    .accessibilityElement(children: .contain).accessibilityLabel("会话详情")
    .task(id: computerKey) { checkComputer() }
    .sheet(isPresented: $configuringComputer, onDismiss: checkComputer) {
      ConversationAdvancedSettings(thread: thread, store: store)
    }
    .alert("无法保存文件", isPresented: Binding(get: { libraryError != nil },
      set: { if !$0 { libraryError = nil } })) {
      Button("好") { libraryError = nil }
    } message: { Text(libraryError ?? "") }
  }

  private var identityHeader: some View {
    VStack(spacing: 10) {
      if thread.kind == .direct, let agent = bot {
        Button {
          editingAvatar.toggle()
        } label: {
          EditableBotAvatar(style: agent.avatarStyle)
        }
        .buttonStyle(PressableButtonStyle()).accessibilityLabel("编辑 Bot 头像").help("编辑 Bot 头像")
        .popover(isPresented: $editingAvatar, arrowEdge: .leading) {
          VStack(alignment: .leading, spacing: 14) {
            Text("Bot 头像").font(Theme.Typography.h3)
            BotAvatarPicker(bot: agent, store: store)
            if !agent.avatarShape.isEmpty || !agent.avatarColor.isEmpty {
              Button("恢复默认") {
                _ = workspace.apply(.updateBot(
                  agentID: agent.id, settings: .init(avatarShape: "", avatarColor: "")))
              }
              .buttonStyle(.borderless)
            }
          }
          .padding(16)
        }
        BotNameField(bot: agent, store: store).textFieldStyle(.plain).font(Theme.Typography.h2)
          .multilineTextAlignment(.center).help("编辑 Bot 名称")
      } else {
        RoomMark(members: thread.members, agents: workspace.catalog.agents, size: 64)
        Text(thread.title).font(Theme.Typography.h2).lineLimit(1)
      }
    }
    .padding(.horizontal, 16)
  }

  private var activity: some View {
    let workerIDs = Set(store.workspaceActiveWorkerIDs(in: threadID))
    let workers = messages.filter { workerIDs.contains($0.id) }
    let working = store.workspaceIsBusy(threadID) || !workers.isEmpty
    return VStack(alignment: .leading, spacing: 12) {
      if thread.kind == .direct {
        RoutineSection(threadID: threadID, store: store, workers: workers, jumpTo: jumpTo)
      }
      sectionTitle("电脑")
      computerCard(working: working)
      workerRows(workers)
      if thread.kind == .group { roomMembers }
      else { settings }
    }
  }

  private struct ComputerKey: Hashable {
    let directory: String
    let binary: String
    let runtimes: [RuntimeKind]
  }

  private var computerKey: ComputerKey {
    let runtimes = bot.map { [$0.runtime] }
      ?? thread.members.sorted { $0.position < $1.position }.compactMap { member in
        member.agentID.flatMap { workspace.agent($0)?.runtime }
      }
    return ComputerKey(directory: thread.workingDirectory, binary: thread.binaryPath, runtimes: runtimes)
  }

  private enum ComputerStatus: String {
    case checking = "检查中"
    case ready = "就绪"
    case working = "工作中"
    case archived = "已归档"
    case missingDirectory = "工作目录不可用"
    case missingMembers = "没有可用成员"
    case missingMemberCLI = "成员缺少 CLI"
    case missingCLI = "找不到 CLI"
    case unverified = "运行时尚未验证"

    var color: Color {
      switch self {
      case .ready: Theme.Palette.success
      case .working, .checking, .unverified: Theme.Palette.warning
      case .missingDirectory, .missingMembers, .missingMemberCLI, .missingCLI: Theme.Palette.danger
      case .archived: Theme.Palette.textTertiary
      }
    }
  }

  private func checkComputer() {
    let key = computerKey
    var isDirectory: ObjCBool = false
    if !key.directory.hasPrefix("/")
      || !FileManager.default.fileExists(atPath: key.directory, isDirectory: &isDirectory)
      || !isDirectory.boolValue
    {
      computerCheck = .missingDirectory
    } else if key.runtimes.isEmpty {
      computerCheck = .missingMembers
    } else if Set(key.runtimes).contains(where: { RuntimeDiscovery.find($0, override: key.binary) == nil }) {
      computerCheck = thread.kind == .group ? .missingMemberCLI : .missingCLI
    } else if key.runtimes.contains(where: { !RuntimeCapabilities.isVerified($0) }) {
      computerCheck = .unverified
    } else {
      computerCheck = .ready
    }
  }

  private var roomMembers: some View {
    VStack(alignment: .leading, spacing: 8) {
      sectionTitle("成员")
      ForEach(thread.members.sorted { $0.position < $1.position }) { member in
        if let agent = member.agentID.flatMap(workspace.agent) {
          HStack(spacing: 8) {
            AvatarView(style: agent.avatarStyle, size: 24)
            Text(agent.name).lineLimit(1)
            Spacer(minLength: 0)
            Text(agent.runtime.rawValue).foregroundStyle(Theme.Palette.textSecondary)
          }
          .font(Theme.Typography.meta)
        }
      }
      Button("添加或管理成员", systemImage: "person.badge.plus", action: editMembers).buttonStyle(QuietChipStyle())
        .disabled(store.workspaceIsBusy(threadID) || thread.archived)
    }
  }

  @ViewBuilder private var settings: some View {
    if let agent = bot {
      sectionTitle("这个 Bot")
      BotSettingsPane(agentID: agent.id, threadID: threadID, store: store,
        harnessBlock: harnessSwitchBlock(threadID, store: store))
    }
  }

  @ViewBuilder private func workerRows(_ workers: [WorkspaceMessage]) -> some View {
    if !workers.isEmpty {
      VStack(alignment: .leading, spacing: 9) {
        ForEach(workers, id: \.id) { worker in
          VStack(alignment: .leading, spacing: 4) {
            Text(store.workspaceOriginPrompt(for: worker.id, in: threadID)).font(Theme.Typography.metaMedium).lineLimit(2)
            HStack {
              Text(worker.run == nil ? "排队中" : store.workspaceActivity(forMessage: worker.id)?.stage.label ?? "进行中")
                .foregroundStyle(Theme.Palette.textSecondary)
              Spacer()
              if store.workspaceCanStopWorker(worker.id) {
                Button("停止") { _ = workspace.apply(.stopWorker(messageID: worker.id)) }.buttonStyle(.borderless)
              }
            }
            .font(Theme.Typography.meta)
          }
        }
      }
      .insetCard()
    }
  }

  private func computerCard(working: Bool) -> some View {
    let status = thread.archived ? ComputerStatus.archived : working ? .working : computerCheck
    return Button { configuringComputer = true } label: {
      HStack(spacing: 8) {
        VStack(alignment: .leading, spacing: 3) {
          Text("这台 Mac").font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textPrimary)
          HStack(spacing: 5) {
            Circle().fill(status.color).frame(width: 5, height: 5).accessibilityHidden(true)
            Text(status.rawValue).font(Theme.Typography.micro)
              .foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
          }
        }
        Spacer(minLength: 8)
        Image(systemName: working ? "bolt.fill" : "desktopcomputer")
          .font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.Palette.textSecondary)
          .frame(width: 52, height: 36)
          .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
          .gHairlineBorder(8)
      }
      .insetCard()
    }
    .buttonStyle(QuietHoverStyle(radius: Theme.Metrics.radiusCard)).help("配置工作目录与 CLI")
    .accessibilityElement(children: .combine).accessibilityLabel("这台 Mac")
    .accessibilityValue(status.rawValue)
    .accessibilityHint("打开配置")
  }

  private func sectionTitle(_ title: String) -> some View {
    Text(title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textSecondary)
      .accessibilityAddTraits(.isHeader)
  }

  private var libraryFilters: some View {
    VStack(alignment: .leading, spacing: 8) {
      FlowLayout(spacing: 6) {
        ForEach(LibraryFilter.allCases, id: \.self) { filter in
          let on = libraryFilter == filter
          Button {
            libraryFilter = filter
          } label: {
            Text(filter.rawValue).font(Theme.Typography.metaMedium)
              .foregroundStyle(on ? Theme.Palette.actionGlyph : Theme.Palette.textSecondary)
              .padding(.horizontal, 11).padding(.vertical, 6)
              .background(on ? Theme.Palette.actionFill : Theme.Palette.surfaceRaised, in: Capsule())
              .gHairlineBorder(999, color: on ? .clear : Theme.Palette.hairline)
              .contentShape(Capsule())
          }
          .buttonStyle(PressableButtonStyle())
          .accessibilityAddTraits(on ? .isSelected : [])
        }
      }
      HStack(spacing: 4) {
        Menu {
          Picker("排序", selection: $newestFirst) {
            Text("最新在前").tag(true)
            Text("最早在前").tag(false)
          }
        } label: {
          Image(systemName: "arrow.up.arrow.down").font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.Palette.textSecondary).frame(width: 28, height: 28)
            .contentShape(Circle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("排序")
        .help(newestFirst ? "当前最新在前" : "当前最早在前")
        Button {
          favoritesOnly.toggle()
        } label: {
          Image(systemName: favoritesOnly ? "star.fill" : "star").font(.system(size: 12, weight: .medium))
            .foregroundStyle(favoritesOnly ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
            .frame(width: 28, height: 28)
            .background(favoritesOnly ? Theme.Palette.menuSelection.opacity(0.92) : .clear, in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle()).accessibilityLabel("只看收藏")
        .accessibilityAddTraits(favoritesOnly ? .isSelected : [])
      }
      .padding(.leading, 2)
    }
    .padding(.horizontal, 14)
  }

  private var library: some View {
    let messages = self.messages.sorted { $0.sequence < $1.sequence }
      .filter { !$0.hidden && !$0.isInFlightWorker }
    let linkSources = libraryFilter.includesLinks
      ? messages.filter { $0.run?.status != .running } : []
    let loadingLinks = linkSources.contains { linksByMessage[$0.id] == nil }
    let favorites = favoriteKeys
    let entries = libraryEntries(messages, linkGroups: groupedLinks(from: linkSources),
      favorites: favorites)
    let query = libraryQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let now = Date.now
    let groups = Dictionary(grouping: newestFirst ? Array(entries.reversed()) : entries) {
      LibraryAge(date: $0.date, now: now)
    }
    let order = newestFirst ? LibraryAge.allCases : Array(LibraryAge.allCases.reversed())
    return LazyVStack(alignment: .leading, spacing: 10) {
      if entries.isEmpty {
        VStack(spacing: 10) {
          if loadingLinks { ProgressView().controlSize(.small) }
          else { FeatureGlyph(symbol: favoritesOnly ? "star" : "tray.full.fill", color: .violet, size: 48) }
          Text(loadingLinks ? "正在整理链接…" : (
            query.isEmpty && libraryFilter == .all && !favoritesOnly
              ? "链接、媒体、会话文件和任务结果会出现在这里。"
              : "没有匹配的项目。"))
            .font(Theme.Typography.meta).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.horizontal, 20).padding(.top, 26)
      }
      ForEach(order, id: \.self) { age in
        if let group = groups[age] {
          sectionTitle(age.rawValue)
          VStack(spacing: 0) {
            ForEach(group.enumerated(), id: \.element.id) { index, entry in
              libraryRow(entry, isFavorite: entry.isFavorite(in: favorites))
              if index < group.count - 1 { Hairline().padding(.leading, 10) }
            }
          }
          .background(Theme.Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard, style: .continuous))
          .gHairlineBorder(Theme.Metrics.radiusCard)
        }
      }
    }
    .task(id: linkSources.map(\.id)) { await indexLibraryLinks(linkSources) }
  }

  private func groupedLinks(from messages: [WorkspaceMessage]) -> [ReplyMarkdown.LibraryLinkGroup] {
    ReplyMarkdown.groupedLibraryLinks(messages.flatMap { message in
      (linksByMessage[message.id] ?? []).map { link in
        .init(messageID: message.id, date: message.createdAt, link: link)
      }
    })
  }

  private func libraryEntries(_ messages: [WorkspaceMessage], linkGroups: [ReplyMarkdown.LibraryLinkGroup],
    favorites: Set<String>) -> [LibraryEntry] {
    let query = libraryQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let matches: (String) -> Bool = { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
    let onlyFavorites = favoritesOnly
    let taskNames: [UUID: String] = libraryFilter == .all || libraryFilter == .results
      ? Dictionary(thread.savedTasks.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
      : [:]
    var entries = messages.flatMap { message -> [LibraryEntry] in
      var entries: [LibraryEntry] = []
      func add(_ id: String, title: String, content: LibraryEntry.Content) {
        guard (!onlyFavorites || favorites.contains(id)), matches(title) else { return }
        entries.append(.init(id: id, messageID: message.id, title: title,
          date: message.createdAt, content: content))
      }
      if (libraryFilter == .all || libraryFilter == .results),
        message.isWorkerTask, message.run?.status == .completed
      {
        add("result:\(message.id)", title: resultTitle(message, taskNames: taskNames), content: .result)
      }
      if libraryFilter == .all || libraryFilter == .artifacts {
        for artifact in message.artifacts {
          add("artifact:\(artifact.id)", title: artifact.title, content: .artifact(artifact))
        }
      }
      if libraryFilter == .all || libraryFilter == .files || libraryFilter == .media {
        for file in message.orderedAttachments {
          let isMedia = file.isImage || file.mimeType.hasPrefix("video/") || file.mimeType.hasPrefix("audio/")
          if libraryFilter == .all || (libraryFilter == .media) == isMedia {
            add("file:\(file.id)", title: file.filename, content: .file(file))
          }
        }
      }
      return entries
    }
    for group in linkGroups {
      let entry = LibraryEntry(id: group.favoriteID(in: thread.id), messageID: group.latest.messageID,
        title: group.title, date: group.latest.date, content: .link(group))
      guard (!favoritesOnly || entry.isFavorite(in: favorites)),
        group.variants.contains(where: { matches($0.title) || matches($0.url.absoluteString) })
      else { continue }
      entries.append(entry)
    }
    return entries.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date < $1.date }
  }

  @MainActor private func indexLibraryLinks(_ messages: [WorkspaceMessage]) async {
    let snapshots = messages.filter { linksByMessage[$0.id] == nil }.map {
      (id: $0.id, text: $0.displayReplyText, markdown: $0.role == .assistant)
    }
    guard !snapshots.isEmpty else { return }
    let scan = Task.detached(priority: .utility) {
      var indexed: [UUID: [ReplyMarkdown.LibraryLink]] = [:]
      for message in snapshots {
        guard !Task.isCancelled else { break }
        indexed[message.id] = ReplyMarkdown.libraryLinks(in: message.text, markdown: message.markdown)
      }
      return indexed
    }
    let indexed = await withTaskCancellationHandler {
      await scan.value
    } onCancel: {
      scan.cancel()
    }
    guard !Task.isCancelled else { return }
    linksByMessage.merge(indexed) { _, recent in recent }
    var keys = favoriteKeys
    if keys.contains(where: { $0.hasPrefix("link:") }) {
      let original = keys
      for group in groupedLinks(from: messages) { group.migrateFavorites(&keys, in: thread.id) }
      if keys != original { saveFavoriteKeys(keys) }
    }
  }

  private var favoriteKeys: Set<String> {
    Set((try? JSONDecoder().decode([String].self, from: libraryFavorites)) ?? [])
  }

  private func toggleFavorite(_ entry: LibraryEntry) {
    var keys = favoriteKeys
    if case .link(let group) = entry.content { group.migrateFavorites(&keys, in: thread.id) }
    if keys.remove(entry.id) == nil { keys.insert(entry.id) }
    saveFavoriteKeys(keys)
  }

  private func saveFavoriteKeys(_ keys: Set<String>) {
    if let data = try? JSONEncoder().encode(keys.sorted()) { libraryFavorites = data }
  }

  private func libraryRow(_ entry: LibraryEntry, isFavorite: Bool) -> some View {
    HoveredLibraryRow { hovering in
      Button {
        switch entry.content {
        case .artifact(let artifact): openArtifact(artifact)
        case .result: jumpTo(entry.messageID)
        case .file(let file): NSWorkspace.shared.open(file.url)
        case .link(let group): NSWorkspace.shared.open(group.latest.link.url)
        }
      } label: {
        HStack(spacing: 8) {
          libraryGlyph(entry)
          VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
              Text(entry.title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textPrimary)
              if case .link = entry.content {
                Image(systemName: "arrow.up.right.square").font(Theme.Typography.micro)
                  .foregroundStyle(Theme.Palette.textSecondary).accessibilityHidden(true)
              }
            }
            if case .link(let group) = entry.content {
              let host = group.latest.link.url.host() ?? ""
              let subtitle = [host == entry.title ? "" : host,
                group.sources.count > 1 ? "\(group.sources.count) 条来源" : ""]
                .filter { !$0.isEmpty }.joined(separator: " · ")
              if !subtitle.isEmpty {
                Text(subtitle).font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textSecondary)
              }
            }
          }.lineLimit(1)
          Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
      }
      .buttonStyle(.plain).help(entry.openLabel)
      .accessibilityHint(entry.openLabel)
      if hovering || isFavorite {
        HStack(spacing: 2) {
          libraryAction(isFavorite ? "取消收藏" : "收藏", symbol: isFavorite ? "star.fill" : "star") {
            toggleFavorite(entry)
          }
          librarySourceAction(entry)
          if case .file(let file) = entry.content {
            Menu {
              Button("在 Finder 中显示", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([file.url])
              }
              Button("另存为…", systemImage: "arrow.down.to.line") { saveCopy(of: file) }
            } label: {
              libraryActionGlyph("ellipsis")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("\(entry.title)的更多操作")
          }
        }
        .fixedSize()
      }
    }
  }

  private struct HoveredLibraryRow<Content: View>: View {
    @State private var hovered = false
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
      HStack(spacing: 8) { content(hovered) }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(hovered ? Theme.Palette.rowHover : .clear,
          in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusRow, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovered)
    }
  }

  @ViewBuilder private func libraryGlyph(_ entry: LibraryEntry) -> some View {
    switch entry.content {
    case .artifact(let artifact):
      FeatureGlyph(symbol: artifact.kind.symbol, color: artifact.kind.iconColor)
    case .result:
      FeatureGlyph(symbol: "checkmark.seal.fill", color: .moss)
    case .link:
      FeatureGlyph(symbol: "globe", color: .teal)
    case .file(let file):
      if let source = thumbnailSource(file) {
        AttachmentThumbnail(id: file.id, source: source, size: 28, radius: 7) { file.fileGlyph() }
          .accessibilityHidden(true)
      } else {
        file.fileGlyph()
      }
    }
  }

  private func thumbnailSource(_ file: WorkspaceAttachment) -> AttachmentThumbnailCache.Source? {
    if file.isImage { return .file(file.url) }
    if file.mimeType.hasPrefix("video/") { return .video(file.url) }
    if file.mimeType.hasPrefix("audio/") { return .audio(file.url) }
    return nil
  }

  @ViewBuilder private func librarySourceAction(_ entry: LibraryEntry) -> some View {
    if case .link(let group) = entry.content, group.sources.count > 1 {
      Menu {
        ForEach(group.sources.enumerated(), id: \.element.messageID) { index, source in
          let timestamp = source.date.formatted(.dateTime.month().day().hour().minute().second())
          Button("\(index + 1). \(timestamp) · \(source.link.title)") { jumpTo(source.messageID) }
        }
      } label: {
        libraryActionGlyph("text.bubble")
      }
      .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .accessibilityLabel("查看 \(group.sources.count) 条聊天来源").help("选择原消息")
    } else if case .result = entry.content {
      EmptyView()
    } else {
      libraryAction("返回原消息", symbol: "text.bubble") { jumpTo(entry.messageID) }
    }
  }

  private func libraryActionGlyph(_ symbol: String) -> some View {
    Image(systemName: symbol).font(Theme.Typography.metaMedium)
      .foregroundStyle(Theme.Palette.textSecondary).frame(width: 20, height: 20).contentShape(Rectangle())
  }

  private func libraryAction(_ label: String, symbol: String, action: @escaping () -> Void) -> some View {
    Button(action: action) { libraryActionGlyph(symbol) }
      .buttonStyle(PressableButtonStyle()).accessibilityLabel(label).help(label)
  }

  private func saveCopy(of file: WorkspaceAttachment) {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = file.filename
    guard panel.runModal() == .OK, let destination = panel.url else { return }
    if destination.standardizedFileURL == file.url.standardizedFileURL { return }
    do {
      try Data(contentsOf: file.url, options: .mappedIfSafe).write(to: destination, options: .atomic)
    } catch {
      libraryError = error.localizedDescription
    }
  }

  private func resultTitle(_ result: WorkspaceMessage, taskNames: [UUID: String]) -> String {
    if let taskID = result.savedTaskID,
      let name = taskNames[taskID], !name.isEmpty { return name }
    let excerpt = ReplyMarkdown.preview(result.displayReplyText, limit: 72)
    if !excerpt.isEmpty { return excerpt }
    let fallback = ReplyMarkdown.preview(result.dispatchedTask ?? "", limit: 72)
    return fallback.isEmpty ? "任务结果" : fallback
  }
}

private struct EditableBotAvatar: View {
  let style: AvatarStyle
  @State private var hovered = false

  var body: some View {
    AvatarView(style: style, size: 64)
      .overlay(alignment: .bottomTrailing) {
        if hovered {
          Image(systemName: "pencil").font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Theme.Palette.textPrimary)
            .frame(width: 21, height: 21).glassEffect(.regular, in: .circle)
            .offset(x: 2, y: 2).transition(.opacity)
            .allowsHitTesting(false).accessibilityHidden(true)
        }
      }
      .onHover { hovered = $0 }
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovered)
  }
}

extension RuntimeKind {
  static let chooserOrder: [Self] = [.pi, .claude, .codex, .agy]

  var chooserLabel: String {
    switch self {
    case .pi: "Pi"
    case .claude: "Claude Code"
    case .codex: "Codex"
    case .opencode: "OpenCode"
    case .agy: "agy · 未验证"
    }
  }
}

private struct HarnessIcon: View {
  let runtime: RuntimeKind
  var body: some View {
    Group {
      switch runtime {
      case .pi: Text("π").fontWeight(.semibold)
      case .claude: Image(systemName: "sun.max")
      case .codex: Image(systemName: "terminal")
      case .opencode: Image(systemName: "square.dashed")
      case .agy: Image(systemName: "sparkles")
      }
    }.accessibilityHidden(true)
  }
}

private func effortLabel(_ effort: String) -> String {
  switch effort {
  case "": "CLI 默认"
  case "off": "关闭"
  case "minimal": "最低"
  case "low": "低"
  case "medium": "中"
  case "high": "高"
  case "xhigh": "超高"
  case "max": "最高"
  case "ultra": "极限"
  default: effort
  }
}

private struct PickerModelName {
  let title: String
  let alias: String?

  init(_ name: String, id: String, runtime: RuntimeKind) {
    guard runtime == .claude, ClaudeCapabilities.fallbackModels.contains(id),
      name.caseInsensitiveCompare(id) != .orderedSame else {
      title = name
      alias = nil
      return
    }
    let suffix = " (\(id.capitalized))"
    title = name.lowercased().hasSuffix(suffix.lowercased()) ? String(name.dropLast(suffix.count)) : name
    alias = id.capitalized
  }

  var compact: String { alias.map { $0 + " · " + title } ?? title }
}

struct HarnessPickerButton: View {
  let agent: WorkspaceAgent
  let thread: WorkspaceThread
  let store: SessionStore
  var settings = false
  var compact = false
  @State private var open = false
  @State private var inspector = RuntimeInspector()

  private var label: String {
    let model = agent.model.isEmpty ? inspector.configuredDefault
      : inspector.modelChoices.first { $0.id == agent.model }
    let name = model.map { PickerModelName($0.name, id: $0.id, runtime: agent.runtime).compact }
      ?? (agent.model.isEmpty ? "CLI 默认" : agent.model)
    return agent.effort.isEmpty ? name : name + " · " + effortLabel(agent.effort)
  }

  var body: some View {
    let block = harnessSwitchBlock(thread.id, store: store)
    let source = agent.model.isEmpty ? "跟随 CLI 默认" : agent.model
    let details = "\(agent.runtime.chooserLabel) · \(label)（\(source)）"
    Button { open = true } label: {
      HStack(spacing: 6) {
        if settings {
          Text("模型与运行时").foregroundStyle(.primary).fixedSize()
          Spacer(minLength: 4)
        }
        HarnessIcon(runtime: agent.runtime).font(.system(size: 15))
        if !compact { Text(label).lineLimit(1).truncationMode(.tail) }
        Image(systemName: "chevron.down").font(.system(size: 9, weight: .medium))
      }
      .font(Theme.Typography.meta).foregroundStyle(.secondary)
      .padding(.horizontal, 8)
      .frame(maxWidth: settings ? .infinity : compact ? nil : 190, minHeight: settings ? 36 : 30,
        alignment: settings ? .leading : .trailing)
      .contentShape(Rectangle())
    }
    .buttonStyle(QuietHoverStyle(radius: 8)).disabled(block != nil)
    .help(block.map { details + "\n" + $0 } ?? details).accessibilityLabel("模型与运行时").accessibilityValue(details)
    .popover(isPresented: $open, arrowEdge: settings ? .leading : .top) {
      HarnessModelChooser(agentID: agent.id, threadID: thread.id, store: store, inspector: inspector)
    }
    .task(id: [agent.runtime.rawValue, thread.binaryPath, thread.workingDirectory]) {
      inspector.reset()
      // Browsing past conversations shouldn't launch a process for each one.
      try? await Task.sleep(for: .milliseconds(300))
      guard !Task.isCancelled, !open else { return }
      inspector.refresh(runtime: agent.runtime, override: thread.binaryPath, directory: thread.workingDirectory, force: false)
    }
    .onDisappear { inspector.cancel() }
  }
}

private struct ModelKey: Hashable, Codable {
  let runtime: RuntimeKind
  let id: String
}

private struct HarnessModelChooser: View {
  let agentID: UUID
  let threadID: UUID
  let store: SessionStore
  @Environment(\.dismiss) private var dismiss
  @AppStorage("loki.modelFavorites") private var saved = Data()
  @State private var provider: RuntimeKind?
  @State private var search = ""
  @State private var inspectors: [RuntimeKind: RuntimeInspector]
  @State private var focus: ModelKey?
  @State private var failure: String?
  @FocusState private var searchFocused: Bool

  private var workspace: WorkspaceClient { store.workspaceClient }
  private var agent: WorkspaceAgent {
    workspace.agent(agentID) ?? WorkspaceAgent(
      id: agentID, name: "", model: "", effort: "", about: "", domain: "", defaultWorkdir: "",
      runtime: .claude, avatarShape: "", avatarColor: "", botThreadID: nil, proactiveMinutes: 0,
      enabled: false, permissionMode: "", harnessModels: [:])
  }
  private var thread: WorkspaceThread {
    workspace.thread(threadID) ?? WorkspaceThread(
      id: threadID, title: "", kind: .direct, createdAt: .now, updatedAt: .now, archived: true,
      hasUnreadTaskUpdate: nil, hasUnreadTaskFailure: nil, firstUnreadReplySequence: nil,
      savedTasks: [], members: [], draft: "", workingDirectory: "", binaryPath: "", agentID: agentID,
      preview: "", harnessBinaries: [:], messageCount: 0)
  }

  init(agentID: UUID, threadID: UUID, store: SessionStore, inspector: RuntimeInspector) {
    self.agentID = agentID
    self.threadID = threadID
    self.store = store
    let runtime = store.workspaceClient.agent(agentID)?.runtime ?? .claude
    _provider = State(initialValue: runtime)
    _inspectors = State(initialValue: [runtime: inspector])
  }

  private var favorites: [ModelKey] { (try? JSONDecoder().decode([ModelKey].self, from: saved)) ?? [] }
  private var active: ModelKey { ModelKey(runtime: agent.runtime, id: agent.model) }
  private var filter: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var providers: [RuntimeKind] {
    if let provider { return [provider] }
    return RuntimeKind.chooserOrder.filter { runtime in favorites.contains { $0.runtime == runtime } }
  }
  private var checking: Bool { providers.contains { inspectors[$0]?.checking == true } }

  private struct Row: Identifiable {
    let id: ModelKey
    let name: PickerModelName
    let efforts: [String]
    let available: Bool
    var help: String { id.runtime.chooserLabel + " · " + (id.id.isEmpty ? name.title : id.id) }
  }

  private var rows: [Row] {
    var catalog: [ModelKey: RuntimeModel] = [:]
    var keys = provider == nil ? favorites : []
    for runtime in providers {
      let inspector = inspectors[runtime]
      let cli = ModelKey(runtime: runtime, id: "")
      catalog[cli] = inspector?.configuredDefault
      if provider != nil { keys.append(cli) }
      for model in inspector?.modelChoices ?? [] where !model.id.isEmpty {
        let key = ModelKey(runtime: runtime, id: model.id)
        if provider != nil && catalog[key] == nil { keys.append(key) }
        catalog[key] = model
      }
      let savedModel = agent.modelSelection(for: runtime).model
      let key = ModelKey(runtime: runtime, id: savedModel)
      if provider != nil && !savedModel.isEmpty && catalog[key] == nil { keys.insert(key, at: 1) }
    }
    let query = filter
    return keys.compactMap { key in
      let inspector = inspectors[key.runtime]
      let model = catalog[key]
      let name = key.id.isEmpty ? "CLI 默认" + (model.map { " · " + $0.name } ?? "") : model?.name ?? key.id
      let item = Row(id: key, name: PickerModelName(name, id: key.id, runtime: key.runtime),
        efforts: model?.efforts ?? (key.id.isEmpty ? inspector?.claude?.efforts ?? [] : []),
        available: inspector?.binary != nil && inspector?.checking == false && (key.id.isEmpty || model != nil))
      return query.isEmpty || name.localizedCaseInsensitiveContains(query)
        || item.help.localizedCaseInsensitiveContains(query) ? item : nil
    }
  }

  private func highlightedRow(in list: [Row]) -> Row? {
    list.first { $0.id == focus } ?? list.first { $0.id == active } ?? list.first
  }

  var body: some View {
    let list = rows
    let current = highlightedRow(in: list)
    let showsEfforts = !checking && list.contains { !$0.efforts.isEmpty }
    HStack(spacing: 0) {
      VStack(spacing: 4) {
        railButton(nil)
        ForEach(RuntimeKind.chooserOrder, id: \.self) { railButton($0) }
        Spacer()
      }.padding(.vertical, 6).frame(width: 48).background(Color.primary.opacity(0.025))
      divider
      VStack(spacing: 0) {
        SearchField(spacing: 7) {
          TextField("搜索模型", text: $search).focused($searchFocused)
            // The field editor may keep the submit handler from before keyboard navigation.
            .onSubmit { if let target = highlightedRow(in: rows) { commit(target) } }
            .onKeyPress(.downArrow) { move(1) }
            .onKeyPress(.upArrow) { move(-1) }
            .onKeyPress(.leftArrow) { changeProvider(-1) }
            .onKeyPress(.rightArrow) { changeProvider(1) }
          if checking {
            ProgressView().controlSize(.small).frame(width: 18, height: 18).accessibilityLabel("正在读取模型")
          } else {
            Button("刷新模型列表", systemImage: "arrow.clockwise") { refresh(force: true) }
              .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
              .frame(width: 18, height: 18).help("刷新模型列表")
          }
        }.padding(.horizontal, 12).frame(width: 461, height: 38)
        Hairline()
        HStack(alignment: .top, spacing: 0) {
          VStack(spacing: 0) {
            heading(provider?.chooserLabel ?? "收藏")
            ScrollViewReader { proxy in
              ScrollView {
                LazyVStack(spacing: 0) {
                  ForEach(list) { item in modelRow(item, highlighted: current?.id == item.id) }
                  if let notice = notice(list) {
                    Text(notice).font(.system(size: 12)).foregroundStyle(.secondary)
                      .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                  }
                }.padding(.horizontal, 6)
              }
              .onChange(of: current?.id, initial: true) { _, id in
                if let id { proxy.scrollTo(id) }
              }
            }
            if let reason = harnessSwitchBlock(threadID, store: store) ?? failure {
              Text(reason).font(.system(size: 12)).foregroundStyle(.secondary).padding(8)
            }
          }.frame(width: showsEfforts ? 310 : 461)
          if showsEfforts, let current {
            divider
            effortColumn(current)
          }
        }
      }.frame(width: 461)
    }
    .font(.system(size: 13)).frame(width: 510, height: 346)
    .onAppear { refresh() }
    .onChange(of: search) { _, _ in focus = nil }
    .onExitCommand { dismiss() }
    .onDisappear {
      for (runtime, inspector) in inspectors where runtime != agent.runtime { inspector.cancel() }
    }
  }

  private var divider: some View { Rectangle().fill(Theme.Palette.hairline).frame(width: 1) }
  private func heading(_ title: String) -> some View {
    Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 13).frame(height: 30)
  }
  private func notice(_ list: [Row]) -> String? {
    if provider == nil && favorites.isEmpty { return "点击模型旁的星标即可收藏。" }
    if checking { return nil }
    if let provider, let inspector = inspectors[provider] {
      if inspector.binary == nil { return "未找到 CLI。可在「电脑」设置中指定路径。" }
      if provider == .agy { return "此运行时不提供模型选择。" }
      if inspector.modelChoices.isEmpty { return "未读到模型列表。可使用 CLI 默认模型，或刷新重试。" }
    }
    return list.isEmpty ? "没有匹配的模型。" : nil
  }

  private func railButton(_ option: RuntimeKind?) -> some View {
    let title = option?.chooserLabel ?? "收藏"
    return Button {
      provider = option
      search = ""
      refresh()
    } label: {
      Group {
        if let option { HarnessIcon(runtime: option) } else { Image(systemName: "star") }
      }.font(.system(size: 15)).frame(width: 36, height: 32)
        .overlay(alignment: .trailing) {
          if option == agent.runtime { Circle().frame(width: 4, height: 4).padding(.trailing, 3) }
        }
        .background(Color.primary.opacity(option == provider ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 8))
    }.buttonStyle(QuietHoverStyle(radius: 8, fill: .primary.opacity(0.05)))
      .help(title).accessibilityLabel(title).accessibilityAddTraits(option == provider ? .isSelected : [])
  }

  private func modelRow(_ item: Row, highlighted: Bool) -> some View {
    let starred = favorites.contains(item.id)
    let selected = active == item.id
    return HStack(spacing: 0) {
      Button { commit(item) } label: {
        HStack(spacing: 6) {
          if provider == nil { HarnessIcon(runtime: item.id.runtime) }
          Text(item.name.title).lineLimit(1).truncationMode(.tail)
          Spacer(minLength: 2)
          if let alias = item.name.alias {
            Text(alias).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
          }
          if !item.available && inspectors[item.id.runtime]?.checking != true { Text("不可用").font(.system(size: 11)).foregroundStyle(.secondary) }
          if selected { Image(systemName: "checkmark").font(.system(size: 11, weight: .medium)) }
        }.padding(.leading, 8).frame(height: 32).contentShape(Rectangle())
      }.buttonStyle(.plain).disabled(!item.available)
        .help(item.help).accessibilityLabel(item.help).accessibilityAddTraits(selected ? .isSelected : [])
      Button {
        var keys = favorites.filter { $0 != item.id }
        if !starred { keys.append(item.id) }
        if let data = try? JSONEncoder().encode(keys) { saved = data }
      } label: {
        Image(systemName: starred ? "star.fill" : "star").font(.system(size: 11))
          .foregroundStyle(starred ? .primary : .tertiary).frame(width: 28, height: 32).contentShape(Rectangle())
      }.buttonStyle(.plain).help(starred ? "取消收藏" : "收藏")
        .accessibilityLabel((starred ? "取消收藏 " : "收藏 ") + item.help)
    }.background(Color.primary.opacity(highlighted ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 6))
      .onHover { if $0 { focus = item.id } }
  }

  private func effortColumn(_ item: Row) -> some View {
    let selection = agent.modelSelection(for: item.id.runtime)
    return VStack(spacing: 0) {
      heading("推理强度")
      if item.efforts.isEmpty {
        Text("此模型不支持调整").font(.system(size: 12)).foregroundStyle(.secondary)
      }
      ScrollView {
        VStack(spacing: 0) {
          ForEach(item.efforts.isEmpty ? [] : [""] + item.efforts, id: \.self) { effort in
            let chosen = selection.model == item.id.id && selection.effort == effort
            Button { commit(item, effort: effort) } label: {
              HStack {
                Text(effortLabel(effort))
                Spacer()
                if chosen { Image(systemName: "checkmark").font(.system(size: 11)) }
              }.padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle())
            }.buttonStyle(QuietHoverStyle()).accessibilityAddTraits(chosen ? .isSelected : [])
          }
        }.padding(.horizontal, 6)
      }
    }.frame(width: 150).background(Color.primary.opacity(0.025))
  }

  private func move(_ delta: Int) -> KeyPress.Result {
    let list = rows
    let current = highlightedRow(in: list)
    let options = list.filter(\.available)
    guard !options.isEmpty else { return .handled }
    let index = options.firstIndex { $0.id == current?.id } ?? (delta > 0 ? -1 : 0)
    focus = options[(index + delta + options.count) % options.count].id
    return .handled
  }

  private func changeProvider(_ delta: Int) -> KeyPress.Result {
    guard search.isEmpty else { return .ignored }
    let options: [RuntimeKind?] = [nil] + RuntimeKind.chooserOrder
    let index = options.firstIndex(of: provider) ?? 0
    provider = options[(index + delta + options.count) % options.count]
    refresh()
    return .handled
  }

  private func refresh(force: Bool = false) {
    failure = nil
    focus = nil
    for runtime in providers {
      let inspector = inspectors[runtime] ?? RuntimeInspector()
      if !force && inspector.checking { continue }
      inspectors[runtime] = inspector
      inspector.refresh(
        runtime: runtime, override: thread.binaryPath(for: runtime, agentRuntime: agent.runtime),
        directory: thread.workingDirectory, force: force)
    }
    searchFocused = true
  }

  private func commit(_ item: Row, effort: String? = nil) {
    guard item.available, harnessSwitchBlock(threadID, store: store) == nil else { return }
    let previous = agent.modelSelection(for: item.id.runtime)
    let retained = previous.model == item.id.id && item.efforts.contains(previous.effort) ? previous.effort : ""
    let result = workspace.apply(.selectHarness(
      threadID: threadID, runtime: item.id.runtime, model: item.id.id, effort: effort ?? retained))
    if result.succeeded {
      dismiss()
    } else { failure = result.errorMessage ?? store.errorMessage ?? "未能切换，请重试。" }
  }
}

struct BotNameField: View {
  let bot: WorkspaceAgent
  let store: SessionStore
  @State private var draft: String
  @State private var hovered = false
  @FocusState private var focused: Bool

  init(bot: WorkspaceAgent, store: SessionStore) {
    self.bot = bot
    self.store = store
    _draft = State(initialValue: bot.name)
  }

  var body: some View {
    TextField("Bot 名称", text: $draft).accessibilityLabel("Bot 名称")
      .focused($focused)
      .padding(.horizontal, 8).padding(.vertical, 4)
      .background(hovered || focused ? Theme.Palette.rowHover : .clear,
        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
      .onHover { hovered = $0 }
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovered || focused)
      .onSubmit { commit(); focused = false }
      .onChange(of: focused) { wasFocused, isFocused in
        if wasFocused && !isFocused { commit() }
      }
      .onChange(of: bot.name) { _, name in
        if !focused { draft = name }
      }
      .onDisappear { commit() }
  }

  private var liveName: String { store.workspaceClient.agent(bot.id)?.name ?? bot.name }

  private func commit() {
    if draft != liveName {
      _ = store.workspaceClient.apply(.renameBot(agentID: bot.id, name: draft))
    }
    draft = liveName
  }
}

private struct FlowLayout: Layout {
  var spacing: CGFloat = 6

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    arrange(subviews, width: proposal.width, origin: nil)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    _ = arrange(subviews, width: bounds.width, origin: bounds.origin)
  }

  private func arrange(_ subviews: Subviews, width: CGFloat?, origin: CGPoint?) -> CGSize {
    var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
    for subview in subviews {
      let size = subview.sizeThatFits(.unspecified)
      if x > 0, x + spacing + size.width > (width ?? .infinity) {
        y += rowHeight + spacing
        x = 0
        rowHeight = 0
      }
      if x > 0 { x += spacing }
      if let origin {
        subview.place(at: CGPoint(x: origin.x + x, y: origin.y + y), anchor: .topLeading, proposal: .unspecified)
      }
      x += size.width
      rowHeight = max(rowHeight, size.height)
    }
    return CGSize(width: width ?? x, height: y + rowHeight)
  }
}

@MainActor
func harnessSwitchBlock(_ threadID: UUID, store: SessionStore) -> String? {
  store.workspaceHarnessSwitchBlock(threadID)
}
