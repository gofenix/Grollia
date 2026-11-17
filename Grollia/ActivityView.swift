import GrolliaCore
import SwiftUI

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
      Text(activity.stage.label).foregroundStyle(.secondary)
      Text("·").foregroundStyle(.tertiary)
      ElapsedLabel(startedAt: activity.startedAt, size: 11)
    }
    .font(.system(size: 11))
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder private var indicator: some View {
    if activity.stage == .waitingForApproval {
      Image(systemName: "hand.raised.fill").foregroundStyle(.orange).font(.system(size: 9))
    } else {
      ProgressView().controlSize(.mini)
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
        Image(systemName: "hand.raised.fill").foregroundStyle(.orange).font(.caption2)
      } else {
        ProgressView().controlSize(.mini)
      }
      Text(text).font(.caption).lineLimit(1)
      ElapsedLabel(startedAt: activity.startedAt, size: 10)
    }
    .accessibilityElement(children: .combine)
  }

  private var text: String {
    let label = activity.stage.label
    guard showSender, let sender = activity.sender, !sender.isEmpty else { return label }
    return "\(sender) · \(label)"
  }
}

/// Elapsed time that re-renders every second without waking the whole timeline.
private struct ElapsedLabel: View {
  let startedAt: Date
  let size: CGFloat

  var body: some View {
    SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { context in
      Text(formatElapsed(context.date.timeIntervalSince(startedAt)))
        .font(.system(size: size)).monospacedDigit().foregroundStyle(.secondary)
    }
  }
}
