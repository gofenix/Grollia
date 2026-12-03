import AppKit
import Foundation
import IoriCore
import Markdown
import MarkdownView
import SwiftUI

/// Give the reader the first and final text immediately. While it grows, publish
/// the newest snapshot at most once per interval so Markdown keeps pace with reading.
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
          // Tables are expensive to re-split and remeasure; give them a longer
          // coalescing window than plain prose.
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

/// A reply, rendered as selectable text.
///
/// `MarkdownText` lays prose out in a single text view, so a drag from the first
/// word selects through paragraphs, lists, quotes and code. A stack of `Text`
/// views cannot do that: SwiftUI gives each one its own selection, and a reply
/// built that way can only be selected a paragraph — or a bullet — at a time.
///
/// Tables are the exception, and they are lifted out first. The renderer draws a
/// table as one attachment inside that text view, and an attachment is a single
/// character to selection: dragging across it tints the whole table and a reader
/// cannot pick one meeting's name out of a row. Each table is therefore drawn
/// here as ordinary views, where every cell is text the pointer can select.
///
/// Parsing is `swift-markdown` (cmark), the same parser GitHub uses; this file
/// only supplies the theme, so the reply matches the chrome around it.
struct MarkdownView: View, Equatable {
  let source: String
  let cachesWidth: Bool

  private var segments: [ReplySegment] {
    // A reply with no table is the common case, and it must not pay for a split.
    source.contains("|") ? ReplySegments.split(source) : [.markdown(source)]
  }

  var body: some View {
    let segments = segments
    let hasWideBlock = ReplyBlockWidth.isWide(source, segments: segments)
    let cap = hasWideBlock
      ? Theme.Metrics.structuredReplyMax - 24
      : ReplyWidth.cap(for: source, cachesWidth: cachesWidth)
    // Propose a concrete width into the text view. A plain `maxWidth` left
    // AppKit measuring height at a wider size than the grey plate, so the last
    // line painted past the bubble.
    ReplyWidthCap(cap: cap) {
      ReplyLayout {
        ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
          switch segment {
          case .markdown(let text):
            prose(text)
              .frame(maxWidth: .infinity, alignment: .leading)
          case .table(let table):
            ReplyTableView(table: table)
          }
        }
      }
    }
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
        .background(InlineCodePlateInstaller())
    }
      .markdownElementRenderer(.link(ReplyLinkRenderer(), urlScheme: "https"))
      .markdownElementRenderer(.link(ReplyLinkRenderer(), urlScheme: "http"))
      .markdownElementRenderer(.link(ReplyLinkRenderer(), urlScheme: "mailto"))
  }
}

/// Restricts the parsed document before it reaches MarkdownView's HTML and link fallbacks.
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

/// Caps the reply at a measured width while still shrinking when the column is
/// narrower. Always forwards that concrete width to children so AppKit wraps
/// and reports height for the same plate the background draws.
private struct ReplyWidthCap<Content: View>: View {
  let cap: CGFloat
  @ViewBuilder let content: Content

  var body: some View {
    ReplyWidthCapLayout(cap: cap) { content }
  }
}

private struct ReplyWidthCapLayout: Layout {
  var cap: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let child = subviews.first else { return .zero }
    let width = resolvedWidth(proposal: proposal)
    let size = child.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
    return CGSize(width: width, height: size.height)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    guard let child = subviews.first else { return }
    let width = bounds.width
    child.place(
      at: CGPoint(x: bounds.minX, y: bounds.minY),
      anchor: .topLeading,
      proposal: ProposedViewSize(width: width, height: bounds.height))
  }

  private func resolvedWidth(proposal: ProposedViewSize) -> CGFloat {
    let offered = proposal.width ?? .infinity
    if offered.isFinite { return min(max(0, offered), cap) }
    return max(0, cap)
  }
}

/// Give each section the same width during measurement and placement. The
/// native text view wraps at that width and reports its natural height.
private struct ReplyLayout: Layout {
  private let spacing: CGFloat = 14

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
      ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
    let childProposal = ProposedViewSize(width: width, height: nil)
    let height = subviews.reduce(CGFloat.zero) {
      $0 + $1.sizeThatFits(childProposal).height
    }
    return CGSize(width: width, height: height + spacing * CGFloat(max(0, subviews.count - 1)))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let childProposal = ProposedViewSize(width: bounds.width, height: nil)
    var y = bounds.minY
    for subview in subviews {
      subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: childProposal)
      y += subview.sizeThatFits(childProposal).height + spacing
    }
  }
}

// MARK: - Width

/// Code fences and tables use the wide plate. Prose, lists, and bold do not.
enum ReplyBlockWidth {
  static func isWide(_ source: String, segments: [ReplySegment]? = nil) -> Bool {
    if source.contains("```") || source.contains("~~~") { return true }
    guard source.contains("|") else { return false }
    let parts = segments ?? ReplySegments.split(source)
    return parts.contains { if case .table = $0 { return true }; return false }
  }
}

/// How wide a reply's text should be.
///
/// The renderer fills the width it is offered. The unwrapped measure keeps a
/// short answer short and puts a ceiling on prose line length.
@MainActor private enum ReplyWidth {
  private static var entries: [String: CGFloat] = [:]
  private static var order: [String] = []

  static func cap(for source: String, cachesWidth: Bool) -> CGFloat {
    let limit = Theme.Metrics.replyMax - 24
    if let hit = entries[source] { return min(hit, limit) }
    let width = measure(source)
    guard cachesWidth else { return min(width, limit) }
    entries[source] = width
    order.append(source)
    if order.count > 64 { entries.removeValue(forKey: order.removeFirst()) }
    return min(width, limit)
  }

  /// Matches `.markdownListIndent(18)` plus a bullet/number gutter so a list
  /// line is not measured narrower than what AppKit actually draws.
  private static let listGutter: CGFloat = 28
  /// Inline-code plate pads 4 pt each side (`radiusInlineCode`).
  private static let inlineCodePad: CGFloat = 8

  private static func measure(_ source: String) -> CGFloat {
    let font = NSFont.systemFont(ofSize: Theme.Typography.bodySize, weight: .regular)
    let strong = NSFont.systemFont(ofSize: Theme.Typography.bodySize, weight: .semibold)
    let mono = NSFont.monospacedSystemFont(ofSize: Theme.Typography.codeSize, weight: .regular)
    let inlineMono = NSFont.monospacedSystemFont(
      ofSize: Theme.Typography.inlineCodeSize, weight: .regular)
    var widest: CGFloat = 0
    var inFence = false
    for raw in source.components(separatedBy: "\n") {
      let trimmed = raw.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
        inFence.toggle()
        continue
      }
      if inFence {
        let extra: CGFloat = 24
        widest = max(
          widest, (raw as NSString).size(withAttributes: [.font: mono]).width + extra)
        continue
      }
      let list = listIndent(trimmed)
      let face = headingFace(trimmed) ? strong : font
      let width = proseWidth(trimmed, font: face, inlineMono: inlineMono) + list
      widest = max(widest, width)
    }
    // A few points of slack so glyph rounding and CJK punctuation cannot spill
    // past the grey plate.
    return ceil(widest) + 8
  }

  private static func listIndent(_ line: String) -> CGFloat {
    let pattern = #"^\s{0,3}([-*+]\s+|\d+[.)]\s+|>\s?)"#
    guard line.range(of: pattern, options: .regularExpression) != nil else { return 0 }
    return listGutter
  }

  private static func headingFace(_ line: String) -> Bool {
    line.range(of: #"^\s{0,3}#{1,6}\s+"#, options: .regularExpression) != nil
  }

  /// Strip markdown marks, but measure inline code with the mono face and plate.
  private static func proseWidth(_ line: String, font: NSFont, inlineMono: NSFont) -> CGFloat {
    var text = line
    text = text.replacingOccurrences(
      of: #"^\s{0,3}(#{1,6}\s+|>\s?|[-*+]\s+|\d+[.)]\s+)"#,
      with: "", options: .regularExpression)
    text = text.replacingOccurrences(
      of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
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
    total += markedWidth(String(remaining), font: font)
    return total
  }

  private static func markedWidth(_ text: String, font: NSFont) -> CGFloat {
    let plain = text.replacingOccurrences(
      of: #"(?<!\\)[*_~]{1,3}"#, with: "", options: .regularExpression)
    return (plain as NSString).size(withAttributes: [.font: font]).width
  }
}

// MARK: - Type

/// The reply's type ramp, taken from `Theme` so a reply reads at the same size
/// as the composer and the byline above it.
private struct ReplyFontGroup: MarkdownFontGroup {
  var body: any CustomCTFontConvertible {
    NSFont.systemFont(ofSize: Theme.Typography.bodySize)
  }
  var h1: (any CustomCTFontConvertible)? {
    NSFont.systemFont(ofSize: 20, weight: .semibold)
  }
  var h2: (any CustomCTFontConvertible)? {
    NSFont.systemFont(ofSize: 16, weight: .semibold)
  }
  var h3: (any CustomCTFontConvertible)? {
    NSFont.systemFont(ofSize: 14.5, weight: .semibold)
  }
  var codeBlock: (any CustomCTFontConvertible)? {
    NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
  }
  var blockQuote: (any CustomCTFontConvertible)? {
    NSFont.systemFont(ofSize: Theme.Typography.bodySize)
  }
}

// MARK: - Blocks

/// A fenced block the way Grok Bot draws one: 13 px mono, secondary ink, an
/// 8 px corner and 8 by 12 px of padding on the quaternary wash. No language
/// label and no syntax colour. The identity matters. The renderer hosts each
/// block as its own view, and without an id it mints a new one on every refresh.
private struct ReplyCodeBlockStyle: MarkdownCodeBlockStyle {
  func makeBody(configuration: Configuration) -> some View {
    Text(code(configuration.code))
      .textSelection(.enabled)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .background(
        Theme.Palette.inlineCodeFill,
        in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusCode, style: .continuous))
      .id(configuration.code.hashValue)
  }

  /// 20 px line height, and a break on any character, matching the turn's
  /// `overflow-wrap: anywhere` and the fence's `line-height`.
  private func code(_ source: String) -> AttributedString {
    var text = AttributedString(source)
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byCharWrapping
    style.minimumLineHeight = 20
    text.font = Font.system(size: Theme.Typography.codeSize, design: .monospaced)
    text.foregroundColor = Theme.Palette.inlineCodeText
    text.paragraphStyle = style
    return text
  }
}

/// A quote with the same left rule the app uses elsewhere: a quiet bar, not a
/// tinted plate.
private struct ReplyBlockQuoteStyle: MarkdownBlockQuoteStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.content
      .font(Theme.Typography.body)
      .foregroundStyle(Theme.Palette.textSecondary)
      .padding(.leading, 14)
      .frame(maxWidth: .infinity, alignment: .leading)
      .overlay(alignment: .leading) {
        Rectangle()
          .fill(Theme.Palette.hairlineStrong)
          .frame(width: 2)
      }
  }
}

// MARK: - Tables

/// A table drawn as views, so every cell is text the pointer can select.
///
/// The style below only reaches the tables the renderer still owns — one nested
/// in a quote or a list, which stays in the markdown. Top-level tables never
/// reach it: `MarkdownView` lifts them out and draws them here.
struct ReplyTableView: View {
  let table: ReplyTable
  /// The width this table may occupy. It is read from the scroll view, which
  /// takes the width its parent offers; measuring the grid instead would feed
  /// the chosen column widths back in as the budget and let the table ratchet
  /// wider than the bubble it sits in.
  @State private var available: CGFloat = 0
  @State private var widthMemo = ColumnWidthMemo()

  var body: some View {
    // SwiftUI's horizontal ScrollView eats vertical wheels over a wide table and
    // freezes the transcript. Forward vertical-dominant gestures to the outer
    // chat scroll; only pan the table when the gesture is mostly sideways.
    TableHorizontalScroll(
      panning: !fits,
      contentKey: tableContentKey &* 31 &+ Int((available * 2).rounded())
    ) {
      grid(fitting: max(0, available - 24))
    }
    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
      if abs(width - available) > 0.5 { available = width }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .textSelection(.enabled)
  }

  private var tableContentKey: Int {
    var hash = table.headers.count &* 31 &+ table.rows.count
    for header in table.headers { hash = hash &* 31 &+ header.hashValue }
    if let first = table.rows.first {
      for cell in first { hash = hash &* 31 &+ cell.hashValue }
    }
    if table.rows.count > 1, let last = table.rows.last {
      for cell in last { hash = hash &* 31 &+ cell.hashValue }
    }
    return hash
  }

  /// Whether the content fits the width offered, in which case the table must
  /// not pan: a horizontal scroll view would otherwise swallow wheel gestures
  /// the transcript needs.
  private var fits: Bool {
    guard available > 0 else { return true }
    return columnWidths(fitting: available - 24).reduce(0, +) <= available - 24
  }

  private func grid(fitting available: CGFloat) -> some View {
    let widths = columnWidths(fitting: available)
    return Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
      GridRow {
        ForEach(Array(table.headers.enumerated()), id: \.offset) { index, header in
          cell(header, column: index, width: widths[index])
            .font(Theme.Typography.body.weight(.semibold))
            .foregroundStyle(Theme.Palette.textSecondary)
        }
      }
      ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
        Divider().overlay(Theme.Palette.hairline)
          .gridCellUnsizedAxes(.horizontal)
        GridRow {
          ForEach(Array(row.enumerated()), id: \.offset) { index, value in
            cell(value, column: index, width: widths[index])
              .font(Theme.Typography.body)
              .foregroundStyle(Theme.Palette.textPrimary)
          }
        }
      }
    }
    .padding(12)
    .overlay {
      RoundedRectangle(cornerRadius: Theme.Metrics.radiusBlock, style: .continuous)
        .strokeBorder(Theme.Palette.hairline)
    }
  }

  private func cell(_ value: String, column: Int, width: CGFloat) -> some View {
    Text(inlineText(value))
      // Prose cells wrap inside the column. Truncating with "…" hid the point of
      // comparison tables — the words themselves.
      .lineLimit(nil)
      .fixedSize(horizontal: false, vertical: true)
      .frame(width: max(0, width - 20), alignment: alignment(for: column))
      .padding(.horizontal, 10).padding(.vertical, 8)
      .textSelection(.enabled)
  }

  /// A cell's words with their inline marks drawn.
  ///
  /// Cells are drawn outside the markdown renderer, so `**bold**` used to print
  /// its own asterisks. Parsing is Foundation's inline Markdown, the same
  /// emphasis and code the prose gets; only the link policy stays ours, because
  /// a cell may not open what a reply may not open.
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

  /// Soft cap for a prose column. Wider than this and the cell wraps; the table
  /// pans horizontally instead of crushing text into "…".
  private static let wrapColumn: CGFloat = 260
  private static let minColumn: CGFloat = 96

  /// Column widths from what each column actually says.
  ///
  /// Short label columns stay tight. Long prose is capped at `wrapColumn` so it
  /// wraps rather than stretching one line across the window. If the sum still
  /// exceeds the bubble, keep those widths and pan — never squeeze cells until
  /// the words disappear behind an ellipsis.
  private func columnWidths(fitting available: CGFloat) -> [CGFloat] {
    let count = table.headers.count
    guard count > 0 else { return [] }
    let key = tableContentKey
    if widthMemo.key == key, abs(widthMemo.available - available) < 0.5, !widthMemo.widths.isEmpty {
      return widthMemo.widths
    }
    let natural = (0..<count).map { naturalWidth(of: $0) }
    let widths: [CGFloat]
    if available > 0 {
      let total = natural.reduce(0, +)
      if total <= available {
        let extra = available - total
        widths = natural.map { $0 + extra * ($0 / max(total, 1)) }
      } else {
        widths = natural
      }
    } else {
      widths = natural
    }
    widthMemo.key = key
    widthMemo.available = available
    widthMemo.widths = widths
    return widths
  }

  private func naturalWidth(of column: Int) -> CGFloat {
    let body = NSFont.systemFont(ofSize: Theme.Typography.bodySize)
    let strong = NSFont.systemFont(ofSize: Theme.Typography.bodySize, weight: .semibold)
    var widest: CGFloat = 0
    func measure(_ value: String, _ font: NSFont) {
      let line = ReplyMarkdown.preview(value, limit: 10_000)
      widest = max(widest, (line as NSString).size(withAttributes: [.font: font]).width)
    }
    if table.headers.indices.contains(column) { measure(table.headers[column], strong) }
    for row in table.rows where row.indices.contains(column) { measure(row[column], body) }
    return min(Self.wrapColumn, max(Self.minColumn, ceil(widest) + 20))
  }

  private func alignment(for column: Int) -> Alignment {
    switch table.alignments.indices.contains(column) ? table.alignments[column] : .leading {
    case .leading: return .leading
    case .center: return .center
    case .trailing: return .trailing
    }
  }
}

/// Horizontal pan for wide tables that still lets the transcript scroll.
///
/// A SwiftUI `ScrollView(.horizontal)` claims every wheel/trackpad event over
/// the table, so a tall comparison grid freezes vertical reading. This scroll
/// view only keeps sideways gestures; vertical-dominant ones go to the enclosing
/// chat `NSScrollView`.
private final class ColumnWidthMemo {
  var key = 0
  var available: CGFloat = -1
  var widths: [CGFloat] = []
}

private struct TableHorizontalScroll<Content: View>: NSViewRepresentable {
  var panning: Bool
  var contentKey: Int
  @ViewBuilder var content: () -> Content

  final class Coordinator {
    var host: NSHostingView<Content>?
    var contentKey = Int.min
    var panning = true
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> PreferVerticalOuterScrollView {
    let scroll = PreferVerticalOuterScrollView()
    let host = NSHostingView(rootView: content())
    host.translatesAutoresizingMaskIntoConstraints = true
    context.coordinator.host = host
    context.coordinator.contentKey = contentKey
    context.coordinator.panning = panning
    scroll.documentView = host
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
    let sameContent = context.coordinator.contentKey == contentKey
      && context.coordinator.panning == panning
    context.coordinator.panning = panning
    guard let host = context.coordinator.host else { return }
    guard !sameContent else { return }
    context.coordinator.contentKey = contentKey
    host.rootView = content()
    host.layoutSubtreeIfNeeded()
    let size = host.fittingSize
    let next = CGSize(width: max(size.width, 1), height: max(size.height, 1))
    if abs(host.frame.width - next.width) > 0.5 || abs(host.frame.height - next.height) > 0.5 {
      host.frame = CGRect(origin: .zero, size: next)
    }
    scroll.noteDocumentResized()
  }
}

private final class PreferVerticalOuterScrollView: NSScrollView {
  /// When true the table fits, so every wheel goes to the transcript.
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
      if let outer = enclosingScrollView {
        outer.scrollWheel(with: event)
      } else {
        nextResponder?.scrollWheel(with: event)
      }
      return
    }
    super.scrollWheel(with: event)
  }

  func noteDocumentResized() {
    invalidateIntrinsicContentSize()
  }
}

/// The table style for tables the renderer still owns.
///
/// It matches `ReplyTableView` so a table looks the same wherever it lands, but
/// its cells cannot be selected individually — that is the cost of a table
/// nested somewhere the split does not reach.
private struct ReplyTableStyle: MarkdownTableStyle {
  func makeBody(configuration: Configuration) -> some View {
    ReplyStyledTable(configuration: configuration)
  }

  private struct ReplyStyledTable: View {
    let configuration: MarkdownTableStyleConfiguration

    var body: some View {
      Grid(horizontalSpacing: 0, verticalSpacing: 0) {
        configuration.table.header
        ForEach(Array(configuration.table.rows.enumerated()), id: \.offset) { _, row in
          Divider().overlay(Theme.Palette.hairline)
          row
        }
      }
      .markdownTableCellPadding(8)
      .padding(12)
      .frame(maxWidth: .infinity, alignment: .leading)
      .overlay {
        RoundedRectangle(cornerRadius: Theme.Metrics.radiusBlock, style: .continuous)
          .strokeBorder(Theme.Palette.hairline)
      }
    }
  }
}

// MARK: - Inline code

/// Grok Bot draws inline code as a run, not a view: mono at 0.93 em, secondary
/// ink, 4 px of horizontal padding, a 4 px corner, and `box-decoration-break:
/// clone` so a token that wraps keeps a plate on each line.
///
/// The markdown library can only paint a square background in the run's own
/// tint, and that rectangle runs out to the margin once the token wraps. This
/// clears that background and draws the plate behind the glyphs instead.
private enum InlineCodeMark {
  static let key = NSAttributedString.Key("iori.inline-code")
  static let font = NSFont.monospacedSystemFont(
    ofSize: Theme.Typography.inlineCodeSize, weight: .regular)

  @MainActor static func restyle(_ storage: NSTextStorage) {
    let full = NSRange(location: 0, length: storage.length)
    var ranges: [NSRange] = []
    storage.enumerateAttribute(.backgroundColor, in: full) { value, range, _ in
      if value != nil { ranges.append(range) }
    }
    // `endEditing` posts this notification again. The second pass finds no
    // background, because this pass just removed it, and stops.
    guard !ranges.isEmpty else { return }
    storage.beginEditing()
    let ink = NSColor(Theme.Palette.inlineCodeText)
    for range in ranges {
      storage.addAttributes(
        [.font: font, .foregroundColor: ink, key: true], range: range)
      storage.removeAttribute(.backgroundColor, range: range)
    }
    storage.endEditing()
  }
}

/// Draws one rounded plate per line of an inline-code run.
///
/// TextKit's own background rect is the whole line fragment: a wrapped token
/// paints out to the margin, and the rect is as tall as the line. Grok Bot's
/// plate is the glyphs on that line, plus 4 px on each side, one piece per line.
private final class CodePlateLayoutManager: NSLayoutManager {
  override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
    paintPlates(in: glyphsToShow, at: origin)
    super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
  }

  /// The library wash is what smears. Selection and marked-text fills stay.
  override func fillBackgroundRectArray(
    _ rectArray: UnsafePointer<NSRect>,
    count rectCount: Int,
    forCharacterRange charRange: NSRange,
    color: NSColor
  ) {
    if hasLibraryWash(charRange) { return }
    super.fillBackgroundRectArray(
      rectArray, count: rectCount, forCharacterRange: charRange, color: color)
  }

  private func hasLibraryWash(_ chars: NSRange) -> Bool {
    guard let storage = textStorage, chars.length > 0, chars.location < storage.length else {
      return false
    }
    return storage.attribute(.backgroundColor, at: chars.location, effectiveRange: nil) != nil
  }

  private func paintPlates(in glyphsToShow: NSRange, at origin: NSPoint) {
    guard let storage = textStorage else { return }
    let shown = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
    guard shown.length > 0 else { return }
    var covered = IndexSet()
    for key in [InlineCodeMark.key, .backgroundColor] {
      storage.enumerateAttribute(key, in: shown) { value, range, _ in
        guard value != nil else { return }
        let span = range.location..<NSMaxRange(range)
        guard !covered.contains(integersIn: span) else { return }
        covered.insert(integersIn: span)
        self.paint(range, glyphsToShow: glyphsToShow, origin: origin)
      }
    }
  }

  private func paint(_ chars: NSRange, glyphsToShow: NSRange, origin: NSPoint) {
    let glyphs = glyphRange(forCharacterRange: chars, actualCharacterRange: nil)
    let draw = NSIntersectionRange(glyphs, glyphsToShow)
    guard draw.length > 0 else { return }
    enumerateLineFragments(forGlyphRange: draw) { _, _, _, fragment, _ in
      let hit = NSIntersectionRange(fragment, draw)
      guard let plate = self.plate(for: hit, origin: origin) else { return }
      NSColor(Theme.Palette.inlineCodeFill).setFill()
      let radius = min(Theme.Metrics.radiusInlineCode, plate.height / 2)
      NSBezierPath(roundedRect: plate, xRadius: radius, yRadius: radius).fill()
    }
  }

  /// `boundingRect` of a run that wraps is the whole column. Split by line
  /// first and it is the glyphs. The rect's height is still the line, so the
  /// plate uses the font's em box, seated on the baseline.
  private func plate(for glyphs: NSRange, origin: NSPoint) -> NSRect? {
    guard glyphs.length > 0, let storage = textStorage else { return nil }
    guard let container = textContainer(forGlyphAt: glyphs.location, effectiveRange: nil) else {
      return nil
    }
    let chars = characterRange(
      forGlyphRange: NSRange(location: glyphs.location, length: 1), actualGlyphRange: nil)
    guard chars.location < storage.length else { return nil }
    let font = (storage.attribute(.font, at: chars.location, effectiveRange: nil) as? NSFont)
      ?? InlineCodeMark.font
    let bounds = boundingRect(forGlyphRange: glyphs, in: container)
    guard bounds.width > 0.5 else { return nil }
    let line = lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
    let baseline = location(forGlyphAt: glyphs.location)
    let pad = Theme.Metrics.radiusInlineCode
    let height = font.ascender - font.descender
    let x = bounds.origin.x + origin.x - pad
    let y = line.origin.y + baseline.y - font.ascender + origin.y
    return NSRect(x: x, y: y, width: bounds.width + pad * 2, height: height)
  }
}

/// Finds the prose text view and installs the plate. One installer per reader,
/// so a transcript of many replies does not restyle a neighbour's text.
private struct InlineCodePlateInstaller: NSViewRepresentable {
  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSView {
    let view = NSView(frame: .zero)
    view.isHidden = true
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    let coordinator = context.coordinator
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        guard let textView = Self.nearestTextView(to: nsView) else { return }
        coordinator.attach(textView)
      }
    }
  }

  /// The prose text view lives in this row. The document view holds every row,
  /// and a zero-sized installer whose search reaches it restyles whichever
  /// text view happens to be nearest — that swap is what leaves an empty plate.
  private static func nearestTextView(to view: NSView) -> NSTextView? {
    let anchor = view.convert(view.bounds, to: nil)
    var node: NSView? = view.superview
    var hops = 0
    while let current = node, hops < 8 {
      if current.superview is NSClipView { return nil }
      let owned = textViews(in: current)
      if let best = owned.min(by: { lhs, rhs in
        let left = lhs.convert(lhs.bounds, to: nil)
        let right = rhs.convert(rhs.bounds, to: nil)
        return hypot(left.midX - anchor.midX, left.midY - anchor.midY)
          < hypot(right.midX - anchor.midX, right.midY - anchor.midY)
      }) {
        return best
      }
      node = current.superview
      hops += 1
    }
    return nil
  }

  private static func textViews(in view: NSView) -> [NSTextView] {
    var found: [NSTextView] = []
    if let textView = view as? NSTextView { found.append(textView) }
    for subview in view.subviews { found.append(contentsOf: textViews(in: subview)) }
    return found
  }

  final class Coordinator: NSObject, @MainActor NSTextStorageDelegate {
    private weak var textView: NSTextView?
    private var restyling = false

    @MainActor func attach(_ textView: NSTextView) {
      // A text view still at zero width lays out one empty line and then caches
      // that height. Installing the plate then keeps the empty plate.
      guard textView.bounds.width > 1 else { return }
      guard self.textView !== textView else {
        if let storage = textView.textStorage { InlineCodeMark.restyle(storage) }
        return
      }
      self.textView = textView
      installPlate(on: textView)
      guard let storage = textView.textStorage else { return }
      storage.delegate = self
      InlineCodeMark.restyle(storage)
    }

    @MainActor func textStorage(
      _ textStorage: NSTextStorage,
      didProcessEditing edited: NSTextStorageEditActions,
      range: NSRange,
      changeInLength delta: Int
    ) {
      guard !restyling else { return }
      restyling = true
      defer { restyling = false }
      InlineCodeMark.restyle(textStorage)
    }

    @MainActor private func installPlate(on textView: NSTextView) {
      guard !(textView.layoutManager is CodePlateLayoutManager),
        let container = textView.textContainer
      else { return }
      // Taking the layout manager off the storage by hand detaches the text
      // view. The wash stays; the glyphs do not. Replacement keeps the string.
      let plate = CodePlateLayoutManager()
      container.replaceLayoutManager(plate)
      let width = textView.bounds.width
      // The text view caches its height for this width. The cache was filled
      // before the plate existed, so a one-line empty measure would stick.
      textView.setFrameSize(NSSize(width: width + 1, height: textView.bounds.height))
      textView.layoutSubtreeIfNeeded()
      textView.setFrameSize(NSSize(width: width, height: textView.bounds.height))
      plate.ensureLayout(for: container)
      textView.invalidateIntrinsicContentSize()
      textView.needsDisplay = true
    }

  }
}

// MARK: - Links

private struct ReplyLinkRenderer: MarkdownLinkRenderer {
  func makeBody(configuration: MarkdownLinkRendererConfiguration) -> some View {
    ReplyLinkView(url: configuration.url, label: configuration.label)
  }
}

private struct ReplyLinkView: View {
  let url: URL
  let label: AnyView

  private var sourceIcon: String {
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

  var body: some View {
    if ReplyMarkdown.isAllowedLink(url) {
      Button {
        NSWorkspace.shared.open(url)
      } label: {
        HStack(spacing: 3) {
          Image(systemName: sourceIcon)
            .font(.system(size: 9)).accessibilityHidden(true)
          label
        }
        .foregroundStyle(Theme.Palette.textPrimary)
        .overlay(alignment: .bottom) {
          Rectangle().fill(Theme.Palette.textTertiary.opacity(0.45)).frame(height: 1)
            .allowsHitTesting(false)
        }
      }
      .buttonStyle(.plain)
      .help(url.host ?? url.scheme ?? "")
      .onHover { inside in
        if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
      }
    } else {
      label
    }
  }
}
