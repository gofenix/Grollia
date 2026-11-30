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
