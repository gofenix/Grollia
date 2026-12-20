import LokiCore
import SwiftUI

struct BreathingDot: View {
  var size: CGFloat = 6
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ZStack {
      if !reduceMotion { BreathingHalo(size: size) }
      Circle().fill(Theme.Palette.textPrimary.opacity(0.68)).frame(width: size, height: size)
    }
    .frame(width: size + 6, height: size + 6)
    .accessibilityHidden(true)
  }
}

private struct BreathingHalo: View {
  let size: CGFloat
  @State private var expanded = false

  var body: some View {
    Circle().strokeBorder(Theme.Palette.textPrimary.opacity(0.26), lineWidth: 1)
      .frame(width: size + 6, height: size + 6)
      .scaleEffect(expanded ? 1 : 0.58)
      .opacity(expanded ? 0.18 : 0.56)
      .onAppear {
        withAnimation(.easeInOut(duration: Theme.Motion.dot / 2).repeatForever()) {
          expanded = true
        }
      }
  }
}

struct ShimmerText: ViewModifier {
  let isRunning: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content.overlay {
      // No animated view, schedule, or clock is mounted for settled rows.
      if isRunning && !reduceMotion {
        ShimmerSweep().mask { content }
          .allowsHitTesting(false).accessibilityHidden(true)
      }
    }
  }
}

private struct ShimmerSweep: View {
  @State private var sweeping = false

  var body: some View {
    GeometryReader { geometry in
      let width = geometry.size.width
      LinearGradient(colors: [.clear, Theme.Palette.textPrimary.opacity(0.55), .clear],
        startPoint: .bottomLeading, endPoint: .topTrailing)
        .frame(width: width * 0.65)
        .offset(x: sweeping ? width * 1.25 : -width)
    }
    .onAppear {
      withAnimation(.linear(duration: 2.2).repeatForever(autoreverses: false)) {
        sweeping = true
      }
    }
  }
}

struct PendingReplyStatus: View {
  var body: some View {
    HStack(spacing: 6) {
      BreathingDot()
      Text("思考中").font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textSecondary)
        .modifier(ShimmerText(isRunning: true))
    }
  }
}

struct LiveStatusLine: View {
  let activity: LiveActivity
  var compact = false

  var body: some View {
    HStack(spacing: compact ? 5 : 6) {
      if activity.stage == .waitingForApproval {
        Image(systemName: "hand.raised.fill").font(.system(size: 9)).foregroundStyle(Theme.Palette.warning)
      } else {
        BreathingDot(size: compact ? 5 : 6)
      }
      Text(activity.stage.label).foregroundStyle(Theme.Palette.textSecondary)
        .lineLimit(compact ? 1 : nil).contentTransition(.opacity)
        .modifier(ShimmerText(isRunning: activity.stage != .waitingForApproval))
      ElapsedLabel(startedAt: activity.startedAt, size: compact ? 10.5 : 11.5,
        prefix: compact ? "" : "· ", minimumSeconds: 4)
    }
    .font(Theme.Typography.meta)
    .gAnimation(Theme.Motion.settle(Theme.Motion.collapse), value: activity.stage)
    .accessibilityElement(children: .combine)
  }
}

struct ElapsedLabel: View {
  let startedAt: Date
  let size: CGFloat
  var prefix: String = ""
  var minimumSeconds: TimeInterval = 0

  var body: some View {
    SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { context in
      let elapsed = max(0, context.date.timeIntervalSince(startedAt))
      if elapsed >= minimumSeconds {
        Text(prefix + formatElapsed(elapsed)).font(.system(size: size)).monospacedDigit()
          .foregroundStyle(Theme.Palette.textTertiary)
          .contentTransition(.numericText())
          .gAnimation(Theme.Motion.settle(0.22), value: Int(elapsed))
      }
    }
  }
}

struct RoutineSection: View {
  let threadID: UUID
  let store: SessionStore
  let workers: [WorkspaceMessage]
  let jumpTo: (UUID) -> Void
  private var workspace: WorkspaceClient { store.workspaceClient }
  private var thread: WorkspaceThread {
    workspace.conversation(threadID)?.thread ?? workspace.thread(threadID) ?? WorkspaceThread(
      id: threadID, title: "", kind: .direct, createdAt: .now, updatedAt: .now, archived: true,
      hasUnreadTaskUpdate: nil, hasUnreadTaskFailure: nil, firstUnreadReplySequence: nil,
      savedTasks: [], members: [], draft: "", workingDirectory: "", binaryPath: "", agentID: nil,
      preview: "", harnessBinaries: [:], messageCount: 0)
  }
  private var bot: WorkspaceAgent? { workspace.bot(of: thread) }
  @Environment(\.calendar) private var calendar
  @Environment(\.locale) private var locale
  @Environment(\.timeZone) private var timeZone
  @State private var editor: Editor?
  @State private var pendingRemoval: BotTask?

  private enum Editor: Identifiable {
    case create
    case edit(BotTask)

    var id: String { task?.id.uuidString ?? "new" }
    var task: BotTask? {
      guard case .edit(let task) = self else { return nil }
      return task
    }
  }

  var body: some View {
    let tasks = thread.savedTasks
    let running = Set(workers.compactMap(\.savedTaskID))
    let previous = tasks.isEmpty ? [:] : lastRuns()
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("常用任务").font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textSecondary)
          .accessibilityAddTraits(.isHeader)
        Spacer(minLength: 8)
        Button("添加") { editor = .create }
          .buttonStyle(.plain).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
          .disabled(thread.archived).accessibilityLabel("添加常用任务")
      }
      VStack(alignment: .leading, spacing: 7) {
        if !thread.archived, bot?.enabled == false {
          Text("Bot 已停用，自动常用任务已暂停。仍可手动运行。")
            .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
        }
        if tasks.isEmpty {
          Button { editor = .create } label: {
            HStack(spacing: 10) {
              Image(systemName: "clock.arrow.circlepath").font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.Palette.textSecondary)
              Text("创建常用任务").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textPrimary)
              Spacer(minLength: 8)
              Image(systemName: "chevron.right").font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.Palette.textTertiary)
            }
            .padding(.horizontal, 12).padding(.vertical, 12).contentShape(Rectangle())
          }
          .buttonStyle(PressableButtonStyle()).disabled(thread.archived)
        }
        ForEach(tasks) { task in
          routineRow(task, running: running.contains(task.id), last: previous[task.id])
        }
      }
      .insetCard()
    }
    .sheet(item: $editor) { selected in
      RoutineEditorSheet(threadID: threadID, store: store, task: selected.task)
    }
    .alert("移除常用任务？", isPresented: Binding(get: { pendingRemoval != nil },
      set: { if !$0 { pendingRemoval = nil } }), presenting: pendingRemoval) { task in
        Button("取消", role: .cancel) {}
        Button("移除常用任务", role: .destructive) {
          _ = workspace.apply(.removeTask(threadID: threadID, taskID: task.id))
        }
      } message: { task in
        Text("「\(task.name)」不会再自动运行。聊天记录会保留，已提交的运行不会停止。")
      }
  }

  private func lastRuns() -> [UUID: WorkspaceMessage] {
    var workers: [UUID: WorkspaceMessage] = [:]
    for message in workspace.messages(in: threadID) where !message.hidden {
      if let id = message.savedTaskID, let status = message.run?.status, status != .running {
        if workers[id].map({ $0.sequence < message.sequence }) ?? true { workers[id] = message }
      }
    }
    return workers
  }

  private func routineRow(_ task: BotTask, running: Bool, last: WorkspaceMessage?) -> some View {
    HStack(alignment: .top, spacing: 8) {
      FeatureGlyph(symbol: task.dailyMinute == nil ? "bolt" : "calendar", color: .teal)
      VStack(alignment: .leading, spacing: 3) {
        Text(task.name).font(Theme.Typography.metaMedium).lineLimit(2)
        Text(scheduleLabel(task)).foregroundStyle(Theme.Palette.textSecondary)
        if running {
          Text("正在处理此常用任务").foregroundStyle(Theme.Palette.textSecondary)
        }
        if let last {
          Button { jumpTo(last.id) } label: {
            Label(lastRunLabel(last), systemImage: "arrow.up.right")
              .multilineTextAlignment(.leading)
          }
          .buttonStyle(.borderless).font(Theme.Typography.meta).help("回到聊天中的运行结果")
        } else {
          Text("尚未运行").foregroundStyle(Theme.Palette.textTertiary)
        }
      }.font(Theme.Typography.meta)
      Spacer(minLength: 0)
      Menu {
        Button("立即运行", systemImage: "play.fill") {
          _ = workspace.apply(.runTask(threadID: threadID, taskID: task.id))
        }
          .disabled(thread.archived || running)
        Button("编辑常用任务", systemImage: "pencil") { editor = .edit(task) }
          .disabled(thread.archived || running)
        if task.dailyMinute != nil {
          Button(task.nextRun == nil ? "恢复每日运行" : "暂停每日运行",
            systemImage: task.nextRun == nil ? "play.circle" : "pause.circle") {
            _ = workspace.apply(.pauseTask(
              threadID: threadID, taskID: task.id, paused: task.nextRun != nil))
          }
          .disabled(thread.archived)
        }
        Divider()
        Button("移除常用任务…", systemImage: "trash", role: .destructive) { pendingRemoval = task }
        .disabled(thread.archived)
      } label: { Image(systemName: "ellipsis") }
      .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .accessibilityLabel("\(task.name)的更多操作")
    }
  }

  private func scheduleLabel(_ task: BotTask) -> String {
    if thread.archived { return "会话已归档" }
    guard task.dailyMinute != nil else { return "仅手动运行" }
    guard let next = task.nextRun else { return "每日运行已暂停" }
    if bot?.enabled == false { return "随 Bot 暂停" }
    return "下次 · \(shortDate(next))"
  }

  private func lastRunLabel(_ last: WorkspaceMessage) -> String {
    let status = switch last.run?.status {
    case .failed, .unavailable: "上次未完成"
    case .cancelled: "上次已停止"
    default: "上次完成"
    }
    return "\(status) · \(shortDate(last.createdAt))"
  }

  private func shortDate(_ date: Date) -> String {
    date.formatted(Date.FormatStyle(date: .numeric, time: .shortened,
      locale: locale, calendar: calendar, timeZone: timeZone))
  }
}

struct RoutineEditorSheet: View {
  let threadID: UUID
  let store: SessionStore
  let task: BotTask?
  @Environment(\.dismiss) private var dismiss
  @State private var name: String
  @State private var prompt: String
  @State private var daily: Bool
  @State private var time: Date
  @State private var savingFailed = false

  private var workspace: WorkspaceClient { store.workspaceClient }
  private var thread: WorkspaceThread {
    workspace.thread(threadID) ?? WorkspaceThread(
      id: threadID, title: "", kind: .direct, createdAt: .now, updatedAt: .now, archived: true,
      hasUnreadTaskUpdate: nil, hasUnreadTaskFailure: nil, firstUnreadReplySequence: nil,
      savedTasks: [], members: [], draft: "", workingDirectory: "", binaryPath: "", agentID: nil,
      preview: "", harnessBinaries: [:], messageCount: 0)
  }
  private var bot: WorkspaceAgent? { workspace.bot(of: thread) }

  init(threadID: UUID, store: SessionStore, initialPrompt: String = "", task: BotTask? = nil) {
    self.threadID = threadID
    self.store = store
    self.task = task
    _name = State(initialValue: task?.name ?? "")
    _prompt = State(initialValue: task?.prompt ?? initialPrompt)
    _daily = State(initialValue: task?.dailyMinute != nil)
    let minute = task?.dailyMinute ?? (9 * 60)
    _time = State(initialValue: Calendar.current.nextDate(after: .now,
      matching: DateComponents(hour: minute / 60, minute: minute % 60, second: 0),
      matchingPolicy: .strict) ?? .now)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 9) {
        FeatureGlyph(symbol: "calendar.badge.plus", color: .teal, size: 34)
        Text(task == nil ? "添加常用任务" : "编辑常用任务").font(Theme.Typography.h2)
      }
      TextField("任务名称", text: $name)
      TextField("要让 Bot 定期或按需做什么？", text: $prompt, axis: .vertical).lineLimit(3...8)
      Toggle("每天运行", isOn: $daily)
      if daily {
        DatePicker("运行时间", selection: $time, displayedComponents: .hourAndMinute)
        Text("使用本机时间。仅在 Mac 和 Loki 保持运行时调度。").font(Theme.Typography.meta).foregroundStyle(.secondary)
        if let task, task.dailyMinute != nil, task.nextRun == nil {
          Text("此常用任务已暂停。保存不会自动恢复。").font(Theme.Typography.meta).foregroundStyle(.secondary)
        } else if bot?.enabled == false {
          Text("Bot 已停用。重新启用后才会自动运行。").font(Theme.Typography.meta).foregroundStyle(.secondary)
        }
      }
      if savingFailed {
        Text("未能保存。请确认常用任务没有正在运行后重试。").font(Theme.Typography.meta).foregroundStyle(Theme.Palette.danger)
      }
      HStack {
        Spacer()
        Button("取消") { dismiss() }
          .buttonStyle(QuietChipStyle()).keyboardShortcut(.cancelAction)
        Button("保存", action: save).buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.defaultAction)
          .disabled(thread.archived || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(22).frame(width: 400)
    .background(Theme.Palette.canvas)
  }

  private func save() {
    let components = Calendar.current.dateComponents([.hour, .minute], from: time)
    let minute = (components.hour ?? 0) * 60 + (components.minute ?? 0)
    if workspace.apply(.teachTask(
      threadID: threadID, editing: task?.id, name: name, prompt: prompt,
      dailyMinute: daily ? minute : nil)).succeeded {
      dismiss()
    } else {
      savingFailed = true
    }
  }
}
