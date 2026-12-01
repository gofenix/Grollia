import IoriCore
import SwiftUI

/// Subtle pulsing indicator for live turns and background workers.
struct BreathingDot: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var pulse = false
  var size: CGFloat = 6

  var body: some View {
    Circle()
      .fill(Theme.Palette.textSecondary)
      .frame(width: size, height: size)
      .opacity(reduceMotion ? 0.65 : (pulse ? 1 : 0.35))
      .onAppear {
        guard !reduceMotion else { return }
        // `dot` is the full .35 → 1 → .35 cycle. Autoreverse covers one half.
        withAnimation(.easeInOut(duration: Theme.Motion.dot / 2).repeatForever(autoreverses: true)) {
          pulse = true
        }
      }
      .accessibilityHidden(true)
  }
}

/// The one line that answers "what is it doing right now".
///
/// It sits in the caption slot of the reply that is streaming, so the stage it
/// shows becomes the finished caption in place: nothing appears above the
/// composer, and no bar has to slide away when the turn ends.
struct LiveCaption: View {
  let activity: LiveActivity

  var body: some View {
    HStack(spacing: 6) {
      indicator
      Text(activity.stage.label).foregroundStyle(Theme.Palette.textSecondary)
        .contentTransition(.opacity)
      ElapsedLabel(startedAt: activity.startedAt, size: 11.5, prefix: "· ", minimumSeconds: 4)
    }
    .font(Theme.Typography.meta)
    .gAnimation(Theme.Motion.settle(Theme.Motion.collapse), value: activity.stage)
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder private var indicator: some View {
    if activity.stage == .waitingForApproval {
      Image(systemName: "hand.raised.fill").foregroundStyle(Theme.Palette.warning)
        .font(.system(size: 9))
    } else {
      BreathingDot()
    }
  }
}

/// The sidebar variant: one compact line replacing the preview while a bot works.
struct LiveStatusLine: View {
  let activity: LiveActivity
  var showSender = false

  var body: some View {
    HStack(spacing: 5) {
      if activity.stage == .waitingForApproval {
        Image(systemName: "hand.raised.fill").foregroundStyle(Theme.Palette.warning)
          .font(.system(size: 9))
      } else {
        BreathingDot(size: 5)
      }
      Text(text).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
        .lineLimit(1).contentTransition(.opacity)
      ElapsedLabel(startedAt: activity.startedAt, size: 10.5, minimumSeconds: 4)
    }
    .gAnimation(Theme.Motion.settle(Theme.Motion.collapse), value: activity.stage)
    .accessibilityElement(children: .combine)
  }

  private var text: String {
    let label = activity.stage.label
    guard showSender, let sender = activity.sender, !sender.isEmpty else { return label }
    return "\(sender) · \(label)"
  }
}

/// Elapsed time that re-renders every second without waking the whole timeline.
///
/// Not private: the transcript's status caption shows the same clock beside a
/// background task, and two copies of a ticking label would drift apart.
struct ElapsedLabel: View {
  let startedAt: Date
  let size: CGFloat
  var prefix: String = ""
  var minimumSeconds: TimeInterval = 0

  var body: some View {
    SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { context in
      let elapsed = max(0, context.date.timeIntervalSince(startedAt))
      if elapsed >= minimumSeconds {
        Text(prefix + formatElapsed(elapsed))
          .font(.system(size: size)).monospacedDigit()
          .foregroundStyle(Theme.Palette.textTertiary)
      }
    }
  }
}

/// Saved commands live beside the activity they create, not among Bot settings.
struct RoutineSection: View {
  let thread: ChatThread
  let store: SessionStore
  let workers: [Message]
  let jumpTo: (UUID) -> Void
  @State private var editor: Editor?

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
        Text("例程").font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textSecondary)
          .accessibilityAddTraits(.isHeader)
        Spacer(minLength: 8)
        Button("教一个任务", systemImage: "plus") { editor = .create }
          .buttonStyle(.borderless)
          .font(Theme.Typography.meta)
          .disabled(thread.archived)
      }
      VStack(alignment: .leading, spacing: 9) {
        if tasks.isEmpty {
          Text("把常用任务保存下来，随时运行，或在这台 Mac 上每天运行。")
            .font(Theme.Typography.meta).foregroundStyle(.secondary)
        }
        ForEach(tasks) { task in
          routineRow(task, running: running.contains(task.id), last: previous[task.id])
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .gSurface(Theme.Metrics.radiusCard)
      .gHairlineBorder(Theme.Metrics.radiusCard)
    }
    .sheet(item: $editor) { selected in
      RoutineEditorSheet(thread: thread, store: store, task: selected.task)
    }
  }

  private func lastRuns() -> [UUID: Message] {
    var workers: [UUID: Message] = [:]
    var outcomes: [UUID: Message] = [:]
    for message in thread.messages where !message.hidden {
      if let id = message.savedTaskID, let status = message.run?.status, status != .running {
        if workers[id].map({ $0.sequence < message.sequence }) ?? true { workers[id] = message }
      } else if message.isWorkerResult, let id = message.workerTaskID ?? message.replyToID {
        if outcomes[id].map({ $0.sequence < message.sequence }) ?? true { outcomes[id] = message }
      }
    }
    return workers.mapValues { outcomes[$0.id] ?? $0 }
  }

  private func routineRow(_ task: BotTask, running: Bool, last: Message?) -> some View {
    HStack(alignment: .top, spacing: 8) {
      FeatureGlyph(symbol: task.dailyMinute == nil ? "bolt" : "calendar", color: .violet)
      VStack(alignment: .leading, spacing: 4) {
        Text(task.name).font(Theme.Typography.metaMedium).lineLimit(2)
        Text(scheduleLabel(task)).font(Theme.Typography.meta).foregroundStyle(.secondary)
        if running {
          Text("正在处理此例程").font(Theme.Typography.meta).foregroundStyle(.secondary)
        }
        if let last {
          Button { jumpTo(last.id) } label: {
            Label(lastRunLabel(last), systemImage: "arrow.up.right")
              .multilineTextAlignment(.leading)
          }
          .buttonStyle(.borderless)
          .font(Theme.Typography.meta)
          .help("回到聊天中的运行结果")
        } else {
          Text("尚未运行").font(Theme.Typography.meta).foregroundStyle(.secondary)
        }
      }
      Spacer(minLength: 0)
      Menu {
        Button("立即运行", systemImage: "play.fill") { store.runTask(task.id, in: thread) }
          .disabled(thread.archived || running)
        Button("编辑例程", systemImage: "pencil") { editor = .edit(task) }
          .disabled(thread.archived || running)
        if task.dailyMinute != nil {
          Button(task.nextRun == nil ? "恢复每日运行" : "暂停每日运行",
            systemImage: task.nextRun == nil ? "play.circle" : "pause.circle") {
            store.pauseTask(task.id, paused: task.nextRun != nil, in: thread)
          }
          .disabled(thread.archived)
        }
      } label: { Image(systemName: "ellipsis") }
      .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .accessibilityLabel("\(task.name)的更多操作")
    }
  }

  private func scheduleLabel(_ task: BotTask) -> String {
    if thread.archived { return "会话已归档" }
    if let next = task.nextRun {
      return "下次 · \(next.formatted(date: .abbreviated, time: .shortened))"
    }
    return task.dailyMinute == nil ? "仅手动运行" : "每日运行已暂停"
  }

  private func lastRunLabel(_ last: Message) -> String {
    let status: String
    switch last.run?.status {
    case .failed, .unavailable: status = "上次未完成"
    case .cancelled: status = "上次已停止"
    default: status = last.isWorkerFailure ? "上次未完成" : "上次完成"
    }
    return "\(status) · \(last.createdAt.formatted(date: .abbreviated, time: .shortened))"
  }
}

struct RoutineEditorSheet: View {
  let thread: ChatThread
  let store: SessionStore
  let task: BotTask?
  @Environment(\.dismiss) private var dismiss
  @State private var name: String
  @State private var prompt: String
  @State private var daily: Bool
  @State private var time: Date
  @State private var savingFailed = false

  init(thread: ChatThread, store: SessionStore, initialPrompt: String = "", task: BotTask? = nil) {
    self.thread = thread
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
        FeatureGlyph(symbol: "calendar.badge.plus", color: .violet, size: 34)
        Text(task == nil ? "教一个任务" : "编辑例程").font(Theme.Typography.h2)
      }
      TextField("任务名称", text: $name)
      TextField("要让 Bot 做什么？", text: $prompt, axis: .vertical)
        .lineLimit(3...8)
      Toggle("每天运行", isOn: $daily)
      if daily {
        DatePicker("运行时间", selection: $time, displayedComponents: .hourAndMinute)
        Text("使用本机时间。仅在 Mac 和 Iori 保持运行时调度。")
          .font(Theme.Typography.meta).foregroundStyle(.secondary)
        if let task, task.dailyMinute != nil, task.nextRun == nil {
          Text("此例程已暂停。保存不会自动恢复。")
            .font(Theme.Typography.meta).foregroundStyle(.secondary)
        }
      }
      if savingFailed {
        Text("未能保存。请确认例程没有正在运行后重试。")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.danger)
      }
      HStack {
        Spacer()
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("保存例程", action: save).keyboardShortcut(.defaultAction)
          .disabled(thread.archived || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(22).frame(width: 400)
  }

  private func save() {
    let components = Calendar.current.dateComponents([.hour, .minute], from: time)
    let minute = (components.hour ?? 0) * 60 + (components.minute ?? 0)
    if store.teachTask(editing: task?.id, name: name, prompt: prompt,
      dailyMinute: daily ? minute : nil, in: thread) {
      dismiss()
    } else {
      savingFailed = true
    }
  }
}
