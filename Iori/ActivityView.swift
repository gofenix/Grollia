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

/// Grok-like caret at the tip of a streaming reply.
struct StreamingCaret: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var on = true

  var body: some View {
    RoundedRectangle(cornerRadius: 1, style: .continuous)
      .fill(Theme.Palette.textPrimary.opacity(0.72))
      .frame(width: 2, height: 14)
      .opacity(reduceMotion ? 0.7 : (on ? 1 : 0.15))
      .onAppear {
        guard !reduceMotion else { return }
        withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
          on = false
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

/// Built-in cadence jobs (look / tidy) live with other things that run, not in
/// durable Bot settings. Memory text itself stays editable under 设置.
struct HousekeepingSection: View {
  @Bindable var agent: Agent
  let thread: ChatThread
  let store: SessionStore
  /// Opens memory where it lives — 设置 — instead of hosting a second editor here.
  let openMemory: () -> Void
  @State private var scheduleNote: String?
  @State private var awaitingTidyResult = false

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("内务").font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textSecondary)
        .accessibilityAddTraits(.isHeader)
      VStack(alignment: .leading, spacing: 10) {
        if !thread.archived, !agent.enabled {
          Text("Bot 已停用，内务已暂停。仍可在设置里改灵魂与记忆。")
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
        }
        scheduleJob(
          title: "巡视",
          detail: "按节奏扫一眼工作区，把值得跟进的事列出来。",
          isOn: lookAroundOn,
          cadence: agent.lookAroundOn
            ? AnyView(cadenceMenu(LookAroundChoice.short(agent.lookAroundEvery)) {
              ForEach(LookAroundChoice.all, id: \.stored) { choice in
                Button(choice.label) { agent.lookAroundEvery = choice.stored }
              }
            }) : nil,
          status: lookStatus,
          disabled: thread.archived || !agent.enabled
        ) {
          Toggle("仅工作日", isOn: $agent.lookAroundWeekdays)
            .font(Theme.Typography.meta)
            .toggleStyle(.checkbox)
            .disabled(thread.archived || !agent.enabled)
          TextField("巡视重点（可选）", text: $agent.lookAroundFocus)
            .textFieldStyle(.plain)
            .font(Theme.Typography.meta)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(Theme.Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 7))
            .overlay(
              RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.Palette.hairline, lineWidth: 1))
          HStack(spacing: 8) {
            Button("立即巡视") {
              scheduleNote = store.runLookAroundNow(thread)
                ? nil
                : (store.errorMessage ?? "现在无法巡视。等当前回复结束后再试。")
            }
            .buttonStyle(QuietChipStyle())
            .disabled(thread.archived || !agent.enabled || lookRunning)
          }
          if !agent.lookSuggestions.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
              ForEach(Array(agent.lookSuggestions.enumerated()), id: \.element.id) { index, item in
                if index > 0 { Hairline().padding(.vertical, 6) }
                lookSuggestionRow(item)
              }
            }
            .padding(.top, 2)
          }
        }

        Hairline().padding(.vertical, 2)

        scheduleJob(
          title: "记忆整理",
          detail: "从近期对话提炼事实，写入设置里的记忆。",
          isOn: tidyOn,
          cadence: agent.tidyOn
            ? AnyView(cadenceMenu(TidyChoice.label(agent.tidyEvery)) {
              Button("每晚") { agent.tidyEvery = "night" }
              Button("每周") { agent.tidyEvery = "week" }
            }) : nil,
          status: tidyStatus,
          disabled: thread.archived || !agent.enabled
        ) {
          HStack(spacing: 8) {
            Button("立即整理") {
              if store.runTidyNow(agent) {
                scheduleNote = nil
                awaitingTidyResult = true
              } else {
                scheduleNote = store.errorMessage ?? "现在无法整理。等当前回复结束后再试。"
              }
            }
            .buttonStyle(QuietChipStyle())
            .disabled(thread.archived || !agent.enabled || tidyRunning)
            Button("查看记忆") { openMemory() }
              .buttonStyle(QuietChipStyle())
              .help("在设置中打开记忆")
            if agent.tidyUndo != nil {
              Button("撤销上次") { _ = store.undoTidy(agent) }
                .buttonStyle(QuietChipStyle())
            }
          }
          if !agent.tidyError.isEmpty {
            Text(agent.tidyError)
              .font(Theme.Typography.meta)
              .foregroundStyle(Theme.Palette.danger)
              .fixedSize(horizontal: false, vertical: true)
          }
        }

        if let scheduleNote {
          Text(scheduleNote)
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .gSurface(Theme.Metrics.radiusCard)
      .gHairlineBorder(Theme.Metrics.radiusCard)
    }
    .onChange(of: tidyRunning) { _, running in
      guard awaitingTidyResult, !running else { return }
      awaitingTidyResult = false
      if agent.tidyError.isEmpty { openMemory() }
    }
    .onChange(of: agent.lookAroundEvery) { _, _ in store.save() }
    .onChange(of: agent.lookAroundFocus) { _, _ in store.save() }
    .onChange(of: agent.lookAroundWeekdays) { _, _ in store.save() }
    .onChange(of: agent.tidyEvery) { _, _ in store.save() }
  }

  private func latestScheduleNote(kind: String) -> String? {
    thread.orderedMessages.last {
      $0.scheduleRaw == kind && $0.role == .assistant && !$0.hidden && !$0.text.isEmpty
    }?.text
  }

  private var lookAroundOn: Binding<Bool> {
    Binding(get: { agent.lookAroundOn }, set: { on in
      agent.lookAroundOn = on
      scheduleNote = nil
      store.save()
    })
  }
  private var tidyOn: Binding<Bool> {
    Binding(get: { agent.tidyOn }, set: { on in
      agent.tidyOn = on
      if on { agent.tidyError = "" }
      scheduleNote = nil
      store.save()
    })
  }

  private var lookRunning: Bool {
    thread.messages.contains {
      $0.scheduleRaw == "look" && $0.role == .assistant && $0.run?.status == .running
    }
  }
  private var tidyRunning: Bool {
    thread.messages.contains {
      $0.scheduleRaw == "tidy" && $0.role == .assistant && $0.run?.status == .running
    }
  }
  private var lookStatus: String? {
    if lookRunning { return "正在巡视…" }
    return latestScheduleNote(kind: "look")
  }
  private var tidyStatus: String? {
    if tidyRunning { return "正在整理…" }
    if let note = latestScheduleNote(kind: "tidy"),
      note.hasPrefix("记了") || note.hasPrefix("整理") || note.contains("都还在")
        || note == "记忆无需更新"
    {
      return note
    }
    return nil
  }

  @ViewBuilder
  private func scheduleJob<Extras: View>(
    title: String, detail: String, isOn: Binding<Bool>, cadence: AnyView?,
    status: String?, disabled: Bool, @ViewBuilder extras: () -> Extras
  ) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .top, spacing: 10) {
        VStack(alignment: .leading, spacing: 3) {
          Text(title)
            .font(Theme.Typography.metaMedium)
            .foregroundStyle(Theme.Palette.textPrimary)
          Text(detail)
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 8)
        if let cadence, isOn.wrappedValue {
          cadence
        }
        Toggle(title, isOn: isOn).labelsHidden().disabled(disabled)
      }
      if isOn.wrappedValue {
        VStack(alignment: .leading, spacing: 8) { extras() }
          .transition(.opacity.combined(with: .move(edge: .top)))
      }
      if let status {
        Text(status)
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textTertiary)
      }
    }
  }

  private func cadenceMenu<Content: View>(
    _ label: String, @ViewBuilder content: () -> Content
  ) -> some View {
    Menu(content: content) {
      HStack(spacing: 4) {
        Text(label)
        Image(systemName: "chevron.up.chevron.down")
          .font(.system(size: 8, weight: .semibold))
      }
      .font(Theme.Typography.meta)
      .foregroundStyle(Theme.Palette.textSecondary)
      .padding(.horizontal, 8).padding(.vertical, 4)
      .background(Theme.Palette.surfaceRaised, in: Capsule())
      .overlay(Capsule().strokeBorder(Theme.Palette.hairline, lineWidth: 1))
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
  }

  private func lookSuggestionRow(_ item: BotSuggestion) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(item.title)
        .font(Theme.Typography.metaMedium)
        .foregroundStyle(Theme.Palette.textPrimary)
      if !item.why.isEmpty {
        Text(item.why)
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      HStack(spacing: 8) {
        if !item.ask.isEmpty {
          Button("发给它") { _ = store.send(item.ask, in: thread, preservingDraft: true) }
            .buttonStyle(QuietChipStyle())
            .disabled(thread.archived)
        }
        Button("忽略") { store.dismissLookSuggestion(item.id, agent: agent) }
          .buttonStyle(QuietChipStyle())
      }
    }
  }
}

private enum LookAroundChoice {
  static let all: [(stored: String, label: String, short: String)] = [
    ("4h", "每 4 小时 · 8:00–20:00", "每 4 小时"),
    ("2h", "每 2 小时 · 8:00–20:00", "每 2 小时"),
    ("twice", "每天两次 · 8:00 / 13:00", "每天两次"),
    ("morning", "每天早上 · 8:00", "每天早上"),
  ]
  static func short(_ stored: String) -> String {
    all.first { $0.stored == stored }?.short ?? "每 4 小时"
  }
}

private enum TidyChoice {
  static func label(_ stored: String) -> String { stored == "week" ? "每周" : "每晚" }
}

/// Saved commands live beside the activity they create, not among Bot settings.
struct RoutineSection: View {
  let thread: ChatThread
  let store: SessionStore
  let workers: [Message]
  let jumpTo: (UUID) -> Void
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
          .buttonStyle(.plain)
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary)
          .disabled(thread.archived)
          .accessibilityLabel("添加常用任务")
      }
      VStack(alignment: .leading, spacing: 7) {
        if !thread.archived, thread.agent?.enabled == false {
          Text("Bot 已停用，自动常用任务已暂停。仍可手动运行。")
            .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
        }
        if tasks.isEmpty {
          // Grok: an empty routine list is one "Create a routine" row.
          Button { editor = .create } label: {
            HStack(spacing: 10) {
              Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.Palette.textSecondary)
              Text("创建常用任务")
                .font(Theme.Typography.meta)
                .foregroundStyle(Theme.Palette.textPrimary)
              Spacer(minLength: 8)
              Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.Palette.textTertiary)
            }
            .padding(.horizontal, 12).padding(.vertical, 12)
            .contentShape(Rectangle())
          }
          .buttonStyle(PressableButtonStyle())
          .disabled(thread.archived)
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
    .alert("移除常用任务？", isPresented: Binding(get: { pendingRemoval != nil },
      set: { if !$0 { pendingRemoval = nil } }), presenting: pendingRemoval) { task in
        Button("取消", role: .cancel) {}
        Button("移除常用任务", role: .destructive) { store.removeTask(task.id, in: thread) }
      } message: { task in
        Text("「\(task.name)」不会再自动运行。聊天记录会保留，已提交的运行不会停止。")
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
      FeatureGlyph(symbol: task.dailyMinute == nil ? "bolt" : "calendar", color: .teal)
      VStack(alignment: .leading, spacing: 3) {
        Text(task.name).font(Theme.Typography.metaMedium).lineLimit(2)
        Text(scheduleLabel(task)).font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary)
        if running {
          Text("正在处理此常用任务").font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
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
          Text("尚未运行").font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textTertiary)
        }
      }
      Spacer(minLength: 0)
      Menu {
        Button("立即运行", systemImage: "play.fill") { store.runTask(task.id, in: thread) }
          .disabled(thread.archived || running)
        Button("编辑常用任务", systemImage: "pencil") { editor = .edit(task) }
          .disabled(thread.archived || running)
        if task.dailyMinute != nil {
          Button(task.nextRun == nil ? "恢复每日运行" : "暂停每日运行",
            systemImage: task.nextRun == nil ? "play.circle" : "pause.circle") {
            store.pauseTask(task.id, paused: task.nextRun != nil, in: thread)
          }
          .disabled(thread.archived)
        }
        Divider()
        Button("移除常用任务…", systemImage: "trash", role: .destructive) {
          pendingRemoval = task
        }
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
    if thread.agent?.enabled == false { return "随 Bot 暂停" }
    return "下次 · \(shortDate(next))"
  }

  private func lastRunLabel(_ last: Message) -> String {
    let status: String
    switch last.run?.status {
    case .failed, .unavailable: status = "上次未完成"
    case .cancelled: status = "上次已停止"
    default: status = last.isWorkerFailure ? "上次未完成" : "上次完成"
    }
    return "\(status) · \(shortDate(last.createdAt))"
  }

  private func shortDate(_ date: Date) -> String {
    date.formatted(Date.FormatStyle(date: .numeric, time: .shortened,
      locale: locale, calendar: calendar, timeZone: timeZone))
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
        FeatureGlyph(symbol: "calendar.badge.plus", color: .teal, size: 34)
        Text(task == nil ? "添加常用任务" : "编辑常用任务").font(Theme.Typography.h2)
      }
      TextField("任务名称", text: $name)
      TextField("要让 Bot 定期或按需做什么？", text: $prompt, axis: .vertical)
        .lineLimit(3...8)
      Toggle("每天运行", isOn: $daily)
      if daily {
        DatePicker("运行时间", selection: $time, displayedComponents: .hourAndMinute)
        Text("使用本机时间。仅在 Mac 和 Iori 保持运行时调度。")
          .font(Theme.Typography.meta).foregroundStyle(.secondary)
        if let task, task.dailyMinute != nil, task.nextRun == nil {
          Text("此常用任务已暂停。保存不会自动恢复。")
            .font(Theme.Typography.meta).foregroundStyle(.secondary)
        } else if thread.agent?.enabled == false {
          Text("Bot 已停用。重新启用后才会自动运行。")
            .font(Theme.Typography.meta).foregroundStyle(.secondary)
        }
      }
      if savingFailed {
        Text("未能保存。请确认常用任务没有正在运行后重试。")
          .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.danger)
      }
      HStack {
        Spacer()
        Button("取消") { dismiss() }
          .buttonStyle(QuietChipStyle())
          .keyboardShortcut(.cancelAction)
        Button("保存", action: save)
          .buttonStyle(PrimaryButtonStyle())
          .keyboardShortcut(.defaultAction)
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
    if store.teachTask(editing: task?.id, name: name, prompt: prompt,
      dailyMinute: daily ? minute : nil, in: thread) {
      dismiss()
    } else {
      savingFailed = true
    }
  }
}
