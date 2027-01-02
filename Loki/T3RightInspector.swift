import AppKit
import LokiCore
import SwiftUI

enum T3InspectorTab: String, CaseIterable, Identifiable {
  case overview = "详情"
  case library = "资料库"
  case settings = "设置"

  var id: Self { self }
}

struct T3InspectorGitChangedFile: Identifiable, Equatable {
  let id: String
  let path: String
  let status: String
  let added: Int
  let deleted: Int

  init(id: String? = nil, path: String, status: String, added: Int, deleted: Int) {
    self.id = id ?? path
    self.path = path
    self.status = status
    self.added = added
    self.deleted = deleted
  }
}

struct T3InspectorGitInfo: Equatable {
  let isGitRepo: Bool
  let branch: String
  let upstream: String?
  let addedLines: Int
  let deletedLines: Int
  let changedFiles: [T3InspectorGitChangedFile]
  let localBranches: [String]

  static let nonRepo = Self(isGitRepo: false, branch: "", upstream: nil, addedLines: 0,
    deletedLines: 0, changedFiles: [], localBranches: [])
}

struct T3InspectorContextUsage: Equatable {
  let usedTokens: Int
  let maxTokens: Int?
  let inputTokens: Int?
  let cachedInputTokens: Int?
  let outputTokens: Int?
  let isEstimated: Bool
  let summaryText: String
  let fraction: Double?
}

struct T3InspectorMachineLoad: Equatable {
  let cpuPercent: Double
  let memoryUsedBytes: UInt64
  let memoryTotalBytes: UInt64
  let diskUsedBytes: UInt64
  let diskTotalBytes: UInt64
}

struct T3InspectorWorkerItem: Identifiable, Equatable {
  let id: UUID
  let title: String
  let statusLabel: String
  let startedAt: Date?
  let isRunning: Bool
  let canStop: Bool
}

enum StatusTone {
  case ready, warning, danger, idle

  fileprivate var color: Color {
    switch self {
    case .ready: Theme.Palette.success
    case .warning: Theme.Palette.warning
    case .danger: Theme.Palette.danger
    case .idle: Theme.Palette.textTertiary
    }
  }
}

struct T3InspectorCallbacks {
  var onOpenComputerSettings: () -> Void = {}
  var onChooseWorkdir: () -> Void = {}
  var onOpenInFinder: () -> Void = {}
  var onOpenInApp: (URL) -> Void = { _ in }
  var onCopyPath: () -> Void = {}
  var onAddRoutine: () -> Void = {}
  var onRunRoutine: (UUID) -> Void = { _ in }
  var onToggleRoutinePause: (UUID, Bool) -> Void = { _, _ in }
  var onSwitchBranch: (String) -> Void = { _ in }
  var onRefreshGit: () -> Void = {}
  var onStopWorker: (UUID) -> Void = { _ in }
  var onJumpToMessage: (UUID) -> Void = { _ in }
  var onOpenPersonalAgent: () -> Void = {}
  var onEditMembers: () -> Void = {}
  var onOpenSettingsTab: () -> Void = {}
}

// The conversation split view owns the drag handle and persisted column width.
struct T3RightInspector<LibraryContent: View, SettingsContent: View>: View {
  @Binding var tab: T3InspectorTab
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
  let machineLoad: T3InspectorMachineLoad?
  let callbacks: T3InspectorCallbacks
  let onClose: () -> Void
  @ViewBuilder let libraryContent: () -> LibraryContent
  @ViewBuilder let settingsContent: () -> SettingsContent

  @State private var showFiles = false
  @State private var showHistory = false

  @State private var overviewHeight: CGFloat?

  var body: some View {
    let card = RoundedRectangle(cornerRadius: 16, style: .continuous)
    VStack(spacing: 0) {
      if tab == .overview {
        overview
      } else {
        sectionHeader
        Group {
          if tab == .library { libraryContent() } else { settingsContent() }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      }
    }
    .clipShape(card)
    .background {
      card.fill(Theme.Palette.inspector)
        .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
    }
    .overlay { card.strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 0.5).allowsHitTesting(false) }
    .padding(.top, 8).padding([.trailing, .bottom], 12)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .background(Theme.Palette.canvas)
  }

  private var sectionHeader: some View {
    HStack(spacing: 6) {
      Button { tab = .overview } label: {
        Label("详情", systemImage: "chevron.left")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
          .padding(.horizontal, 6).frame(height: 28)
      }.buttonStyle(QuietHoverStyle(radius: 7))
      Spacer(minLength: 0)
      InspectorButton("xmark", "关闭详情栏", action: onClose)
    }
    .overlay {
      Text(tab == .library ? "资料库" : "Bot 设置")
        .font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textPrimary)
    }
    .padding(.horizontal, 8).frame(height: 36)
    .overlay(alignment: .bottom) { Hairline() }
  }

  private var overview: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        environment
        if gitInfo.isGitRepo {
          divider
          versionControl
        }
        divider
        relationships
        divider
        harness
        metrics
      }
      .padding(.horizontal, 12).padding(.vertical, 8)
      .font(.system(size: 12.5)).monospacedDigit().lineLimit(1)
      .foregroundStyle(Theme.Palette.textPrimary)
      .buttonStyle(QuietHoverStyle(radius: 7))
    }
    .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, height in
      if height > 0, abs((overviewHeight ?? -1) - height) > 0.5 {
        overviewHeight = height
      }
    }
    .frame(maxHeight: overviewHeight)
    .scrollBounceBehavior(.basedOnSize)
  }

  private var divider: some View { Hairline().padding(.vertical, 8) }

  private var directory: URL {
    URL(fileURLWithPath: (workingDirectory as NSString).expandingTildeInPath, isDirectory: true)
  }

  @ViewBuilder private var environment: some View {
    let host = MachineLoadSampler.localComputerName
    Button(action: callbacks.onOpenComputerSettings) {
      InspectorRow("laptopcomputer", host) {
        Circle().fill(statusTone.color)
          .frame(width: 6, height: 6)
      }
    }.help("电脑设置")
    Button(action: callbacks.onChooseWorkdir) {
      InspectorRow("folder", "本地工作副本") {
        Text(workingDirectory.isEmpty ? "选择文件夹" : directory.lastPathComponent)
          .truncationMode(.middle).inspectorDetail()
      }
    }.help(workingDirectory.isEmpty ? "选择工作目录" : workingDirectory)
    WorkspaceOpenMenu(callbacks: callbacks).disabled(workingDirectory.isEmpty)
    Button(action: callbacks.onAddRoutine) {
      InspectorRow("plus", "添加常用任务") { EmptyView() }
    }
    ForEach(savedTasks) { task in
      RoutineRow(task: task, callbacks: callbacks)
    }
  }

  @ViewBuilder private var versionControl: some View {
    let branch = gitInfo.branch.isEmpty ? "HEAD" : gitInfo.branch
    Menu {
      ForEach(gitInfo.localBranches, id: \.self) { name in
        Button {
          callbacks.onSwitchBranch(name)
        } label: {
          if name == branch { Label(name, systemImage: "checkmark") } else { Text(name) }
        }.disabled(name == branch)
      }
      if !gitInfo.localBranches.isEmpty { Divider() }
      Button("刷新", systemImage: "arrow.clockwise", action: callbacks.onRefreshGit)
    } label: {
      InspectorRow("arrow.triangle.branch", branch) { MenuIndicator() }
    }.menuStyle(.button).menuIndicator(.hidden).help(branch)

    let base = gitInfo.upstream.flatMap { $0.isEmpty ? nil : $0 } ?? "HEAD"
    Button { showFiles.toggle() } label: {
      InspectorRow("plus.forwardslash.minus", "更改") {
        ViewThatFits(in: .horizontal) {
          Text("对比 \(base)")
          Text(base)
          Text(String(base.split(separator: "/").last ?? "")).truncationMode(.middle)
        }.inspectorDetail().layoutPriority(-1)
        DiffStats(added: gitInfo.addedLines, deleted: gitInfo.deletedLines)
      }
    }
    .disabled(gitInfo.changedFiles.isEmpty)
    .help("对比 \(base) · \(gitInfo.changedFiles.count) 个文件")
    if showFiles {
      ForEach(gitInfo.changedFiles) { file in
        Button {
          let target = directory.appending(path: file.path)
          if FileManager.default.fileExists(atPath: target.path) {
            NSWorkspace.shared.activateFileViewerSelecting([target])
          } else {
            NSWorkspace.shared.open(directory)
          }
        } label: {
          HStack(spacing: 6) {
            Text(file.status).inspectorDetail().frame(width: 16)
            Text(file.path).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            DiffStats(added: file.added, deleted: file.deleted)
          }.inspectorRow()
        }.help("在 Finder 中显示 \(file.path)").disabled(workingDirectory.isEmpty)
      }
    }
  }

  @ViewBuilder private var relationships: some View {
    HStack(spacing: 5) {
      Text("会话关系").font(Theme.Typography.byline)
      Text("· \(activeWorkers.filter(\.isRunning).count) 个运行中").inspectorDetail()
      Spacer(minLength: 0)
      if isGroup {
        InspectorButton("person.2", "管理成员", action: callbacks.onEditMembers)
      } else {
        InspectorButton("books.vertical", "订阅与资料库", action: callbacks.onOpenPersonalAgent)
      }
    }.padding(.leading, 6).frame(height: 28)
    ForEach(activeWorkers) { worker in
      WorkerRow(worker: worker, callbacks: callbacks)
    }
    if !pastWorkers.isEmpty {
      Button { showHistory.toggle() } label: {
        InspectorRow("clock.arrow.circlepath", "之前的后台任务") {
          Text("\(pastWorkers.count)").inspectorDetail()
          Image(systemName: "chevron.right").font(Theme.Typography.micro)
            .foregroundStyle(Theme.Palette.textTertiary)
            .rotationEffect(.degrees(showHistory ? 90 : 0))
        }
      }
      if showHistory {
        ForEach(pastWorkers) { worker in
          WorkerRow(worker: worker, callbacks: callbacks)
        }
      }
    }
    if isGroup {
      ForEach(groupMembers) { member in
        HStack(spacing: 8) {
          AvatarView(style: member.avatarStyle, size: 16)
          Text(member.name)
          Spacer(minLength: 0)
          Text(member.runtime.chooserLabel).inspectorDetail()
        }.inspectorRow()
      }
    }
  }

  @ViewBuilder private var harness: some View {
    Button(action: callbacks.onOpenSettingsTab) {
      HStack(spacing: 8) {
        InspectorHarnessIcon(runtime: runtime).frame(width: 16)
        Text(modelSummary).truncationMode(.middle)
        Spacer(minLength: 0)
        Text(harnessStatusLabel).font(Theme.Typography.meta).foregroundStyle(statusTone.color)
        Image(systemName: "chevron.right").font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textTertiary)
      }.inspectorRow()
    }.help("\(modelSummary) · \(harnessStatusLabel)")
  }

  private var metrics: some View {
    VStack(spacing: 0) {
      if let contextUsage {
        Grid(horizontalSpacing: 6, verticalSpacing: 0) {
          MetricRow(label: "上下文", fraction: contextUsage.fraction, value: contextUsage.summaryText,
            dangerAt: 0.90).help(contextUsage.tooltip)
        }.padding(.horizontal, 6)
      }
      if let load = machineLoad {
        divider
        Grid(horizontalSpacing: 6, verticalSpacing: 0) {
          MachineMetricRows(load: load)
        }.padding(.horizontal, 6)
      } else {
        T3InspectorMachineMetricsView(workingDirectory: workingDirectory)
      }
    }
  }
}

private extension View {
  func inspectorRow() -> some View {
    padding(.horizontal, 6).frame(maxWidth: .infinity, alignment: .leading).frame(height: 28)
      .contentShape(Rectangle())
  }

  func inspectorDetail() -> some View {
    font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
  }
}

private struct InspectorRow<Trailing: View>: View {
  let symbol: String
  let title: String
  let trailing: Trailing

  init(_ symbol: String, _ title: String, @ViewBuilder trailing: () -> Trailing) {
    self.symbol = symbol
    self.title = title
    self.trailing = trailing()
  }

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: symbol).frame(width: 16).foregroundStyle(Theme.Palette.textSecondary)
        .accessibilityHidden(true)
      Text(title).truncationMode(.middle)
      Spacer(minLength: 0)
      trailing
    }.inspectorRow()
  }
}

private struct InspectorButton: View {
  let symbol: String
  let label: String
  let action: () -> Void

  init(_ symbol: String, _ label: String, action: @escaping () -> Void) {
    self.symbol = symbol
    self.label = label
    self.action = action
  }

  var body: some View {
    Button(action: action) {
      Image(systemName: symbol).font(Theme.Typography.metaMedium)
        .foregroundStyle(Theme.Palette.textSecondary).frame(width: 28, height: 28)
    }
    .buttonStyle(QuietHoverStyle(radius: 7)).accessibilityLabel(label).help(label)
  }
}

private struct MenuIndicator: View {
  var body: some View {
    Image(systemName: "chevron.down").font(Theme.Typography.micro)
      .foregroundStyle(Theme.Palette.textTertiary).accessibilityHidden(true)
  }
}

private struct WorkspaceOpenMenu: View {
  let callbacks: T3InspectorCallbacks
  @State private var resolvedApps: [(name: String, identifier: String, url: URL?)] = [
    ("终端", "com.apple.Terminal", nil),
    ("Cursor", "com.todesktop.230313mzl4w4u92", nil),
    ("Visual Studio Code", "com.microsoft.VSCode", nil),
    ("Xcode", "com.apple.dt.Xcode", nil),
  ]

  private static let cachedApps = AppLookupCache()

  @MainActor
  private final class AppLookupCache {
    var loaded = false
    var apps: [(name: String, identifier: String, url: URL?)] = []
  }

  var body: some View {
    HStack(spacing: 0) {
      Button(action: callbacks.onOpenInFinder) {
        HStack(spacing: 8) {
          Image(systemName: "macwindow").frame(width: 16).foregroundStyle(Theme.Palette.textSecondary)
            .accessibilityHidden(true)
          Text("在 Finder 中打开")
        }.inspectorRow()
      }
      Menu {
        Button("在 Finder 中打开", systemImage: "folder", action: callbacks.onOpenInFinder)
        ForEach(resolvedApps, id: \.identifier) { app in
          Button("在 \(app.name) 中打开") {
            if let url = app.url { callbacks.onOpenInApp(url) }
          }.disabled(app.url == nil)
        }
        Divider()
        Button("复制路径", systemImage: "doc.on.doc", action: callbacks.onCopyPath)
      } label: {
        MenuIndicator().frame(width: 28, height: 28).contentShape(Rectangle())
      }.menuStyle(.button).menuIndicator(.hidden).accessibilityLabel("打开方式").help("打开方式")
    }
    .task {
      if Self.cachedApps.loaded {
        resolvedApps = Self.cachedApps.apps
        return
      }
      let targets = [
        ("终端", "com.apple.Terminal"), ("Cursor", "com.todesktop.230313mzl4w4u92"),
        ("Visual Studio Code", "com.microsoft.VSCode"), ("Xcode", "com.apple.dt.Xcode"),
      ]
      let found = await Task.detached(priority: .utility) {
        targets.map { name, identifier in
          (name, identifier, NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier))
        }
      }.value
      guard !Task.isCancelled else { return }
      Self.cachedApps.apps = found
      Self.cachedApps.loaded = true
      resolvedApps = found
    }
  }
}

private struct DiffStats: View {
  let added: Int
  let deleted: Int

  var body: some View {
    HStack(spacing: 5) {
      Text("+\(added)").foregroundStyle(Theme.Palette.success)
      Text("-\(deleted)").foregroundStyle(Theme.Palette.danger)
    }.font(Theme.Typography.meta).monospacedDigit().fixedSize()
  }
}

private struct RoutineRow: View {
  let task: BotTask
  let callbacks: T3InspectorCallbacks
  @State private var hovered = false

  var body: some View {
    HStack(spacing: 0) {
      InspectorRow(task.dailyMinute == nil ? "bolt" : "calendar", task.name) {
        if !hovered, let minute = task.dailyMinute {
          Text(task.nextRun == nil ? "已暂停" : String(format: "%02d:%02d", minute / 60, minute % 60))
            .inspectorDetail()
        }
      }
      if hovered {
        InspectorButton("play.fill", "立即运行") { callbacks.onRunRoutine(task.id) }
        if task.dailyMinute != nil {
          let scheduled = task.nextRun != nil
          InspectorButton(scheduled ? "pause.fill" : "play.circle", scheduled ? "暂停每日运行" : "恢复每日运行") {
            callbacks.onToggleRoutinePause(task.id, scheduled)
          }
        }
      }
    }
    .background(hovered ? Theme.Palette.rowHover : .clear, in: RoundedRectangle(cornerRadius: 7))
    .contentShape(Rectangle()).onHover { hovered = $0 }
    .accessibilityElement(children: .combine)
    .accessibilityAction(named: "立即运行") { callbacks.onRunRoutine(task.id) }
    .accessibilityActions {
      if task.dailyMinute != nil {
        Button(task.nextRun == nil ? "恢复每日运行" : "暂停每日运行") {
          callbacks.onToggleRoutinePause(task.id, task.nextRun != nil)
        }
      }
    }
  }
}

private struct WorkerRow: View {
  private func elapsed(_ interval: TimeInterval) -> String {
    let seconds = max(0, Int(interval))
    if seconds < 60 { return "\(seconds) 秒" }
    if seconds < 3600 { return "\(seconds / 60) 分钟" }
    return "\(seconds / 3600) 小时 \(seconds / 60 % 60) 分"
  }

  let worker: T3InspectorWorkerItem
  let callbacks: T3InspectorCallbacks
  @State private var hovered = false

  var body: some View {
    HStack(spacing: 0) {
      Button { callbacks.onJumpToMessage(worker.id) } label: {
        InspectorRow(worker.isRunning ? "gearshape.2" : "clock", worker.title) {
          if worker.isRunning, let start = worker.startedAt {
            SwiftUI.TimelineView(.periodic(from: start, by: 1)) { context in
              Text(elapsed(context.date.timeIntervalSince(start))).monospacedDigit().inspectorDetail()
            }
          } else {
            Text(worker.statusLabel).inspectorDetail()
          }
        }
      }.buttonStyle(.plain).help("\(worker.title) · \(worker.statusLabel)")
      if hovered && worker.canStop {
        InspectorButton("stop.fill", "停止") { callbacks.onStopWorker(worker.id) }
      }
    }
    .background(hovered ? Theme.Palette.rowHover : .clear, in: RoundedRectangle(cornerRadius: 7))
    .contentShape(Rectangle()).onHover { hovered = $0 }
    .accessibilityActions {
      if worker.canStop { Button("停止") { callbacks.onStopWorker(worker.id) } }
    }
  }
}

private struct InspectorHarnessIcon: View {
  let runtime: RuntimeKind?

  var body: some View {
    if let runtime {
      T3HarnessMark(runtime: runtime, size: 14)
    } else {
      Image(systemName: "cpu").foregroundStyle(Theme.Palette.textSecondary).accessibilityHidden(true)
    }
  }
}

private extension T3InspectorContextUsage {
  var tooltip: String {
    let used = (isEstimated ? "约 " : "") + usedTokens.formatted()
    let total = maxTokens.map { " / " + $0.formatted() } ?? ""
    return [
      "上下文  \(used)\(total)",
      "Input  \(inputTokens?.formatted() ?? "—")",
      "Cached  \(cachedInputTokens?.formatted() ?? "—")",
      "Output  \(outputTokens?.formatted() ?? "—")",
    ].joined(separator: "\n")
  }
}

private struct T3InspectorMachineMetricsView: View {
  let workingDirectory: String
  @State private var load: T3InspectorMachineLoad?
  @State private var sampler = MachineLoadSampler()

  var body: some View {
    Group {
      if let load {
        Hairline().padding(.vertical, 8)
        Grid(horizontalSpacing: 6, verticalSpacing: 0) {
          MachineMetricRows(load: load)
        }.padding(.horizontal, 6)
      }
    }
    .task(id: workingDirectory) {
      let diskPath = workingDirectory.isEmpty ? "/" : workingDirectory
      while !Task.isCancelled {
        let sample = await sampler.sample(diskPath: diskPath)
        guard !Task.isCancelled else { return }
        let next = T3InspectorMachineLoad(
          cpuPercent: sample.cpuPercent,
          memoryUsedBytes: sample.memoryUsedBytes,
          memoryTotalBytes: sample.memoryTotalBytes,
          diskUsedBytes: sample.diskUsedBytes,
          diskTotalBytes: sample.diskTotalBytes)
        if load != next { load = next }
        try? await Task.sleep(for: .seconds(5))
      }
    }
  }
}

private struct MachineMetricRows: View {
  let load: T3InspectorMachineLoad

  var body: some View {
    let cpu = load.cpuPercent
    MetricRow(label: "CPU", fraction: cpu / 100,
      value: cpu.isFinite ? String(format: "%.0f%%", cpu) : "—")
    storage("内存", used: load.memoryUsedBytes, total: load.memoryTotalBytes, unit: 1_073_741_824, digits: 1)
    storage("磁盘", used: load.diskUsedBytes, total: load.diskTotalBytes, unit: 1_000_000_000, digits: 0)
  }

  private func storage(_ label: String, used: UInt64, total: UInt64, unit: Double, digits: Int) -> some View {
    let fraction = total > 0 ? Double(used) / Double(total) : nil
    let value = String(format: "%.*f GB / %.*f GB", digits, Double(used) / unit, digits, Double(total) / unit)
    return MetricRow(label: label, fraction: fraction, value: total > 0 ? value : "—")
  }
}

private struct MetricRow: View {
  let label: String
  let fraction: Double?
  let value: String
  var dangerAt = 0.92

  private var progress: Double {
    guard let fraction, fraction.isFinite else { return 0 }
    return min(1, max(0, fraction))
  }

  private var tint: Color {
    if progress >= dangerAt { return Theme.Palette.danger }
    if progress >= 0.8 { return Theme.Palette.warning }
    return Theme.Palette.inspectorBarFill
  }

  var body: some View {
    GridRow {
      Text(label).inspectorDetail().frame(width: 46, height: 28, alignment: .leading)
      Capsule().fill(Theme.Palette.inspectorBarTrack)
        .overlay(alignment: .leading) {
          Capsule().fill(tint).scaleEffect(x: progress, y: 1, anchor: .leading)
        }
        .frame(minWidth: 22).frame(height: 3)
      Text(value).inspectorDetail().monospaced().minimumScaleFactor(0.8).layoutPriority(1)
        .gridColumnAlignment(.trailing)
    }
    .accessibilityElement(children: .combine)
  }
}
