import AppKit
import IoriCore
import SwiftUI

struct ConversationDetails: View {
  let thread: ChatThread
  let store: SessionStore
  @Binding var tab: Tab
  let close: () -> Void
  let jumpTo: (UUID) -> Void
  let openArtifact: (ConversationArtifact) -> Void
  @State private var editingAvatar = false
  @State private var configuringComputer = false
  @State private var searchingLibrary = false
  @State private var libraryQuery = ""
  @State private var newestFirst = true
  @State private var libraryFilter = LibraryFilter.all
  @State private var libraryError: String?
  @FocusState private var librarySearchFocused: Bool

  enum Tab: String, CaseIterable {
    case activity = "活动"
    case library = "资料库"
  }

  private enum LibraryFilter: String, CaseIterable {
    case all = "全部"
    case artifacts = "网页与应用"
    case results = "任务结果"
    case files = "文件"
  }

  private struct LibraryEntry: Identifiable {
    enum Content {
      case artifact(ConversationArtifact)
      case result
      case file(Attachment)
    }

    let id: UUID
    let messageID: UUID
    let title: String
    let date: Date
    let content: Content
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

      HStack(spacing: 4) {
        ForEach(Tab.allCases, id: \.self) { tab in
          Button { self.tab = tab } label: {
            Text(tabTitle(tab)).font(Theme.Typography.metaMedium)
              .foregroundStyle(self.tab == tab ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
              .padding(.horizontal, 13).padding(.vertical, 6)
              .background(self.tab == tab ? Theme.Palette.surfaceRaised : .clear, in: Capsule())
              .contentShape(Capsule())
          }
          .buttonStyle(PressableButtonStyle())
          .accessibilityAddTraits(self.tab == tab ? .isSelected : [])
        }
      }
      .frame(maxWidth: .infinity)
      .overlay(alignment: .trailing) {
        if tab == .library {
          Menu {
            Picker("排序", selection: $newestFirst) {
              Text("最新在前").tag(true)
              Text("最早在前").tag(false)
            }
            Picker("显示", selection: $libraryFilter) {
              ForEach(LibraryFilter.allCases, id: \.self) { filter in
                Text(filter.rawValue).tag(filter)
              }
            }
          } label: {
            Image(systemName: "arrow.up.arrow.down").font(Theme.Typography.meta)
          }
          .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
          .accessibilityLabel("排序与筛选")
          .help("排序与筛选")
          .padding(.trailing, 15)
        }
      }
      if tab == .library && searchingLibrary {
        TextField("搜索资料库", text: $libraryQuery)
          .textFieldStyle(.roundedBorder)
          .focused($librarySearchFocused)
          .padding(.horizontal, 14)
      }

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          switch tab {
          case .activity: activity
          case .library: library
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
    .sheet(isPresented: $configuringComputer) {
      ConversationAdvancedSettings(thread: thread, store: store)
    }
    .alert("无法保存文件", isPresented: Binding(get: { libraryError != nil },
      set: { if !$0 { libraryError = nil } })) {
      Button("好") { libraryError = nil }
    } message: { Text(libraryError ?? "") }
  }

  private func tabTitle(_ tab: Tab) -> String {
    if tab == .activity, thread.kind == .direct { return "设置" }
    return tab.rawValue
  }

  private var activity: some View {
    let workers = store.activeWorkers(in: thread)
    let working = store.isBusy(thread) || !workers.isEmpty
    return VStack(alignment: .leading, spacing: 12) {
      if thread.kind == .direct, let agent = thread.agent {
        workerRows(workers)
        BotSettingsPane(agent: agent, thread: thread, store: store, working: working) {
          configuringComputer = true
        }
      } else {
        sectionTitle("电脑")
        computerCard(working: working)
        workerRows(workers)
      }
    }
  }

  @ViewBuilder private func workerRows(_ workers: [Message]) -> some View {
    ForEach(workers, id: \.id) { worker in
        VStack(alignment: .leading, spacing: 4) {
          Text(store.originPrompt(for: worker, in: thread)).lineLimit(2)
          HStack {
            Text(worker.run == nil ? "排队中" : "进行中").foregroundStyle(.secondary)
            Spacer()
            if store.canStopWorker(worker) {
              Button("停止") { store.stopWorker(worker) }.buttonStyle(.borderless)
            }
          }
          .font(Theme.Typography.meta)
        }
      }
  }

  private func computerCard(working: Bool) -> some View {
    VStack(spacing: 9) {
      Button {
        configuringComputer = true
      } label: {
        HStack(spacing: 8) {
          FeatureGlyph(symbol: working ? "bolt.fill" : "desktopcomputer")
          Text(WorkdirLabel.short(thread.workingDirectory))
            .font(Theme.Typography.metaMedium)
            .lineLimit(1)
            .truncationMode(.middle)
          Spacer()
          Text(working ? "工作中" : "就绪").font(Theme.Typography.meta).foregroundStyle(.secondary)
          Image(systemName: "chevron.right").font(Theme.Typography.micro)
            .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("电脑")
      .accessibilityValue(working ? "工作中" : "就绪")
      .help("工作目录和 CLI")
    }
    .padding(10)
    .gSurface(Theme.Metrics.radiusCard)
    .gHairlineBorder(Theme.Metrics.radiusCard)
  }

  private func sectionTitle(_ title: String) -> some View {
    Text(title).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textSecondary)
      .accessibilityAddTraits(.isHeader)
  }

  private var library: some View {
    let messages = thread.orderedMessages.filter { !$0.hidden && !$0.isInFlightWorker }
    let query = libraryQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    func matches(_ text: String) -> Bool { query.isEmpty || text.localizedCaseInsensitiveContains(query) }
    let delivered = Set(messages.filter { $0.kind == .workerResult }.compactMap {
      $0.workerTaskID ?? $0.replyToID
    })
    let entries = messages.flatMap { message -> [LibraryEntry] in
      var entries: [LibraryEntry] = []
      if libraryFilter == .all || libraryFilter == .results {
        if message.kind == .workerResult
          || (message.isWorkerTask && message.run?.status == .completed && !delivered.contains(message.id))
        {
          let title = resultTitle(message)
          if matches(title) {
            entries.append(.init(id: message.id, messageID: message.id, title: title,
              date: message.createdAt, content: .result))
          }
        }
      }
      if libraryFilter == .all || libraryFilter == .artifacts {
        entries += message.artifacts.filter { matches($0.title) }.map {
          .init(id: $0.id, messageID: message.id, title: $0.title,
            date: message.createdAt, content: .artifact($0))
        }
      }
      if libraryFilter == .all || libraryFilter == .files {
        entries += message.orderedAttachments.filter { matches($0.filename) }.map {
          .init(id: $0.id, messageID: message.id, title: $0.filename,
            date: message.createdAt, content: .file($0))
        }
      }
      return entries
    }
    let now = Date.now
    let groups = Dictionary(grouping: newestFirst ? Array(entries.reversed()) : entries) {
      LibraryAge(date: $0.date, now: now)
    }
    let order = newestFirst ? LibraryAge.allCases : Array(LibraryAge.allCases.reversed())
    return VStack(alignment: .leading, spacing: 10) {
      if entries.isEmpty {
        VStack(spacing: 10) {
          FeatureGlyph(symbol: "tray.full.fill", color: .violet, size: 48)
          Text(query.isEmpty && libraryFilter == .all
            ? "网页、应用、任务结果和会话文件会出现在这里。"
            : "没有匹配的项目。")
            .font(Theme.Typography.meta).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20).padding(.top, 26)
      }
      ForEach(order, id: \.self) { age in
        if let group = groups[age] {
          sectionTitle(age.rawValue)
          ForEach(group, content: libraryRow)
        }
      }
    }
  }

  private func libraryRow(_ entry: LibraryEntry) -> some View {
    HStack(spacing: 8) {
      Button {
        switch entry.content {
        case .artifact(let artifact): openArtifact(artifact)
        case .result: jumpTo(entry.messageID)
        case .file(let file): NSWorkspace.shared.open(file.url)
        }
      } label: {
        HStack(spacing: 8) {
          switch entry.content {
          case .artifact(let artifact):
            FeatureGlyph(symbol: artifact.kind.symbol, color: artifact.kind.iconColor)
          case .result:
            FeatureGlyph(symbol: "checkmark.seal.fill", color: .moss)
          case .file(let file):
            file.fileGlyph()
          }
          Text(entry.title).lineLimit(2).multilineTextAlignment(.leading)
          Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      Menu {
        Button("在聊天中查看", systemImage: "arrow.up.right") { jumpTo(entry.messageID) }
        if case .file(let file) = entry.content {
          Button("在 Finder 中显示", systemImage: "folder") {
            NSWorkspace.shared.activateFileViewerSelecting([file.url])
          }
          Button("另存为…", systemImage: "arrow.down.to.line") { saveCopy(of: file) }
        }
      } label: { Image(systemName: "ellipsis") }
      .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .accessibilityLabel("\(entry.title)的更多操作")
    }
    .padding(.vertical, 3)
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

  private func resultTitle(_ result: Message) -> String {
    result.workerTask?.dispatchedTask ?? ReplyMarkdown.preview(result.displayReplyText)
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
        Text("Harness").font(Theme.Typography.metaMedium).foregroundStyle(.secondary)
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
              Spacer(minLength: 0)
              if agent.runtime == option {
                Image(systemName: "checkmark").font(Theme.Typography.micro)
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
      Divider()
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 7) {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField("搜索模型", text: $search).textFieldStyle(.plain).focused($searchFocused)
          if inspector.checking {
            ProgressView().controlSize(.small).accessibilityLabel("正在读取模型")
          } else {
            Button("刷新模型列表", systemImage: "arrow.clockwise", action: refresh)
              .labelStyle(.iconOnly).buttonStyle(.plain).help("刷新模型列表")
          }
        }
        .padding(7)
        Hairline()
        catalog
        if !efforts.isEmpty && harness == agent.runtime {
          Hairline()
          Picker("推理强度", selection: Binding(
            get: { efforts.contains(selection.effort) ? selection.effort : "" },
            set: { save(model: selection.model, effort: $0) }
          )) {
            Text("默认").tag("")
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
          modelRow("默认", id: "", efforts: inspector.claude?.efforts ?? [])
          if !selection.model.isEmpty && !choices.contains(where: { $0.id == selection.model }) {
            Text("已保存：\(selection.model)")
              .font(.caption).foregroundStyle(.secondary).padding(7)
          }
        }
        ForEach(filtered) { model in
          modelRow(model.name, id: model.id, efforts: model.efforts)
        }
        if filtered.isEmpty {
          Text(catalogMessage).font(.caption).foregroundStyle(.secondary).padding(7)
        }
      }
    }
  }

  private var catalogMessage: String {
    if inspector.checking { return "正在从本机读取模型…" }
    if inspector.binary == nil { return "未找到 CLI。可在「电脑」设置中指定路径。" }
    if harness == .agy { return "此 Harness 不提供模型选择。" }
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
