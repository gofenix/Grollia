import AppKit
import LokiCore
import SwiftUI

struct TimelineView: View, Equatable {
  let rows: [TraceRow]
  let isRunning: Bool
  var stage: RunStage?
  var showsDisclosure = true
  var showsThinkingPreview = true
  var runDuration: Double? = nil
  var thinkingDuration: Double? = nil
  var thinkingStartedAt: Date? = nil
  @State private var expanded = false
  @State private var needsBottomCollapse = false

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    guard lhs.isRunning == rhs.isRunning,
      lhs.stage == rhs.stage,
      lhs.showsDisclosure == rhs.showsDisclosure,
      lhs.showsThinkingPreview == rhs.showsThinkingPreview,
      lhs.runDuration == rhs.runDuration,
      lhs.thinkingDuration == rhs.thinkingDuration,
      lhs.thinkingStartedAt == rhs.thinkingStartedAt,
      lhs.rows.count == rhs.rows.count
    else { return false }
    // `TraceRow` is not Equatable; its wire counterpart is and carries the same fields.
    return zip(lhs.rows, rhs.rows).allSatisfy { WorkspaceTraceRow($0) == WorkspaceTraceRow($1) }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if showsDisclosure {
        let group = ToolGroup(rows)
        if !group.counts.isEmpty {
          toolHeader(group)
          if expanded { expandedDetails { toolBody } }
        } else if expanded {
          expandedDetails { expandedThinking }
        } else {
          collapsedThinking
        }
      } else {
        traceRows.traceSurface()
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    // Animate manual disclosure changes only.
    .gAnimation(Theme.Motion.trace(opening: expanded), value: expanded)
  }

  private var collapsedThinking: some View {
    let preview = showsThinkingPreview ? thinkingPreview : nil
    let title = preview ?? (isRunning ? stage?.label : nil) ?? "在想"
    // The run duration also covers writing the reply, so it cannot stand in for thinking time.
    let seconds = thinkingDuration ?? 0
    let elapsed = !isRunning && seconds >= 0.5 ? formatElapsed(seconds) : nil
    return Button {
      expanded = true
    } label: {
      HStack(spacing: 5) {
        headerIcon("brain")
        DisclosureChevron(expanded: false)
        if isRunning {
          GPUShimmerLabel(
            text: title,
            fontSize: 11.5,
            italic: preview != nil,
            color: NSColor(Theme.Palette.textTertiary),
            lineLimit: 1,
            isRunning: true)
        } else {
          Text(title).font(Theme.Typography.meta).italic(preview != nil)
            .foregroundStyle(Theme.Palette.textTertiary).lineLimit(1)
          settledMetadata(elapsed: elapsed)
        }
        Spacer(minLength: 0)
        if isRunning, let thinkingStartedAt {
          ElapsedLabel(startedAt: thinkingStartedAt, size: 10.5).fixedSize()
        }
      }
      .padding(.horizontal, 4).padding(.vertical, 2)
    }
    .buttonStyle(QuietHoverStyle()).accessibilityLabel("展开思考")
    .accessibilityValue([title, elapsed].compactMap { $0 }.joined(separator: "，"))
  }

  private func headerIcon(_ symbol: String) -> some View {
    Image(systemName: symbol).font(.system(size: 10.5))
      .foregroundStyle(Theme.Palette.textTertiary).frame(width: 14).accessibilityHidden(true)
  }

  private func settledMetadata(elapsed: String?, failed: Bool = false) -> some View {
    HStack(spacing: 5) {
      if let elapsed {
        Text(elapsed).font(Theme.Typography.micro.monospacedDigit())
          .foregroundStyle(Theme.Palette.textTertiary)
      }
      Image(systemName: failed ? "exclamationmark.circle.fill" : "checkmark")
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundStyle(failed ? Theme.Palette.danger : Theme.Palette.textTertiary.opacity(0.75))
    }
    .fixedSize()
  }

  private var expandedThinking: some View {
    let body = thinkingBody
    return HStack(alignment: .top, spacing: 5) {
      Button(action: collapse) { DisclosureChevron(expanded: true).padding(.top, 2) }
      .buttonStyle(QuietHoverStyle()).accessibilityLabel("收起思考").help("收起思考")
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
    content().traceSurface()
      .onGeometryChange(for: Bool.self, of: { $0.size.height >= 128 }) { needsBottomCollapse = $0 }
    if needsBottomCollapse { collapseTail }
  }

  private func collapse() {
    expanded = false
    needsBottomCollapse = false
  }

  private func toolHeader(_ group: ToolGroup) -> some View {
    let title = isRunning
      ? ((stage == .waitingForApproval ? stage?.label : group.active?.runningLabel) ?? stage?.label ?? "进行中") : group.settledSummary
    // A zero sum means no tool step reported a duration. Use the run total only when
    // thinking time is unknown too, so it is never presented as tool time.
    let fallback = thinkingDuration == nil ? (runDuration ?? 0) : 0
    let seconds = group.duration > 0 ? group.duration : fallback
    let elapsed = !isRunning && seconds >= 0.5 ? formatElapsed(seconds) : nil
    let failed = !isRunning && group.hasFailure
    return Button {
      if expanded { collapse() } else { expanded = true }
    } label: {
      HStack(spacing: 5) {
        headerIcon(group.symbol)
        DisclosureChevron(expanded: expanded)
        if isRunning {
          GPUShimmerLabel(
            text: title,
            fontSize: 11.5,
            color: NSColor(Theme.Palette.textTertiary),
            lineLimit: 1,
            isRunning: true)
        } else {
          Text(title).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textTertiary)
            .lineLimit(1)
          settledMetadata(elapsed: elapsed, failed: failed)
        }
      }
      .padding(.vertical, 2).padding(.horizontal, 4)
    }
    .buttonStyle(QuietHoverStyle()).accessibilityLabel(expanded ? "收起工具详情" : "展开工具详情")
    .accessibilityValue(
      [title, elapsed, failed ? "有工具失败" : nil].compactMap { $0 }.joined(separator: "，"))
  }

  private var collapseTail: some View {
    Button(action: collapse) {
      HStack(spacing: 5) {
        DisclosureChevron(expanded: true)
        Text("收起").font(Theme.Typography.meta)
      }
      .foregroundStyle(Theme.Palette.textTertiary).padding(.vertical, 2).padding(.horizontal, 4)
    }
    .buttonStyle(QuietHoverStyle()).accessibilityLabel(toolCount > 0 ? "收起工具详情" : "收起思考")
    .accessibilityValue("收起")
  }

  private var toolBody: some View {
    VStack(alignment: .leading, spacing: 6) {
      let thinking = thinkingBody
      if !thinking.isEmpty {
        Text(thinking).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
          .lineSpacing(3)
          .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true).padding(.leading, 15)
      }
      railedRows(rows.filter { if case .tool = $0 { true } else { false } })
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

  /// Opening sentence of the first non-empty thought; reads only a bounded prefix of long traces.
  private var thinkingPreview: String? {
    let limit = 120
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
      let trimmed = preview.prefix(limit).trimmingCharacters(in: .whitespaces)
      return preview.count > limit ? trimmed + "…" : trimmed
    }
    return nil
  }

  private var traceRows: some View { railedRows(rows) }

  private func railedRows(_ visibleRows: [TraceRow]) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      ForEach(visibleRows) { row in
        TraceRowView(row: row, isRunning: isRunning, isActive: isRunning && row.id == rows.last?.id)
      }
    }
    .background(alignment: .leading) {
      if visibleRows.count > 1 {
        Capsule().fill(Theme.Palette.hairlineStrong).frame(width: 1.5)
          .padding(.leading, 10).padding(.vertical, 9)
          .accessibilityHidden(true)
      }
    }
  }
}

private enum ToolCategory {
  case command, read, edit, search, web, mcp, other

  init(toolName: String) {
    let full = toolName.lowercased()
    let name = full.components(separatedBy: "__").last ?? full
    let parts = name.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    let compact = parts.joined()
    func matches(_ words: Set<String>) -> Bool {
      words.contains(compact) || parts.contains { words.contains($0) }
    }
    // Web precedes search so `web_search` counts as a page lookup.
    if matches(["commandexecution", "execcommand", "bash", "shell", "command", "exec", "terminal"]) {
      self = .command
    } else if matches(["web", "fetch", "browse", "browser", "websearch", "webfetch"]) {
      self = .web
    } else if matches(["grep", "glob", "search", "find", "list", "ls"]) {
      self = .search
    } else if matches(["read", "readfile", "cat", "view"]) {
      self = .read
    } else if matches(["filechange", "applypatch", "edit", "write", "patch", "update", "replace"]) {
      self = .edit
    } else if full.contains("__") || full.contains("mcp") {
      self = .mcp
    } else {
      self = .other
    }
  }

  var symbol: String {
    switch self {
    case .command: "terminal"
    case .read: "doc.text"
    case .edit: "pencil.line"
    case .search: "magnifyingglass"
    case .web: "globe"
    case .mcp: "hammer"
    case .other: "wrench.and.screwdriver"
    }
  }

  var runningLabel: String {
    switch self {
    case .command: "正在运行命令…"
    case .read: "正在读取文件…"
    case .edit: "正在编辑文件…"
    case .search: "正在搜索…"
    case .web: "正在查阅网页…"
    case .mcp: "正在调用工具…"
    case .other: "正在使用工具…"
    }
  }

  func settledLabel(_ count: Int) -> String {
    switch self {
    case .command: "已运行 \(count) 条命令"
    case .read: "已读取 \(count) 个文件"
    case .edit: "已编辑 \(count) 个文件"
    case .search: "已搜索 \(count) 次"
    case .web: "已查阅 \(count) 个网页"
    case .mcp: "已使用 \(count) 次集成工具"
    case .other: "已使用 \(count) 个工具"
    }
  }
}

private struct ToolGroup {
  /// Per-category totals in order of first appearance.
  private(set) var counts: [(category: ToolCategory, count: Int)] = []
  private(set) var duration = 0.0
  private(set) var hasFailure = false
  /// Category of the last tool that is still running.
  private(set) var active: ToolCategory?

  init(_ rows: [TraceRow]) {
    for row in rows {
      guard case .tool(_, _, let name, _, let outcome, let seconds, _, _, _) = row else { continue }
      let category = ToolCategory(toolName: name)
      if let index = counts.firstIndex(where: { $0.category == category }) {
        counts[index].count += 1
      } else {
        counts.append((category, 1))
      }
      duration += max(0, seconds)
      if outcome == .failure { hasFailure = true }
      if outcome == .running { active = category }
    }
  }

  var symbol: String { counts.count == 1 ? counts[0].category.symbol : "hammer" }

  var settledSummary: String {
    counts.prefix(3).map { $0.category.settledLabel($0.count) }.joined(separator: " 和 ")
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
  let isRunning: Bool
  let isActive: Bool
  @State private var expanded = false

  @ViewBuilder private func outcomeMark(_ outcome: ToolOutcome) -> some View {
    switch outcome {
    case .running:
      if isRunning {
        BreathingDot(size: 4).accessibilityLabel("运行中")
      } else {
        Image(systemName: "circle.dotted").foregroundStyle(Theme.Palette.textTertiary)
          .accessibilityLabel("未完成")
      }
    case .success: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.Palette.success)
      .accessibilityLabel("成功")
    case .failure: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.Palette.danger)
      .accessibilityHidden(true)
    case .cancelled: Image(systemName: "stop.circle").foregroundStyle(Theme.Palette.textTertiary)
      .accessibilityLabel("已停止")
    case .unknown: Image(systemName: "questionmark.circle").foregroundStyle(Theme.Palette.textTertiary)
      .accessibilityLabel("状态未知")
    }
  }

  private func flattened(_ text: String) -> String {
    text.replacingOccurrences(of: "\n", with: " ")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if isExpandable {
        Button { expanded.toggle() } label: { rowLabel }
          .buttonStyle(QuietHoverStyle())
          .accessibilityHint(expanded ? "收起详情" : "展开详情")
      } else {
        rowLabel
      }
      if expanded && isExpandable {
        detail
          .padding(.leading, 16).padding(.top, 5).padding(.bottom, 3)
      }
    }
    .gAnimation(Theme.Motion.trace(opening: expanded), value: expanded)
  }

  private var rowLabel: some View {
    HStack(spacing: 6) {
      label
      Spacer(minLength: 0)
      if isExpandable { DisclosureChevron(expanded: expanded) }
    }
    .padding(.horizontal, 4).padding(.vertical, 3)
  }

  private func marker(_ symbol: String) -> some View {
    Image(systemName: symbol).font(.system(size: 9, weight: .medium))
      .foregroundStyle(Theme.Palette.textSecondary).frame(width: 14, height: 14)
      .background(Theme.Palette.surface, in: Circle()).accessibilityHidden(true)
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
        marker("brain")
        if isActive {
          GPUShimmerLabel(
            text: isLegacy ? "先前的思考" : "思考",
            fontSize: 11.5,
            weight: .medium,
            color: NSColor(Theme.Palette.textSecondary),
            lineLimit: 1,
            isRunning: true)
        } else {
          Text(isLegacy ? "先前的思考" : "思考")
            .font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textSecondary)
        }
        if !text.isEmpty {
          Text(flattened(text)).font(Theme.Typography.meta).italic()
            .foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
        }
      }
    case .tool(_, _, let name, let summary, let outcome, let duration, _, _, let callID):
      HStack(spacing: 7) {
        marker(ToolCategory(toolName: name).symbol)
        Text(ToolSummary.displayName(name))
          .font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.textPrimary)
        let line = ToolSummary.line(summary, limit: 90)
        if !line.isEmpty {
          Text(line).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
        }
        outcomeMark(outcome).font(.system(size: 10))
        if outcome == .failure {
          Text("失败").font(Theme.Typography.micro).foregroundStyle(Theme.Palette.danger)
        } else if outcome != .running && duration > 0.05 {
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
          Text(result).font(Theme.Typography.monoSmall)
            .foregroundStyle(outcome == .failure ? Theme.Palette.danger : Theme.Palette.textSecondary)
            .textSelection(.enabled).lineLimit(8).traceCodeSurface()
          if result.count > 400 { payload("完整结果", result, height: 220) }
        }
        Text("调用 ID：\(callID)").font(Theme.Typography.monoSmall).foregroundStyle(Theme.Palette.textTertiary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func payload(_ title: String, _ text: String, height: CGFloat) -> some View {
    DisclosureGroup(title) {
      ScrollView {
        Text(text).font(Theme.Typography.monoSmall).textSelection(.enabled)
          .traceCodeSurface()
      }.frame(maxHeight: height)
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

private extension View {
  func traceSurface() -> some View {
    padding(8).frame(maxWidth: .infinity, alignment: .leading)
      .background(Theme.Palette.surface.opacity(0.65),
        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
      .gHairlineBorder(10)
  }

  func traceCodeSurface() -> some View {
    frame(maxWidth: .infinity, alignment: .leading).padding(8)
      .background(Theme.Palette.codeSurface,
        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
      .gHairlineBorder(7)
  }
}

struct QuietHoverStyle: ButtonStyle {
  var radius: CGFloat = 6
  var fill: Color = Theme.Palette.rowHover

  func makeBody(configuration: Configuration) -> some View {
    Label(label: configuration.label, radius: radius, fill: fill, pressed: configuration.isPressed)
  }

  private struct Label<Content: View>: View {
    let label: Content
    let radius: CGFloat
    let fill: Color
    let pressed: Bool
    @State private var hovering = false

    var body: some View {
      label.background(hovering || pressed ? fill : .clear,
        in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .onHover { hovering = $0 }
        .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovering)
    }
  }
}
