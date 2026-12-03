import IoriCore
import SwiftUI

/// One agent turn's reasoning and tool calls as a single timeline.
///
/// The timeline is collapsed by default unless it is already inside a disclosure.
/// Within it only the running reasoning row can expand on its own.
///
/// The fold is the thought itself, or a tool count. Opening it shows that text
/// once. A title, a preview, and a filled card were the same sentence three times.
///
/// Rows use a hand-rolled disclosure rather than `DisclosureGroup`, which reserves
/// its own wide chevron gutter and then indents the expanded body a second time.
struct TimelineView: View {
  let rows: [TraceRow]
  let isRunning: Bool
  var stage: RunStage?
  var showsDisclosure = true
  var showsThinkingPreview = true
  @State private var expanded = false
  @State private var needsBottomCollapse = false

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if showsDisclosure {
        let count = toolCount
        if count > 0 {
          toolHeader(count: count)
          if expanded { expandedDetails { toolBody } }
        } else if expanded {
          expandedDetails { expandedThinking }
        } else {
          collapsedThinking
        }
      } else {
        traceRows
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    // Only a reader's own click animates. A turn starting or ending changes what
    // is inside, not whether the fold is open, so it must not animate at all.
    .gAnimation(Theme.Motion.trace(opening: expanded), value: expanded)
  }

  private var collapsedThinking: some View {
    let preview = showsThinkingPreview ? thinkingPreview : isRunning ? (stage?.label ?? "在想") : "在想"
    return Button {
      expanded = true
    } label: {
      HStack(alignment: .top, spacing: 5) {
        DisclosureChevron(expanded: false).padding(.top, 2)
        Text(preview)
          .font(Theme.Typography.meta.italic())
          .foregroundStyle(Theme.Palette.textTertiary)
          .lineLimit(1)
          .frame(maxWidth: .infinity, alignment: .leading)
        if isRunning {
          ProgressView().controlSize(.mini).accessibilityHidden(true)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("展开思考")
    .accessibilityValue(preview)
  }

  private var expandedThinking: some View {
    let body = thinkingBody
    return HStack(alignment: .top, spacing: 5) {
      Button(action: collapse) {
        DisclosureChevron(expanded: true)
          .padding(.top, 2)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("收起思考")
      .help("收起思考")
      Text(body.isEmpty ? (stage?.label ?? "在想") : body)
        .font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textSecondary)
        .lineSpacing(3)
        .multilineTextAlignment(.leading)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  @ViewBuilder private func expandedDetails<Content: View>(
    @ViewBuilder content: () -> Content
  ) -> some View {
    content()
      .onGeometryChange(for: Bool.self, of: { $0.size.height >= 128 }) { tall in
        needsBottomCollapse = tall
      }
    if needsBottomCollapse { collapseTail }
  }

  private func collapse() {
    expanded = false
    needsBottomCollapse = false
  }

  private func toolHeader(count: Int) -> some View {
    let summary = isRunning ? (stage?.label ?? "进行中") : "\(count) 个工具"
    return Button {
      if expanded { collapse() } else { expanded = true }
    } label: {
      HStack(spacing: 5) {
        DisclosureChevron(expanded: expanded)
        Text(summary)
          .font(Theme.Typography.meta)
        if isRunning {
          ProgressView().controlSize(.mini)
            .accessibilityHidden(true)
        }
      }
      .foregroundStyle(Theme.Palette.textTertiary)
      .padding(.vertical, 2)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(expanded ? "收起工具详情" : "展开工具详情")
    .accessibilityValue(summary)
  }

  /// Same chevron as the header, so a reader at the bottom of a long list can
  /// close it without scrolling back up.
  private var collapseTail: some View {
    Button(action: collapse) {
      HStack(spacing: 5) {
        DisclosureChevron(expanded: true)
        Text("收起")
          .font(Theme.Typography.meta)
      }
      .foregroundStyle(Theme.Palette.textTertiary)
      .padding(.vertical, 2)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(toolCount > 0 ? "收起工具详情" : "收起思考")
  }

  /// Tools stay one line each. Any thought sits under them as text, not as a
  /// second fold named the same thing.
  private var toolBody: some View {
    VStack(alignment: .leading, spacing: 6) {
      if !thinkingBody.isEmpty {
        Text(thinkingBody)
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary)
          .lineSpacing(3)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.leading, 15)
      }
      ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
        if case .tool = row {
          TraceRowView(row: row, isActive: isRunning && isCurrent(row, at: index))
        }
      }
    }
  }

  private var toolCount: Int {
    rows.reduce(into: 0) { count, row in
      if case .tool = row { count += 1 }
    }
  }

  private var thinkingBody: String {
    // Only pay to assemble the full thought when the fold is open (or still live).
    guard expanded || isRunning || !showsDisclosure else { return "" }
    return rows.compactMap { row -> String? in
      guard case .thinking(_, let text, _) = row else { return nil }
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }.joined(separator: "\n\n")
  }

  private var thinkingPreview: String {
    // Huge completed thoughts (tens of KB) used to pay for sentence scanning on
    // every body pass while collapsed. Keep a short label unless the reader opens it.
    if !isRunning, !expanded {
      let total = rows.reduce(into: 0) { count, row in
        if case .thinking(_, let text, _) = row { count += text.utf16.count }
      }
      if total > 2_000 { return "思考过程" }
    }
    let limit = 160
    for row in rows {
      guard case .thinking(_, let text, _) = row else { continue }
      let first = text.drop(while: \.isWhitespace).prefix(limit + 1).prefix(while: { !$0.isNewline })
      guard !first.isEmpty else { continue }
      let bounded = String(first)
      var sentence = ""
      bounded.enumerateSubstrings(in: bounded.startIndex..<bounded.endIndex, options: .bySentences) {
        substring, _, _, stop in
        sentence = substring ?? ""
        stop = true
      }
      let preview = sentence.isEmpty ? bounded : sentence
      return preview.count > limit ? String(preview.prefix(limit)) + "…" : preview
    }
    return stage?.label ?? "在想"
  }

  private var traceRows: some View {
    VStack(alignment: .leading, spacing: 1) {
      // No per-row transition. A turn adds rows while it streams, and an
      // animated insert replays the whole list's motion on every arrival —
      // that is the flicker. Rows appear in place; only the fold animates.
      ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
        TraceRowView(row: row, isActive: isRunning && isCurrent(row, at: index))
      }
    }
  }

  /// While a turn streams, exactly one row can be live: the trailing reasoning
  /// block the model is still writing into.
  ///
  /// It stays live for the whole turn, not only while the stage reads
  /// "thinking". The stage flips to "writing" between deltas and back, so
  /// following it opened and closed the same row several times a second — the
  /// blinking a reader sees. The last row is where new reasoning lands, so it is
  /// the live one until the turn ends.
  private func isCurrent(_ row: TraceRow, at index: Int) -> Bool {
    switch row {
    // A running tool already says what it is doing on its own line, and opening
    // it only prints the raw JSON payload while it is still filling in.
    case .tool: return false
    case .thinking: return index == rows.count - 1
    }
  }
}

/// The single chevron column shared by the fold and every row, so the whole
/// timeline reads as one indent grid.
private struct DisclosureChevron: View {
  let expanded: Bool

  var body: some View {
    Image(systemName: "chevron.right")
      .font(.system(size: 8.5, weight: .semibold))
      .foregroundStyle(Theme.Palette.textTertiary)
      .rotationEffect(.degrees(expanded ? 90 : 0))
      .frame(width: 10, alignment: .leading)
      .gAnimation(Theme.Motion.trace(opening: expanded), value: expanded)
      // The fold's own label already says it opens; a chevron is a picture of
      // that, not something to read, and every extra node costs a layout pass.
      .accessibilityHidden(true)
  }
}

private struct TraceRowView: View {
  let row: TraceRow
  let isActive: Bool
  /// A row opens only when the reader opens it.
  ///
  /// It used to open by itself whenever it was the live row, which made it
  /// expand and collapse dozens of times per turn as the stage moved between
  /// thinking, writing and running a tool. Each of those played an animation,
  /// which is the flicker: a row that keeps changing size while text arrives
  /// under it leaves a smear of the old frame behind.
  @State private var manual = false

  private var expanded: Bool { manual }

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
    .gAnimation(Theme.Motion.trace(opening: expanded), value: expanded)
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
        Image(systemName: "brain").font(.system(size: 10))
          .foregroundStyle(Theme.Palette.textTertiary)
        Text(isLegacy ? "先前的思考" : "思考")
          .font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textSecondary)
        if !text.isEmpty {
          Text(flattened(text))
            .font(Theme.Typography.meta).italic()
            .foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
        }
        if isActive { ProgressView().controlSize(.mini) }
      }
    case .tool(_, _, let name, let summary, let outcome, let duration, _, _, let callID):
      HStack(spacing: 7) {
        Image(systemName: icon(outcome))
          .font(.system(size: 10))
          .foregroundStyle(outcome == .failure ? Theme.Palette.danger : Theme.Palette.textSecondary)
        Text(ToolSummary.displayName(name))
          .font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textPrimary)
        let line = ToolSummary.line(summary, limit: 90)
        if !line.isEmpty {
          Text(line).font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
        }
        if outcome == .failure {
          Text("失败").font(Theme.Typography.micro).foregroundStyle(Theme.Palette.danger)
        } else if outcome == .running {
          ProgressView().controlSize(.mini)
        } else if duration > 0.05 {
          Text("\(duration, specifier: "%.1f")s")
            .font(Theme.Typography.micro).monospacedDigit()
            .foregroundStyle(Theme.Palette.textTertiary)
        }
      }
      .help("调用 ID：\(callID)")
    }
  }

  @ViewBuilder private var detail: some View {
    switch row {
    case .thinking(_, let text, _):
      Text(text)
        .font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textSecondary)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .gSurface(Theme.Metrics.radiusChip)
    case .tool(_, _, _, let summary, let outcome, _, _, let result, let callID):
      VStack(alignment: .leading, spacing: 6) {
        // The payload reads as a sentence; the raw JSON is one disclosure away so
        // it can never dominate the reply.
        let human = ToolSummary.line(summary, limit: 400)
        if !human.isEmpty {
          Text(human)
            .font(Theme.Typography.meta)
            .foregroundStyle(Theme.Palette.textSecondary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        if let raw = prettyPayload(summary), raw != human {
          DisclosureGroup("原始输入") {
            ScrollView { Text(raw).textSelection(.enabled) }.frame(maxHeight: 200)
          }
          .font(Theme.Typography.meta)
          .foregroundStyle(Theme.Palette.textSecondary)
        }
        if let result, !result.isEmpty {
          Text(result)
            .font(Theme.Typography.meta)
            .foregroundStyle(
              outcome == .failure ? Theme.Palette.danger : Theme.Palette.textSecondary)
            .textSelection(.enabled).lineLimit(8)
          if result.count > 400 {
            DisclosureGroup("完整结果") {
              ScrollView { Text(result).textSelection(.enabled) }.frame(maxHeight: 220)
            }
            .font(Theme.Typography.meta)
          }
        }
        Text("调用 ID：\(callID)")
          .font(Theme.Typography.monoSmall).foregroundStyle(Theme.Palette.textTertiary)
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
