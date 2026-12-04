import AppKit
import IoriCore
import SwiftUI

struct ConversationDetails: View {
  let thread: ChatThread
  let store: SessionStore
  @Binding var tab: Tab
  let close: () -> Void
  let jumpTo: (UUID) -> Void
  let editMembers: () -> Void
  let openArtifact: (ConversationArtifact) -> Void
  @State private var editingAvatar = false
  @State private var configuringComputer = false
  @State private var computerCheck: String?
  @State private var searchingLibrary = false
  @State private var libraryQuery = ""
  @State private var newestFirst = true
  @State private var libraryFilter = LibraryFilter.all
  @State private var favoritesOnly = false
  @State private var hoveredLibraryEntry: String?
  @State private var linksByMessage: [UUID: [ReplyMarkdown.LibraryLink]] = [:]
  @AppStorage("iori.library.favorites") private var libraryFavorites = Data()
  @State private var libraryError: String?
  @State private var revealMemory = false
  @FocusState private var librarySearchFocused: Bool

  enum Tab: String, CaseIterable {
    /// Grok: Activity / Library. Keep Chinese labels; settings stays Iori-side.
    case activity = "活动"
    case library = "资料库"
    case settings = "设置"
  }

  private var visibleTabs: [Tab] {
    thread.kind == .direct ? Tab.allCases : [.activity, .library]
  }

  private enum LibraryFilter: String, CaseIterable {
    /// Chip labels track Grok Library: All / Pages / Links / Files.
    /// Iori keeps 任务结果 + 媒体 as extra chips past that core set.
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
      case file(Attachment)
      case link(ReplyMarkdown.LibraryLinkGroup)
    }

    let id: String
    let messageID: UUID
    let title: String
    let date: Date
    let content: Content

    var opensSource: Bool {
      if case .result = content { return true }
      return false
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
    VStack(spacing: 14) {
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
        CircleGlyphButton(symbol: "xmark", label: "收起会话详情", action: close)
          .keyboardShortcut(.cancelAction)
          .background(Theme.Palette.surface, in: Circle())
          .overlay { Circle().strokeBorder(Theme.Palette.hairline).allowsHitTesting(false) }
      }
      .padding(.horizontal, 14).padding(.top, 8)

      VStack(spacing: 10) {
        if thread.kind == .direct, let agent = thread.agent {
          Button {
            editingAvatar.toggle()
          } label: {
            AvatarView(style: agent.avatarStyle, size: 64)
          }
          .buttonStyle(PressableButtonStyle())
          .accessibilityLabel("编辑 Bot 头像")
          .help("编辑 Bot 头像")
          .popover(isPresented: $editingAvatar, arrowEdge: .leading) {
            VStack(alignment: .leading, spacing: 14) {
              Text("Bot 头像").font(Theme.Typography.h3)
              BotAvatarPicker(bot: agent, store: store)
              if !agent.avatarShape.isEmpty || !agent.avatarColor.isEmpty {
                Button("恢复默认") {
                  agent.avatarShape = ""
                  agent.avatarColor = ""
                  store.save()
                }
                .buttonStyle(.borderless)
              }
            }
            .padding(16)
          }
          BotNameField(bot: agent, store: store)
            .textFieldStyle(.plain)
            .font(Theme.Typography.h2)
            .multilineTextAlignment(.center)
            .help("编辑 Bot 名称")
        } else {
          RoomMark(members: thread.members, size: 64)
          Text(thread.title).font(Theme.Typography.h2).lineLimit(1)
        }
      }
      .padding(.horizontal, 16)

      // Grok: centred pill tabs (Activity / Library), the active one on a grey plate.
      HStack(spacing: 4) {
        ForEach(visibleTabs, id: \.self) { tab in
          let on = self.tab == tab
          Button { self.tab = tab } label: {
            Text(tab.rawValue)
              .font(Theme.Typography.metaMedium)
              .foregroundStyle(on ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
              .padding(.horizontal, 12).padding(.vertical, 6)
              .background(on ? Theme.Palette.menuSelection : .clear, in: Capsule())
              .contentShape(Capsule())
          }
          .buttonStyle(PressableButtonStyle())
          .accessibilityAddTraits(on ? .isSelected : [])
        }
      }
      .frame(maxWidth: .infinity)
      if tab == .library { libraryFilters }
      if tab == .library && searchingLibrary {
        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass").font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textTertiary)
          TextField("搜索资料库", text: $libraryQuery)
            .textFieldStyle(.plain).font(Theme.Typography.meta)
            .focused($librarySearchFocused)
          if !libraryQuery.isEmpty {
            Button {
              libraryQuery = ""
            } label: {
              Image(systemName: "xmark.circle.fill").font(Theme.Typography.meta)
                .foregroundStyle(Theme.Palette.textTertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("清除搜索")
          }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(Theme.Palette.surfaceRaised, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.Palette.hairline, lineWidth: 1))
        .padding(.horizontal, 14)
      }

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          switch tab {
          case .activity: activity
          case .library: library
          case .settings: settings
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14).padding(.bottom, 16)
      }
      .frame(maxHeight: .infinity)
    }
    .background(Theme.Palette.canvas)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("会话详情")
    .task(id: computerKey) { checkComputer() }
    .sheet(isPresented: $configuringComputer, onDismiss: checkComputer) {
      ConversationAdvancedSettings(thread: thread, store: store)
    }
    .alert("无法保存文件", isPresented: Binding(get: { libraryError != nil },
      set: { if !$0 { libraryError = nil } })) {
      Button("好") { libraryError = nil }
    } message: { Text(libraryError ?? "") }
  }

  private var activity: some View {
    let workers = store.activeWorkers(in: thread)
    let working = store.isBusy(thread) || !workers.isEmpty
    // Grok Activity: Suggested (routines) → Computer → (Voice excluded).
    // Housekeeping stays Iori-side after Computer.
    return VStack(alignment: .leading, spacing: 12) {
      if thread.kind == .direct {
        RoutineSection(thread: thread, store: store, workers: workers, jumpTo: jumpTo)
      }
      sectionTitle("电脑")
      computerCard(working: working)
      workerRows(workers)
      if thread.kind == .direct, let agent = thread.agent {
        HousekeepingSection(agent: agent, thread: thread, store: store) {
          tab = .settings
          revealMemory = true
        }
      } else if thread.kind == .group {
        roomMembers
      }
    }
  }

  private struct ComputerKey: Hashable {
    let directory: String
    let binary: String
    let runtimes: [RuntimeKind]
  }

  private var computerKey: ComputerKey {
    let runtimes = thread.agent.map { [$0.runtime] }
      ?? thread.members.sorted { $0.position < $1.position }.compactMap { $0.agent?.runtime }
    return ComputerKey(directory: thread.workingDirectory, binary: thread.binaryPath, runtimes: runtimes)
  }

  private func checkComputer() {
    let key = computerKey
    var isDirectory: ObjCBool = false
    if !key.directory.hasPrefix("/")
      || !FileManager.default.fileExists(atPath: key.directory, isDirectory: &isDirectory)
      || !isDirectory.boolValue
    {
      computerCheck = "工作目录不可用"
    } else if key.runtimes.isEmpty {
      computerCheck = "没有可用成员"
    } else if Set(key.runtimes).contains(where: { RuntimeDiscovery.find($0, override: key.binary) == nil }) {
      computerCheck = thread.kind == .group ? "成员缺少 CLI" : "找不到 CLI"
    } else if key.runtimes.contains(where: { !RuntimeCapabilities.isVerified($0) }) {
      computerCheck = "运行时尚未验证"
    } else {
      computerCheck = "就绪"
    }
  }

  private func computerStatus(working: Bool) -> String {
    thread.archived ? "已归档" : working ? "工作中" : computerCheck ?? "检查中"
  }

  private var roomMembers: some View {
    VStack(alignment: .leading, spacing: 8) {
      sectionTitle("成员")
      ForEach(thread.members.sorted { $0.position < $1.position }) { member in
        if let agent = member.agent {
          HStack(spacing: 8) {
            AvatarView(style: agent.avatarStyle, size: 24)
            Text(agent.name).lineLimit(1)
            Spacer(minLength: 0)
            Text(agent.runtime.rawValue).foregroundStyle(Theme.Palette.textSecondary)
          }
          .font(Theme.Typography.meta)
        }
      }
      Button("添加或管理成员", systemImage: "person.badge.plus", action: editMembers)
        .buttonStyle(QuietChipStyle())
        .disabled(store.isBusy(thread) || thread.archived)
    }
  }

  @ViewBuilder private var settings: some View {
    if let agent = thread.agent {
      let replying = store.isBusy(thread)
      let workers = store.activeWorkers(in: thread)
      let directory = WorkdirLabel.short(thread.workingDirectory)
      BotSettingsPane(agent: agent, thread: thread, store: store,
        harnessBlock: harnessBlock(replying: replying, workers: workers),
        computerValue: directory == "~" ? "主目录" : directory,
        revealMemory: $revealMemory) {
        configuringComputer = true
      }
    }
  }

  private func harnessBlock(replying: Bool, workers: [Message]) -> String? {
    if thread.archived { return "恢复会话后才能切换。" }
    if replying { return "等当前回复结束，或停止回复后再切换。" }
    guard let worker = workers.first else { return nil }
    if workers.count > 1 { return "还有 \(workers.count) 个后台任务，等任务结束或停止后再切换。" }
    let title = thread.savedTasks.first(where: { $0.id == worker.savedTaskID })?.name
      ?? String(store.originPrompt(for: worker, in: thread).prefix(32))
    return "「\(title)」还未结束。任务结束或停止后可以切换。"
  }

  @ViewBuilder private func workerRows(_ workers: [Message]) -> some View {
    if !workers.isEmpty {
      VStack(alignment: .leading, spacing: 9) {
        ForEach(workers, id: \.id) { worker in
          VStack(alignment: .leading, spacing: 4) {
            Text(store.originPrompt(for: worker, in: thread))
              .font(Theme.Typography.metaMedium)
              .lineLimit(2)
            HStack {
              Text(worker.run == nil ? "排队中" : store.activity(for: worker)?.stage.label ?? "进行中")
                .foregroundStyle(Theme.Palette.textSecondary)
              Spacer()
              if store.canStopWorker(worker) {
                Button("停止") { store.stopWorker(worker) }.buttonStyle(.borderless)
              }
            }
            .font(Theme.Typography.meta)
          }
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .gSurface(Theme.Metrics.radiusCard)
      .gHairlineBorder(Theme.Metrics.radiusCard)
    }
  }

  private func computerCard(working: Bool) -> some View {
    // Grok: title over status, a computer thumbnail on the trailing edge, no
    // button. Configuration lives in 设置 → 本会话工作目录与 CLI.
    Button {
      if thread.kind == .direct { tab = .settings } else { configuringComputer = true }
    } label: {
      HStack(spacing: 8) {
        VStack(alignment: .leading, spacing: 3) {
          Text("这台 Mac").font(Theme.Typography.metaMedium)
            .foregroundStyle(Theme.Palette.textPrimary)
          Text(computerStatus(working: working))
            .font(Theme.Typography.micro)
            .foregroundStyle(Theme.Palette.textSecondary)
            .lineLimit(1)
        }
        Spacer(minLength: 8)
        Image(systemName: working ? "bolt.fill" : "desktopcomputer")
          .font(.system(size: 15, weight: .medium))
          .foregroundStyle(Theme.Palette.textSecondary)
          .frame(width: 52, height: 36)
          .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
          .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
              .strokeBorder(Theme.Palette.hairline, lineWidth: 1))
      }
      .padding(10)
      .contentShape(RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard))
    }
    .buttonStyle(PressableButtonStyle())
    .help(thread.kind == .direct ? "在设置里改工作目录与 CLI" : "配置工作目录与 CLI")
    .accessibilityElement(children: .combine)
    .accessibilityLabel("这台 Mac")
    .accessibilityValue(computerStatus(working: working))
    .accessibilityHint(thread.kind == .direct ? "打开设置" : "打开配置")
  }

  private func sectionTitle(_ title: String) -> some View {
    Text(title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textSecondary)
      .accessibilityAddTraits(.isHeader)
  }

  private var libraryFilters: some View {
    // Grok: All / Pages / Links / Files chips (selected = ink plate), then a
    // sort control. Favorites stay a trailing star. The pane can be as narrow
    // as 212pt, so the chips wrap instead of scrolling out of sight.
    VStack(alignment: .leading, spacing: 8) {
      FlowLayout(spacing: 6) {
        ForEach(LibraryFilter.allCases, id: \.self) { filter in
          let on = libraryFilter == filter
          Button {
            libraryFilter = filter
          } label: {
            Text(filter.rawValue)
              .font(Theme.Typography.metaMedium)
              .foregroundStyle(on ? Theme.Palette.actionGlyph : Theme.Palette.textSecondary)
              .padding(.horizontal, 11).padding(.vertical, 6)
              .background(on ? Theme.Palette.actionFill : Theme.Palette.surfaceRaised, in: Capsule())
              .overlay(
                Capsule().strokeBorder(
                  on ? Color.clear : Theme.Palette.hairline, lineWidth: 1))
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
          Image(systemName: "arrow.up.arrow.down")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.Palette.textSecondary)
            .frame(width: 28, height: 28)
            .contentShape(Circle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("排序")
        .help(newestFirst ? "当前最新在前" : "当前最早在前")
        Button {
          favoritesOnly.toggle()
        } label: {
          Image(systemName: favoritesOnly ? "star.fill" : "star")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(favoritesOnly ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
            .frame(width: 28, height: 28)
            .background(favoritesOnly ? Theme.Palette.menuSelection.opacity(0.92) : .clear, in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("只看收藏")
        .accessibilityAddTraits(favoritesOnly ? .isSelected : [])
      }
      .padding(.leading, 2)
    }
    .padding(.horizontal, 14)
  }

  private var library: some View {
    let messages = thread.orderedMessages.filter { !$0.hidden && !$0.isInFlightWorker }
    let linkSources = libraryFilter.includesLinks
      ? messages.filter { !$0.isWorkerFailure && $0.run?.status != .running } : []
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
          if loadingLinks {
            ProgressView().controlSize(.small)
          } else {
            FeatureGlyph(symbol: favoritesOnly ? "star" : "tray.full.fill",
              color: .violet, size: 48)
          }
          Text(loadingLinks ? "正在整理链接…" : (
            query.isEmpty && libraryFilter == .all && !favoritesOnly
              ? "链接、媒体、会话文件和任务结果会出现在这里。"
              : "没有匹配的项目。"))
            .font(Theme.Typography.meta).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20).padding(.top, 26)
      }
      ForEach(order, id: \.self) { age in
        if let group = groups[age] {
          sectionTitle(age.rawValue)
          // Grok: one card per age group, rows split by hairlines.
          VStack(spacing: 0) {
            ForEach(Array(group.enumerated()), id: \.element.id) { index, entry in
              libraryRow(entry, isFavorite: entry.isFavorite(in: favorites))
              if index < group.count - 1 { Hairline().padding(.leading, 10) }
            }
          }
          .background(Theme.Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard, style: .continuous))
          .overlay(
            RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard, style: .continuous)
              .strokeBorder(Theme.Palette.hairline, lineWidth: 1))
        }
      }
    }
    .task(id: linkSources.map(\.id)) {
      await indexLibraryLinks(linkSources)
    }
  }

  private func groupedLinks(from messages: [Message]) -> [ReplyMarkdown.LibraryLinkGroup] {
    ReplyMarkdown.groupedLibraryLinks(messages.flatMap { message in
      (linksByMessage[message.id] ?? []).map { link in
        .init(messageID: message.id, date: message.createdAt, link: link)
      }
    })
  }

  private func libraryEntries(_ messages: [Message], linkGroups: [ReplyMarkdown.LibraryLinkGroup],
    favorites: Set<String>) -> [LibraryEntry] {
    let query = libraryQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    func matches(_ text: String) -> Bool { query.isEmpty || text.localizedCaseInsensitiveContains(query) }
    let delivered = Set(messages.filter { $0.kind == .workerResult }.compactMap {
      $0.workerTaskID ?? $0.replyToID
    })
    let taskNames: [UUID: String] = libraryFilter == .all || libraryFilter == .results
      ? Dictionary(thread.savedTasks.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
      : [:]
    var entries = messages.flatMap { message -> [LibraryEntry] in
      var entries: [LibraryEntry] = []
      func add(_ id: String, title: String, content: LibraryEntry.Content) {
        guard (!favoritesOnly || favorites.contains(id)), matches(title) else { return }
        entries.append(.init(id: id, messageID: message.id, title: title,
          date: message.createdAt, content: content))
      }
      if libraryFilter == .all || libraryFilter == .results {
        if message.kind == .workerResult
          || (message.isWorkerTask && message.run?.status == .completed && !delivered.contains(message.id))
        {
          let resultID = message.kind == .workerResult
            ? (message.workerTaskID ?? message.replyToID ?? message.id) : message.id
          add("result:\(resultID)", title: resultTitle(message, taskNames: taskNames), content: .result)
        }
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

  @MainActor private func indexLibraryLinks(_ messages: [Message]) async {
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
    HStack(spacing: 8) {
      Button {
        switch entry.content {
        case .artifact(let artifact): openArtifact(artifact)
        case .result: jumpTo(entry.messageID)
        case .file(let file): NSWorkspace.shared.open(file.url)
        case .link(let group): NSWorkspace.shared.open(group.latest.link.url)
        }
      } label: {
        HStack(spacing: 8) {
          // Grok: a small monochrome glyph, not a coloured plate.
          libraryGlyph(entry)
          VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
              Text(entry.title)
                .font(Theme.Typography.metaMedium)
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineLimit(1).truncationMode(.tail)
              if case .link = entry.content {
                Image(systemName: "arrow.up.right.square").font(Theme.Typography.micro)
                  .foregroundStyle(Theme.Palette.textSecondary).accessibilityHidden(true)
              }
            }
            if case .link(let group) = entry.content {
              let host = group.latest.link.url.host() ?? ""
              let source = group.sources.count > 1 ? "\(group.sources.count) 条来源" : ""
              let subtitle = [host == entry.title ? "" : host, source].filter { !$0.isEmpty }
                .joined(separator: " · ")
              if !subtitle.isEmpty {
                Text(subtitle).font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textSecondary)
                  .lineLimit(1).truncationMode(.tail)
              }
            }
          }
          Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(libraryOpenLabel(entry))
      .accessibilityHint(libraryOpenLabel(entry))
      // Grok: the row is glyph + title; its actions only show under the pointer.
      // At the pane's narrowest the title needs the whole row, so hidden actions
      // take no width. Shown, they sit tight so the title keeps one line.
      if hoveredLibraryEntry == entry.id || isFavorite {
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
              Image(systemName: "ellipsis")
                .font(Theme.Typography.metaMedium)
                .foregroundStyle(Theme.Palette.textSecondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("\(entry.title)的更多操作")
          }
        }
        .fixedSize()
      }
    }
    .padding(.horizontal, 10).padding(.vertical, 8)
    .contentShape(Rectangle())
    .onHover { hoveredLibraryEntry = $0 ? entry.id : (hoveredLibraryEntry == entry.id ? nil : hoveredLibraryEntry) }
  }

  private func libraryGlyph(_ entry: LibraryEntry) -> some View {
    let symbol: String
    switch entry.content {
    case .artifact(let artifact): symbol = artifact.kind.symbol
    case .result: symbol = "checkmark.seal"
    case .file(let file):
      if file.isImage { symbol = "photo" }
      else if file.mimeType.hasPrefix("audio/") { symbol = "waveform" }
      else if file.mimeType.hasPrefix("video/") { symbol = "film" }
      else if file.mimeType == "application/pdf" { symbol = "doc.richtext" }
      else { symbol = "doc" }
    case .link: symbol = "globe"
    }
    return Image(systemName: symbol)
      .font(.system(size: 13, weight: .medium))
      .foregroundStyle(Theme.Palette.textTertiary)
      .frame(width: 18)
      .accessibilityHidden(true)
  }

  private func libraryOpenLabel(_ entry: LibraryEntry) -> String {
    switch entry.content {
    case .link: "在浏览器中打开"
    case .file: "打开文件"
    case .artifact: "预览交付物"
    case .result: "在聊天中查看"
    }
  }

  @ViewBuilder private func librarySourceAction(_ entry: LibraryEntry) -> some View {
    if case .link(let group) = entry.content, group.sources.count > 1 {
      Menu {
        ForEach(Array(group.sources.enumerated()), id: \.element.messageID) { index, source in
          let timestamp = source.date.formatted(.dateTime.month().day().hour().minute().second())
          Button("\(index + 1). \(timestamp) · \(source.link.title)") { jumpTo(source.messageID) }
        }
      } label: {
        Image(systemName: "text.bubble")
          .font(Theme.Typography.metaMedium)
          .foregroundStyle(Theme.Palette.textSecondary)
          .frame(width: 20, height: 20)
          .contentShape(Rectangle())
      }
      .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .accessibilityLabel("查看 \(group.sources.count) 条聊天来源")
      .help("选择原消息")
    } else if !entry.opensSource {
      libraryAction("返回原消息", symbol: "text.bubble") { jumpTo(entry.messageID) }
    }
  }

  private func libraryAction(_ label: String, symbol: String,
    action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(Theme.Typography.metaMedium)
        .foregroundStyle(Theme.Palette.textSecondary)
        .frame(width: 20, height: 20)
        .contentShape(Rectangle())
    }
    .buttonStyle(PressableButtonStyle())
    .accessibilityLabel(label)
    .help(label)
  }

  private func saveCopy(of file: Attachment) {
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

  private func resultTitle(_ result: Message, taskNames: [UUID: String]) -> String {
    let worker = result.workerTask
    if let taskID = result.savedTaskID ?? worker?.savedTaskID,
      let name = taskNames[taskID], !name.isEmpty { return name }
    let excerpt = ReplyMarkdown.preview(result.displayReplyText, limit: 72)
    if !excerpt.isEmpty { return excerpt }
    let fallback = ReplyMarkdown.preview(worker?.dispatchedTask ?? "", limit: 72)
    return fallback.isEmpty ? "任务结果" : fallback
  }
}

extension RuntimeKind {
  static let chooserOrder: [Self] = [.pi, .claude, .codex, .agy]

  var chooserLabel: String {
    switch self {
    case .pi: "Pi"
    case .claude: "Claude Code"
    case .codex: "Codex"
    case .agy: "agy · 未验证"
    }
  }
}

struct HarnessModelChooser: View {
  let agent: Agent
  let thread: ChatThread
  let store: SessionStore
  @State private var harness: RuntimeKind
  @State private var search = ""
  @State private var inspector = RuntimeInspector()
  @FocusState private var searchFocused: Bool

  init(agent: Agent, thread: ChatThread, store: SessionStore) {
    self.agent = agent
    self.thread = thread
    self.store = store
    _harness = State(initialValue: agent.runtime)
  }

  private var selection: HarnessModelSelection { agent.modelSelection(for: harness) }
  private var choices: [RuntimeModel] { inspector.modelChoices }
  private var efforts: [String] {
    if selection.model.isEmpty { return inspector.claude?.efforts ?? [] }
    return choices.first { $0.id == selection.model }?.efforts ?? []
  }
  private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    HStack(alignment: .top, spacing: 0) {
      VStack(alignment: .leading, spacing: 5) {
        Text("运行时").font(Theme.Typography.metaMedium)
          .foregroundStyle(Theme.Palette.textSecondary)
          .padding(.horizontal, 8).padding(.bottom, 3)
        ForEach(RuntimeKind.chooserOrder, id: \.self) { option in
          Button {
            guard option != harness else { return }
            search = ""
            harness = option
            refresh()
          } label: {
            HStack(spacing: 4) {
              Text(option.chooserLabel).lineLimit(1)
                .foregroundStyle(Theme.Palette.textPrimary)
              Spacer(minLength: 0)
              if agent.runtime == option {
                Image(systemName: "checkmark").font(Theme.Typography.micro)
                  .foregroundStyle(Theme.Palette.textSecondary)
              }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(option == harness ? Theme.Palette.selection : .clear,
              in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityAddTraits(option == harness ? .isSelected : [])
        }
      }
      .frame(width: 130)
      .padding(9)
      Hairline(vertical: true)
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 7) {
          Image(systemName: "magnifyingglass")
            .foregroundStyle(Theme.Palette.textTertiary)
          TextField("搜索模型", text: $search)
            .textFieldStyle(.plain)
            .font(Theme.Typography.meta)
            .focused($searchFocused)
          if inspector.checking {
            ProgressView().controlSize(.small).accessibilityLabel("正在读取模型")
          } else {
            Button("刷新模型列表", systemImage: "arrow.clockwise", action: refresh)
              .labelStyle(.iconOnly).buttonStyle(.plain)
              .foregroundStyle(Theme.Palette.textSecondary)
              .help("刷新模型列表")
          }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(Theme.Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.Palette.hairline, lineWidth: 1))
        catalog
        if !efforts.isEmpty && harness == agent.runtime {
          Hairline()
          Picker("推理强度", selection: Binding(
            get: { efforts.contains(selection.effort) ? selection.effort : "" },
            set: { save(model: selection.model, effort: $0) }
          )) {
            Text("CLI 默认").tag("")
            ForEach(efforts, id: \.self) { effort in
              Text(effortLabel(effort)).tag(effort)
            }
          }
          .pickerStyle(.menu)
          .padding(.horizontal, 6)
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    .font(Theme.Typography.meta)
    .frame(width: 490, height: 334)
    .background(Theme.Palette.canvas)
    .clipShape(RoundedRectangle(cornerRadius: Theme.Metrics.radiusCard))
    .gHairlineBorder(Theme.Metrics.radiusCard)
    .onAppear { refresh(); searchFocused = true }
    .onDisappear { inspector.cancel() }
  }

  private var catalog: some View {
    let filtered = choices.filter {
      query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query)
    }
    return ScrollView {
      LazyVStack(alignment: .leading, spacing: 2) {
        if query.isEmpty {
          modelRow("CLI 默认", id: "", efforts: inspector.claude?.efforts ?? [])
          if !selection.model.isEmpty && !choices.contains(where: { $0.id == selection.model }) {
            Text("已保存：\(selection.model)")
              .font(Theme.Typography.meta)
              .foregroundStyle(Theme.Palette.textSecondary)
              .padding(7)
          }
        }
        ForEach(filtered) { model in
          modelRow(model.name, id: model.id, efforts: model.efforts)
        }
        if filtered.isEmpty {
          Text(catalogMessage)
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
            .padding(7)
        }
      }
    }
  }

  private var catalogMessage: String {
    if inspector.checking { return "正在从本机读取模型…" }
    if inspector.binary == nil { return "未找到 CLI。可在「电脑」设置中指定路径。" }
    if harness == .agy { return "此运行时不提供模型选择。" }
    if choices.isEmpty { return "未读到模型列表。可使用 CLI 默认模型，或刷新重试。" }
    return "没有匹配的模型。"
  }

  private func effortLabel(_ effort: String) -> String {
    switch effort {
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

  private func modelRow(_ name: String, id: String, efforts: [String]) -> some View {
    let selected = harness == agent.runtime && selection.model == id
    return Button {
      save(model: id, effort: id == selection.model && efforts.contains(selection.effort) ? selection.effort : "")
    } label: {
      HStack {
        Text(name).lineLimit(1).truncationMode(.middle)
        Spacer()
        if selected { Image(systemName: "checkmark").font(Theme.Typography.micro) }
      }
      .padding(.horizontal, 7).padding(.vertical, 6)
      .background(selected ? Theme.Palette.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(inspector.binary == nil)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func refresh() {
    inspector.refresh(runtime: harness, override: thread.binaryPath(for: harness), directory: thread.workingDirectory)
  }

  private func save(model: String, effort: String) {
    guard inspector.binary != nil else { return }
    store.selectHarness(harness, model: .init(model: model, effort: effort), in: thread)
  }
}

struct BotNameField: View {
  let bot: Agent
  let store: SessionStore
  @State private var draft: String
  @FocusState private var focused: Bool

  init(bot: Agent, store: SessionStore) {
    self.bot = bot
    self.store = store
    _draft = State(initialValue: bot.name)
  }

  var body: some View {
    TextField("Bot 名称", text: $draft)
      .accessibilityLabel("Bot 名称")
      .focused($focused)
      .onSubmit { commit(); focused = false }
      .onChange(of: focused) { wasFocused, isFocused in
        if wasFocused && !isFocused { commit() }
      }
      .onChange(of: bot.name) { _, name in
        if !focused { draft = name }
      }
      .onDisappear { commit() }
  }

  private func commit() {
    if draft != bot.name { store.renameBot(bot, to: draft) }
    draft = bot.name
  }
}

/// Left-to-right chips that move to the next line once the row is full.
private struct FlowLayout: Layout {
  var spacing: CGFloat = 6

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? .infinity
    var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
    for subview in subviews {
      let size = subview.sizeThatFits(.unspecified)
      if x > 0, x + spacing + size.width > width {
        y += rowHeight + spacing
        x = 0
        rowHeight = 0
      }
      x += (x > 0 ? spacing : 0) + size.width
      rowHeight = max(rowHeight, size.height)
    }
    return CGSize(width: proposal.width ?? x, height: y + rowHeight)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
    for subview in subviews {
      let size = subview.sizeThatFits(.unspecified)
      if x > 0, x + spacing + size.width > bounds.width {
        y += rowHeight + spacing
        x = 0
        rowHeight = 0
      }
      if x > 0 { x += spacing }
      subview.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), anchor: .topLeading, proposal: .unspecified)
      x += size.width
      rowHeight = max(rowHeight, size.height)
    }
  }
}
