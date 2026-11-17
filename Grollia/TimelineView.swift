import GrolliaCore
import SwiftUI

/// One agent turn's reasoning and tool calls as a single timeline.
///
/// Rows are collapsed by default. Only the row that is running right now expands
/// on its own and collapses again when it finishes, and the outer frame follows
/// the same rule for the whole turn.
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
    DisclosureGroup(
      isExpanded: Binding(get: { expanded }, set: { outerManual = $0 })
    ) {
      VStack(alignment: .leading, spacing: 2) {
        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
          TraceRowView(row: row, isActive: isRunning && isCurrent(row, at: index))
        }
      }
      .padding(.top, 10)
      .padding(.leading, 2)
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "terminal")
        Text(rows.count == 1 ? "1 step" : "\(rows.count) steps")
        if failed > 0 { Text("\(failed) failed").foregroundStyle(.red) }
        Text(isRunning ? "Working" : "Finished").foregroundStyle(.secondary)
        if isRunning { ProgressView().controlSize(.mini) }
      }
      .font(.caption)
    }
    .padding(12)
    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    .animation(.easeInOut(duration: 0.15), value: expanded)
  }

  /// While a turn streams, exactly one row can be live: the running tool call, or
  /// the trailing reasoning block the model is still writing into.
  private func isCurrent(_ row: TraceRow, at index: Int) -> Bool {
    switch row {
    case .tool(_, _, _, _, let outcome, _, _, _, _): return outcome == .running
    case .thinking: return index == rows.count - 1 && stage == .thinking
    }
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

  private func preview(_ text: String, limit: Int) -> String {
    let flat = text.replacingOccurrences(of: "\n", with: " ")
    return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
  }

  var body: some View {
    DisclosureGroup(isExpanded: Binding(get: { expanded }, set: { manual = $0 })) {
      detail.padding(.top, 8).padding(.leading, 20)
    } label: {
      label.lineLimit(1)
    }
    .animation(.easeInOut(duration: 0.15), value: expanded)
    .padding(.vertical, 3)
  }

  @ViewBuilder private var label: some View {
    switch row {
    case .thinking(_, let text, let isLegacy):
      HStack(spacing: 6) {
        Image(systemName: "brain").foregroundStyle(.secondary)
        Text(isLegacy ? "Earlier reasoning" : "Thinking")
          .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
        if text.isEmpty {
          Text("Thinking").font(.system(size: 11)).italic().foregroundStyle(.secondary)
        } else {
          Text(preview(text, limit: 150))
            .font(.system(size: 11)).italic().foregroundStyle(.secondary)
        }
        if isActive && text.isEmpty { ProgressView().controlSize(.mini) }
      }
    case .tool(_, _, let name, let summary, let outcome, let duration, let source, _, let callID):
      HStack(spacing: 8) {
        Label(name, systemImage: icon(outcome)).font(.system(size: 12, weight: .semibold))
        Text(preview(summary, limit: 120)).font(.caption).foregroundStyle(.secondary)
        Spacer(minLength: 8)
        if let source {
          Text("\(duration, specifier: "%.1f")s · \(source)").font(.caption).monospacedDigit()
            .foregroundStyle(.secondary)
        }
        if outcome == .failure { Text("Failed").font(.caption).foregroundStyle(.red) }
        if outcome == .running { ProgressView().controlSize(.mini) }
      }
      .help("call_id: \(callID)")
    }
  }

  @ViewBuilder private var detail: some View {
    switch row {
    case .thinking(_, let text, _):
      if !text.isEmpty {
        Text(text).font(.caption).textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    case .tool(_, _, _, let summary, let outcome, _, _, let result, let callID):
      VStack(alignment: .leading, spacing: 6) {
        Text(summary).font(.caption).textSelection(.enabled)
        if let result {
          Text(result)
            .font(.caption)
            .foregroundStyle(outcome == .failure ? Color.red : Color.secondary)
            .textSelection(.enabled).lineLimit(8)
          DisclosureGroup("Full sanitized result") {
            ScrollView { Text(result).textSelection(.enabled) }.frame(maxHeight: 220)
          }
          .font(.caption)
        }
        Text("call_id: \(callID)").font(.system(size: 10, design: .monospaced))
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}
