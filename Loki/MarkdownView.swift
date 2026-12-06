import AppKit
import Foundation
import LokiCore
import Markdown
import MarkdownView
import SwiftUI

// Show the first and final text immediately, coalescing intermediate streaming updates.
struct ReplyMarkdownView: View {
  let source: String
  let isStreaming: Bool
  @State private var displayed: String
  @State private var pending: String
  @State private var refreshTask: Task<Void, Never>?

  init(source: String, isStreaming: Bool) {
    self.source = source
    self.isStreaming = isStreaming
    _displayed = State(initialValue: source)
    _pending = State(initialValue: source)
  }

  var body: some View {
    MarkdownView(source: isStreaming ? displayed : source, cachesWidth: !isStreaming)
      .equatable()
      .onAppear { displayed = source }
      .onChange(of: source) { _, text in
        guard isStreaming else { return }
        pending = text
        guard refreshTask == nil else { return }
        refreshTask = Task { @MainActor in
          let delay = pending.contains("|") ? 80 : 40
          try? await Task.sleep(for: .milliseconds(delay))
          guard !Task.isCancelled else { return }
          displayed = pending
          refreshTask = nil
        }
      }
      .onChange(of: isStreaming) { _, _ in
        refreshTask?.cancel()
        refreshTask = nil
        displayed = source
        pending = source
      }
      .onDisappear {
        refreshTask?.cancel()
        refreshTask = nil
      }
  }
}

// Render selectable prose together and split top-level tables into selectable cells.
struct MarkdownView: View, Equatable {
  let source: String
  let cachesWidth: Bool

  private var segments: [ReplySegment] {
    // Avoid splitting the common case with no table.
    source.contains("|") ? ReplySegments.split(source) : [.markdown(source)]
  }

  var body: some View {
    let segments = segments
    let hasWideBlock = ReplyBlockWidth.isWide(source, segments: segments)
    let cap = hasWideBlock
      ? Theme.Metrics.structuredReplyMax - 24
      : ReplyWidth.cap(for: source, cachesWidth: cachesWidth)
    VStack(alignment: .leading, spacing: 14) {
      ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
        switch segment {
        case .markdown(let text): prose(text).frame(maxWidth: .infinity, alignment: .leading)
        case .table(let table): ReplyTableView(table: table)
        }
      }
    }
    .frame(maxWidth: cap, alignment: .leading)
  }

  private func prose(_ text: String) -> some View {
    MarkdownReader(text) { parsed in
      MarkdownText(ReplyMarkupPolicy.applying(to: parsed))
        .markdownFontGroup(ReplyFontGroup())
        .lineSpacing(Theme.Typography.bodyLineSpacing)
        .markdownComponentSpacing(14)
        .markdownListIndent(18)
        .markdownCodeBlockStyle(ReplyCodeBlockStyle())
        .markdownBlockQuoteStyle(ReplyBlockQuoteStyle())
        .markdownTableStyle(ReplyTableStyle())
        .tint(Theme.Palette.inlineCodeText, for: .inlineCodeBlock)
        .tint(Theme.Palette.link, for: .link)
    }
      .markdownElementRenderer(.link(ReplyLinkRenderer(), urlScheme: "https"))
      .markdownElementRenderer(.link(ReplyLinkRenderer(), urlScheme: "http"))
      .markdownElementRenderer(.link(ReplyLinkRenderer(), urlScheme: "mailto"))
  }
}

// Apply the reply link policy before MarkdownView receives the parsed document.
private struct ReplyMarkupPolicy: MarkupRewriter {
  static func applying(to parsed: MarkdownParseResult) -> MarkdownParseResult {
    var rewriter = Self()
    var safe = parsed
    safe.document = rewriter.visit(parsed.document) as? Markdown.Document
      ?? Markdown.Document([Paragraph(Markdown.Text(parsed.sourceSnapshot.text))])
    return safe
  }

  mutating func defaultVisit(_ markup: any Markup) -> (any Markup)? {
    let children = markup.children
    let rewritten = children.compactMap { visit($0) }
    if markup.childCount == rewritten.count,
      zip(children, rewritten).allSatisfy({ $0.isIdentical(to: $1) })
    {
      return markup
    }
    return markup.withUncheckedChildren(rewritten)
  }

  mutating func visitHTMLBlock(_ html: HTMLBlock) -> (any Markup)? {
    Paragraph(Markdown.Text(html.rawHTML))
  }

  mutating func visitInlineHTML(_ html: InlineHTML) -> (any Markup)? {
    Markdown.Text(html.rawHTML)
  }

  mutating func visitLink(_ link: Markdown.Link) -> (any Markup)? {
    guard let destination = link.destination else { return defaultVisit(link) }
    if let url = URL(string: destination), ReplyMarkdown.isAllowedLink(url) {
      return defaultVisit(link)
    }
    var label = link
    label.destination = nil
    return defaultVisit(label)
  }
}

enum ReplyBlockWidth {
  static func isWide(_ source: String, segments: [ReplySegment]? = nil) -> Bool {
    if source.contains("```") || source.contains("~~~") { return true }
    guard source.contains("|") else { return false }
    let parts = segments ?? ReplySegments.split(source)
    return parts.contains { if case .table = $0 { return true }; return false }
  }
}

@MainActor private enum ReplyWidth {
  private static let entries: NSCache<NSString, NSNumber> = {
    let cache = NSCache<NSString, NSNumber>()
    cache.countLimit = 512
    cache.totalCostLimit = 2 * 1024 * 1024
    return cache
  }()

  static func cap(for source: String, cachesWidth: Bool) -> CGFloat {
    let limit = Theme.Metrics.replyMax - 24
    guard cachesWidth else { return measure(source, limit: limit) }
    let key = source as NSString
    if let hit = entries.object(forKey: key) { return CGFloat(hit.doubleValue) }
    let width = measure(source, limit: limit)
    entries.setObject(NSNumber(value: Double(width)), forKey: key, cost: key.length * 2)
    return width
  }

  // Budget the list indent plus its marker gutter.
  private static let listGutter: CGFloat = 28
  private static let inlineCodePad: CGFloat = 8

  private static func measure(_ source: String, limit: CGFloat) -> CGFloat {
    let font = NSFont.systemFont(ofSize: Theme.Typography.bodySize, weight: .regular)
    let strong = NSFont.systemFont(ofSize: Theme.Typography.bodySize, weight: .semibold)
    let inlineMono = NSFont.monospacedSystemFont(ofSize: Theme.Typography.inlineCodeSize, weight: .regular)
    var widest: CGFloat = 0
    var remaining = source.unicodeScalars[...]
    while !remaining.isEmpty {
      let end = remaining.firstIndex(of: "\n") ?? remaining.endIndex
      let raw = String(remaining[..<end])
      remaining = end == remaining.endIndex ? remaining[end...] : remaining[remaining.index(after: end)...]
      let trimmed = raw.trimmingCharacters(in: .whitespaces)
      let face = headingFace(trimmed) ? strong : font
      widest = max(widest, proseWidth(trimmed, font: face, inlineMono: inlineMono) + listIndent(trimmed))
      if widest >= limit { return limit }
    }
    return min(ceil(widest) + 8, limit)
  }

  private static let listPattern = try! NSRegularExpression(pattern: #"^\s{0,3}([-*+]\s+|\d+[.)]\s+|>\s?)"#)
  private static let headingPattern = try! NSRegularExpression(pattern: #"^\s{0,3}#{1,6}\s+"#)
  private static let blockPattern = try! NSRegularExpression(pattern: #"^\s{0,3}(#{1,6}\s+|>\s?|[-*+]\s+|\d+[.)]\s+)"#)
  private static let linkPattern = try! NSRegularExpression(pattern: #"!?\[([^\]]*)\]\([^)]*\)"#)
  private static let markPattern = try! NSRegularExpression(pattern: #"(?<!\\)[*_~]{1,3}"#)

  private static func range(_ text: String) -> NSRange { NSRange(location: 0, length: text.utf16.count) }

  private static func listIndent(_ line: String) -> CGFloat {
    listPattern.firstMatch(in: line, range: range(line)) != nil ? listGutter : 0
  }

  private static func headingFace(_ line: String) -> Bool {
    headingPattern.firstMatch(in: line, range: range(line)) != nil
  }

  private static func proseWidth(_ line: String, font: NSFont, inlineMono: NSFont) -> CGFloat {
    var text = blockPattern.stringByReplacingMatches(in: line, range: range(line), withTemplate: "")
    if text.contains("[") {
      text = linkPattern.stringByReplacingMatches(in: text, range: range(text), withTemplate: "$1")
    }
    var total: CGFloat = 0
    var remaining = text[...]
    while let open = remaining.firstIndex(of: "`") {
      total += markedWidth(String(remaining[..<open]), font: font)
      let afterOpen = remaining[remaining.index(after: open)...]
      if let close = afterOpen.firstIndex(of: "`") {
        let code = String(afterOpen[..<close])
        total += (code as NSString).size(withAttributes: [.font: inlineMono]).width
          + inlineCodePad
        remaining = afterOpen[afterOpen.index(after: close)...]
      } else {
        total += markedWidth("`", font: font)
        remaining = afterOpen
      }
    }
    return total + markedWidth(String(remaining), font: font)
  }

  private static func markedWidth(_ text: String, font: NSFont) -> CGFloat {
    let plain = markPattern.stringByReplacingMatches(in: text, range: range(text), withTemplate: "")
    return (plain as NSString).size(withAttributes: [.font: font]).width
  }
}

// MARK: - Type

private struct ReplyFontGroup: MarkdownFontGroup {
  var body: any CustomCTFontConvertible { NSFont.systemFont(ofSize: Theme.Typography.bodySize) }
  var h1: (any CustomCTFontConvertible)? { NSFont.systemFont(ofSize: 20, weight: .semibold) }
  var h2: (any CustomCTFontConvertible)? { NSFont.systemFont(ofSize: 16, weight: .semibold) }
  var h3: (any CustomCTFontConvertible)? { NSFont.systemFont(ofSize: 14.5, weight: .semibold) }
  var codeBlock: (any CustomCTFontConvertible)? { NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular) }
  var blockQuote: (any CustomCTFontConvertible)? { body }
}

// MARK: - Blocks

// Stable identity prevents the renderer from remounting unchanged code blocks.
private struct ReplyCodeBlockStyle: MarkdownCodeBlockStyle {
  func makeBody(configuration: Configuration) -> some View {
    Text(code(configuration.code))
      .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12)
      .padding(.vertical, 8).background(Theme.Palette.inlineCodeFill,
        in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusCode, style: .continuous))
      .id(configuration.code.hashValue)
  }

  private func code(_ source: String) -> AttributedString {
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byCharWrapping
    style.minimumLineHeight = 20
    var text = AttributedString(NSAttributedString(string: source, attributes: [.paragraphStyle: style]))
    text.font = Font.system(size: Theme.Typography.codeSize, design: .monospaced)
    text.foregroundColor = Theme.Palette.inlineCodeText
    return text
  }
}

private struct ReplyBlockQuoteStyle: MarkdownBlockQuoteStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.content
      .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary).padding(.leading, 14)
      .frame(maxWidth: .infinity, alignment: .leading)
      .overlay(alignment: .leading) { Rectangle().fill(Theme.Palette.hairlineStrong).frame(width: 2) }
  }
}

// MARK: - Tables

struct ReplyTableView: View {
  let table: ReplyTable
  // Measure the parent width so changing column widths cannot inflate the budget.
  @State private var available: CGFloat = 0
  @State private var tableMemo = ReplyTableMemo()

  var body: some View {
    let measured = preparedTable()
    let budget = max(0, available - 24)
    let widths = columnWidths(natural: measured.natural, fitting: budget)
    let fits = available <= 0 || widths.reduce(0, +) <= budget
    // Keep vertical scrolling responsive when the pointer is over the table.
    TableHorizontalScroll(panning: !fits, revision: tableMemo.revision, width: available) {
      grid(measured, widths: widths)
    }
    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
      if abs(width - available) > 0.5 { available = width }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .textSelection(.enabled)
  }

  private func grid(_ content: ReplyTableMemo.Content, widths: [CGFloat]) -> some View {
    Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
      columns(content.headers, widths: widths).font(Theme.Typography.body.weight(.semibold))
        .foregroundStyle(Theme.Palette.textSecondary)
      ForEach(content.rows.enumerated(), id: \.offset) { _, row in
        Hairline().gridCellUnsizedAxes(.horizontal)
        columns(row, widths: widths).font(Theme.Typography.body).foregroundStyle(Theme.Palette.textPrimary)
      }
    }
    .padding(12).gHairlineBorder(Theme.Metrics.radiusBlock)
  }

  private func columns(_ values: [AttributedString], widths: [CGFloat]) -> some View {
    GridRow {
      ForEach(values.enumerated(), id: \.offset) { index, value in
        Text(value).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
          .frame(width: max(0, widths[index] - 20), alignment: alignment(for: index))
          .padding(.horizontal, 10).padding(.vertical, 8).textSelection(.enabled)
      }
    }
  }

  // Apply the same link policy to selectable table cells.
  private func inlineText(_ value: String) -> AttributedString {
    guard
      var text = try? AttributedString(
        markdown: value, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    else { return AttributedString(value) }
    let disallowed = text.runs.compactMap { run -> Range<AttributedString.Index>? in
      guard let url = run.link, !ReplyMarkdown.isAllowedLink(url) else { return nil }
      return run.range
    }
    for range in disallowed { text[range].link = nil }
    return text
  }

  private static let wrapColumn: CGFloat = 260
  private static let minColumn: CGFloat = 96

  private func columnWidths(natural: [CGFloat], fitting available: CGFloat) -> [CGFloat] {
    let total = natural.reduce(0, +)
    guard available > 0, total > 0, total <= available else { return natural }
    return natural.map { $0 + (available - total) * ($0 / total) }
  }

  private func preparedTable() -> ReplyTableMemo.Content {
    if tableMemo.table == table, let content = tableMemo.content { return content }
    let body = NSFont.systemFont(ofSize: Theme.Typography.bodySize)
    let strong = NSFont.systemFont(ofSize: Theme.Typography.bodySize, weight: .semibold)
    var natural = Array(repeating: Self.minColumn, count: table.headers.count)
    func measure(_ value: String, column: Int, font: NSFont) -> AttributedString {
      let parsed = inlineText(value)
      let line = ReplyMarkdown.preview(value, limit: 10_000)
      let width = ceil((line as NSString).size(withAttributes: [.font: font]).width) + 20
      natural[column] = min(Self.wrapColumn, max(natural[column], width))
      return parsed
    }
    let headers = table.headers.enumerated().map { measure($0.element, column: $0.offset, font: strong) }
    let rows = table.rows.map { row in
      row.enumerated().map { measure($0.element, column: $0.offset, font: body) }
    }
    let content = ReplyTableMemo.Content(headers: headers, rows: rows, natural: natural)
    tableMemo.table = table
    tableMemo.content = content
    tableMemo.revision &+= 1
    return content
  }

  private func alignment(for column: Int) -> Alignment {
    switch table.alignments.indices.contains(column) ? table.alignments[column] : .leading {
    case .leading: return .leading
    case .center: return .center
    case .trailing: return .trailing
    }
  }
}

private final class ReplyTableMemo {
  struct Content {
    let headers: [AttributedString]
    let rows: [[AttributedString]]
    let natural: [CGFloat]
  }
  var table: ReplyTable?
  var content: Content?
  var revision = 0
}

private struct TableHorizontalScroll<Content: View>: NSViewRepresentable {
  var panning: Bool
  let revision: Int
  let width: CGFloat
  @ViewBuilder let content: () -> Content

  final class Coordinator {
    var revision: Int?
    var width: CGFloat?
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> PreferVerticalOuterScrollView {
    let scroll = PreferVerticalOuterScrollView()
    scroll.documentView = NSHostingView(rootView: content())
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = false
    scroll.hasHorizontalScroller = true
    scroll.autohidesScrollers = true
    scroll.horizontalScrollElasticity = .allowed
    scroll.verticalScrollElasticity = .none
    scroll.scrollerStyle = .overlay
    scroll.forwardsAllWheels = !panning
    return scroll
  }

  func updateNSView(_ scroll: PreferVerticalOuterScrollView, context: Context) {
    scroll.forwardsAllWheels = !panning
    let coordinator = context.coordinator
    guard coordinator.revision != revision || coordinator.width != width,
      let host = scroll.documentView as? NSHostingView<Content> else { return }
    coordinator.revision = revision
    coordinator.width = width
    host.rootView = content()
    host.layoutSubtreeIfNeeded()
    let size = host.fittingSize
    let next = CGSize(width: max(size.width, 1), height: max(size.height, 1))
    if abs(host.frame.width - next.width) > 0.5 || abs(host.frame.height - next.height) > 0.5 {
      host.frame = CGRect(origin: .zero, size: next)
    }
    scroll.invalidateIntrinsicContentSize()
  }
}

private final class PreferVerticalOuterScrollView: NSScrollView {
  // When the table fits, forward all wheel input to the transcript.
  var forwardsAllWheels = true

  override var intrinsicContentSize: NSSize {
    let height = documentView?.fittingSize.height
      ?? documentView?.frame.height
      ?? 1
    return NSSize(width: NSView.noIntrinsicMetric, height: max(1, ceil(height)))
  }

  override func scrollWheel(with event: NSEvent) {
    let dy = abs(event.scrollingDeltaY)
    let dx = abs(event.scrollingDeltaX)
    if forwardsAllWheels || dy > dx {
      (enclosingScrollView ?? nextResponder)?.scrollWheel(with: event)
    } else {
      super.scrollWheel(with: event)
    }
  }
}

private struct ReplyTableStyle: MarkdownTableStyle {
  func makeBody(configuration: Configuration) -> some View {
    Grid(horizontalSpacing: 0, verticalSpacing: 0) {
      configuration.table.header
      ForEach(configuration.table.rows.enumerated(), id: \.offset) { _, row in
        Hairline()
        row
      }
    }
    .markdownTableCellPadding(8).padding(12).frame(maxWidth: .infinity, alignment: .leading)
    .gHairlineBorder(Theme.Metrics.radiusBlock)
  }
}

private struct ReplyLinkRenderer: MarkdownLinkRenderer {
  private func sourceIcon(_ url: URL) -> String {
    if url.scheme == "mailto" { return "envelope" }
    let host = url.host?.lowercased() ?? ""
    func from(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
    if from("github.com") || from("gitlab.com") { return "chevron.left.forwardslash.chevron.right" }
    if from("youtube.com") || from("youtu.be") { return "play.rectangle" }
    if from("developer.apple.com") { return "apple.logo" }
    if from("wikipedia.org") { return "book.closed" }
    if url.pathExtension.lowercased() == "pdf" { return "doc.richtext" }
    return "globe"
  }

  @ViewBuilder func makeBody(configuration: MarkdownLinkRendererConfiguration) -> some View {
    let url = configuration.url
    if ReplyMarkdown.isAllowedLink(url) {
      Button { NSWorkspace.shared.open(url) } label: {
        HStack(spacing: 3) {
          Image(systemName: sourceIcon(url)).font(.system(size: 9)).accessibilityHidden(true)
          configuration.label
        }
        .foregroundStyle(Theme.Palette.textPrimary)
        .overlay(alignment: .bottom) {
          Rectangle().fill(Theme.Palette.textTertiary.opacity(0.45)).frame(height: 1)
            .allowsHitTesting(false)
        }
      }
      .buttonStyle(.plain).help(url.host ?? url.scheme ?? "")
      .onHover { if $0 { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
    } else {
      configuration.label
    }
  }
}
