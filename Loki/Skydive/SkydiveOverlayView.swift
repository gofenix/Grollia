import SwiftUI

struct SkydiveOverlayView: View {
  @Bindable var model: SkydiveViewModel
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var jobsExpanded = false

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      capsule
      if let request = model.pendingConfirmation {
        SkydiveConfirmCard(
          request: request,
          onApprove: { model.approveConfirmation() },
          onReject: { model.rejectConfirmation() }
        )
        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
      }
    }
    .padding(10)
    .frame(maxWidth: 420)
    .gAnimation(Theme.Motion.smooth, value: model.pendingConfirmation?.id)
    .gAnimation(Theme.Motion.snappy, value: model.phase)
    .gAnimation(Theme.Motion.snappy, value: jobsExpanded)
    .gAnimation(Theme.Motion.snappy, value: model.backgroundJobs.map(\.id))
    .gAnimation(Theme.Motion.snappy, value: model.fastPathBadge)
  }

  private var capsule: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .center, spacing: 10) {
        SkydiveVoiceOrb(
          phase: model.phase, micLevel: model.micLevel, speakerLevel: model.speakerLevel,
          muted: model.isMuted)
        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 6) {
            Text(model.previewCanvasActive ? "Skydive 预览" : model.phase.title)
              .font(Theme.Typography.headerTitle)
              .foregroundStyle(Theme.Palette.textPrimary)
            if let badge = holdBadge {
              Text(badge.title)
                .font(Theme.Typography.micro)
                .foregroundStyle(badge.color)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(badge.color.opacity(0.12), in: Capsule())
            }
            Spacer(minLength: 0)
          }
          if model.previewCanvasActive {
            Text("仅展示浮层，未开启麦克风").font(Theme.Typography.meta).foregroundStyle(.secondary)
          } else { captionBlock }
        }
        controls
      }

      if !model.previewCanvasActive { modeBar }

      if let fast = model.fastPathBadge, !fast.isEmpty {
        Text(fast)
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textPrimary)
          .padding(.horizontal, 8).padding(.vertical, 3)
          .background(Theme.Palette.surface, in: Capsule())
          .gHairlineBorder(999, color: Theme.Palette.composerRestingBorder)
          .transition(.opacity)
      }

      if !model.backgroundJobs.isEmpty {
        jobsStrip
      }

      if !model.previewCanvasActive, let error = model.errorMessage, !error.isEmpty {
        Text(error)
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.danger)
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
      }
      if !model.previewCanvasActive, model.globalHotkeyEnabled {
        Text("⌥Space 结束会话")
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textTertiary)
      }
    }
    .padding(.horizontal, 12).padding(.vertical, 10)
    .frame(maxWidth: 420, alignment: .leading)
    .background {
      let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
      shape
        .fill(Theme.Palette.composer)
        .glassEffect(.regular.tint(Theme.Palette.glassTint), in: shape)
    }
    .gHairlineBorder(24, color: Theme.Palette.composerRestingBorder)
    .shadow(color: Theme.Palette.menuShadowAmbient, radius: 18, y: 10)
    .shadow(color: Theme.Palette.menuShadowContact, radius: 2, y: 1)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Skydive \(model.phase.title)")
  }

  private var modeBar: some View {
    HStack(spacing: 4) {
      ForEach(SkydiveControlModeChoice.allCases) { choice in
        Button {
          Theme.Haptics.tap()
          model.setControlMode(choice)
        } label: {
          Text(choice.shortTitle)
            .font(Theme.Typography.micro)
            .foregroundStyle(
              model.controlMode == choice ? Theme.Palette.textPrimary : Theme.Palette.textTertiary)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(
              model.controlMode == choice ? Theme.Palette.surface : Color.clear, in: Capsule())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(choice.title)
        .accessibilityAddTraits(model.controlMode == choice ? .isSelected : [])
      }
      Spacer(minLength: 0)
      if let name = model.scopedAppName {
        Text("仅限 \(name)")
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textSecondary)
          .padding(.horizontal, 7).padding(.vertical, 3)
          .background(Theme.Palette.surface, in: Capsule())
          .lineLimit(1)
      }
    }
  }

  private var jobsStrip: some View {
    VStack(alignment: .leading, spacing: 6) {
      Button {
        Theme.Haptics.tap()
        jobsExpanded.toggle()
      } label: {
        HStack(spacing: 6) {
          Text("\(model.backgroundJobs.count) 个后台任务")
            .font(Theme.Typography.micro)
            .foregroundStyle(Theme.Palette.textPrimary)
          Spacer(minLength: 0)
          Image(systemName: jobsExpanded ? "chevron.up" : "chevron.down")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Theme.Palette.textTertiary)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Theme.Palette.surface, in: Capsule())
      }
      .buttonStyle(PressableButtonStyle())
      .accessibilityLabel("\(model.backgroundJobs.count) 个后台任务")

      if jobsExpanded {
        ForEach(model.backgroundJobs) { job in
          HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
              Text(job.title)
                .font(Theme.Typography.meta)
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineLimit(1)
              Text(job.status)
                .font(Theme.Typography.micro)
                .foregroundStyle(Theme.Palette.textTertiary)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button("停止") {
              Theme.Haptics.tap()
              model.stopBackgroundJob(job.id)
            }
            .buttonStyle(.borderless)
            .font(Theme.Typography.micro)
            .foregroundStyle(Theme.Palette.textSecondary)
          }
          .padding(.horizontal, 4)
        }
      }
    }
  }

  private var captionBlock: some View {
    VStack(alignment: .leading, spacing: 1) {
      ForEach(captionLines, id: \.self) { line in
        Text(line)
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary)
          .lineLimit(1)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .frame(minHeight: 30, alignment: .topLeading)
    .accessibilityLabel(captionLines.joined(separator: "，"))
  }

  private var captionLines: [String] {
    var lines: [String] = []
    let user = model.userCaption.trimmingCharacters(in: .whitespacesAndNewlines)
    let agent = model.agentCaption.trimmingCharacters(in: .whitespacesAndNewlines)
    let action = model.currentActionSummary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !user.isEmpty { lines.append("你  \(user)") }
    if !agent.isEmpty { lines.append("Loki  \(agent)") }
    if lines.count < 2, !action.isEmpty { lines.append(action) }
    if lines.isEmpty {
      lines.append(idleHint)
    }
    return Array(lines.suffix(2))
  }

  private var idleHint: String {
    switch model.phase {
    case .idle: "准备就绪"
    case .connecting: "正在接通语音"
    case .listening: model.isMuted ? "麦克风已静音" : "请直接说话"
    case .speaking: "正在回复"
    case .acting: "正在操作当前界面"
    case .softHeld: "语音已暂停，点继续恢复"
    case .humanHeld: "你已接管，点继续交还"
    case .confirming: "请在下方确认或取消"
    case .error: "会话出错"
    }
  }

  private var holdBadge: (title: String, color: Color)? {
    switch model.phase {
    case .softHeld: ("暂停", Theme.Palette.warning)
    case .humanHeld: ("接管", Theme.Palette.danger)
    default: nil
    }
  }

  private var controls: some View {
    HStack(spacing: 4) {
      if !model.previewCanvasActive {
        Button {
          Theme.Haptics.tap()
          model.toggleMute()
        } label: {
          CircleGlyphLabel(symbol: model.isMuted ? "mic.slash" : "mic")
        }
        .buttonStyle(CircleGlyphStyle())
        .help(model.isMuted ? "取消静音" : "静音")
        .accessibilityLabel(model.isMuted ? "取消静音" : "静音")

      }
      if model.isHeld {
        Button("继续") {
          Theme.Haptics.tap()
          model.resumeAfterHold()
        }
        .buttonStyle(PrimaryButtonStyle(compact: true))
        .help("继续由 Skydive 操作")
      }

      if model.isSessionActive {
        Button {
          Theme.Haptics.tap()
          model.emergencyStop()
        } label: {
          Text("急停")
            .font(Theme.Typography.metaMedium)
            .foregroundStyle(Theme.Palette.onBubble)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Theme.Palette.stopRed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(PressableButtonStyle())
        .help("立即停止并交还控制")
        .accessibilityLabel("急停")
      }

      Button {
        Theme.Haptics.tap()
        model.stopSession()
      } label: {
        CircleGlyphLabel(symbol: "xmark")
      }
      .buttonStyle(CircleGlyphStyle(plated: true))
      .keyboardShortcut(model.pendingConfirmation == nil ? .cancelAction : nil)
      .help("结束会话")
      .accessibilityLabel("结束会话")
    }
    .fixedSize()
  }
}

/// Click-through pulse ring drawn in the highlight panel's SwiftUI coordinates
/// (origin top-left of that panel).
struct SkydiveActionPulseView: View {
  var localRect: CGRect
  var label: String
  var token: UUID

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var expanded = false

  var body: some View {
    let ring = ringRect
    ZStack(alignment: .topLeading) {
      Color.clear
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(Theme.Palette.textPrimary.opacity(0.88), lineWidth: 2)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Theme.Palette.textPrimary.opacity(0.06)))
        .frame(width: ring.width, height: ring.height)
        .scaleEffect(expanded && !reduceMotion ? 1.06 : 1)
        .opacity(expanded && !reduceMotion ? 0.92 : 1)
        .position(x: ring.midX, y: ring.midY)
      if !label.isEmpty {
        Text(label)
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textPrimary)
          .padding(.horizontal, 8).padding(.vertical, 4)
          .background {
            Capsule()
              .fill(Theme.Palette.composer)
              .glassEffect(.regular.tint(Theme.Palette.glassTint), in: Capsule())
          }
          .gHairlineBorder(999, color: Theme.Palette.composerRestingBorder)
          .shadow(color: Theme.Palette.composerShadow, radius: 6, y: 2)
          .position(x: ring.midX, y: max(14, ring.minY - 16))
      }
    }
    .allowsHitTesting(false)
    .onAppear { animate() }
    .onChange(of: token) { _, _ in
      expanded = false
      animate()
    }
    .accessibilityHidden(true)
  }

  private var ringRect: CGRect {
    let minSide: CGFloat = 28
    let width = max(localRect.width, minSide)
    let height = max(localRect.height, minSide)
    return CGRect(
      x: localRect.midX - width / 2, y: localRect.midY - height / 2,
      width: width, height: height)
  }

  private func animate() {
    guard !reduceMotion else { return }
    withAnimation(Theme.Motion.ease(0.28)) { expanded = true }
  }
}

private struct SkydiveVoiceOrb: View {
  var phase: SkydivePhase
  var micLevel: Double
  var speakerLevel: Double
  var muted: Bool

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    SwiftUI.TimelineView(
      .animation(minimumInterval: reduceMotion ? 1 : 1.0 / 24.0, paused: reduceMotion || !isLive)
    ) { timeline in
      let t = timeline.date.timeIntervalSinceReferenceDate
      orb(time: t)
    }
    .frame(width: 36, height: 36)
    .accessibilityHidden(true)
  }

  private var isLive: Bool {
    phase == .listening || phase == .speaking || phase == .connecting
  }

  private var level: Double {
    switch phase {
    case .speaking: min(1, max(0.08, speakerLevel))
    case .listening: muted ? 0.08 : min(1, max(0.08, micLevel))
    default: 0.12
    }
  }

  private func orb(time: TimeInterval) -> some View {
    let pulse = reduceMotion ? 1 : (0.92 + 0.08 * sin(time * (phase == .speaking ? 6.4 : 3.6)))
    let glow = CGFloat(level) * (phase == .speaking ? 10 : 7)
    return ZStack {
      Circle()
        .strokeBorder(ringColor.opacity(0.35), lineWidth: 1.5)
        .scaleEffect(1 + CGFloat(level) * 0.18 * pulse)
      Circle()
        .fill(Theme.Palette.composerControl)
        .frame(width: 28, height: 28)
      Circle()
        .fill(coreFill)
        .frame(width: 16 + glow * 0.15, height: 16 + glow * 0.15)
      badge
    }
  }

  @ViewBuilder private var badge: some View {
    switch phase {
    case .acting, .connecting, .confirming:
      ProgressView().controlSize(.mini).tint(Theme.Palette.textSecondary)
    case .softHeld:
      Image(systemName: "pause.fill")
        .font(.system(size: 9, weight: .bold))
        .foregroundStyle(Theme.Palette.warning)
    case .humanHeld:
      Image(systemName: "lock.fill")
        .font(.system(size: 9, weight: .bold))
        .foregroundStyle(Theme.Palette.danger)
    case .error:
      Image(systemName: "exclamationmark")
        .font(.system(size: 10, weight: .bold))
        .foregroundStyle(Theme.Palette.danger)
    default:
      EmptyView()
    }
  }

  private var ringColor: Color {
    switch phase {
    case .speaking: Theme.Palette.warning
    case .softHeld: Theme.Palette.warning
    case .humanHeld, .error: Theme.Palette.danger
    case .acting, .confirming: Theme.Palette.textSecondary
    default: Theme.Palette.accent
    }
  }

  private var coreFill: Color {
    switch phase {
    case .speaking: Theme.Palette.warning.opacity(0.85)
    case .softHeld: Theme.Palette.warning.opacity(0.7)
    case .humanHeld, .error: Theme.Palette.danger.opacity(0.78)
    case .listening: muted ? Theme.Palette.textTertiary : Theme.Palette.accent
    default: Theme.Palette.accent.opacity(0.82)
    }
  }
}
