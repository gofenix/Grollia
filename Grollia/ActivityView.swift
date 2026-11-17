import GrolliaCore
import SwiftUI

/// The single line under the composer that answers "what is it doing right now".
///
/// It ticks once a second and disappears when the run ends, where the finished
/// caption on the reply picks up the same elapsed format.
struct LiveStatusBar: View {
  let activity: LiveActivity
  var showSender = false

  private var text: String {
    let label = activity.stage.label
    guard showSender, let sender = activity.sender, !sender.isEmpty else { return label }
    return "\(sender) · \(label)"
  }

  var body: some View {
    HStack(spacing: 8) {
      indicator
      Text(text).font(.caption)
      ElapsedLabel(startedAt: activity.startedAt)
      Spacer(minLength: 0)
    }
    // Same column as the composer and the reply text, so the line reads as part
    // of the conversation instead of drifting to the window edge.
    .frame(maxWidth: 720, alignment: .leading)
    .frame(maxWidth: .infinity)
    .padding(.horizontal, 32)
    .padding(.bottom, 6)
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder private var indicator: some View {
    if activity.stage == .waitingForApproval {
      Image(systemName: "hand.raised.fill").foregroundStyle(.orange).font(.caption)
    } else {
      ProgressView().controlSize(.small)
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
      ElapsedLabel(startedAt: activity.startedAt).font(.caption2)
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

  var body: some View {
    SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { context in
      Text(formatElapsed(context.date.timeIntervalSince(startedAt)))
        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
    }
  }
}
