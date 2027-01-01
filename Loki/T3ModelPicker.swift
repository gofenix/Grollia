import LokiCore
import SwiftUI

// MARK: - Marks & labels

struct OpenCodeMarkShape: Shape {
  func path(in rect: CGRect) -> Path {
    let unit = min(rect.width, rect.height) / 14
    let border = rect.insetBy(dx: unit, dy: unit)
    var path = Path(border).strokedPath(StrokeStyle(lineWidth: 2 * unit))
    path.addRect(CGRect(x: rect.minX + 5 * unit, y: rect.minY + 5 * unit,
                        width: 6 * unit, height: 6 * unit))
    return path
  }
}

struct AntigravityMarkShape: Shape {
  func path(in rect: CGRect) -> Path {
    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
      CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
    }
    var path = Path()
    path.move(to: point(0.02, 0.9))
    path.addCurve(to: point(0.5, 0.1), control1: point(0.31, 0.73), control2: point(0.26, 0.1))
    path.addCurve(to: point(0.98, 0.9), control1: point(0.74, 0.1), control2: point(0.69, 0.73))
    path.addCurve(to: point(0.5, 0.4), control1: point(0.67, 0.88), control2: point(0.6, 0.4))
    path.addCurve(to: point(0.02, 0.9), control1: point(0.4, 0.4), control2: point(0.33, 0.88))
    path.closeSubpath()
    return path
  }
}

struct ClaudeMarkShape: Shape {
  func path(in rect: CGRect) -> Path {
    let radius = min(rect.width, rect.height) / 2
    let spokes: [(angle: CGFloat, length: CGFloat)] = [
      (3, 1), (31, 0.93), (58, 1), (88, 0.89), (119, 0.98), (152, 0.94),
      (182, 1), (214, 0.99), (243, 0.93), (272, 1), (301, 0.92), (330, 0.98),
    ]
    var path = Path()
    for (index, spoke) in spokes.enumerated() {
      let angle = spoke.angle * .pi / 180
      func point(_ distance: CGFloat, _ offset: CGFloat) -> CGPoint {
        CGPoint(x: rect.midX + radius * (distance * cos(angle) - offset * sin(angle)),
                y: rect.midY + radius * (distance * sin(angle) + offset * cos(angle)))
      }
      let base = point(0.21, -0.056)
      if index == 0 { path.move(to: base) } else { path.addLine(to: base) }
      path.addLine(to: point(spoke.length - 0.035, -0.09))
      path.addLine(to: point(spoke.length, 0.048))
      path.addLine(to: point(spoke.length - 0.04, 0.09))
    }
    path.closeSubpath()
    return path
  }
}

struct CodexMarkShape: Shape {
  func path(in rect: CGRect) -> Path {
    // Rotate one outer arc and its interlocking cutout around a 24-unit blossom.
    let scale = min(rect.width, rect.height) / 24
    var outline = Path()
    var holes = Path()
    var center = Path()
    for index in 0..<6 {
      let angle = CGFloat(index) * .pi / 3
      func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: rect.midX + scale * (x * cos(angle) - y * sin(angle)),
                y: rect.midY + scale * (x * sin(angle) + y * cos(angle)))
      }
      if index == 0 { outline.move(to: point(7.03, 7.79)) }
      outline.addCurve(to: point(1.26, 12), control1: point(6.22, 10.3), control2: point(3.9, 12))
      outline.addCurve(to: point(-3.23, 9.98), control1: point(-0.46, 12), control2: point(-2.1, 11.27))
      holes.move(to: point(5.75, 5.93))
      holes.addCurve(to: point(1.26, 10.43), control1: point(5.75, 8.42), control2: point(3.74, 10.43))
      holes.addCurve(to: point(-1.62, 9.39), control1: point(0.21, 10.43), control2: point(-0.81, 10.06))
      holes.addLine(to: point(3.3, 6.55))
      holes.addQuadCurve(to: point(3.7, 5.87), control: point(3.7, 6.32))
      holes.addLine(to: point(3.7, -0.87))
      holes.addLine(to: point(5.75, 0.33))
      holes.closeSubpath()
      if index == 0 { center.move(to: point(0, -3)) }
      else { center.addLine(to: point(0, -3)) }
    }
    outline.closeSubpath()
    center.closeSubpath()
    outline.addPath(holes)
    outline.addPath(center)
    return outline
  }
}

struct T3HarnessMark: View {
  let runtime: RuntimeKind
  var size: CGFloat = 14

  var body: some View {
    Group {
      switch runtime {
      case .codex: CodexMarkShape().fill(Theme.Palette.textPrimary, style: FillStyle(eoFill: true))
      case .claude: ClaudeMarkShape().fill(Color(red: 0.851, green: 0.467, blue: 0.341))
      case .local: Image(systemName: "cpu")
      case .pi: Text("π").font(.system(size: size * 0.92, weight: .semibold))
      case .opencode: OpenCodeMarkShape().frame(width: size, height: size)
      case .agy:
        AntigravityMarkShape().fill(LinearGradient(
          stops: [
            .init(color: Color(red: 0.259, green: 0.522, blue: 0.957), location: 0.0),
            .init(color: Color(red: 0.918, green: 0.263, blue: 0.208), location: 0.28),
            .init(color: Color(red: 0.984, green: 0.737, blue: 0.020), location: 0.50),
            .init(color: Color(red: 0.204, green: 0.659, blue: 0.325), location: 0.72),
            .init(color: Color(red: 0.259, green: 0.522, blue: 0.957), location: 1.0),
          ],
          startPoint: .leading, endPoint: .trailing))
      }
    }
    .font(.system(size: size * 0.86, weight: .medium))
    .foregroundStyle(Theme.Palette.textPrimary)
    .frame(width: size, height: size, alignment: .center)
    .accessibilityHidden(true)
  }
}

func pickerEffort(_ value: String) -> String {
  value == "default" || value == "t3:default" ? "" : value
}

func pickerEffortOptions(_ efforts: [String]) -> [String] {
  [""] + efforts.filter { !pickerEffort($0).isEmpty }
}

@MainActor
func pickerModelNotice(_ inspector: RuntimeInspector) -> String? {
  if inspector.modelChoices.isEmpty,
     ["尚未登录", "需要登录", "升级", "无法", "超时"].contains(where: { inspector.status.contains($0) }) {
    return inspector.status
  }
  if inspector.binary == nil { return "未找到 CLI。可在「电脑」设置中指定路径。" }
  return inspector.modelChoices.isEmpty ? "未读到模型列表。可使用 CLI 默认模型，或刷新重试。" : nil
}

func t3EffortLabel(_ effort: String) -> String {
  switch pickerEffort(effort) {
  case "": "CLI 默认"
  case "off", "none": "关闭"
  case "minimal": "最低"
  case "low": "低"
  case "medium": "中"
  case "high": "高"
  case "xhigh": "超高"
  case "max": "最高"
  case "ultra": "极限"
  case "persistent": "持久"
  default: effort
  }
}

struct T3EffortBars: View {
  let effort: String

  private var filled: Int {
    switch pickerEffort(effort) {
    case "off", "none": 0
    case "minimal", "low": 1
    case "", "medium": 2
    case "high": 3
    default: 4
    }
  }

  var body: some View {
    let heights: [CGFloat] = [4, 6.5, 9, 11.5]
    HStack(alignment: .bottom, spacing: 1.5) {
      ForEach(0..<4, id: \.self) { index in
        RoundedRectangle(cornerRadius: 1, style: .continuous)
          .fill(index < filled ? Theme.Palette.textPrimary : Theme.Palette.textTertiary.opacity(0.28))
          .frame(width: 2, height: heights[index])
      }
    }
    .frame(height: 12, alignment: .bottom)
    .accessibilityHidden(true)
  }
}

struct T3PickerModelName {
  let title: String
  let alias: String?
  let compact: String

  static func defaultLabel(_ model: RuntimeModel?, runtime: RuntimeKind) -> String {
    guard let model else { return "CLI 默认" }
    let label = runtime == .opencode ? Self(model.name, id: model.id, runtime: runtime).compact : model.name
    return "CLI 默认 · " + label
  }

  init(_ name: String, id: String, runtime: RuntimeKind) {
    if runtime == .opencode, name == id, let slash = id.firstIndex(of: "/"),
       slash != id.startIndex, id.index(after: slash) != id.endIndex {
      title = String(id[id.index(after: slash)...])
      alias = String(id[..<slash])
      compact = title + " · " + id[..<slash]
      return
    }
    guard runtime == .claude, ClaudeCapabilities.fallbackModels.contains(id),
      name.caseInsensitiveCompare(id) != .orderedSame else {
      title = name
      compact = name
      alias = nil
      return
    }
    let suffix = " (\(id.capitalized))"
    title = name.lowercased().hasSuffix(suffix.lowercased()) ? String(name.dropLast(suffix.count)) : name
    alias = id.capitalized
    compact = id.capitalized + " · " + title
  }
}

private struct T3ModelKey: Hashable, Codable {
  let runtime: RuntimeKind
  let id: String
}

@MainActor
private func t3ModelDisplayName(
  agent: WorkspaceAgent, inspector: RuntimeInspector
) -> String {
  if agent.runtime == .local { return RuntimeCapabilities.localModel.name }
  let model = agent.model.isEmpty ? inspector.configuredDefault
    : inspector.modelChoices.first { $0.id == agent.model }
  return model.map { T3PickerModelName($0.name, id: $0.id, runtime: agent.runtime).compact }
    ?? (agent.model.isEmpty ? "CLI 默认" : T3PickerModelName(agent.model, id: agent.model, runtime: agent.runtime).compact)
}

@MainActor
private func t3ActiveEfforts(agent: WorkspaceAgent, inspector: RuntimeInspector) -> [String] {
  if agent.model.isEmpty {
    return inspector.configuredDefault?.efforts ?? inspector.claude?.efforts ?? []
  }
  return inspector.modelChoices.first { $0.id == agent.model }?.efforts ?? []
}

@MainActor
private func t3PresentedBinding(_ external: Binding<Bool>?, local: Binding<Bool>) -> Binding<Bool> {
  Binding(
    get: { external?.wrappedValue ?? local.wrappedValue },
    set: { value in
      external?.wrappedValue = value
      local.wrappedValue = value
    })
}

// MARK: - Composer trigger

struct T3ModelAndEffortTrigger: View {
  let agent: WorkspaceAgent
  let thread: WorkspaceThread
  let store: SessionStore
  var openModelPicker: Binding<Bool>? = nil
  var openEffortPicker: Binding<Bool>? = nil
  @State private var modelOpen = false
  @State private var effortOpen = false
  @State private var inspector = RuntimeInspector()

  private var modelPresented: Binding<Bool> { t3PresentedBinding(openModelPicker, local: $modelOpen) }
  private var effortPresented: Binding<Bool> { t3PresentedBinding(openEffortPicker, local: $effortOpen) }
  private var modelName: String { t3ModelDisplayName(agent: agent, inspector: inspector) }
  private var efforts: [String] { t3ActiveEfforts(agent: agent, inspector: inspector) }
  private var showsEffortPill: Bool { !efforts.isEmpty || !agent.effort.isEmpty }

  var body: some View {
    let block = harnessSwitchBlock(thread.id, store: store)
    let source = agent.model.isEmpty ? "跟随 CLI 默认" : agent.model
    let details = "\(agent.runtime.chooserLabel) · \(modelName)（\(source)）"
    HStack(spacing: 0) {
      Button { modelPresented.wrappedValue = true } label: {
        HStack(spacing: 6) {
          T3HarnessMark(runtime: agent.runtime, size: 14)
          Text(agent.runtime == .local ? "本地 · " + modelName : modelName)
            .lineLimit(1).truncationMode(.tail)
        }
        .font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textSecondary)
        .padding(.horizontal, 7)
        .frame(height: 28)
        .contentShape(Rectangle())
      }
      .buttonStyle(QuietHoverStyle(radius: 7))
      .disabled(block != nil)
      .help(block.map { details + "\n" + $0 } ?? details)
      .accessibilityLabel("模型与运行时")
      .accessibilityValue(details)
      .popover(isPresented: modelPresented, arrowEdge: .top) {
        T3HarnessModelPopover(
          agentID: agent.id, threadID: thread.id, store: store, inspector: inspector)
      }

      if showsEffortPill {
        T3EffortQuickButton(
          agent: agent, thread: thread, store: store, efforts: efforts,
          open: effortPresented)
      }
    }
    .task(id: [agent.runtime.rawValue, thread.binaryPath, thread.workingDirectory]) {
      inspector.reset()
      try? await Task.sleep(for: .milliseconds(300))
      guard !Task.isCancelled, !modelPresented.wrappedValue else { return }
      inspector.refresh(
        runtime: agent.runtime, override: thread.binaryPath,
        directory: thread.workingDirectory, force: false)
    }
    .onDisappear { inspector.detach() }
  }
}

struct T3EffortQuickButton: View {
  let agent: WorkspaceAgent
  let thread: WorkspaceThread
  let store: SessionStore
  let efforts: [String]
  var open: Binding<Bool>
  @State private var failure: String?

  private var workspace: WorkspaceClient { store.workspaceClient }
  private var shortLabel: String { t3EffortLabel(agent.effort) }
  private var options: [String] { pickerEffortOptions(efforts) }

  var body: some View {
    let block = harnessSwitchBlock(thread.id, store: store)
    Button { open.wrappedValue = true } label: {
      HStack(spacing: 5) {
        T3EffortBars(effort: agent.effort)
        Text(shortLabel).lineLimit(1).truncationMode(.tail)
      }
      .font(Theme.Typography.meta)
      .foregroundStyle(Theme.Palette.textSecondary)
      .padding(.horizontal, 7)
      .frame(height: 28)
      .contentShape(Rectangle())
    }
    .buttonStyle(QuietHoverStyle(radius: 7))
    .disabled(block != nil)
    .help(block ?? "思考深度 · \(t3EffortLabel(agent.effort))")
    .accessibilityLabel("思考深度")
    .accessibilityValue(t3EffortLabel(agent.effort))
    .popover(isPresented: open, arrowEdge: .top) {
      VStack(alignment: .leading, spacing: 0) {
        Text("思考深度").font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textTertiary)
          .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 4)
        ForEach(options, id: \.self) { effort in
          let chosen = pickerEffort(agent.effort) == effort
          Button { commit(effort) } label: {
            HStack(spacing: 8) {
              T3EffortBars(effort: effort)
              Text(t3EffortLabel(effort))
                .foregroundStyle(Theme.Palette.textPrimary)
              Spacer(minLength: 4)
              if chosen {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .medium))
                  .foregroundStyle(Theme.Palette.textPrimary)
              }
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .contentShape(Rectangle())
          }
          .buttonStyle(QuietHoverStyle(radius: 7))
          .accessibilityAddTraits(chosen ? .isSelected : [])
        }
        if let failure {
          Text(failure).font(Theme.Typography.micro)
            .foregroundStyle(Theme.Palette.textSecondary)
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
      }
      .padding(.horizontal, 4).padding(.bottom, 6)
      .frame(width: 184)
    }
  }

  private func commit(_ effort: String) {
    guard harnessSwitchBlock(thread.id, store: store) == nil else { return }
    let result = workspace.apply(.selectHarness(
      threadID: thread.id, runtime: agent.runtime, model: agent.model, effort: effort))
    if result.succeeded {
      failure = nil
      open.wrappedValue = false
    } else {
      failure = result.errorMessage ?? store.errorMessage ?? "未能切换，请重试。"
    }
  }
}

// MARK: - 3-column popover

struct T3HarnessModelPopover: View {
  let agentID: UUID
  let threadID: UUID
  let store: SessionStore
  @Environment(\.dismiss) private var dismiss
  @AppStorage("loki.modelFavorites") private var saved = Data()
  @State private var provider: RuntimeKind?
  @State private var search = ""
  @State private var inspectors: [RuntimeKind: RuntimeInspector]
  @State private var ownedInspectors: Set<RuntimeKind>
  @State private var focus: T3ModelKey?
  @State private var hovered: T3ModelKey?
  @State private var keyboardModel: T3ModelKey?
  // nil routes keys to models. The empty string is the CLI default effort.
  @State private var focusedEffort: String?
  @State private var failure: String?
  @State private var didPrefetchForSearch = false
  @FocusState private var searchFocused: Bool
  private let sharedInspector: RuntimeInspector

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
    self.sharedInspector = inspector
    let runtime = store.workspaceClient.agent(agentID)?.runtime ?? .pi
    let initial = runtime.isTemporarilyHidden ? (RuntimeKind.chooserOrder.first ?? .pi) : runtime
    _provider = State(initialValue: initial)
    _inspectors = State(initialValue: [runtime: inspector])
    _ownedInspectors = State(initialValue: [])
  }

  private var favorites: [T3ModelKey] {
    ((try? JSONDecoder().decode([T3ModelKey].self, from: saved)) ?? [])
      .filter { !$0.runtime.isTemporarilyHidden }
  }
  private func selectedKey(for runtime: RuntimeKind) -> T3ModelKey {
    let model = agent.modelSelection(for: runtime).model
    let id = model.isEmpty ? inspectors[runtime]?.configuredDefault?.id ?? "" : model
    return T3ModelKey(runtime: runtime, id: id)
  }

  private var active: T3ModelKey { selectedKey(for: agent.runtime) }
  private var filter: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var searching: Bool { !filter.isEmpty }
  private var listedRuntimes: [RuntimeKind] {
    if searching { return RuntimeKind.chooserOrder }
    if let provider { return provider.isTemporarilyHidden ? [] : [provider] }
    return RuntimeKind.chooserOrder.filter { runtime in favorites.contains { $0.runtime == runtime } }
  }
  private var checking: Bool { listedRuntimes.contains { inspectors[$0]?.checking == true } }

  private struct Row: Identifiable {
    let id: T3ModelKey
    let name: T3PickerModelName
    let efforts: [String]
    let available: Bool
    var help: String { id.runtime.chooserLabel + " · " + (id.id.isEmpty ? name.title : id.id) }
  }

  private var rows: [Row] {
    var catalog: [T3ModelKey: RuntimeModel] = [:]
    var keys = (provider == nil && !searching) ? favorites : []
    keys.removeAll { $0.runtime.isTemporarilyHidden }
    for runtime in listedRuntimes {
      let inspector = inspectors[runtime]
      let cli = T3ModelKey(runtime: runtime, id: "")
      let choices = inspector?.modelChoices ?? []
      if choices.isEmpty {
        catalog[cli] = inspector?.configuredDefault
        if provider != nil || searching { keys.append(cli) }
      } else {
        keys.removeAll { $0 == cli }
      }
      for model in choices where !model.id.isEmpty {
        let key = T3ModelKey(runtime: runtime, id: model.id)
        if (provider != nil || searching) && catalog[key] == nil { keys.append(key) }
        catalog[key] = model
      }
      let savedModel = agent.modelSelection(for: runtime).model
      let key = T3ModelKey(runtime: runtime, id: savedModel)
      if (provider != nil || searching) && !savedModel.isEmpty && catalog[key] == nil {
        keys.insert(key, at: choices.isEmpty ? min(1, keys.count) : 0)
      }
    }
    let query = filter
    return keys.compactMap { key in
      let inspector = inspectors[key.runtime]
      let model = catalog[key]
      let name = key.id.isEmpty ? T3PickerModelName.defaultLabel(model, runtime: key.runtime)
        : model?.name ?? key.id
      let item = Row(
        id: key, name: T3PickerModelName(name, id: key.id, runtime: key.runtime),
        efforts: model?.efforts ?? (key.id.isEmpty ? inspector?.claude?.efforts ?? [] : []),
        available: (key.runtime == .local || inspector?.binary != nil) && inspector?.checking == false
          && (key.id.isEmpty || model != nil))
      return query.isEmpty || name.localizedCaseInsensitiveContains(query)
        || item.help.localizedCaseInsensitiveContains(query)
        || key.runtime.chooserLabel.localizedCaseInsensitiveContains(query) ? item : nil
    }
  }

  private func highlightedRow(in list: [Row]) -> Row? {
    list.first { $0.id == focus } ?? list.first { $0.id == active } ?? list.first
  }

  var body: some View {
    let list = rows
    let current = highlightedRow(in: list)
    HStack(spacing: 0) {
      rail
      Hairline(vertical: true).frame(width: 1)
      modelColumn(list: list, current: current)
      Hairline(vertical: true).frame(width: 1)
      effortColumn(current)
    }
    .font(Theme.Typography.meta)
    .frame(width: 548, height: 364)
    .background(Theme.Palette.surfaceRaised)
    .clipped()
    .onAppear {
      refreshVisible(force: false)
      searchFocused = true
    }
    .onChange(of: search) { _, _ in
      resetNavigation()
      if searching && !didPrefetchForSearch {
        didPrefetchForSearch = true
        prefetchAll(force: false)
      }
    }
    .onChange(of: current?.id) { _, _ in focusedEffort = nil }
    .onChange(of: current?.efforts) { _, _ in focusedEffort = nil }
    .onExitCommand { dismiss() }
    .onDisappear {
      for runtime in ownedInspectors where inspectors[runtime] !== sharedInspector {
        inspectors[runtime]?.detach()
      }
    }
  }

  private var rail: some View {
    VStack(spacing: 4) {
      railButton(nil)
      Rectangle().fill(Theme.Palette.hairline).frame(width: 28, height: 1)
      ForEach(RuntimeKind.chooserOrder, id: \.self) { railButton($0) }
      Spacer(minLength: 0)
    }
    .padding(.vertical, 8)
    .frame(width: 44)
    .frame(maxHeight: .infinity)
    .background(Theme.Palette.surface.opacity(0.65))
  }

  private func modelColumn(list: [Row], current: Row?) -> some View {
    VStack(spacing: 0) {
      SearchField(spacing: 7) {
        TextField("搜索模型…", text: $search)
          .focused($searchFocused)
          .onSubmit {
            if let target = highlightedRow(in: rows) { commit(target, effort: focusedEffort) }
          }
          .onKeyPress(.tab) { toggleColumn() }
          .onKeyPress(.escape) {
            dismiss()
            return .handled
          }
          .onKeyPress(.downArrow) { move(1) }
          .onKeyPress(.upArrow) { move(-1) }
          .onKeyPress(.leftArrow) { changeProvider(-1) }
          .onKeyPress(.rightArrow) { changeProvider(1) }
        if checking {
          ProgressView().controlSize(.small).frame(width: 18, height: 18)
            .accessibilityLabel("正在读取模型")
        } else {
          Button("刷新模型列表", systemImage: "arrow.clockwise") { prefetchAll(force: true) }
            .labelStyle(.iconOnly).buttonStyle(.plain)
            .foregroundStyle(Theme.Palette.textSecondary)
            .frame(width: 18, height: 18).help("刷新模型列表")
        }
      }
      .padding(.horizontal, 12)
      .frame(height: 38)
      Rectangle()
        .fill(searchFocused ? Theme.Palette.textPrimary.opacity(0.45) : Theme.Palette.hairline)
        .frame(height: 1)
      if searching || provider == nil {
        Text(searching ? "搜索结果" : "收藏")
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textTertiary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 12)
          .frame(height: 24)
      }
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(list) { item in
              modelRow(item, highlighted: current?.id == item.id)
            }
            if let notice = notice(list) {
              Text(notice).font(Theme.Typography.meta)
                .foregroundStyle(Theme.Palette.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8).padding(.vertical, 8)
            }
          }
          .padding(.top, (searching || provider == nil) ? 0 : 6)
          .padding(.horizontal, 6).padding(.bottom, 6)
        }
        .onChange(of: current?.id, initial: true) { _, id in
          if let id { proxy.scrollTo(id) }
        }
      }
      .frame(maxHeight: .infinity)
      if let message = harnessSwitchBlock(threadID, store: store) ?? failure {
        Hairline()
        Text(message)
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textSecondary)
          .lineLimit(2)
          .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .leading)
          .padding(.horizontal, 10)
      }
    }
    .frame(width: 314)
    .frame(maxHeight: .infinity)
  }

  private func notice(_ list: [Row]) -> String? {
    if !searching && provider == nil && list.isEmpty { return "点击模型旁的星标即可收藏。" }
    if checking {
      if !searching, let provider, inspectors[provider]?.modelChoices.isEmpty == true {
        return "正在读取模型列表…"
      }
      return nil
    }
    if searching {
      return list.isEmpty ? "没有匹配的模型。" : nil
    }
    if let provider, provider != .local, let inspector = inspectors[provider] {
      if let notice = pickerModelNotice(inspector) { return notice }
    }
    return list.isEmpty ? "没有匹配的模型。" : nil
  }

  private func railButton(_ option: RuntimeKind?) -> some View {
    let title = option?.chooserLabel ?? "收藏"
    let selected = searching ? false : option == provider
    return Button {
      resetNavigation()
      searchFocused = true
      provider = option
      search = ""
      if let option { refresh(option, force: false) }
    } label: {
      Group {
        if let option { T3HarnessMark(runtime: option, size: 16) }
        else {
          Image(systemName: selected ? "star.fill" : "star")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Theme.Palette.textPrimary)
        }
      }
      .frame(width: 34, height: 30)
      .overlay(alignment: .trailing) {
        if selected {
          Capsule().fill(Theme.Palette.textPrimary)
            .frame(width: 2.5, height: 20)
            .offset(x: 5)
            .transition(.scale(scale: 0.6).combined(with: .opacity))
        } else if option == agent.runtime {
          Circle().fill(Theme.Palette.textTertiary).frame(width: 4, height: 4).padding(.trailing, 3)
        }
      }
      .background(
        Theme.Palette.menuSelection.opacity(selected ? 1 : 0),
        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
    .buttonStyle(QuietHoverStyle(radius: 8, fill: Theme.Palette.rowHover))
    .gAnimation(Theme.Motion.snappy, value: selected)
    .help(title).accessibilityLabel(title)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func modelRow(_ item: Row, highlighted: Bool) -> some View {
    let starred = favorites.contains(item.id)
    let selected = active == item.id
    return HStack(spacing: 0) {
      Button { commit(item) } label: {
        HStack(spacing: 8) {
          T3HarnessMark(runtime: item.id.runtime, size: 15)
          Text(item.name.title).lineLimit(1).truncationMode(.tail)
            .foregroundStyle(Theme.Palette.textPrimary)
          Spacer(minLength: 2)
          if let alias = item.name.alias {
            Text(alias).font(Theme.Typography.micro)
              .foregroundStyle(Theme.Palette.textTertiary).fixedSize()
          }
          if !item.available && inspectors[item.id.runtime]?.checking != true {
            Text("不可用").font(Theme.Typography.micro)
              .foregroundStyle(Theme.Palette.textTertiary)
          }
          if selected {
            Image(systemName: "checkmark").font(.system(size: 11, weight: .medium))
              .foregroundStyle(Theme.Palette.textPrimary)
          }
        }
        .padding(.leading, 8)
        .frame(height: 34)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain).disabled(!item.available)
      .help(item.help).accessibilityLabel(item.help)
      .accessibilityAddTraits(selected ? .isSelected : [])
      Button {
        var keys = favorites.filter { $0 != item.id }
        if !starred { keys.append(item.id) }
        if let data = try? JSONEncoder().encode(keys) { saved = data }
      } label: {
        Image(systemName: starred ? "star.fill" : "star")
          .font(.system(size: 11))
          .foregroundStyle(starred ? Theme.Palette.warning : Theme.Palette.textTertiary)
          .opacity(starred || hovered == item.id || keyboardModel == item.id ? 1 : 0)
          .frame(width: 28, height: 34)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain).help(starred ? "取消收藏" : "收藏")
      .accessibilityLabel((starred ? "取消收藏 " : "收藏 ") + item.help)
    }
    .background(
      Theme.Palette.menuSelection.opacity(highlighted ? 1 : 0),
      in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    .onHover { inside in
      if inside {
        hovered = item.id
        keyboardModel = nil
        focus = item.id
      } else if hovered == item.id {
        hovered = nil
      }
    }
  }

  private func effortColumn(_ item: Row?) -> some View {
    let efforts = item?.efforts ?? []
    let previewName = item?.name.compact ?? "—"
    return VStack(spacing: 0) {
      HStack(spacing: 6) {
        Text(item?.id.runtime == .local ? "本地" : "思考深度")
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textTertiary)
          .fixedSize()
        Text(previewName)
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textSecondary)
          .lineLimit(1).truncationMode(.tail)
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 10)
      .frame(height: 38)
      Hairline()
      if item?.id.runtime == .local {
        ScrollView {
          LocalModelControls().padding(12)
        }
      } else if let item, !efforts.isEmpty {
        ScrollViewReader { proxy in
          ScrollView {
            VStack(spacing: 0) {
              ForEach(pickerEffortOptions(efforts), id: \.self) { effort in
                effortRow(item, effort: effort)
              }
            }
            .padding(.horizontal, 6).padding(.vertical, 6)
          }
          .onChange(of: focusedEffort) { _, effort in
            if let effort { proxy.scrollTo(effort) }
          }
        }
      } else {
        Text(checking && (item == nil || item?.id.id.isEmpty == true)
          ? "正在读取模型列表…" : "没有可选的思考深度")
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textTertiary)
          .multilineTextAlignment(.leading)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          .padding(.horizontal, 12).padding(.top, 12)
      }
    }
    .frame(width: 188)
    .frame(maxHeight: .infinity)
    .background(Theme.Palette.surface.opacity(0.55))
  }

  private func effortRow(_ item: Row, effort: String) -> some View {
    let selection = agent.modelSelection(for: item.id.runtime)
    let chosen = selectedKey(for: item.id.runtime) == item.id && pickerEffort(selection.effort) == effort
    return Button { commit(item, effort: effort) } label: {
      HStack(spacing: 8) {
        T3EffortBars(effort: effort)
        Text(t3EffortLabel(effort))
          .foregroundStyle(Theme.Palette.textPrimary)
          .lineLimit(1)
        Spacer(minLength: 2)
        if chosen {
          Image(systemName: "checkmark").font(.system(size: 11, weight: .medium))
            .foregroundStyle(Theme.Palette.textPrimary)
        }
      }
      .padding(.horizontal, 8)
      .frame(height: 32)
      .background(
        Theme.Palette.menuSelection.opacity(focusedEffort == effort ? 1 : (chosen ? 0.5 : 0)),
        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
      .contentShape(Rectangle())
    }
    .buttonStyle(QuietHoverStyle(radius: 7))
    .accessibilityAddTraits(chosen ? .isSelected : [])
  }

  private func resetNavigation() {
    focus = nil
    hovered = nil
    keyboardModel = nil
    focusedEffort = nil
  }

  private func toggleColumn() -> KeyPress.Result {
    guard let item = highlightedRow(in: rows), !item.efforts.isEmpty else { return .ignored }
    if focusedEffort == nil {
      keyboardModel = nil
      focusedEffort = retainedEffort(for: item)
    } else {
      focusedEffort = nil
      keyboardModel = item.id
    }
    return .handled
  }

  private func move(_ delta: Int) -> KeyPress.Result {
    let list = rows
    let current = highlightedRow(in: list)
    if let focusedEffort, let current {
      let efforts = pickerEffortOptions(current.efforts)
      let index = efforts.firstIndex(of: focusedEffort) ?? 0
      self.focusedEffort = efforts[(index + delta + efforts.count) % efforts.count]
      return .handled
    }
    let options = list.filter(\.available)
    guard !options.isEmpty else { return .handled }
    let index = options.firstIndex { $0.id == current?.id } ?? (delta > 0 ? -1 : 0)
    focus = options[(index + delta + options.count) % options.count].id
    keyboardModel = focus
    return .handled
  }

  private func changeProvider(_ delta: Int) -> KeyPress.Result {
    guard search.isEmpty else { return .ignored }
    let options: [RuntimeKind?] = [nil] + RuntimeKind.chooserOrder
    let index = options.firstIndex(of: provider) ?? 0
    provider = options[(index + delta + options.count) % options.count]
    if let provider { refresh(provider, force: false) }
    resetNavigation()
    return .handled
  }

  private func refreshVisible(force: Bool) {
    failure = nil
    let targets: [RuntimeKind]
    if let provider {
      targets = provider.isTemporarilyHidden ? [] : [provider]
    } else {
      targets = RuntimeKind.chooserOrder.filter { runtime in favorites.contains { $0.runtime == runtime } }
    }
    for runtime in targets { refresh(runtime, force: force) }
  }

  private func prefetchAll(force: Bool = false) {
    failure = nil
    if force { didPrefetchForSearch = true }
    for runtime in RuntimeKind.chooserOrder { refresh(runtime, force: force) }
    searchFocused = true
  }

  private func refresh(_ runtime: RuntimeKind, force: Bool) {
    let inspector: RuntimeInspector
    if let existing = inspectors[runtime] {
      inspector = existing
    } else {
      inspector = RuntimeInspector()
      inspectors[runtime] = inspector
      ownedInspectors.insert(runtime)
    }
    if !force && inspector.checking { return }
    inspector.refresh(
      runtime: runtime,
      override: thread.binaryPath(for: runtime, agentRuntime: agent.runtime),
      directory: thread.workingDirectory, force: force)
  }

  private func retainedEffort(for item: Row) -> String {
    let previous = agent.modelSelection(for: item.id.runtime)
    return selectedKey(for: item.id.runtime) == item.id && item.efforts.contains(previous.effort)
      ? pickerEffort(previous.effort) : ""
  }

  private func commit(_ item: Row, effort: String? = nil) {
    guard item.available, harnessSwitchBlock(threadID, store: store) == nil else { return }
    let result = workspace.apply(.selectHarness(
      threadID: threadID, runtime: item.id.runtime, model: item.id.id, effort: effort ?? retainedEffort(for: item)))
    if result.succeeded {
      dismiss()
    } else {
      failure = result.errorMessage ?? store.errorMessage ?? "未能切换，请重试。"
    }
  }
}

// MARK: - Settings row

struct T3ModelSettingsRow: View {
  let agent: WorkspaceAgent
  let thread: WorkspaceThread
  let store: SessionStore
  @State private var open = false
  @State private var inspector = RuntimeInspector()

  private var modelName: String { t3ModelDisplayName(agent: agent, inspector: inspector) }

  var body: some View {
    let block = harnessSwitchBlock(thread.id, store: store)
    let source = agent.model.isEmpty ? "跟随 CLI 默认" : agent.model
    let details = "\(agent.runtime.chooserLabel) · \(modelName)（\(source)）"
    Button { open = true } label: {
      HStack(spacing: 8) {
        Text("模型与运行时")
          .foregroundStyle(Theme.Palette.textPrimary)
          .fixedSize()
        Spacer(minLength: 4)
        T3HarnessMark(runtime: agent.runtime, size: 14)
        Text(modelName)
          .foregroundStyle(Theme.Palette.textSecondary)
          .lineLimit(1).truncationMode(.tail)
        Image(systemName: "chevron.right")
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textTertiary)
      }
      .font(Theme.Typography.meta)
      .padding(.horizontal, 8)
      .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(QuietHoverStyle(radius: 8))
    .disabled(block != nil)
    .help(block.map { details + "\n" + $0 } ?? details)
    .accessibilityLabel("模型与运行时")
    .accessibilityValue(details)
    .popover(isPresented: $open, arrowEdge: .leading) {
      T3HarnessModelPopover(
        agentID: agent.id, threadID: thread.id, store: store, inspector: inspector)
    }
    .task(id: [agent.runtime.rawValue, thread.binaryPath, thread.workingDirectory]) {
      inspector.reset()
      try? await Task.sleep(for: .milliseconds(300))
      guard !Task.isCancelled, !open else { return }
      inspector.refresh(
        runtime: agent.runtime, override: thread.binaryPath,
        directory: thread.workingDirectory, force: false)
    }
    .onDisappear { inspector.detach() }
  }
}
