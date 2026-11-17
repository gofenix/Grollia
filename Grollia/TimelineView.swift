import GrolliaCore
import SwiftUI

/// One agent turn's reasoning and tool calls as a single timeline.
///
/// Rows are collapsed by default. Only the row that is running right now expands
/// on its own and collapses again when it finishes, and the outer fold follows
/// the same rule for the whole turn.
///
/// The fold is a plain line of muted text with the rows hung underneath a hairline
/// rule. A filled card would fight the reply text for attention and, in a narrow
/// column, make the indentation impossible to read.
///
/// Rows use a hand-rolled disclosure rather than `DisclosureGroup`, which reserves
/// its own wide chevron gutter and then indents the expanded body a second time.
struct TimelineView: View {
  let rows: [TraceRow]
  let isRunning: Bool
  var stage: RunStage?
  @State private var outerManual: Bool?

  private var expanded: Bool { outerManual ?? isRunning }
  private var failed: Int {
    rows.reduce(0) {
      if case .tool(_, _, _, _, let outcome, _, _, _, _) = $1, outcome == .failure {
        return $0 + 1
      }
      return $0
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      header
      if expanded {
        VStack(alignment: .leading, spacing: 1) {
          ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
            TraceRowView(row: row, isActive: isRunning && isCurrent(row, at: index))
          }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 6))
        .padding(.leading, 3)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .animation(.easeInOut(duration: 0.15), value: expanded)
  }

  /// The count is the fold's own label; what the turn is doing right now belongs
  /// to the live caption under the reply, so it is not repeated here.
  private var header: some View {
    Button {
      outerManual = !expanded
    } label: {
      HStack(spacing: 6) {
        DisclosureChevron(expanded: expanded)
        Text(rows.count == 1 ? "1 step" : "\(rows.count) steps")
          .font(.system(size: 11, weight: .medium))
        if failed > 0 { Text("\(failed) failed").foregroundStyle(.red) }
        if isRunning { ProgressView().controlSize(.mini) }
        Spacer(minLength: 0)
      }
      .font(.system(size: 11))
      .foregroundStyle(.secondary)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  /// While a turn streams, exactly one row can be live: the running tool call, or
  /// the trailing reasoning block the model is still writing into.
  private func isCurrent(_ row: TraceRow, at index: Int) -> Bool {
    switch row {
    // A running tool already says what it is doing on its own line, and opening
    // it only prints the raw JSON payload while it is still filling in.
    case .tool: return false
    case .thinking: return index == rows.count - 1 && stage == .thinking
    }
  }
}

/// The single chevron column shared by the fold and every row, so the whole
/// timeline reads as one indent grid.
private struct DisclosureChevron: View {
  let expanded: Bool

  var body: some View {
    Image(systemName: "chevron.right")
      .font(.system(size: 8, weight: .semibold))
      .foregroundStyle(.tertiary)
      .rotationEffect(.degrees(expanded ? 90 : 0))
      .frame(width: 10, alignment: .leading)
      .animation(.easeInOut(duration: 0.15), value: expanded)
  }
}

private struct TraceRowView: View {
  let row: TraceRow
  let isActive: Bool
  @State private var manual: Bool?

  private var expanded: Bool { manual ?? isActive }

  private func icon(_ outcome: ToolOutcome) -> String {
    switch outcome {
    case .running: "clock"
    case .success: "checkmark.circle"
    case .failure: "exclamationmark.circle"
    case .cancelled: "stop.circle"
    case .unknown: "questionmark.circle"
    }
  }

  private func flattened(_ text: String) -> String {
    text.replacingOccurrences(of: "\n", with: " ")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Button {
        guard isExpandable else { return }
        manual = !expanded
      } label: {
        HStack(spacing: 6) {
          DisclosureChevron(expanded: expanded && isExpandable)
            .opacity(isExpandable ? 1 : 0)
          label
          Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      if expanded && isExpandable {
        detail
          .padding(.leading, 16)
          .padding(.top, 5)
          .padding(.bottom, 3)
      }
    }
    .padding(.vertical, 2)
    .animation(.easeInOut(duration: 0.15), value: expanded)
  }

  /// A short reasoning block already reads in full on its own line, so opening it
  /// would print the same sentence twice.
  private var isExpandable: Bool {
    switch row {
    case .thinking(_, let text, _): return flattened(text).count > 150
    case .tool: return true
    }
  }

  @ViewBuilder private var label: some View {
    switch row {
    case .thinking(_, let text, let isLegacy):
      HStack(spacing: 6) {
        Image(systemName: "brain").font(.system(size: 10)).foregroundStyle(.tertiary)
        Text(isLegacy ? "Earlier reasoning" : "Thinking")
          .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
        if !text.isEmpty {
          Text(flattened(text))
            .font(.system(size: 11)).italic().foregroundStyle(.secondary).lineLimit(1)
        }
        if isActive { ProgressView().controlSize(.mini) }
      }
    case .tool(_, _, let name, let summary, let outcome, let duration, _, _, let callID):
      HStack(spacing: 7) {
        Image(systemName: icon(outcome))
          .font(.system(size: 10))
          .foregroundStyle(outcome == .failure ? Color.red : Color.secondary)
        Text(ToolSummary.displayName(name))
          .font(.system(size: 11, weight: .medium))
        let line = ToolSummary.line(summary, limit: 90)
        if !line.isEmpty {
          Text(line).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        }
        if outcome == .failure {
          Text("Failed").font(.system(size: 10)).foregroundStyle(.red)
        } else if outcome == .running {
          ProgressView().controlSize(.mini)
        } else if duration > 0.05 {
          Text("\(duration, specifier: "%.1f")s")
            .font(.system(size: 10)).monospacedDigit().foregroundStyle(.tertiary)
        }
      }
      .help("call_id: \(callID)")
    }
  }

  @ViewBuilder private var detail: some View {
    switch row {
    case .thinking(_, let text, _):
      Text(text)
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
    case .tool(_, _, _, let summary, let outcome, _, _, let result, let callID):
      VStack(alignment: .leading, spacing: 6) {
        // The payload reads as a sentence; the raw JSON is one disclosure away so
        // it can never dominate the reply.
        let human = ToolSummary.line(summary, limit: 400)
        if !human.isEmpty {
          Text(human)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        if let raw = prettyPayload(summary), raw != human {
          DisclosureGroup("Raw input") {
            ScrollView { Text(raw).textSelection(.enabled) }.frame(maxHeight: 200)
          }
          .font(.system(size: 11))
        }
        if let result, !result.isEmpty {
          Text(result)
            .font(.system(size: 11))
            .foregroundStyle(outcome == .failure ? Color.red : Color.secondary)
            .textSelection(.enabled).lineLimit(8)
          if result.count > 400 {
            DisclosureGroup("Full result") {
              ScrollView { Text(result).textSelection(.enabled) }.frame(maxHeight: 220)
            }
            .font(.system(size: 11))
          }
        }
        Text("call_id: \(callID)")
          .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  /// The expanded body shows the raw call, so the line above can be checked
  /// against what the CLI actually sent.
  private func prettyPayload(_ summary: String) -> String? {
    let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data)
    else { return trimmed }
    guard
      let pretty = try? JSONSerialization.data(
        withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    else { return trimmed }
    return String(data: pretty, encoding: .utf8) ?? trimmed
  }
}
