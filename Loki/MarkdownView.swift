import AppKit
import Foundation
import ImageIO
import LokiCore
import Markdown
import MarkdownView
import SwiftUI

// Show the first and final text immediately, coalescing intermediate streaming updates.
struct ReplyMarkdownView: View {
  let source: String
  let isStreaming: Bool
  var workspaceRoot: String = ""
  var onOpenImage: ((URL, String) -> Void)? = nil
  var onOpenFile: ((ReplyMarkdown.LocalFileTarget) -> Void)? = nil
  @State private var displayed: String
  @State private var pending: String
  @State private var splitter = StreamingMarkdownSplitState()
  @State private var refreshTask: Task<Void, Never>?

  init(
    source: String, isStreaming: Bool, workspaceRoot: String = "",
    onOpenImage: ((URL, String) -> Void)? = nil,
    onOpenFile: ((ReplyMarkdown.LocalFileTarget) -> Void)? = nil
  ) {
    self.workspaceRoot = workspaceRoot
    self.onOpenImage = onOpenImage
    self.onOpenFile = onOpenFile
    self.source = source
    self.isStreaming = isStreaming
    _displayed = State(initialValue: source)
    _pending = State(initialValue: source)
  }

  var body: some View {
    let split = isStreaming ? splitter.update(displayed) : nil
    // A stable host keeps the refresh lifecycle independent of which branch is showing.
    VStack(alignment: .leading, spacing: 0) {
      if let split, split.count > 0 {
        streamingBlocks(split)
      } else {
        markdown(split?.tail ?? source, cachesWidth: !isStreaming, layout: split?.layout).equatable()
      }
    }
      .onAppear {
        displayed = source
        pending = source
      }
      .onChange(of: source) { _, text in
        guard isStreaming else { return }
        pending = text
        guard refreshTask == nil else { return }
        let delay = splitter.containsPipe(text) ? 80 : 40
        refreshTask = Task { @MainActor in
          try? await Task.sleep(for: .milliseconds(delay))
          guard !Task.isCancelled else { return }
          displayed = pending
          refreshTask = nil
        }
      }
      .onChange(of: isStreaming) { _, streaming in
        if !streaming { splitter = StreamingMarkdownSplitState() }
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

  private func markdown(_ text: String, cachesWidth: Bool, layout: ReplyLayout?) -> MarkdownView {
    MarkdownView(source: text, cachesWidth: cachesWidth,
      workspaceRoot: workspaceRoot, onOpenImage: onOpenImage, onOpenFile: onOpenFile, layout: layout)
  }

  // Keep a stable index as the tail freezes. Older closures see only their snapshot's prefix.
  private func streamingBlocks(_ split: StreamingMarkdownSplitState.Snapshot) -> some View {
    VStack(alignment: .leading, spacing: 14) {
      ForEach(0...split.count, id: \.self) { index in
        let frozen = index < split.count
        let block = frozen ? split.blocks.values[index] : nil
        markdown(block?.text ?? split.tail, cachesWidth: frozen, layout: block?.layout ?? split.layout)
          .equatable().frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .frame(
      maxWidth: split.anyFrozenWide || split.layout.isWide ? Theme.Metrics.structuredReplyMax : Theme.Metrics.replyMax,
      alignment: .leading)
  }
}

// Compare exact bytes because canonical Unicode equality does not preserve UTF-8 offsets.
private func extendsBytes(_ text: String, _ prefix: String) -> Bool {
  guard text.utf8.count >= prefix.utf8.count else { return false }
  if prefix.isEmpty { return true }
  return text.utf8.withContiguousStorageIfAvailable { bytes in
    prefix.utf8.withContiguousStorageIfAvailable { old in
      memcmp(bytes.baseAddress!, old.baseAddress!, old.count) == 0
    } ?? false
  } ?? false
}

@MainActor private final class StreamingMarkdownSplitState {
  // Append only. Replacing this buffer on reset keeps previous SwiftUI snapshots valid
  // without copying the entire array at each append.
  final class Blocks {
    var values: [(text: String, layout: ReplyLayout)] = []
  }

  struct Snapshot {
    let blocks: Blocks
    let count: Int
    let anyFrozenWide: Bool
    let tail: String
    let layout: ReplyLayout
  }

  private var previous = ""
  private var tailStartUTF8Offset = 0
  private var snapshot: Snapshot?
  private var hasPipe = false

  func containsPipe(_ text: String) -> Bool {
    guard extendsBytes(text, previous) else { return text.utf8.contains(UInt8(ascii: "|")) }
    return hasPipe || text.utf8.dropFirst(previous.utf8.count).contains(UInt8(ascii: "|"))
  }

  func update(_ text: String) -> Snapshot {
    let extending = extendsBytes(text, previous)
    if extending, previous.utf8.count == text.utf8.count, let snapshot { return snapshot }
    if !extending { tailStartUTF8Offset = 0 }
    let start = text.utf8.index(text.startIndex, offsetBy: tailStartUTF8Offset)
    let split = StreamingMarkdownSplitter.scan(text[start...])
    let reuse = extending && !split.hasDefinition
    let blocks = reuse ? snapshot?.blocks ?? Blocks() : Blocks()
    var wide = reuse && snapshot?.anyFrozenWide == true
    for block in split.frozen {
      let layout = ReplySegmentsCache.layout(block)
      blocks.values.append((block, layout))
      wide = wide || layout.isWide
    }
    let tail = split.hasDefinition ? text : String(split.tail)
    tailStartUTF8Offset = text.utf8.count - tail.utf8.count
    let result = Snapshot(blocks: blocks, count: blocks.values.count, anyFrozenWide: wide,
      tail: tail, layout: ReplyLayout(tail))
    if !extending || !hasPipe {
      let offset = extending ? previous.utf8.count : 0
      hasPipe = text.utf8.dropFirst(offset).contains(UInt8(ascii: "|"))
    }
    previous = text
    snapshot = result
    return result
  }
}

// Split a growing reply into completed top-level blocks and the block still being written.
enum StreamingMarkdownSplitter {
  private struct Fence {
    let marker: UInt8
    let length: Int
  }

  static func splitFrozenAndTail(_ source: String) -> (frozen: [String], tail: String) {
    var text = source
    text.makeContiguousUTF8()
    let result = scan(text[...])
    return (result.frozen, String(result.tail))
  }

  fileprivate static func scan(_ text: Substring) -> (frozen: [String], tail: Substring, hasDefinition: Bool) {
    let bytes = text.utf8
    var frozen: [String] = []
    var blockStart: String.Index?
    var blockEnd = bytes.startIndex
    var inContainer = false
    var endsIndented = false
    var afterBlank = false
    var fence: Fence?
    var cursor = bytes.startIndex

    while cursor < bytes.endIndex {
      let lineStart = cursor
      let lineEnd = bytes[lineStart...].firstIndex(of: UInt8(ascii: "\n")) ?? bytes.endIndex
      cursor = lineEnd < bytes.endIndex ? bytes.index(after: lineEnd) : lineEnd
      let line = bytes[lineStart..<lineEnd]
      let content = line.drop(while: isBlank)
      let indent = line.count - content.count
      let hasTab = line.prefix(indent).contains(UInt8(ascii: "\t"))
      let isIndentedCode = hasTab || indent >= 4

      if let open = fence {
        blockEnd = lineEnd
        if inContainer || !isIndentedCode, closes(open, content) { fence = nil }
        continue
      }
      if content.isEmpty {
        afterBlank = true
        continue
      }
      // A definition can serve links in any block, so the reply must be parsed as a whole.
      if indent <= 3, isLinkDefinition(content) { return ([], text, true) }

      let startsContainer = !isIndentedCode
        && startsListOrQuote(content, isUnfinished: lineEnd == bytes.endIndex)
      if afterBlank, let start = blockStart {
        let continues = inContainer
          ? startsContainer || hasTab || indent >= 2
          : endsIndented && isIndentedCode
        if !continues {
          frozen.append(String(text[start..<blockEnd]))
          blockStart = nil
          inContainer = false
        }
      }
      if blockStart == nil { blockStart = lineStart }
      blockEnd = lineEnd
      afterBlank = false
      inContainer = inContainer || startsContainer
      endsIndented = isIndentedCode
      if inContainer || !isIndentedCode { fence = openingFence(content) }
    }

    guard !frozen.isEmpty, let blockStart else { return ([], text, false) }
    return (frozen, text[blockStart...], false)
  }

  private static func isBlank(_ byte: UInt8) -> Bool {
    byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\r")
  }

  private static func isDigit(_ byte: UInt8) -> Bool {
    (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
  }

  private static func isLinkDefinition(_ content: Substring.UTF8View) -> Bool {
    guard content.first == UInt8(ascii: "[") else { return false }
    let label = content.dropFirst()
    guard let close = label.firstIndex(of: UInt8(ascii: "]")), close > label.startIndex else { return false }
    let rest = label[close...].dropFirst()
    guard rest.first == UInt8(ascii: ":") else { return false }
    return true
  }

  // Digits at the very end of the stream may still become an ordered marker.
  private static func startsListOrQuote(_ content: Substring.UTF8View, isUnfinished: Bool) -> Bool {
    content.first == UInt8(ascii: ">") || listMarkerLength(content) != nil
      || (isUnfinished && content.count <= 9 && content.allSatisfy(isDigit))
  }

  private static func listMarkerLength(_ content: Substring.UTF8View) -> Int? {
    guard let first = content.first else { return nil }
    var length = 1
    if first != UInt8(ascii: "-"), first != UInt8(ascii: "*"), first != UInt8(ascii: "+") {
      let digits = content.prefix(while: isDigit).count
      guard (1...9).contains(digits), let delimiter = content.dropFirst(digits).first,
        delimiter == UInt8(ascii: ".") || delimiter == UInt8(ascii: ")") else { return nil }
      length = digits + 1
    }
    return content.dropFirst(length).first.map(isBlank) ?? true ? length : nil
  }

  // A fence can open on the same line as its list marker.
  private static func openingFence(_ line: Substring.UTF8View) -> Fence? {
    var content = line
    while let length = listMarkerLength(content) {
      content = content.dropFirst(length).drop(while: isBlank)
    }
    guard let marker = content.first, marker == UInt8(ascii: "`") || marker == UInt8(ascii: "~") else { return nil }
    let length = content.prefix { $0 == marker }.count
    guard length >= 3 else { return nil }
    // Backticks after the run make it inline code.
    if marker == UInt8(ascii: "`"), content.dropFirst(length).contains(marker) { return nil }
    return Fence(marker: marker, length: length)
  }

  private static func closes(_ fence: Fence, _ content: Substring.UTF8View) -> Bool {
    let length = content.prefix { $0 == fence.marker }.count
    return length >= fence.length && content.dropFirst(length).allSatisfy(isBlank)
  }
}

// Render selectable prose together and split top-level tables into selectable cells.
struct MarkdownView: View, Equatable {
  let source: String
  let cachesWidth: Bool
  var workspaceRoot: String = ""
  var onOpenImage: ((URL, String) -> Void)? = nil
  var onOpenFile: ((ReplyMarkdown.LocalFileTarget) -> Void)? = nil

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.source == rhs.source && lhs.cachesWidth == rhs.cachesWidth && lhs.workspaceRoot == rhs.workspaceRoot
  }

  fileprivate var layout: ReplyLayout? = nil

  var body: some View {
    let layout = layout ?? (cachesWidth ? ReplySegmentsCache.layout(source) : ReplyLayout(source))
    let segments = layout.segments
    let cap = layout.isWide
      ? Theme.Metrics.structuredReplyMax
      : ReplyWidth.cap(for: source, cachesWidth: cachesWidth)
    VStack(alignment: .leading, spacing: 14) {
      ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
        switch segment {
        case .markdown(let text): prose(text).frame(maxWidth: .infinity, alignment: .leading)
        case .table(let table):
          ReplyTableView(table: table, workspaceRoot: workspaceRoot, onOpenFile: onOpenFile, onOpenImage: onOpenImage)
        case .localImage(let alt, let destination):
          LocalReplyImage(alt: alt, destination: destination, workspaceRoot: workspaceRoot, open: onOpenImage)
            .id([workspaceRoot, destination])
        }
      }
    }
    .frame(maxWidth: cap, alignment: .leading)
  }

  private func prose(_ text: String) -> some View {
    Self.styledProse
      .environment(\.replyProseText, text)
      .environment(\.replyWorkspaceRoot, workspaceRoot)
      .environment(\.replyCachesProse, cachesWidth)
      .markdownElementRenderer(.link(LocalFileLinkRenderer(
        workspaceRoot: workspaceRoot, onOpenFile: onOpenFile, onOpenImage: onOpenImage), urlScheme: "loki-file"))
  }
}

// MarkdownView erases the font group when its modifier is constructed. Keep that
// modifier stable while the reader receives streaming text through the environment.
private extension MarkdownView {
  static let styledProse: some View = ReplyProse().markdownFontGroup(ReplyFontGroup.shared)
    .markdownElementRenderer(.link(ReplyLinkRenderer(), urlScheme: "https"))
    .markdownElementRenderer(.link(ReplyLinkRenderer(), urlScheme: "http"))
    .markdownElementRenderer(.link(ReplyLinkRenderer(), urlScheme: "mailto"))
}

private extension EnvironmentValues {
  @Entry var replyProseText = ""
  @Entry var replyWorkspaceRoot = ""
  @Entry var replyCachesProse = false
}

private struct ReplyProse: View {
  @Environment(\.replyProseText) private var text
  @Environment(\.replyWorkspaceRoot) private var workspaceRoot
  @Environment(\.replyCachesProse) private var cachesProse

  var body: some View {
    Group {
      if cachesProse, let cached = ReplyParsedCache.lookup(text, workspaceRoot: workspaceRoot) {
        MarkdownText(cached)
      } else {
        MarkdownReader(text) { parsed in
          MarkdownText(ReplyParsedCache.rewritten(
            parsed, text: text, workspaceRoot: workspaceRoot, stores: cachesProse))
        }
      }
    }
      .lineSpacing(Theme.Typography.bodyLineSpacing)
      .markdownComponentSpacing(14)
      .markdownListIndent(18)
      .markdownCodeBlockStyle(ReplyCodeBlockStyle.shared)
      .markdownBlockQuoteStyle(ReplyBlockQuoteStyle.shared)
      .markdownTableStyle(ReplyTableStyle.shared)
      .tint(Theme.Palette.inlineCodeText, for: .inlineCodeBlock)
      .tint(Theme.Palette.link, for: .link)
  }
}

@MainActor private enum ReplyParsedCache {
  private final class Key: NSObject {
    let text: String
    let workspaceRoot: String

    init(text: String, workspaceRoot: String) {
      self.text = text
      self.workspaceRoot = workspaceRoot
    }

    override var hash: Int {
      var hasher = Hasher()
      hasher.combine(text)
      hasher.combine(workspaceRoot)
      return hasher.finalize()
    }

    override func isEqual(_ object: Any?) -> Bool {
      guard let other = object as? Key else { return false }
      return workspaceRoot == other.workspaceRoot && text == other.text
    }
  }

  private final class Entry {
    let value: MarkdownParseResult
    init(_ value: MarkdownParseResult) { self.value = value }
  }

  private static let cache: NSCache<Key, Entry> = {
    let cache = NSCache<Key, Entry>()
    cache.countLimit = 256
    cache.totalCostLimit = 8 * 1024 * 1024
    return cache
  }()

  static func lookup(_ text: String, workspaceRoot: String) -> MarkdownParseResult? {
    cache.object(forKey: Key(text: text, workspaceRoot: workspaceRoot))?.value
  }

  // A growing tail is never seen twice, so storing it would only evict settled replies.
  static func rewritten(
    _ parsed: MarkdownParseResult, text: String, workspaceRoot: String, stores: Bool
  ) -> MarkdownParseResult {
    guard stores else { return ReplyMarkupPolicy.applying(to: parsed, workspaceRoot: workspaceRoot).result }
    let key = Key(text: text, workspaceRoot: workspaceRoot)
    if let entry = cache.object(forKey: key) { return entry.value }
    let rewrite = ReplyMarkupPolicy.applying(to: parsed, workspaceRoot: workspaceRoot)
    // An unresolved link may point to a file that has not been written yet.
    if !rewrite.hasUnresolvedLink {
      cache.setObject(Entry(rewrite.result), forKey: key, cost: text.utf8.count * 8)
    }
    return rewrite.result
  }
}

// Apply the reply link policy before MarkdownView receives the parsed document.
private struct ReplyMarkupPolicy: MarkupRewriter {
  let workspaceRoot: String
  var hasUnresolvedLink = false

  static func applying(
    to parsed: MarkdownParseResult, workspaceRoot: String
  ) -> (result: MarkdownParseResult, hasUnresolvedLink: Bool) {
    var rewriter = Self(workspaceRoot: workspaceRoot)
    var safe = parsed
    safe.document = rewriter.visit(parsed.document) as? Markdown.Document
      ?? Markdown.Document([Paragraph(Markdown.Text(parsed.sourceSnapshot.text))])
    return (safe, rewriter.hasUnresolvedLink)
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
    label.destination = ReplyMarkdown.localFileTarget(destination, workspaceRoot: workspaceRoot)
      .flatMap(LocalReplyLink.encode)
    if label.destination == nil { hasUnresolvedLink = true }
    return defaultVisit(label)
  }
}

enum ReplyBlockWidth {
  static func isWide(_ source: String, segments: [ReplySegment]? = nil) -> Bool {
    if source.contains("```") || source.contains("~~~") { return true }
    if segments == nil, !source.contains("|"), !source.contains("![") { return false }
    let parts = segments ?? ReplySegments.split(source)
    return parts.contains {
      switch $0 {
      case .table, .localImage: true
      case .markdown: false
      }
    }
  }
}

private final class ReplyLayout {
  let segments: [ReplySegment]
  let isWide: Bool

  init(_ source: String) {
    segments = source.contains("|") || source.contains("![") ? ReplySegments.split(source) : [.markdown(source)]
    isWide = ReplyBlockWidth.isWide(source, segments: segments)
  }
}

@MainActor private enum ReplySegmentsCache {
  private static let cache: NSCache<NSString, ReplyLayout> = {
    let cache = NSCache<NSString, ReplyLayout>()
    cache.countLimit = 512
    cache.totalCostLimit = 4 * 1024 * 1024
    return cache
  }()
  static func layout(_ source: String) -> ReplyLayout {
    let key = source as NSString
    if let hit = cache.object(forKey: key) { return hit }
    let layout = ReplyLayout(source)
    cache.setObject(layout, forKey: key, cost: key.length * 2)
    return layout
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
    let limit = Theme.Metrics.replyMax
    guard cachesWidth else {
      return source.utf8.count > 120 ? limit : measure(source, limit: limit)
    }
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
    let inlineMono = NSFont.monospacedSystemFont(ofSize: Theme.Typography.inlineCodeSize, weight: .regular)
    var widest: CGFloat = 0
    var remaining = source.unicodeScalars[...]
    while !remaining.isEmpty {
      let end = remaining.firstIndex(of: "\n") ?? remaining.endIndex
      let raw = String(remaining[..<end])
      remaining = end == remaining.endIndex ? remaining[end...] : remaining[remaining.index(after: end)...]
      let trimmed = raw.trimmingCharacters(in: .whitespaces)
      // Heading styles are larger than the body font. Let the renderer fit them
      // against the column instead of wrapping isolated frozen headings early.
      if headingFace(trimmed) { return limit }
      widest = max(widest, proseWidth(trimmed, font: font, inlineMono: inlineMono) + listIndent(trimmed))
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
  static let shared = Self()

  let body: any CustomCTFontConvertible = NSFont.systemFont(ofSize: Theme.Typography.bodySize)
  let h1: (any CustomCTFontConvertible)? = NSFont.systemFont(ofSize: 20, weight: .semibold)
  let h2: (any CustomCTFontConvertible)? = NSFont.systemFont(ofSize: 16, weight: .semibold)
  let h3: (any CustomCTFontConvertible)? = NSFont.systemFont(ofSize: 14.5, weight: .semibold)
  let codeBlock: (any CustomCTFontConvertible)? = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
  var blockQuote: (any CustomCTFontConvertible)? { body }
}

// MARK: - Blocks

private struct ReplyCodeBlockStyle: MarkdownCodeBlockStyle {
  static let shared = Self()

  func makeBody(configuration: Configuration) -> some View {
    ReplyCodeBlockView(code: configuration.code, language: configuration.language)
  }
}

private struct ReplyCodeBlockView: View {
  let code: String
  let language: String?
  @Environment(\.colorScheme) private var appearance
  @State private var canScrollRight = false
  @State private var highlightPrefix = CodeSyntaxHighlighter.Prefix()
  @State private var wrapLines = false
  @State private var copied = false
  @State private var copyRevision = 0

  var body: some View {
    let descriptor = CodeSyntaxHighlighter.language(language)
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text(descriptor.label).font(Theme.Typography.monoSmall)
          .foregroundStyle(Theme.Palette.textTertiary)
        Spacer()
        Button { wrapLines.toggle() } label: {
          Label("换行", systemImage: "arrow.turn.down.left")
            .font(Theme.Typography.meta)
            .foregroundStyle(wrapLines ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
            .padding(.horizontal, 6).frame(height: 22)
            .background(wrapLines ? Theme.Palette.selection : .clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(QuietHoverStyle())
        Button {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(code, forType: .string)
          Theme.Haptics.tap()
          copied = true
          copyRevision &+= 1
        } label: {
          HStack(spacing: 4) {
            Image(systemName: copied ? "checkmark" : "square.on.square")
              .contentTransition(.symbolEffect(.replace))
            if copied { SwiftUI.Text("已复制") }
          }
          .font(Theme.Typography.meta)
          .foregroundStyle(copied ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
          .padding(.horizontal, 6).frame(height: 22)
          .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: copied)
        }
        .buttonStyle(QuietHoverStyle())
        .help("复制代码").accessibilityLabel(copied ? "已复制" : "复制代码")
      }
      .padding(.horizontal, 10).frame(height: 28)
      .background(Theme.Palette.surface.opacity(0.65))
      Hairline()
      let highlighted = Text(CodeSyntaxHighlighter.highlight(
        code, language: descriptor.id, isDark: appearance == .dark, prefix: highlightPrefix))
        .font(.system(size: Theme.Typography.codeSize, design: .monospaced))
        .lineSpacing(3).textSelection(.enabled)
        .padding(.horizontal, 12).padding(.vertical, 10)
      if wrapLines {
        highlighted.fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
      } else {
        ScrollView(.horizontal, showsIndicators: false) {
          highlighted.fixedSize(horizontal: true, vertical: false)
        }
        .onScrollGeometryChange(for: Bool.self, of: {
          $0.contentSize.width - $0.visibleRect.maxX > 1
        }) { _, overflow in canScrollRight = overflow }
        .overlay(alignment: .trailing) {
          if canScrollRight { ReplyOverflowFade(surface: Theme.Palette.codeSurface) }
        }
      }
    }
    .background(Theme.Palette.codeSurface)
    .clipShape(RoundedRectangle(cornerRadius: Theme.Metrics.radiusBlock, style: .continuous))
    .gHairlineBorder(Theme.Metrics.radiusBlock)
    .task(id: copyRevision) {
      guard copied else { return }
      do { try await Task.sleep(for: .seconds(1.6)) } catch { return }
      copied = false
    }
  }
}

private enum CodeSyntaxHighlighter {
  private final class Key: NSObject {
    let code: String
    let language: String
    let isDark: Bool

    init(code: String, language: String, isDark: Bool) {
      self.code = code
      self.language = language
      self.isDark = isDark
    }

    override var hash: Int {
      var hasher = Hasher()
      hasher.combine(code)
      hasher.combine(language)
      hasher.combine(isDark)
      return hasher.finalize()
    }

    override func isEqual(_ object: Any?) -> Bool {
      guard let other = object as? Key else { return false }
      return isDark == other.isDark && language == other.language && code == other.code
    }
  }

  private final class Entry {
    let value: AttributedString
    init(_ value: AttributedString) { self.value = value }
  }

  @MainActor private static let cache: NSCache<Key, Entry> = {
    let cache = NSCache<Key, Entry>()
    cache.countLimit = 256
    cache.totalCostLimit = 8 * 1024 * 1024
    return cache
  }()

  private static let aliases = [
    "sh": "bash", "shell": "bash", "zsh": "bash", "shellscript": "bash",
    "js": "javascript", "ts": "typescript", "py": "python", "rb": "ruby", "yml": "yaml",
    "c++": "cpp", "c#": "csharp", "rs": "rust", "objc": "objective-c", "md": "markdown", "txt": "text",
  ]
  private static let names = [
    "swift": "Swift", "bash": "Bash", "json": "JSON", "python": "Python", "yaml": "YAML",
    "javascript": "JavaScript", "typescript": "TypeScript", "html": "HTML", "css": "CSS",
    "sql": "SQL", "cpp": "C++", "csharp": "C#", "objective-c": "Objective-C", "xml": "XML",
  ]

  static func language(_ value: String?) -> (id: String, label: String) {
    let raw = value?.split(whereSeparator: \.isWhitespace).first?.lowercased() ?? ""
    let id = aliases[raw] ?? raw
    return (id, id.isEmpty ? "代码" : (names[id] ?? id.capitalized))
  }

  // Match one token at a time so strings and comments take precedence over their contents.
  private static func tokens(comments: String, flags: String = #"(?!)"#) -> NSRegularExpression {
    try! NSRegularExpression(pattern: comments
      + #"|("(?:\\.|[^"\\\r\n])*"|'(?:\\.|[^'\\\r\n])*'|`(?:\\.|[^`\\])*`)"#
      + #"|(\b(?i:actor|any|as|async|await|break|case|catch|class|const|continue|def|defer|do|elif|else|enum|export|extension|false|fi|finally|fn|for|from|func|function|guard|if|impl|import|in|init|interface|let|match|new|nil|none|null|override|pass|private|protocol|public|return|self|static|struct|super|switch|then|throw|throws|trait|true|try|type|var|where|while|with|yield)\b)"#
      + #"|(\b(?:0[xX][\da-fA-F_]+|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d+)?)\b)"#
      + #"|(@[\p{L}_][\w]*|\b[A-Z][\w]*\b)|("# + flags + ")")
  }

  private static let cTokens = tokens(comments: #"(//[^\r\n]*|/\*[\s\S]*?(?:\*/|\z))"#)
  private static let hashTokens = tokens(comments: #"((?<!\S)#[^\r\n]*)"#)
  private static let shellTokens = tokens(comments: #"((?<!\S)#[^\r\n]*)"#,
    flags: #"(?<!\S)--?[A-Za-z][\w-]*"#)
  private static let sqlTokens = tokens(comments: #"(--[^\r\n]*|/\*[\s\S]*?(?:\*/|\z))"#)
  private static let markupTokens = tokens(comments: #"(<!--[\s\S]*?(?:-->|\z))"#)
  private static let plainTokens = tokens(comments: #"((?!))"#)

  private static let light = palette([0x6C7986, 0xB83227, 0x8B2D89, 0x2A48B8, 0x3F519A, 0x5D6C79])
  private static let dark = palette([0x7F8C98, 0xF48771, 0xE078B8, 0xD9C574, 0x8CD7E8, 0xA0B0BE])

  private static func palette(_ values: [UInt32]) -> [Color] {
    values.map { Color(nsColor: NSColor(srgb: $0)) }
  }

  // A parser may synthesize the final newline. Only earlier lines are stable.
  // Keep them across batches even when a tick adds several lines at once.
  @MainActor final class Prefix {
    fileprivate var code = ""
    fileprivate var language = ""
    fileprivate var isDark = false
    fileprivate var value = AttributedString()
  }

  @MainActor static func highlight(
    _ code: String, language: String, isDark: Bool, prefix: Prefix
  ) -> AttributedString {
    let key = Key(code: code, language: language, isDark: isDark)
    if let entry = cache.object(forKey: key) { return entry.value }

    let reuse = prefix.language == language && prefix.isDark == isDark && extendsBytes(code, prefix.code)
    let start = reuse ? code.utf8.index(code.startIndex, offsetBy: prefix.code.utf8.count) : code.startIndex
    var result = reuse ? prefix.value : AttributedString()
    let remaining = code[start...]
    // A block comment or backtick string may span lines. Leave its opening line
    // and everything after it together for the regex tokenizer.
    let search = remaining.last == "\n" ? remaining.dropLast() : remaining
    let firstMarker = ["/*", "<!--", "`"].compactMap { search.range(of: $0)?.lowerBound }.min() ?? search.endIndex
    let boundary = search[..<firstMarker].lastIndex(of: "\n").map { code.index(after: $0) } ?? start
    if boundary > start {
      let stable = String(code[..<boundary])
      let stableKey = Key(code: stable, language: language, isDark: isDark)
      if let hit = cache.object(forKey: stableKey) {
        result = hit.value
      } else {
        result.append(tokenize(String(code[start..<boundary]), language: language, isDark: isDark))
        cache.setObject(Entry(result), forKey: stableKey, cost: stable.utf8.count * 8)
      }
      prefix.code = stable
      prefix.language = language
      prefix.isDark = isDark
      prefix.value = result
    }
    result.append(tokenize(String(code[boundary...]), language: language, isDark: isDark))
    cache.setObject(Entry(result), forKey: key, cost: code.utf8.count * 8)
    return result
  }

  private static func tokenize(_ code: String, language: String, isDark: Bool) -> AttributedString {
    let pattern = switch language {
    case "bash", "fish": shellTokens
    case "python", "ruby", "yaml", "toml", "makefile": hashTokens
    case "sql": sqlTokens
    case "html", "xml", "markdown": markupTokens
    case "json", "text", "plaintext": plainTokens
    default: cTokens
    }
    let palette = isDark ? dark : light
    var cursor = code.startIndex
    var result = AttributedString()
    pattern.enumerateMatches(in: code, range: NSRange(code.startIndex..., in: code)) { match, _, _ in
      guard let match, let range = Range(match.range, in: code),
        let token = (1..<match.numberOfRanges).first(where: { match.range(at: $0).location != NSNotFound })
      else { return }
      result.append(AttributedString(code[cursor..<range.lowerBound]))
      var styled = AttributedString(code[range])
      styled.foregroundColor = palette[token - 1]
      result.append(styled)
      cursor = range.upperBound
    }
    result.append(AttributedString(code[cursor...]))
    return result
  }

  // Highlight the whole text before slicing so multi-line comments keep their color.
  // Lines must not contain newlines; the result has one element per input line.
  static func highlightLines(_ lines: [String], language: String, isDark: Bool) -> [AttributedString] {
    let text = tokenize(lines.joined(separator: "\n"), language: language, isDark: isDark)
    var cursor = text.startIndex
    return lines.map { _ in
      let end = text.characters[cursor...].firstIndex(of: "\n") ?? text.endIndex
      defer { cursor = end < text.endIndex ? text.index(afterCharacter: end) : end }
      return AttributedString(text[cursor..<end])
    }
  }
}

private struct ReplyBlockQuoteStyle: MarkdownBlockQuoteStyle {
  static let shared = Self()

  func makeBody(configuration: Configuration) -> some View {
    configuration.content
      .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
      .padding(.horizontal, 12).padding(.vertical, 8)
      .frame(maxWidth: .infinity, alignment: .leading)
      .overlay(alignment: .leading) {
        Capsule().fill(Theme.Palette.hairlineStrong).frame(width: 3).padding(.vertical, 2)
      }
      .background(Theme.Palette.surface.opacity(0.5),
        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
  }
}

private struct ReplyOverflowFade: View {
  let surface: Color

  var body: some View {
    LinearGradient(colors: [surface.opacity(0), surface],
      startPoint: .leading, endPoint: .trailing)
      .frame(width: 24).allowsHitTesting(false).accessibilityHidden(true)
  }
}

// MARK: - Tables

struct ReplyTableView: View {
  let table: ReplyTable
  var workspaceRoot: String = ""
  var onOpenFile: ((ReplyMarkdown.LocalFileTarget) -> Void)? = nil
  var onOpenImage: ((URL, String) -> Void)? = nil
  // Measure the parent width so changing column widths cannot inflate the budget.
  @State private var available: CGFloat = 0
  @State private var tableMemo = ReplyTableMemo()

  var body: some View {
    let measured = preparedTable()
    let widths = columnWidths(natural: measured.natural, fitting: available)
    let fits = available <= 0 || widths.reduce(0, +) - available < 0.5
    // Keep vertical scrolling responsive when the pointer is over the table.
    TableHorizontalScroll(panning: !fits, revision: tableMemo.revision, width: available) {
      // The grid lives in its own hosting view, which does not inherit this view's environment.
      grid(measured, widths: widths).environment(\.openURL, openLink)
    }
    .background(Theme.Palette.canvas)
    .overlay(alignment: .trailing) {
      if !fits { ReplyOverflowFade(surface: Theme.Palette.surface) }
    }
    .clipShape(RoundedRectangle(cornerRadius: Theme.Metrics.radiusBlock, style: .continuous))
    .gHairlineBorder(Theme.Metrics.radiusBlock)
    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
      if abs(width - available) > 0.5 { available = width }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .textSelection(.enabled)
  }

  private func grid(_ content: ReplyTableMemo.Content, widths: [CGFloat]) -> some View {
    Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
      columns(content.headers, widths: widths, fill: Theme.Palette.surface)
        .font(Theme.Typography.body.weight(.semibold)).foregroundStyle(Theme.Palette.textSecondary)
      ForEach(content.rows.enumerated(), id: \.offset) { index, row in
        Hairline().gridCellUnsizedAxes(.horizontal)
        let wash = index.isMultiple(of: 2) ? Color.clear : Theme.Palette.textPrimary.opacity(0.018)
        columns(row, widths: widths, fill: wash)
          .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textPrimary)
      }
    }
  }

  private func columns(_ values: [AttributedString], widths: [CGFloat], fill: Color) -> some View {
    GridRow {
      ForEach(values.enumerated(), id: \.offset) { index, value in
        cell(value).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
          .frame(width: max(0, widths[index] - 20), alignment: alignment(for: index))
          .padding(.horizontal, 10).padding(.vertical, 8)
          .frame(maxHeight: .infinity, alignment: .center).background(fill).textSelection(.enabled)
      }
    }
  }

  // A selectable Text in a nested hosting view can swallow link presses.
  // Give a link-only cell a native action, keeping mixed prose selectable.
  @ViewBuilder private func cell(_ value: AttributedString) -> some View {
    if let url = value.link, url.scheme == "loki-file" {
      Button { openLink(url) } label: {
        Text(String(value.characters)).foregroundStyle(Theme.Palette.link).textSelection(.disabled)
      }
      .buttonStyle(.plain).accessibilityAddTraits(.isLink)
    } else {
      Text(value)
    }
  }

  private var openLink: OpenURLAction {
    OpenURLAction { url in
      guard url.scheme == "loki-file" else { return .systemAction }
      // The file may have moved or been replaced since the cell was parsed.
      guard let target = LocalReplyLink.resolve(url, root: workspaceRoot) else { return .discarded }
      if target.isImage, let onOpenImage {
        onOpenImage(target.url, target.displayLabel)
      } else {
        onOpenFile?(target)
      }
      return .handled
    }
  }

  // Apply the same link policy to selectable table cells.
  private func inlineText(_ value: String) -> AttributedString {
    guard
      var text = try? AttributedString(
        markdown: value, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    else { return AttributedString(value) }
    let rewrites = text.runs.compactMap { run -> (range: Range<AttributedString.Index>, link: URL?)? in
      guard let url = run.link, !ReplyMarkdown.isAllowedLink(url) else { return nil }
      return (run.range, localLink(url))
    }
    for (range, link) in rewrites {
      text[range].link = link
      if link != nil { text[range].foregroundColor = Theme.Palette.link }
    }
    return text
  }

  private func localLink(_ url: URL) -> URL? {
    let raw = url.absoluteString
    var target = ReplyMarkdown.localFileTarget(raw, workspaceRoot: workspaceRoot)
    // Parsing percent-encodes spaces and non-ASCII characters in plain paths.
    if target == nil, let decoded = raw.removingPercentEncoding, decoded != raw {
      target = ReplyMarkdown.localFileTarget(decoded, workspaceRoot: workspaceRoot)
    }
    return target.flatMap(LocalReplyLink.encode).flatMap { URL(string: $0) }
  }

  private static let wrapColumn: CGFloat = 260
  private static let minColumn: CGFloat = 96

  private func columnWidths(natural: [CGFloat], fitting available: CGFloat) -> [CGFloat] {
    let total = natural.reduce(0, +)
    guard available > 0, total > 0, total <= available else { return natural }
    return natural.map { $0 + (available - total) * ($0 / total) }
  }

  private func preparedTable() -> ReplyTableMemo.Content {
    if tableMemo.table == table, tableMemo.workspaceRoot == workspaceRoot,
      let content = tableMemo.content { return content }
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
    tableMemo.workspaceRoot = workspaceRoot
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
  // Local links are resolved against the workspace, so parsed cells depend on it.
  var workspaceRoot = ""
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
  static let shared = Self()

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
      ReplyLinkView(url: url, symbol: sourceIcon(url)) { configuration.label }
    } else {
      configuration.label
    }
  }
}

private struct ReplyLinkView<Label: View>: View {
  let url: URL
  let symbol: String
  @ViewBuilder let label: () -> Label

  var body: some View {
    Button { NSWorkspace.shared.open(url) } label: {
      HStack(spacing: 3) {
        Image(systemName: symbol).font(.system(size: 9)).accessibilityHidden(true)
        label()
      }
      .foregroundStyle(Theme.Palette.link).padding(.horizontal, 3)
    }
    .buttonStyle(QuietHoverStyle(radius: 4, fill: Theme.Palette.link.opacity(0.08)))
    .pointerStyle(.link)
    .help(url.host ?? url.scheme ?? "")
  }
}

// MARK: - Workspace files

extension LocalReplyLink {
  // Open the canonical path without following a replacement symlink in any component.
  nonisolated static func read(_ url: URL, root: String, limit: Int) -> Data? {
    guard ReplyMarkdown.localFileTarget(url.path, workspaceRoot: root)?.url == url else { return nil }
    let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else { return nil }
    if info.st_size == 0 { return Data() }
    guard let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
    return data
  }
}

private struct LocalFileLinkRenderer: MarkdownLinkRenderer {
  let workspaceRoot: String
  let onOpenFile: ((ReplyMarkdown.LocalFileTarget) -> Void)?
  let onOpenImage: ((URL, String) -> Void)?

  @ViewBuilder func makeBody(configuration: MarkdownLinkRendererConfiguration) -> some View {
    let url = configuration.url
    if let target = LocalReplyLink.resolve(url, root: workspaceRoot) {
      Button {
        guard LocalReplyLink.resolve(url, root: workspaceRoot) == target else { return }
        if target.isImage, let onOpenImage {
          onOpenImage(target.url, target.displayLabel)
        } else {
          onOpenFile?(target)
        }
      } label: {
        HStack(spacing: 3) {
          Image(systemName: target.isImage ? "photo" : "doc.text").font(.system(size: 9.5))
          configuration.label
        }
        .foregroundStyle(Theme.Palette.link)
      }
      .buttonStyle(QuietHoverStyle(radius: 4, fill: Theme.Palette.link.opacity(0.08)))
      .pointerStyle(.link).help(target.url.path)
    } else {
      configuration.label
    }
  }
}

private struct LocalReplyImage: View {
  let alt: String
  let destination: String
  let workspaceRoot: String
  let open: ((URL, String) -> Void)?
  @State private var thumbnail: CGImage?
  private static let cache: NSCache<NSURL, CGImage> = {
    let cache = NSCache<NSURL, CGImage>()
    cache.totalCostLimit = 32 * 1024 * 1024
    return cache
  }()

  var body: some View {
    let target = ReplyMarkdown.localFileTarget(destination, workspaceRoot: workspaceRoot)
    VStack(alignment: .leading, spacing: 6) {
      if let target, target.isImage, let thumbnail {
        let title = alt.isEmpty ? target.url.lastPathComponent : alt
        Button {
          guard ReplyMarkdown.localFileTarget(destination, workspaceRoot: workspaceRoot) == target else { return }
          open?(target.url, title)
        } label: {
          Image(decorative: thumbnail, scale: 2).resizable().scaledToFit()
            .frame(maxWidth: min(440, CGFloat(thumbnail.width)), maxHeight: min(280, CGFloat(thumbnail.height)))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .gHairlineBorder(10)
        }
        .buttonStyle(.plain).accessibilityLabel(title)
        if !alt.isEmpty { SwiftUI.Text(alt) }
      } else {
        SwiftUI.Text(alt.isEmpty ? "图片不可用" : alt)
      }
    }
    .font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
    .task(id: target?.url) {
      guard let target, target.isImage else { return }
      let url = target.url
      if let hit = Self.cache.object(forKey: url as NSURL) { thumbnail = hit; return }
      let image = await Task.detached(priority: .utility) { [workspaceRoot] () -> CGImage? in
        guard let data = LocalReplyLink.read(url, root: workspaceRoot, limit: 64 * 1024 * 1024),
          let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceShouldCacheImmediately: true,
          kCGImageSourceThumbnailMaxPixelSize: 880,
        ] as CFDictionary)
      }.value
      guard !Task.isCancelled, let image else { return }
      Self.cache.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
      thumbnail = image
    }
  }
}

struct LocalFilePreviewSheet: View {
  let target: ReplyMarkdown.LocalFileTarget
  var workspaceRoot: String = ""
  @Environment(\.dismiss) private var dismiss
  @Environment(\.colorScheme) private var appearance
  @State private var lines: [String]?
  @State private var highlightedLines: [AttributedString]?
  @State private var loading = true

  // Fall back to plain text while the highlighted copy is missing or out of step with the lines.
  private func lineText(_ index: Int, in lines: [String]) -> AttributedString {
    guard let highlightedLines, highlightedLines.count == lines.count else { return AttributedString(lines[index]) }
    return highlightedLines[index]
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        SwiftUI.Text(target.displayLabel).font(Theme.Typography.h3).lineLimit(1)
        Spacer()
        Button("复制路径") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(target.url.path, forType: .string)
        }
        Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([target.url]) }
        Button("关闭") { dismiss() }
      }
      SwiftUI.Text(target.url.path).font(Theme.Typography.meta).foregroundStyle(Theme.Palette.textSecondary)
        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
      Hairline()
      if let lines {
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
              ForEach(lines.indices, id: \.self) { index in
                let number = index + 1
                let marked = target.line.map { ($0...(target.endLine ?? $0)).contains(number) } ?? false
                HStack(alignment: .top, spacing: 14) {
                  SwiftUI.Text(String(number)).foregroundStyle(Theme.Palette.textTertiary).frame(width: 52, alignment: .trailing)
                  SwiftUI.Text(lineText(index, in: lines)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 3)
                .background(marked ? Theme.Palette.selection : .clear)
                .id(number)
              }
            }
            .font(.system(size: 12.5, design: .monospaced))
          }
          .onAppear { if let line = target.line { proxy.scrollTo(line, anchor: .center) } }
        }
      } else if loading {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ContentUnavailableView("无法预览此文件", systemImage: "doc",
          description: SwiftUI.Text("仅支持不超过 512 KiB 的 UTF-8 文本文件。"))
      }
    }
    .padding(20).frame(minWidth: 600, minHeight: 460)
    .task(id: appearance) {
      let dark = appearance == .dark
      let language = CodeSyntaxHighlighter.language(target.url.pathExtension).id
      highlightedLines = nil
      lines = await Task.detached(priority: .userInitiated) { [target, workspaceRoot] () -> [String]? in
        guard let data = LocalReplyLink.read(target.url, root: workspaceRoot, limit: 512 * 1024),
          !data.contains(0), let text = String(data: data, encoding: .utf8) else { return nil }
        return text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
      }.value
      loading = false
      guard let lines, !Task.isCancelled else { return }
      let styled = await Task.detached(priority: .userInitiated) {
        CodeSyntaxHighlighter.highlightLines(lines, language: language, isDark: dark)
      }.value
      if !Task.isCancelled { highlightedLines = styled }
    }
  }
}
