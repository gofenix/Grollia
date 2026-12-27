import AppKit
import LokiCore
import QuartzCore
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

private struct BreathingHalo: NSViewRepresentable {
  let size: CGFloat

  func makeNSView(context: Context) -> GPUBreathingHaloView {
    GPUBreathingHaloView(ringSize: size + 6)
  }

  func updateNSView(_ view: GPUBreathingHaloView, context: Context) {
    view.updateRingSize(size + 6)
    view.ensureAnimating()
  }
}

private final class GPUBreathingHaloView: NSView {
  private let ringLayer = CAShapeLayer()
  private var ringSize: CGFloat
  private static let animKey = "loki.breathingHalo"

  init(ringSize: CGFloat) {
    self.ringSize = ringSize
    super.init(frame: NSRect(x: 0, y: 0, width: ringSize, height: ringSize))
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    ringLayer.fillColor = nil
    ringLayer.lineWidth = 1
    ringLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
    layer?.addSublayer(ringLayer)
    updatePath()
    updateColor()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { nil }

  override var intrinsicContentSize: NSSize { NSSize(width: ringSize, height: ringSize) }

  func updateRingSize(_ next: CGFloat) {
    guard abs(ringSize - next) > 0.25 else { return }
    ringSize = next
    invalidateIntrinsicContentSize()
    updatePath()
  }

  override func layout() {
    super.layout()
    updatePath()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    updateColor()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil {
      ensureAnimating()
    } else {
      ringLayer.removeAnimation(forKey: Self.animKey)
    }
  }

  private func updatePath() {
    let diameter = max(1, ringSize - 1)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    ringLayer.bounds = CGRect(x: 0, y: 0, width: ringSize, height: ringSize)
    ringLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
    ringLayer.path = CGPath(ellipseIn: CGRect(x: 0.5, y: 0.5, width: diameter, height: diameter), transform: nil)
    CATransaction.commit()
  }

  private func updateColor() {
    effectiveAppearance.performAsCurrentDrawingAppearance {
      ringLayer.strokeColor = NSColor(Theme.Palette.textPrimary.opacity(0.26)).cgColor
    }
  }

  func ensureAnimating() {
    guard window != nil, ringLayer.animation(forKey: Self.animKey) == nil else { return }
    let scale = CABasicAnimation(keyPath: "transform.scale")
    scale.fromValue = 0.58
    scale.toValue = 1.0
    let opacity = CABasicAnimation(keyPath: "opacity")
    opacity.fromValue = 0.56
    opacity.toValue = 0.18
    let group = CAAnimationGroup()
    group.animations = [scale, opacity]
    group.duration = Theme.Motion.dot / 2
    group.autoreverses = true
    group.repeatCount = .infinity
    group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    group.isRemovedOnCompletion = false
    ringLayer.add(group, forKey: Self.animKey)
  }
}

struct ShimmerText: ViewModifier {
  let isRunning: Bool
  func body(content: Content) -> some View { content }
}

/// GPU-composited label pulse for running status lines (zero SwiftUI layout ticks).
struct GPUShimmerLabel: NSViewRepresentable {
  let text: String
  var fontSize: CGFloat = 11.5
  var weight: NSFont.Weight = .regular
  var italic: Bool = false
  var color: NSColor = NSColor(Theme.Palette.textSecondary)
  var lineLimit: Int? = 1
  var isRunning: Bool = true
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func makeNSView(context: Context) -> ShimmerTextField {
    let field = ShimmerTextField(labelWithString: text)
    field.wantsLayer = true
    field.layerContentsRedrawPolicy = .onSetNeedsDisplay
    field.drawsBackground = false
    field.isBezeled = false
    field.isEditable = false
    field.isSelectable = false
    field.setContentHuggingPriority(.required, for: .vertical)
    field.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    apply(to: field)
    return field
  }

  func updateNSView(_ field: ShimmerTextField, context: Context) {
    apply(to: field)
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: ShimmerTextField, context: Context) -> CGSize? {
    let natural = nsView.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)) ?? nsView.intrinsicContentSize
    if let limit = lineLimit, limit == 1 {
      let paddedWidth = ceil(natural.width) + 2
      let width = proposal.width.map { min(paddedWidth, max(0, $0)) } ?? paddedWidth
      return CGSize(width: width, height: ceil(natural.height))
    }
    if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth > 0 {
      let wrapped = nsView.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: proposedWidth, height: CGFloat.greatestFiniteMagnitude)) ?? natural
      return CGSize(width: min(ceil(wrapped.width), proposedWidth), height: ceil(wrapped.height))
    }
    return CGSize(width: ceil(natural.width), height: ceil(natural.height))
  }

  private func apply(to field: ShimmerTextField) {
    let base = NSFont.systemFont(ofSize: fontSize, weight: weight)
    let resolvedFont: NSFont = italic
      ? (NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask))
      : base
    if field.stringValue != text { field.stringValue = text }
    if field.font != resolvedFont { field.font = resolvedFont }
    if field.textColor != color { field.textColor = color }
    let singleLine = lineLimit == 1
    if field.usesSingleLineMode != singleLine { field.usesSingleLineMode = singleLine }
    field.maximumNumberOfLines = lineLimit ?? 0
    field.lineBreakMode = singleLine ? .byTruncatingTail : .byWordWrapping
    field.setShimmering(isRunning && !reduceMotion)
  }
}

final class ShimmerTextField: NSTextField {
  private var shouldShimmer = false
  private static let animKey = "loki.shimmerOpacity"

  func setShimmering(_ active: Bool) {
    shouldShimmer = active
    guard let layer else { return }
    if active && window != nil {
      if layer.animation(forKey: Self.animKey) == nil {
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1.0
        pulse.toValue = 0.42
        pulse.duration = 0.95
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulse.isRemovedOnCompletion = false
        layer.add(pulse, forKey: Self.animKey)
      }
    } else {
      layer.removeAnimation(forKey: Self.animKey)
      layer.opacity = 1.0
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    setShimmering(shouldShimmer)
  }
}

struct PendingReplyStatus: View {
  var startedAt: Date? = nil
  var label: String = "正在思考"

  var body: some View {
    HStack(spacing: 6) {
      BreathingDot(size: 6)
      GPUShimmerLabel(
        text: label == RunStage.thinking.label ? "正在思考" : label,
        fontSize: 12,
        color: NSColor(Theme.Palette.textSecondary),
        lineLimit: 1,
        isRunning: true)
      if let startedAt {
        ElapsedLabel(startedAt: startedAt, size: 11, prefix: "· ", minimumSeconds: 4)
      }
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
        Text(activity.stage.label).foregroundStyle(Theme.Palette.textSecondary)
          .lineLimit(1)
      } else {
        BreathingDot(size: compact ? 5 : 6)
        GPUShimmerLabel(
          text: activity.stage.label,
          fontSize: 11.5,
          color: NSColor(Theme.Palette.textSecondary),
          lineLimit: 1,
          isRunning: true)
      }
      ElapsedLabel(startedAt: activity.startedAt, size: compact ? 10.5 : 11.5,
        prefix: compact ? "" : "· ", minimumSeconds: 4)
    }
    .font(Theme.Typography.meta)
    .accessibilityElement(children: .combine)
  }
}

struct ElapsedLabel: View {
  let startedAt: Date
  let size: CGFloat
  var prefix: String = ""
  var minimumSeconds: TimeInterval = 0
  // Advances only when the text changes width, never on an ordinary tick.
  @State private var sizeRevision = 0

  var body: some View {
    ElapsedText(
      startedAt: startedAt, fontSize: size, prefix: prefix, minimumSeconds: minimumSeconds,
      sizeRevision: sizeRevision, onSizeChange: { sizeRevision &+= 1 })
  }
}

private struct ElapsedText: NSViewRepresentable {
  let startedAt: Date
  let fontSize: CGFloat
  let prefix: String
  let minimumSeconds: TimeInterval
  let sizeRevision: Int
  let onSizeChange: () -> Void

  func makeNSView(context: Context) -> ElapsedTextView {
    let view = ElapsedTextView()
    updateNSView(view, context: context)
    return view
  }

  func updateNSView(_ view: ElapsedTextView, context: Context) {
    view.onSizeChange = onSizeChange
    view.configure(
      startedAt: startedAt, fontSize: fontSize, prefix: prefix, minimumSeconds: minimumSeconds)
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: ElapsedTextView, context: Context) -> CGSize? {
    nsView.reportedSize = nsView.textSize
    return nsView.textSize
  }

  static func dismantleNSView(_ view: ElapsedTextView, coordinator: ()) {
    ElapsedClock.shared.remove(view)
  }
}

/// Draws its own text because `NSTextField` invalidates layout whenever its string changes.
private final class ElapsedTextView: NSView {
  private static let color = NSColor(Theme.Palette.textTertiary)

  var onSizeChange: (() -> Void)?
  /// The size SwiftUI last laid out.
  var reportedSize: NSSize?
  private(set) var textSize = NSSize.zero
  private var startedAt = Date.distantFuture
  private var fontSize: CGFloat = 0
  private var prefix = ""
  private var minimumSeconds: TimeInterval = 0
  private var font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
  private var text = ""
  /// The text with every digit replaced by zero. Monospaced digits make equal shapes equally wide.
  private var shape = ""

  override var isFlipped: Bool { true }
  override var intrinsicContentSize: NSSize { textSize }

  // Several labels sit inside buttons, which must keep receiving the click.
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func isAccessibilityElement() -> Bool { !text.isEmpty }
  override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
  override func accessibilityValue() -> Any? { text }

  func configure(startedAt: Date, fontSize: CGFloat, prefix: String, minimumSeconds: TimeInterval) {
    let fontChanged = self.fontSize != fontSize
    guard fontChanged || self.startedAt != startedAt || self.prefix != prefix
      || self.minimumSeconds != minimumSeconds else { return }
    self.startedAt = startedAt
    self.fontSize = fontSize
    self.prefix = prefix
    self.minimumSeconds = minimumSeconds
    if fontChanged { font = .monospacedDigitSystemFont(ofSize: fontSize, weight: .regular) }
    refresh(remeasure: fontChanged)
  }

  func tick() {
    refresh()
    guard let reportedSize, reportedSize != textSize else { return }
    self.reportedSize = textSize
    onSizeChange?()
  }

  private func refresh(remeasure: Bool = false) {
    let elapsed = TimeInterval(
      max(0, ElapsedClock.currentSecond - Int(startedAt.timeIntervalSinceReferenceDate.rounded())))
    let nextText = elapsed >= minimumSeconds ? prefix + formatElapsed(elapsed) : ""
    guard remeasure || nextText != text else { return }
    text = nextText
    needsDisplay = true
    let nextShape = String(nextText.map { $0.isNumber ? "0" : $0 })
    guard remeasure || nextShape != shape else { return }
    shape = nextShape
    let measured: NSSize = nextText.isEmpty ? .zero : attributedText.size()
    textSize = NSSize(width: ceil(measured.width), height: ceil(measured.height))
    invalidateIntrinsicContentSize()
  }

  private var attributedText: NSAttributedString {
    NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: Self.color])
  }

  override func draw(_ dirtyRect: NSRect) {
    guard !text.isEmpty else { return }
    attributedText.draw(at: .zero)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil {
      refresh()
      ElapsedClock.shared.add(self)
    } else {
      ElapsedClock.shared.remove(self)
    }
  }
}

/// One wake-up per second for every mounted elapsed label, and none when no label is mounted.
@MainActor private final class ElapsedClock {
  static let shared = ElapsedClock()
  private let views = NSHashTable<ElapsedTextView>.weakObjects()
  private var task: Task<Void, Never>?

  /// Whole seconds keep labels from skipping or repeating a value when a wake-up is slightly off.
  static var currentSecond: Int {
    Int((Date.timeIntervalSinceReferenceDate + 0.05).rounded(.down))
  }

  func add(_ view: ElapsedTextView) {
    views.add(view)
    guard task == nil else { return }
    task = Task {
      while !Task.isCancelled {
        let now = Date.timeIntervalSinceReferenceDate
        try? await Task.sleep(
          for: .seconds(now.rounded(.down) + 1 - now), tolerance: .milliseconds(20))
        guard !Task.isCancelled else { return }
        tick()
      }
    }
  }

  func remove(_ view: ElapsedTextView) {
    views.remove(view)
    if views.allObjects.isEmpty { stop() }
  }

  private func tick() {
    let mounted = views.allObjects
    if mounted.isEmpty { stop() }
    for view in mounted { view.tick() }
  }

  private func stop() {
    task?.cancel()
    task = nil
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
