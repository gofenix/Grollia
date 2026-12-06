import LokiCore
import SwiftUI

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
    // Animate manual disclosure changes only.
    .gAnimation(Theme.Motion.trace(opening: expanded), value: expanded)
  }

  private var collapsedThinking: some View {
    let preview = showsThinkingPreview ? thinkingPreview : isRunning ? (stage?.label ?? "在想") : "在想"
    return Button {
      expanded = true
    } label: {
      HStack(alignment: .top, spacing: 5) {
        DisclosureChevron(expanded: false).padding(.top, 2)
        Text(preview).font(Theme.Typography.meta.italic()).foregroundStyle(Theme.Palette.textTertiary)
          .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
        if isRunning { ProgressView().controlSize(.mini).accessibilityHidden(true) }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain).accessibilityLabel("展开思考")
    .accessibilityValue(preview)
  }

  private var expandedThinking: some View {
    let body = thinkingBody
    return HStack(alignment: .top, spacing: 5) {
      Button(action: collapse) { DisclosureChevron(expanded: true).padding(.top, 2) }
      .buttonStyle(.plain).accessibilityLabel("收起思考").help("收起思考")
      Text(body.isEmpty ? (stage?.label ?? "在想") : body).font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textSecondary)
        .lineSpacing(3)
        .multilineTextAlignment(.leading)
        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  @ViewBuilder private func expandedDetails<Content: View>(
    @ViewBuilder content: () -> Content
  ) -> some View {
    content()
      .onGeometryChange(for: Bool.self, of: { $0.size.height >= 128 }) { needsBottomCollapse = $0 }
    if needsBottomCollapse { collapseTail }
  }

  private func collapse() {
    expanded = false
    needsBottomCollapse = false
  }

  private func toolHeader(count: Int) -> some View {
    let summary = isRunning ? (stage?.label ?? "进行中") : "\(count) 个工具"
    return disclosure(summary, label: expanded ? "收起工具详情" : "展开工具详情",
      open: expanded, loading: isRunning
    ) {
      if expanded { collapse() } else { expanded = true }
    }
  }

  private var collapseTail: some View {
    disclosure("收起", label: toolCount > 0 ? "收起工具详情" : "收起思考", open: true, action: collapse)
  }

  private func disclosure(_ title: String, label: String, open: Bool, loading: Bool = false,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 5) {
        DisclosureChevron(expanded: open)
        Text(title).font(Theme.Typography.meta)
        if loading { ProgressView().controlSize(.mini).accessibilityHidden(true) }
      }
      .foregroundStyle(Theme.Palette.textTertiary).padding(.vertical, 2).contentShape(Rectangle())
    }
    .buttonStyle(.plain).accessibilityLabel(label).accessibilityValue(title)
  }

  private var toolBody: some View {
    VStack(alignment: .leading, spacing: 6) {
      if !thinkingBody.isEmpty {
        Text(thinkingBody).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
          .lineSpacing(3)
          .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true).padding(.leading, 15)
      }
      ForEach(rows.enumerated(), id: \.element.id) { index, row in
        if case .tool = row {
          TraceRowView(row: row, isActive: isRunning && isCurrent(row, at: index))
        }
      }
    }
  }

  private var toolCount: Int { rows.count { if case .tool = $0 { true } else { false } } }

  private var thinkingBody: String {
    guard expanded || isRunning || !showsDisclosure else { return "" }
    return rows.compactMap { row -> String? in
      guard case .thinking(_, let text, _) = row else { return nil }
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }.joined(separator: "\n\n")
  }

  private var thinkingPreview: String {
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
      ForEach(rows.enumerated(), id: \.element.id) { index, row in
        TraceRowView(row: row, isActive: isRunning && isCurrent(row, at: index))
      }
    }
  }

  private func isCurrent(_ row: TraceRow, at index: Int) -> Bool {
    if case .thinking = row { return index == rows.count - 1 }
    return false
  }
}

private struct DisclosureChevron: View {
  let expanded: Bool

  var body: some View {
    Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .semibold))
      .foregroundStyle(Theme.Palette.textTertiary)
      .rotationEffect(.degrees(expanded ? 90 : 0)).frame(width: 10, alignment: .leading)
      .gAnimation(Theme.Motion.trace(opening: expanded), value: expanded).accessibilityHidden(true)
  }
}

private struct TraceRowView: View {
  let row: TraceRow
  let isActive: Bool
  @State private var expanded = false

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
        expanded.toggle()
      } label: {
        HStack(spacing: 6) {
          DisclosureChevron(expanded: expanded && isExpandable).opacity(isExpandable ? 1 : 0)
          label
          Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      if expanded && isExpandable {
        detail
          .padding(.leading, 16).padding(.top, 5).padding(.bottom, 3)
      }
    }
    .padding(.vertical, 2)
    .gAnimation(Theme.Motion.trace(opening: expanded), value: expanded)
  }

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
        Image(systemName: "brain").font(.system(size: 10)).foregroundStyle(Theme.Palette.textTertiary)
        Text(isLegacy ? "先前的思考" : "思考")
          .font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textSecondary)
        if !text.isEmpty {
          Text(flattened(text)).font(Theme.Typography.meta).italic()
            .foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
        }
        if isActive { ProgressView().controlSize(.mini) }
      }
    case .tool(_, _, let name, let summary, let outcome, let duration, _, _, let callID):
      HStack(spacing: 7) {
        Image(systemName: icon(outcome)).font(.system(size: 10))
          .foregroundStyle(outcome == .failure ? Theme.Palette.danger : Theme.Palette.textSecondary)
        Text(ToolSummary.displayName(name))
          .font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textPrimary)
        let line = ToolSummary.line(summary, limit: 90)
        if !line.isEmpty {
          Text(line).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
        }
        if outcome == .failure {
          Text("失败").font(Theme.Typography.micro).foregroundStyle(Theme.Palette.danger)
        } else if outcome == .running {
          ProgressView().controlSize(.mini)
        } else if duration > 0.05 {
          Text("\(duration, specifier: "%.1f")s").font(Theme.Typography.micro).monospacedDigit()
            .foregroundStyle(Theme.Palette.textTertiary)
        }
      }
      .help("调用 ID：\(callID)")
    }
  }

  @ViewBuilder private var detail: some View {
    switch row {
    case .thinking(_, let text, _):
      Text(text).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(9)
        .gSurface(Theme.Metrics.radiusChip)
    case .tool(_, _, _, let summary, let outcome, _, _, let result, let callID):
      VStack(alignment: .leading, spacing: 6) {
        let human = ToolSummary.line(summary, limit: 400)
        if !human.isEmpty {
          Text(human).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        if let raw = prettyPayload(summary), raw != human {
          payload("原始输入", raw, height: 200).foregroundStyle(Theme.Palette.textSecondary)
        }
        if let result, !result.isEmpty {
          Text(result).font(Theme.Typography.meta)
            .foregroundStyle(outcome == .failure ? Theme.Palette.danger : Theme.Palette.textSecondary)
            .textSelection(.enabled).lineLimit(8)
          if result.count > 400 { payload("完整结果", result, height: 220) }
        }
        Text("调用 ID：\(callID)").font(Theme.Typography.monoSmall).foregroundStyle(Theme.Palette.textTertiary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func payload(_ title: String, _ text: String, height: CGFloat) -> some View {
    DisclosureGroup(title) {
      ScrollView { Text(text).textSelection(.enabled) }.frame(maxHeight: height)
    }.font(Theme.Typography.meta)
  }

  private func prettyPayload(_ summary: String) -> String? {
    let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data)
    else { return trimmed }
    guard
      let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    else { return trimmed }
    return String(data: pretty, encoding: .utf8) ?? trimmed
  }
}
