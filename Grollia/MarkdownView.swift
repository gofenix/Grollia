import Foundation
import GrolliaCore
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
          try? await Task.sleep(for: .milliseconds(40))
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
    let wide = segments.contains { segment in
      if case .table = segment { return true }
      return false
    } || source.contains("```") || source.contains("~~~")
    ReplyLayout {
      ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
        switch segment {
        case .markdown(let text):
          prose(text)
            .frame(
              maxWidth: text.contains("```") || text.contains("~~~")
                ? .infinity : Theme.Metrics.replyBubbleMax,
              alignment: .leading)
        case .table(let table):
          ReplyTableView(table: table)
        }
      }
    }
    // A bubble hugs its words. The renderer fills whatever width it is offered,
    // so the cap has to be measured from the text: without it a two-word answer
    // would still draw a plate the full width of the column.
    .frame(
      maxWidth: wide ? Theme.Metrics.readingWidth : ReplyWidth.cap(for: source, cachesWidth: cachesWidth),
      alignment: .leading)
  }

  private func prose(_ text: String) -> some View {
    MarkdownReader(text) { parsed in
      MarkdownText(ReplyMarkupPolicy.applying(to: parsed))
        .markdownFontGroup(ReplyFontGroup())
        .lineSpacing(5)
        .markdownComponentSpacing(14)
        .markdownListIndent(18)
        .markdownCodeBlockStyle(ReplyCodeBlockStyle())
        .markdownBlockQuoteStyle(ReplyBlockQuoteStyle())
        .markdownTableStyle(ReplyTableStyle())
        // A path or a symbol in backticks is text, not a link. Only the link tint
        // is the link colour; inline code stays the reading colour so a reply full
        // of paths does not read as a wall of blue.
        .tint(Theme.Palette.link, for: .link)
        .tint(Theme.Palette.textPrimary, for: .inlineCodeBlock)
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

/// How wide a reply's bubble should be.
///
/// The renderer is an `NSTextView` that fills the width it is offered, so a
/// short answer left to itself becomes a plate the width of the column. This
/// measures the reply's unwrapped width instead, capped at the reading column:
/// a sentence gets a sentence-sized bubble, a long reply gets the column.
@MainActor private enum ReplyWidth {
  private static var entries: [String: CGFloat] = [:]
  private static var order: [String] = []

  static func cap(for source: String, cachesWidth: Bool) -> CGFloat {
    let limit = Theme.Metrics.replyBubbleMax
    if let hit = entries[source] { return min(hit, limit) }
    let width = measure(source)
    guard cachesWidth else { return min(width, limit) }
    entries[source] = width
    order.append(source)
    if order.count > 64 { entries.removeValue(forKey: order.removeFirst()) }
    return min(width, limit)
  }

  private static func measure(_ source: String) -> CGFloat {
    // Inline emphasis is not wider than the words it wraps, but a heading is,
    // so the measurement is taken at body size with a little room to spare: too
    // wide is a bubble that looks full width, too narrow is a wrapped sentence
    // inside a plate that should have fit it.
    let font = NSFont.systemFont(ofSize: Theme.Typography.bodySize, weight: .semibold)
    var widest: CGFloat = 0
    for line in plainLines(source) {
      let width = (line as NSString).size(withAttributes: [.font: font]).width
      widest = max(widest, width)
    }
    return ceil(widest) + 4
  }

  /// The words of each line, with the marks that are not drawn taken out.
  private static func plainLines(_ source: String) -> [String] {
    source.components(separatedBy: "\n").map { line in
      var text = line
      text = text.replacingOccurrences(
        of: #"^\s{0,3}(#{1,6}\s+|>\s?|[-*+]\s+|\d+[.)]\s+)"#,
        with: "", options: .regularExpression)
      text = text.replacingOccurrences(
        of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
      text = text.replacingOccurrences(
        of: #"(?<!\\)[*_~`]{1,3}"#, with: "", options: .regularExpression)
      return text.trimmingCharacters(in: .whitespaces)
    }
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

/// A code block that reads as an inset card, like the rest of the app's
/// surfaces, instead of the library's default plate.
///
/// The identity matters. The renderer hosts each of these as a separate SwiftUI
/// view inside the text view, and without an id it gives every one a fresh
/// random one — so each refresh tore the block down and built it again. Scrolling
/// a conversation full of code paid for that on every row it brought on screen.
private struct ReplyCodeBlockStyle: MarkdownCodeBlockStyle {
  func makeBody(configuration: Configuration) -> some View {
    ReplyCodeBlockBody(configuration: configuration)
  }

  private struct ReplyCodeBlockBody: View {
    let configuration: MarkdownCodeBlockStyleConfiguration

    var body: some View {
      content.id(configuration.code.hashValue)
    }

    private var content: some View {
    VStack(alignment: .leading, spacing: 6) {
      if let language = configuration.language, !language.isEmpty {
        Text(language)
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textTertiary)
      }
      ScrollView(.horizontal, showsIndicators: false) {
        Text(verbatim: configuration.code)
          .font(Theme.Typography.mono)
          .textSelection(.enabled)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(14)
    .background(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(Theme.Palette.surface)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(Theme.Palette.hairline, lineWidth: 1)
    )
    }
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

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      grid(fitting: max(0, available - 24))
    }
    .scrollDisabled(fits)
    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
      if abs(width - available) > 0.5 { available = width }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .textSelection(.enabled)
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

  /// Column widths from what each column actually says.
  ///
  /// Equal columns crushed a prose column into three or four characters a line
  /// in a narrow window, so each column starts at the width of its own widest
  /// cell and the spare width is shared in proportion. When the table has to
  /// shrink, the squeeze is water-filled: no column goes below an equal share
  /// until the ones that can still use more have taken the rest. A date or a
  /// name therefore keeps its own width and the sentence column absorbs the
  /// loss, instead of every column wrapping mid-token.
  private func columnWidths(fitting available: CGFloat) -> [CGFloat] {
    let count = table.headers.count
    guard count > 0 else { return [] }
    let natural = (0..<count).map { naturalWidth(of: $0) }
    guard available > 0 else { return natural }
    let total = natural.reduce(0, +)
    if total <= available {
      let extra = available - total
      return natural.map { $0 + extra * ($0 / total) }
    }
    var widths = natural
    var remaining = available
    var open = Set(0..<count)
    // Each round gives every open column a fair share; a column that fits inside
    // its share closes at its natural width and hands the rest back.
    while !open.isEmpty {
      let share = remaining / CGFloat(open.count)
      let closing = open.filter { natural[$0] <= share }
      guard !closing.isEmpty else {
        for index in open { widths[index] = share }
        break
      }
      for index in closing {
        widths[index] = natural[index]
        remaining -= natural[index]
        open.remove(index)
      }
    }
    return widths.map { max(56, $0) }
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
    return ceil(widest) + 20
  }

  private func alignment(for column: Int) -> Alignment {
    switch table.alignments.indices.contains(column) ? table.alignments[column] : .leading {
    case .leading: return .leading
    case .center: return .center
    case .trailing: return .trailing
    }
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

// MARK: - Links

/// Opens a link only if it passes `ReplyMarkdown.isAllowedLink`.
private struct ReplyLinkRenderer: MarkdownLinkRenderer {
  func makeBody(configuration: MarkdownLinkRendererConfiguration) -> some View {
    ReplyLinkView(url: configuration.url, label: configuration.label)
  }
}

private struct ReplyLinkView: View {
  let url: URL
  let label: AnyView

  var body: some View {
    if ReplyMarkdown.isAllowedLink(url) {
      Button {
        NSWorkspace.shared.open(url)
      } label: {
        HStack(spacing: 3) {
          Image(systemName: url.scheme == "mailto" ? "envelope" : "globe")
            .font(.system(size: 9)).accessibilityHidden(true)
          label
        }
        .foregroundStyle(Theme.Palette.link)
      }
      .buttonStyle(.plain)
      .onHover { inside in
        if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
      }
    } else {
      label
    }
  }
}
