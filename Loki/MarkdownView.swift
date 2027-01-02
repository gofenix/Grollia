import AppKit
import Foundation
import ImageIO
import LokiCore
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
        if !splitter.containsPipe(text) {
          // SessionStore already batches deltas; avoid double-debouncing normal prose.
          refreshTask?.cancel()
          refreshTask = nil
          displayed = text
          return
        }
        guard refreshTask == nil else { return }
        refreshTask = Task { @MainActor in
          try? await Task.sleep(for: .milliseconds(80))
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

  /// Plain prose with no Markdown syntax or links renders via native SwiftUI Text,
  /// bypassing block parsing for ordinary conversational turns.
  private static func isPlainProse(_ text: String) -> Bool {
    guard !text.isEmpty else { return true }
    var atLineStart = true
    var prev: UInt8 = 0
    for byte in text.utf8 {
      switch byte {
      case UInt8(ascii: "`"), UInt8(ascii: "*"), UInt8(ascii: "_"), UInt8(ascii: "~"),
        UInt8(ascii: "#"), UInt8(ascii: "["), UInt8(ascii: "]"),
        UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "|"), UInt8(ascii: "\\"):
        return false
      case UInt8(ascii: "\n"):
        atLineStart = true
        prev = byte
        continue
      case UInt8(ascii: "\r"):
        prev = byte
        continue
      case UInt8(ascii: "/"):
        if prev == UInt8(ascii: "/") { return false } // http:// or https://
      case UInt8(ascii: ":"):
        // Guard mailto: / scheme: links or bare paths with colons.
        if prev == UInt8(ascii: "o") || prev == UInt8(ascii: "p") || prev == UInt8(ascii: "s") {
          if text.contains("://") || text.contains("mailto:") { return false }
        }
      default:
        break
      }
      if atLineStart {
        // Guard unordered lists, ordered lists, indented code, and horizontal rules.
        if byte == UInt8(ascii: "-") || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "\t")
          || byte == UInt8(ascii: " ") || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
        {
          return false
        }
        atLineStart = false
      }
      prev = byte
    }
    return !text.contains("www.")
  }

  private static func plainParagraphs(_ text: String) -> [String] {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.contains("\n\n") else { return [trimmed] }
    return trimmed.components(separatedBy: "\n\n")
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
  }

  var body: some View {
    Group {
      if Self.isPlainProse(source) {
        let paragraphs = Self.plainParagraphs(source)
        VStack(alignment: .leading, spacing: 14) {
          ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
            Text(paragraph)
              .font(Theme.Typography.body)
              .lineSpacing(Theme.Typography.bodyLineSpacing)
              .foregroundStyle(Theme.Palette.textPrimary)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        .frame(maxWidth: Theme.Metrics.replyMax, alignment: .leading)
      } else if !cachesWidth, MarkdownViewPlain.isSimpleInline(source) {
        Text(MarkdownViewPlain.simpleInline(source))
          .font(Theme.Typography.body)
          .lineSpacing(Theme.Typography.bodyLineSpacing)
          .foregroundStyle(Theme.Palette.textPrimary)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: Theme.Metrics.replyMax, alignment: .leading)
      } else {
        let layout = layout ?? (cachesWidth ? ReplySegmentsCache.layout(source) : ReplyLayout(source))
        let segments = layout.segments
        let cap = layout.isWide
          ? Theme.Metrics.structuredReplyMax
          : ReplyWidth.cap(for: source, cachesWidth: cachesWidth)
        VStack(alignment: .leading, spacing: 14) {
          ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
            switch segment {
            case .markdown(let text):
              NativeMarkdownSegment(
                text: text, workspaceRoot: workspaceRoot, caches: cachesWidth
              )
              .frame(maxWidth: .infinity, alignment: .leading)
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
    }
    .environment(\.openURL, replyOpenURL)
    .tint(Theme.Palette.accent)
  }

  private var replyOpenURL: OpenURLAction {
    OpenURLAction { url in
      if url.scheme == "loki-file" {
        guard let target = LocalReplyLink.resolve(url, root: workspaceRoot) else { return .discarded }
        if target.isImage, let onOpenImage {
          onOpenImage(target.url, target.displayLabel)
        } else {
          onOpenFile?(target)
        }
        return .handled
      }
      if ReplyMarkdown.isAllowedLink(url) { return .systemAction }
      return .discarded
    }
  }
}

// MARK: - Native markdown blocks

private indirect enum NativeMarkdownBlock: Equatable, Sendable {
  case heading(level: Int, text: AttributedString)
  case paragraph(AttributedString)
  case code(language: String?, code: String)
  case list([NativeMarkdownListItem])
  case quote([NativeMarkdownBlock])
  case thematicBreak
}

private struct NativeMarkdownListItem: Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    case unordered
    case ordered(Int)
    case task(Bool)
  }

  var indent: Int
  var kind: Kind
  var text: AttributedString
}

@MainActor private enum NativeMarkdownBlockCache {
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
    let blocks: [NativeMarkdownBlock]
    init(_ blocks: [NativeMarkdownBlock]) { self.blocks = blocks }
  }

  private static let cache: NSCache<Key, Entry> = {
    let cache = NSCache<Key, Entry>()
    cache.countLimit = 256
    cache.totalCostLimit = 8 * 1024 * 1024
    return cache
  }()

  static func blocks(_ text: String, workspaceRoot: String, stores: Bool) -> [NativeMarkdownBlock] {
    let key = Key(text: text, workspaceRoot: workspaceRoot)
    if stores, let hit = cache.object(forKey: key) { return hit.blocks }
    let parsed = NativeMarkdownParser.parse(text, workspaceRoot: workspaceRoot)
    if stores, !parsed.hasUnresolvedLink {
      cache.setObject(Entry(parsed.blocks), forKey: key, cost: text.utf8.count * 8)
    }
    return parsed.blocks
  }
}

private struct NativeMarkdownSegment: View {
  let text: String
  let workspaceRoot: String
  let caches: Bool

  var body: some View {
    if caches {
      // Settled / frozen prefix blocks hit the parse cache directly.
      NativeMarkdownBlocksView(
        blocks: NativeMarkdownBlockCache.blocks(text, workspaceRoot: workspaceRoot, stores: true))
    } else if MarkdownViewPlain.isPlainProse(text) {
      let paragraphs = MarkdownViewPlain.plainParagraphs(text)
      VStack(alignment: .leading, spacing: 14) {
        ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
          Text(paragraph)
            .font(Theme.Typography.body)
            .lineSpacing(Theme.Typography.bodyLineSpacing)
            .foregroundStyle(Theme.Palette.textPrimary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    } else if MarkdownViewPlain.isSimpleInline(text) {
      Text(MarkdownViewPlain.simpleInline(text))
        .font(Theme.Typography.body)
        .lineSpacing(Theme.Typography.bodyLineSpacing)
        .foregroundStyle(Theme.Palette.textPrimary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    } else {
      NativeMarkdownBlocksView(
        blocks: NativeMarkdownBlockCache.blocks(text, workspaceRoot: workspaceRoot, stores: false))
    }
  }
}

// Share the same fast-path predicates without exposing MarkdownView internals.
private enum MarkdownViewPlain {
  static func isPlainProse(_ text: String) -> Bool {
    guard !text.isEmpty else { return true }
    var atLineStart = true
    var prev: UInt8 = 0
    for byte in text.utf8 {
      switch byte {
      case UInt8(ascii: "`"), UInt8(ascii: "*"), UInt8(ascii: "_"), UInt8(ascii: "~"),
        UInt8(ascii: "#"), UInt8(ascii: "["), UInt8(ascii: "]"),
        UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "|"), UInt8(ascii: "\\"):
        return false
      case UInt8(ascii: "\n"):
        atLineStart = true
        prev = byte
        continue
      case UInt8(ascii: "\r"):
        prev = byte
        continue
      case UInt8(ascii: "/"):
        if prev == UInt8(ascii: "/") { return false }
      case UInt8(ascii: ":"):
        if prev == UInt8(ascii: "o") || prev == UInt8(ascii: "p") || prev == UInt8(ascii: "s") {
          if text.contains("://") || text.contains("mailto:") { return false }
        }
      default:
        break
      }
      if atLineStart {
        if byte == UInt8(ascii: "-") || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "\t")
          || byte == UInt8(ascii: " ") || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
        {
          return false
        }
        atLineStart = false
      }
      prev = byte
    }
    return !text.contains("www.")
  }

  /// Live tail: a single paragraph whose only markup is emphasis or inline code.
  static func isSimpleInline(_ text: String) -> Bool {
    guard !text.isEmpty, !isPlainProse(text) else { return false }
    var atLineStart = true
    var sawMarkup = false
    for byte in text.utf8 {
      switch byte {
      case UInt8(ascii: "`"), UInt8(ascii: "*"), UInt8(ascii: "_"):
        sawMarkup = true
      case UInt8(ascii: "~"), UInt8(ascii: "#"), UInt8(ascii: "["), UInt8(ascii: "]"),
        UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "|"), UInt8(ascii: "\\"):
        return false
      case UInt8(ascii: "\n"):
        atLineStart = true
        continue
      case UInt8(ascii: "\r"):
        continue
      default:
        break
      }
      if atLineStart {
        if byte == UInt8(ascii: "-") || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "\t")
          || byte == UInt8(ascii: " ") || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
        {
          return false
        }
        atLineStart = false
      }
    }
    return sawMarkup && !text.contains("://") && !text.contains("www.")
  }

  static func simpleInline(_ text: String) -> AttributedString {
    (try? AttributedString(
      markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
      ?? AttributedString(text)
  }

  static func plainParagraphs(_ text: String) -> [String] {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.contains("\n\n") else { return [trimmed] }
    return trimmed.components(separatedBy: "\n\n")
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
  }
}

private struct NativeMarkdownBlocksView: View {
  let blocks: [NativeMarkdownBlock]

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
        NativeMarkdownBlockView(block: block)
          .padding(.top, topSpacing(block, isFirst: index == 0))
          .padding(.bottom, bottomSpacing(block, isLast: index == blocks.count - 1))
      }
    }
  }

  private func topSpacing(_ block: NativeMarkdownBlock, isFirst: Bool) -> CGFloat {
    guard !isFirst else {
      switch block {
      case .heading(let level, _): return headingTop(level)
      default: return 0
      }
    }
    switch block {
    case .heading(let level, _): return headingTop(level)
    case .paragraph, .list, .quote, .code: return 14
    case .thematicBreak: return 0
    }
  }

  private func bottomSpacing(_ block: NativeMarkdownBlock, isLast: Bool) -> CGFloat {
    switch block {
    case .heading(let level, _): return headingBottom(level)
    default: return isLast ? 0 : 0
    }
  }

  private func headingTop(_ level: Int) -> CGFloat {
    switch level {
    case 1: 14
    case 2: 12
    case 3: 8
    default: 6
    }
  }

  private func headingBottom(_ level: Int) -> CGFloat {
    switch level {
    case 1: 4
    case 2: 3
    default: 2
    }
  }
}

private struct NativeMarkdownBlockView: View {
  let block: NativeMarkdownBlock

  var body: some View {
    switch block {
    case .heading(let level, let text):
      Text(text)
        .font(headingFont(level))
        .tracking(headingTracking(level))
        .foregroundStyle(level >= 5 ? Theme.Palette.textSecondary : Theme.Palette.textPrimary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    case .paragraph(let text):
      Text(text)
        .font(Theme.Typography.body)
        .lineSpacing(Theme.Typography.bodyLineSpacing)
        .foregroundStyle(Theme.Palette.textPrimary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    case .code(let language, let code):
      ReplyCodeBlockView(code: code, language: language)
    case .list(let items):
      VStack(alignment: .leading, spacing: 4) {
        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
          NativeMarkdownListRow(item: item)
        }
      }
    case .quote(let inner):
      HStack(alignment: .top, spacing: 12) {
        RoundedRectangle(cornerRadius: 1.25, style: .continuous)
          .fill(Theme.Palette.hairlineStrong)
          .frame(width: 2.5)
        NativeMarkdownBlocksView(blocks: inner)
          .foregroundStyle(Theme.Palette.textSecondary)
      }
      .padding(.leading, 12)
      .padding(.vertical, 2)
    case .thematicBreak:
      Rectangle()
        .fill(Theme.Palette.hairline)
        .frame(height: 1)
        .padding(.vertical, 6)
    }
  }

  private func headingFont(_ level: Int) -> Font {
    switch level {
    case 1: Theme.Typography.h1
    case 2: Theme.Typography.h2
    case 3: Theme.Typography.h3
    default: .system(size: 13.5, weight: .semibold)
    }
  }

  private func headingTracking(_ level: Int) -> CGFloat {
    switch level {
    case 1: -0.3
    case 2: -0.2
    case 3: -0.1
    default: 0
    }
  }
}

private struct NativeMarkdownListRow: View {
  let item: NativeMarkdownListItem

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 7) {
      marker
      Text(item.text)
        .font(Theme.Typography.body)
        .lineSpacing(Theme.Typography.bodyLineSpacing)
        .foregroundStyle(Theme.Palette.textPrimary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.leading, CGFloat(item.indent) * 16)
  }

  @ViewBuilder private var marker: some View {
    switch item.kind {
    case .unordered:
      Text("•").foregroundStyle(Theme.Palette.textTertiary)
    case .ordered(let number):
      Text("\(number).")
        .font(Theme.Typography.body.monospacedDigit())
        .foregroundStyle(Theme.Palette.textSecondary)
    case .task(let done):
      Image(systemName: done ? "checkmark.square.fill" : "square")
        .font(.system(size: 13))
        .foregroundStyle(done ? Theme.Palette.accent : Theme.Palette.textTertiary)
        .accessibilityHidden(true)
    }
  }
}

// MARK: - Native parser

private enum NativeMarkdownParser {
  struct Result {
    var blocks: [NativeMarkdownBlock]
    var hasUnresolvedLink: Bool
  }

  static func parse(_ source: String, workspaceRoot: String) -> Result {
    var unresolved = false
    let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
      if line.last == "\r" { return String(line.dropLast()) }
      return String(line)
    }
    let definitions = collectDefinitions(lines)
    var context = InlineContext(workspaceRoot: workspaceRoot, definitions: definitions, unresolved: false)
    let blocks = parseBlocks(lines, context: &context)
    unresolved = context.unresolved
    return Result(blocks: blocks, hasUnresolvedLink: unresolved)
  }

  private static func collectDefinitions(_ lines: [String]) -> [String: String] {
    var definitions: [String: String] = [:]
    var fence: (Character, Int)?
    for raw in lines {
      let content = stripIndent(raw, max: 3).content
      if let open = fence {
        if closesFence(content, marker: open.0, length: open.1) { fence = nil }
        continue
      }
      if let opened = openingFence(content) {
        fence = opened
        continue
      }
      guard content.first == "[", let close = content.firstIndex(of: "]"), close > content.startIndex else { continue }
      let rest = content[content.index(after: close)...]
      guard rest.first == ":" else { continue }
      let label = normalizeLabel(String(content[content.index(after: content.startIndex)..<close]))
      let destination = rest.dropFirst().trimmingCharacters(in: .whitespaces)
      guard !label.isEmpty, !destination.isEmpty else { continue }
      definitions[label] = unquoteDestination(String(destination))
    }
    return definitions
  }

  private static func parseBlocks(_ lines: [String], context: inout InlineContext) -> [NativeMarkdownBlock] {
    var blocks: [NativeMarkdownBlock] = []
    var index = 0
    while index < lines.count {
      let raw = lines[index]
      if raw.trimmingCharacters(in: .whitespaces).isEmpty {
        index += 1
        continue
      }
      let indented = stripIndent(raw, max: 4)
      if indented.indent >= 4 || raw.first == "\t" {
        var code: [String] = []
        while index < lines.count {
          let line = lines[index]
          if line.trimmingCharacters(in: .whitespaces).isEmpty {
            var look = index + 1
            while look < lines.count, lines[look].trimmingCharacters(in: .whitespaces).isEmpty { look += 1 }
            if look < lines.count, isIndentedCode(lines[look]) {
              code.append("")
              index += 1
              continue
            }
            break
          }
          guard isIndentedCode(line) else { break }
          code.append(dropIndent(line, count: 4))
          index += 1
        }
        blocks.append(.code(language: nil, code: code.joined(separator: "\n")))
        continue
      }
      let content = stripIndent(raw, max: 3).content
      if let fence = openingFence(content) {
        index += 1
        var body: [String] = []
        while index < lines.count {
          let line = lines[index]
          let inner = stripIndent(line, max: 3).content
          if closesFence(inner, marker: fence.0, length: fence.1) {
            index += 1
            break
          }
          body.append(line)
          index += 1
        }
        let language = fenceLanguage(content, marker: fence.0, length: fence.1)
        blocks.append(.code(language: language, code: body.joined(separator: "\n")))
        continue
      }
      if isThematicBreak(content) {
        blocks.append(.thematicBreak)
        index += 1
        continue
      }
      if let heading = atxHeading(content) {
        blocks.append(.heading(level: heading.level, text: context.parse(heading.text)))
        index += 1
        continue
      }
      if content.first == ">" {
        var quoted: [String] = []
        while index < lines.count {
          let line = lines[index]
          if line.trimmingCharacters(in: .whitespaces).isEmpty {
            if index + 1 < lines.count, stripIndent(lines[index + 1], max: 3).content.first == ">" {
              quoted.append("")
              index += 1
              continue
            }
            break
          }
          let inner = stripIndent(line, max: 3)
          guard inner.content.first == ">" else { break }
          quoted.append(stripQuote(inner.content))
          index += 1
        }
        blocks.append(.quote(parseBlocks(quoted, context: &context)))
        continue
      }
      if listMarker(content) != nil {
        var items: [NativeMarkdownListItem] = []
        while index < lines.count {
          let line = lines[index]
          if line.trimmingCharacters(in: .whitespaces).isEmpty {
            if index + 1 < lines.count, listMarker(stripIndent(lines[index + 1], max: 8).content) != nil
              || (items.last != nil && leadingSpaces(lines[index + 1]) >= 2)
            {
              index += 1
              continue
            }
            break
          }
          let spaces = leadingSpaces(line)
          let body = String(line.drop(while: { $0 == " " || $0 == "\t" }))
          if let marker = listMarker(body) {
            var text = marker.rest
            index += 1
            while index < lines.count {
              let next = lines[index]
              if next.trimmingCharacters(in: .whitespaces).isEmpty { break }
              let nextBody = String(next.drop(while: { $0 == " " || $0 == "\t" }))
              if listMarker(nextBody) != nil { break }
              if stripIndent(next, max: 3).content.first == ">" { break }
              if openingFence(stripIndent(next, max: 3).content) != nil { break }
              if atxHeading(stripIndent(next, max: 3).content) != nil { break }
              if isThematicBreak(stripIndent(next, max: 3).content) { break }
              guard leadingSpaces(next) >= spaces + 2, listMarker(nextBody) == nil else { break }
              text += "\n" + next.trimmingCharacters(in: .whitespaces)
              index += 1
            }
            items.append(NativeMarkdownListItem(
              indent: max(0, spaces / 2), kind: marker.kind, text: context.parse(text)))
            continue
          }
          break
        }
        if !items.isEmpty { blocks.append(.list(items)) }
        continue
      }
      if isLinkDefinitionLine(content) {
        index += 1
        continue
      }

      var paragraph = [content]
      index += 1
      while index < lines.count {
        let line = lines[index]
        if line.trimmingCharacters(in: .whitespaces).isEmpty { break }
        let next = stripIndent(line, max: 3).content
        if openingFence(next) != nil || isThematicBreak(next) || atxHeading(next) != nil
          || next.first == ">" || listMarker(next) != nil || isLinkDefinitionLine(next)
        { break }
        if let setext = setextLevel(next), paragraph.count == 1 {
          let level = setext
          blocks.append(.heading(level: level, text: context.parse(paragraph[0])))
          index += 1
          paragraph.removeAll()
          break
        }
        paragraph.append(next)
        index += 1
      }
      if !paragraph.isEmpty {
        blocks.append(.paragraph(context.parse(joinParagraph(paragraph))))
      }
    }
    return blocks
  }

  private static func joinParagraph(_ lines: [String]) -> String {
    var result = ""
    for (offset, line) in lines.enumerated() {
      if offset > 0 {
        let previous = lines[offset - 1]
        let hard = previous.hasSuffix("  ") || previous.hasSuffix("\\")
        result += hard ? "\n" : " "
      }
      var value = line
      if value.hasSuffix("\\") { value.removeLast() }
      result += value.trimmingCharacters(in: .whitespaces)
    }
    return result
  }

  private static func atxHeading(_ content: String) -> (level: Int, text: String)? {
    let hashes = content.prefix { $0 == "#" }.count
    guard (1...6).contains(hashes) else { return nil }
    let rest = content.dropFirst(hashes)
    guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
    var text = rest.trimmingCharacters(in: .whitespaces)
    while text.last == "#" { text.removeLast() }
    return (hashes, text.trimmingCharacters(in: .whitespaces))
  }

  private static func setextLevel(_ content: String) -> Int? {
    let trimmed = content.trimmingCharacters(in: .whitespaces)
    guard trimmed.count >= 1 else { return nil }
    if trimmed.allSatisfy({ $0 == "=" }) { return 1 }
    if trimmed.allSatisfy({ $0 == "-" }) { return 2 }
    return nil
  }

  private static func isThematicBreak(_ content: String) -> Bool {
    let marks = content.filter { $0 != " " && $0 != "\t" }
    guard marks.count >= 3 else { return false }
    return marks.allSatisfy { $0 == "-" } || marks.allSatisfy { $0 == "*" } || marks.allSatisfy { $0 == "_" }
  }

  private static func openingFence(_ content: String) -> (Character, Int)? {
    guard let marker = content.first, marker == "`" || marker == "~" else { return nil }
    let length = content.prefix { $0 == marker }.count
    guard length >= 3 else { return nil }
    if marker == "`", content.dropFirst(length).contains("`") { return nil }
    return (marker, length)
  }

  private static func closesFence(_ content: String, marker: Character, length: Int) -> Bool {
    let run = content.prefix { $0 == marker }.count
    return run >= length && content.dropFirst(run).allSatisfy(\.isWhitespace)
  }

  private static func fenceLanguage(_ content: String, marker: Character, length: Int) -> String? {
    let info = content.dropFirst(length).trimmingCharacters(in: .whitespaces)
    guard let token = info.split(whereSeparator: \.isWhitespace).first, !token.isEmpty else { return nil }
    return String(token)
  }

  private static func listMarker(_ content: String) -> (kind: NativeMarkdownListItem.Kind, rest: String)? {
    guard let first = content.first else { return nil }
    var rest: Substring
    var kind: NativeMarkdownListItem.Kind
    if first == "-" || first == "*" || first == "+" {
      rest = content.dropFirst()
      kind = .unordered
    } else {
      let digits = content.prefix(while: \.isNumber)
      guard (1...9).contains(digits.count), let delimiter = content.dropFirst(digits.count).first,
        delimiter == "." || delimiter == ")", let number = Int(digits) else { return nil }
      rest = content.dropFirst(digits.count + 1)
      kind = .ordered(number)
    }
    guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
    rest = rest.drop(while: { $0 == " " || $0 == "\t" })
    if rest.hasPrefix("[ ]") || rest.lowercased().hasPrefix("[x]") {
      let done = rest.lowercased().hasPrefix("[x]")
      rest = rest.dropFirst(3).drop(while: { $0 == " " || $0 == "\t" })
      kind = .task(done)
    }
    return (kind, String(rest))
  }

  private static func isLinkDefinitionLine(_ content: String) -> Bool {
    guard content.first == "[", let close = content.firstIndex(of: "]"), close > content.startIndex else { return false }
    return content[content.index(after: close)...].first == ":"
  }

  private static func stripQuote(_ content: String) -> String {
    var value = content
    if value.first == ">" { value.removeFirst() }
    if value.first == " " { value.removeFirst() }
    return value
  }

  private static func stripIndent(_ raw: String, max: Int) -> (indent: Int, content: String) {
    var indent = 0
    var index = raw.startIndex
    while index < raw.endIndex, indent < max {
      let ch = raw[index]
      if ch == " " { indent += 1 }
      else if ch == "\t" { indent += 4 }
      else { break }
      index = raw.index(after: index)
    }
    return (indent, String(raw[index...]))
  }

  private static func leadingSpaces(_ raw: String) -> Int {
    var indent = 0
    for ch in raw {
      if ch == " " { indent += 1 }
      else if ch == "\t" { indent += 4 }
      else { break }
    }
    return indent
  }

  private static func isIndentedCode(_ raw: String) -> Bool {
    raw.first == "\t" || leadingSpaces(raw) >= 4
  }

  private static func dropIndent(_ raw: String, count: Int) -> String {
    var left = count
    var index = raw.startIndex
    while index < raw.endIndex, left > 0 {
      let ch = raw[index]
      if ch == " " { left -= 1 }
      else if ch == "\t" { left -= 4 }
      else { break }
      index = raw.index(after: index)
    }
    return String(raw[index...])
  }

  private static func normalizeLabel(_ label: String) -> String {
    label.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
  }

  private static func unquoteDestination(_ value: String) -> String {
    var text = value
    if let title = text.firstIndex(of: " ") {
      let dest = String(text[..<title])
      if dest.hasPrefix("<"), dest.hasSuffix(">") { return String(dest.dropFirst().dropLast()) }
      return dest
    }
    if text.hasPrefix("<"), text.hasSuffix(">"), text.count >= 2 {
      text = String(text.dropFirst().dropLast())
    }
    return text
  }
}

private struct InlineContext {
  let workspaceRoot: String
  let definitions: [String: String]
  var unresolved: Bool

  mutating func parse(_ source: String) -> AttributedString {
    var parser = NativeInlineParser(source: source, context: self)
    let result = parser.parse()
    unresolved = unresolved || parser.context.unresolved
    return result
  }
}

private struct NativeInlineParser {
  let chars: [Character]
  var index = 0
  var context: InlineContext
  private var closerMemo: [UInt64: Int] = [:]

  init(source: String, context: InlineContext) {
    self.chars = Array(source)
    self.context = context
  }

  mutating func parse(bold: Bool = false, italic: Bool = false, strike: Bool = false, stop: Character? = nil) -> AttributedString {
    var result = AttributedString()
    while index < chars.count {
      if let stop, chars[index] == stop { break }
      let ch = chars[index]
      if ch == "\\" {
        parseEscape(into: &result, bold: bold, italic: italic, strike: strike)
        continue
      }
      if ch == "`" {
        parseCode(into: &result, bold: bold, italic: italic, strike: strike)
        continue
      }
      if ch == "!", peek(1) == "[" {
        index += 1
        if parseLink(into: &result, bold: bold, italic: italic, strike: strike, image: true) { continue }
        emit("!", into: &result, bold: bold, italic: italic, strike: strike)
        continue
      }
      if ch == "[" {
        if parseLink(into: &result, bold: bold, italic: italic, strike: strike, image: false) { continue }
      }
      if ch == "<", parseAutolink(into: &result, bold: bold, italic: italic, strike: strike) { continue }
      if startsBareURL() {
        parseBareURL(into: &result, bold: bold, italic: italic, strike: strike)
        continue
      }
      if ch == "~", peek(1) == "~" {
        if parseDelimited(marker: "~", length: 2, into: &result, bold: bold, italic: italic, strike: true) { continue }
      }
      if ch == "*" || ch == "_" {
        if parseEmphasis(into: &result, bold: bold, italic: italic, strike: strike) { continue }
      }
      emit(String(ch), into: &result, bold: bold, italic: italic, strike: strike)
      index += 1
    }
    return result
  }

  private mutating func parseEscape(
    into result: inout AttributedString, bold: Bool, italic: Bool, strike: Bool
  ) {
    index += 1
    guard index < chars.count else {
      emit("\\", into: &result, bold: bold, italic: italic, strike: strike)
      return
    }
    emit(String(chars[index]), into: &result, bold: bold, italic: italic, strike: strike)
    index += 1
  }

  private mutating func parseCode(
    into result: inout AttributedString, bold: Bool, italic: Bool, strike: Bool
  ) {
    let start = index
    let ticks = runLength("`")
    var cursor = index
    while cursor < chars.count {
      if chars[cursor] == "`" {
        var length = 0
        var look = cursor
        while look < chars.count, chars[look] == "`" {
          length += 1
          look += 1
        }
        if length == ticks {
          var code = String(chars[index..<cursor])
          if code.hasPrefix(" "), code.hasSuffix(" "), code.contains(where: { $0 != " " }) {
            code = String(code.dropFirst().dropLast())
          }
          var piece = AttributedString(code)
          piece.font = .system(size: Theme.Typography.inlineCodeSize, design: .monospaced)
            .weight(bold ? .semibold : .regular)
          piece.foregroundColor = Theme.Palette.inlineCodeText
          piece.backgroundColor = Theme.Palette.inlineCodeFill
          if italic { piece.inlinePresentationIntent = .emphasized }
          if strike { piece.strikethroughStyle = .single }
          result.append(piece)
          index = look
          return
        }
        cursor = look
        continue
      }
      cursor += 1
    }
    index = start
    emit("`", into: &result, bold: bold, italic: italic, strike: strike)
    index += 1
  }

  private mutating func parseEmphasis(
    into result: inout AttributedString, bold: Bool, italic: Bool, strike: Bool
  ) -> Bool {
    let marker = chars[index]
    let length = min(3, runLength(marker))
    guard canOpen(marker: marker, length: length) else { return false }
    guard let close = findCloser(marker: marker, length: length, from: index + length) else { return false }
    let innerStart = index + length
    let nextBold = bold || length >= 2
    let nextItalic = italic || length == 1 || length == 3
    var slice = NativeInlineParser(source: String(chars[innerStart..<close]), context: context)
    let styled = slice.parse(bold: nextBold, italic: nextItalic, strike: strike)
    context.unresolved = context.unresolved || slice.context.unresolved
    result.append(styled)
    index = close + length
    closerMemo.removeAll()
    return true
  }

  private mutating func parseDelimited(
    marker: Character, length: Int, into result: inout AttributedString, bold: Bool, italic: Bool, strike: Bool
  ) -> Bool {
    guard let close = findCloser(marker: marker, length: length, from: index + length) else { return false }
    let innerStart = index + length
    var slice = NativeInlineParser(source: String(chars[innerStart..<close]), context: context)
    let styled = slice.parse(bold: bold, italic: italic, strike: strike)
    context.unresolved = context.unresolved || slice.context.unresolved
    result.append(styled)
    index = close + length
    return true
  }

  private mutating func parseLink(
    into result: inout AttributedString, bold: Bool, italic: Bool, strike: Bool, image: Bool
  ) -> Bool {
    let start = index
    guard chars[index] == "[" else { return false }
    guard let labelEnd = matching(open: "[", close: "]", from: index) else { return false }
    let label = String(chars[(index + 1)..<labelEnd])
    var cursor = labelEnd + 1
    var destination: String?
    if cursor < chars.count, chars[cursor] == "(" {
      guard let destEnd = matchingDestination(from: cursor) else { return false }
      destination = destinationText(from: cursor + 1, to: destEnd)
      cursor = destEnd + 1
    } else if cursor < chars.count, chars[cursor] == "[" {
      guard let refEnd = matching(open: "[", close: "]", from: cursor) else { return false }
      var ref = String(chars[(cursor + 1)..<refEnd])
      if ref.isEmpty { ref = label }
      destination = context.definitions[normalize(ref)]
      cursor = refEnd + 1
    } else if let shortcut = context.definitions[normalize(label)] {
      destination = shortcut
    } else {
      return false
    }
    guard let destination else { return false }
    index = cursor
    var labelParser = NativeInlineParser(source: label, context: context)
    var styled = labelParser.parse(bold: bold, italic: italic, strike: strike)
    context.unresolved = context.unresolved || labelParser.context.unresolved
    if image, styled.characters.isEmpty { styled = AttributedString(label.isEmpty ? "图片" : label) }
    if let url = resolvedURL(destination) {
      styled.link = url
      styled.foregroundColor = Theme.Palette.accent
      styled.underlineStyle = .single
      result.append(styled)
    } else {
      if looksLocal(destination) { context.unresolved = true }
      result.append(styled.characters.isEmpty ? AttributedString(label) : styled)
    }
    _ = start
    return true
  }

  private mutating func parseAutolink(
    into result: inout AttributedString, bold: Bool, italic: Bool, strike: Bool
  ) -> Bool {
    guard let close = chars[index...].firstIndex(of: ">") else { return false }
    let inner = String(chars[(index + 1)..<close])
    guard inner.contains(":"), !inner.contains(where: \.isWhitespace) else { return false }
    let destination = inner.lowercased().hasPrefix("mailto:") || inner.contains("://") ? inner : "mailto:\(inner)"
    guard let url = resolvedURL(destination) ?? resolvedURL(inner) else { return false }
    var piece = AttributedString(inner)
    apply(to: &piece, bold: bold, italic: italic, strike: strike)
    piece.link = url
    piece.foregroundColor = Theme.Palette.accent
    piece.underlineStyle = .single
    result.append(piece)
    index = close + 1
    return true
  }

  private func startsBareURL() -> Bool {
    func has(_ prefix: String) -> Bool {
      let needle = Array(prefix)
      guard index + needle.count <= chars.count else { return false }
      for offset in needle.indices where chars[index + offset] != needle[offset] { return false }
      return index == 0 || !isURLBody(chars[index - 1])
    }
    return has("https://") || has("http://") || has("mailto:")
  }

  private mutating func parseBareURL(
    into result: inout AttributedString, bold: Bool, italic: Bool, strike: Bool
  ) {
    var end = index
    while end < chars.count, isURLBody(chars[end]) { end += 1 }
    while end > index, ".,;:!?)]}>".contains(chars[end - 1]) { end -= 1 }
    let raw = String(chars[index..<end])
    if let url = resolvedURL(raw) {
      var piece = AttributedString(raw)
      apply(to: &piece, bold: bold, italic: italic, strike: strike)
      piece.link = url
      piece.foregroundColor = Theme.Palette.accent
      piece.underlineStyle = .single
      result.append(piece)
    } else {
      emit(raw, into: &result, bold: bold, italic: italic, strike: strike)
    }
    index = end
  }

  private func isURLBody(_ ch: Character) -> Bool {
    !ch.isWhitespace && ch != "<" && ch != ">" && ch != "[" && ch != "]"
  }

  private mutating func emit(
    _ text: String, into result: inout AttributedString, bold: Bool, italic: Bool, strike: Bool
  ) {
    var piece = AttributedString(text)
    apply(to: &piece, bold: bold, italic: italic, strike: strike)
    result.append(piece)
  }

  private func apply(to piece: inout AttributedString, bold: Bool, italic: Bool, strike: Bool) {
    var intent: InlinePresentationIntent = []
    if bold { intent.insert(.stronglyEmphasized) }
    if italic { intent.insert(.emphasized) }
    if !intent.isEmpty { piece.inlinePresentationIntent = intent }
    if strike { piece.strikethroughStyle = .single }
  }

  private func peek(_ offset: Int) -> Character? {
    let next = index + offset
    return next < chars.count ? chars[next] : nil
  }

  private func runLength(_ marker: Character) -> Int {
    var length = 0
    var cursor = index
    while cursor < chars.count, chars[cursor] == marker {
      length += 1
      cursor += 1
    }
    return length
  }

  private func canOpen(marker: Character, length: Int) -> Bool {
    let after = index + length
    guard after <= chars.count else { return false }
    if after < chars.count, chars[after].isWhitespace { return false }
    if marker == "_" {
      let prevWord = index > 0 && (chars[index - 1].isLetter || chars[index - 1].isNumber)
      let nextWord = after < chars.count && (chars[after].isLetter || chars[after].isNumber)
      if prevWord && nextWord { return false }
    }
    return true
  }

  private mutating func findCloser(marker: Character, length: Int, from start: Int) -> Int? {
    let key = (UInt64(start) << 16) | (UInt64(length) << 8) | UInt64(marker.asciiValue ?? 0)
    if let cached = closerMemo[key] { return cached >= 0 ? cached : nil }
    var cursor = start
    var inCode = false
    var ticks = 0
    while cursor < chars.count {
      let ch = chars[cursor]
      if ch == "\\" {
        cursor += min(2, chars.count - cursor)
        continue
      }
      if ch == "`" {
        var run = 0
        var look = cursor
        while look < chars.count, chars[look] == "`" {
          run += 1
          look += 1
        }
        if !inCode {
          inCode = true
          ticks = run
        } else if run == ticks {
          inCode = false
        }
        cursor = look
        continue
      }
      if inCode {
        cursor += 1
        continue
      }
      if ch == marker {
        var run = 0
        var look = cursor
        while look < chars.count, chars[look] == marker {
          run += 1
          look += 1
        }
        if run >= length, canClose(marker: marker, at: cursor, length: length) {
          closerMemo[key] = cursor
          return cursor
        }
        cursor = look
        continue
      }
      cursor += 1
    }
    closerMemo[key] = -1
    return nil
  }

  private func canClose(marker: Character, at position: Int, length: Int) -> Bool {
    if position == 0 || chars[position - 1].isWhitespace { return false }
    if marker == "_" {
      let after = position + length
      let prevWord = chars[position - 1].isLetter || chars[position - 1].isNumber
      let nextWord = after < chars.count && (chars[after].isLetter || chars[after].isNumber)
      if prevWord && nextWord { return false }
    }
    return true
  }

  private func matching(open: Character, close: Character, from start: Int) -> Int? {
    var depth = 0
    var cursor = start
    while cursor < chars.count {
      if chars[cursor] == "\\" {
        cursor += min(2, chars.count - cursor)
        continue
      }
      if chars[cursor] == open { depth += 1 }
      if chars[cursor] == close {
        depth -= 1
        if depth == 0 { return cursor }
      }
      cursor += 1
    }
    return nil
  }

  private func matchingDestination(from start: Int) -> Int? {
    var depth = 0
    var cursor = start
    var quote: Character?
    while cursor < chars.count {
      let ch = chars[cursor]
      if ch == "\\" {
        cursor += min(2, chars.count - cursor)
        continue
      }
      if let current = quote {
        if ch == current { quote = nil }
        cursor += 1
        continue
      }
      if ch == "\"" || ch == "'" {
        quote = ch
        cursor += 1
        continue
      }
      if ch == "(" { depth += 1 }
      if ch == ")" {
        depth -= 1
        if depth == 0 { return cursor }
      }
      cursor += 1
    }
    return nil
  }

  private func destinationText(from start: Int, to end: Int) -> String {
    var text = String(chars[start..<end]).trimmingCharacters(in: .whitespaces)
    if text.hasPrefix("<"), let close = text.firstIndex(of: ">") {
      return String(text[text.index(after: text.startIndex)..<close])
    }
    if let space = text.firstIndex(where: \.isWhitespace) {
      text = String(text[..<space])
    }
    return text
  }

  private func resolvedURL(_ destination: String) -> URL? {
    let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
    if let url = URL(string: trimmed), ReplyMarkdown.isAllowedLink(url) { return url }
    if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
      let url = URL(string: encoded), ReplyMarkdown.isAllowedLink(url)
    {
      return url
    }
    var target = ReplyMarkdown.localFileTarget(trimmed, workspaceRoot: context.workspaceRoot)
    if target == nil, let decoded = trimmed.removingPercentEncoding, decoded != trimmed {
      target = ReplyMarkdown.localFileTarget(decoded, workspaceRoot: context.workspaceRoot)
    }
    return target.flatMap(LocalReplyLink.encode).flatMap(URL.init(string:))
  }

  private func looksLocal(_ destination: String) -> Bool {
    let value = destination.lowercased()
    return value.hasPrefix("/") || value.hasPrefix("file:") || value.hasPrefix("./") || value.hasPrefix("../")
  }

  private func normalize(_ label: String) -> String {
    label.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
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

  private static let bodyFont = NSFont.systemFont(ofSize: Theme.Typography.bodySize, weight: .regular)
  private static let inlineMonoFont = NSFont.monospacedSystemFont(
    ofSize: Theme.Typography.inlineCodeSize, weight: .regular)

  private static func measure(_ source: String, limit: CGFloat) -> CGFloat {
    let font = bodyFont
    let inlineMono = inlineMonoFont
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

private struct ReplyCodeBlockView: View {
  let code: String
  let language: String?
  @Environment(\.colorScheme) private var appearance
  @State private var canScrollRight = false
  @State private var highlightPrefix = CodeSyntaxHighlighter.Prefix()
  @State private var wrapLines = false
  @State private var copied = false
  @State private var copyRevision = 0
  @State private var asyncHighlight: AttributedString?

  var body: some View {
    let descriptor = CodeSyntaxHighlighter.language(language)
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text(descriptor.label)
          .font(.system(size: 11.5, weight: .medium, design: .monospaced))
          .foregroundStyle(Theme.Palette.textTertiary)
        Spacer()
        Button { wrapLines.toggle() } label: {
          Label("换行", systemImage: "arrow.turn.down.left")
            .font(Theme.Typography.meta)
            .foregroundStyle(wrapLines ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
            .padding(.horizontal, 7).frame(height: 22)
            .background(wrapLines ? Theme.Palette.selection : .clear,
              in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(QuietHoverStyle(radius: 6, fill: Theme.Palette.rowHover))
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
          .padding(.horizontal, 7).frame(height: 22)
          .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: copied)
        }
        .buttonStyle(QuietHoverStyle(radius: 6, fill: Theme.Palette.rowHover))
        .help("复制代码").accessibilityLabel(copied ? "已复制" : "复制代码")
      }
      .padding(.horizontal, 12).frame(height: 30)
      .background(Theme.Palette.surface.opacity(0.72))
      Hairline()
      let highlighted = Text(highlightedCode(language: descriptor.id))
        .font(.system(size: Theme.Typography.codeSize, design: .monospaced))
        .lineSpacing(4).textSelection(.enabled)
        .padding(.horizontal, 14).padding(.vertical, 14)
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
    .clipShape(RoundedRectangle(cornerRadius: Theme.Metrics.radiusCode, style: .continuous))
    .gHairlineBorder(Theme.Metrics.radiusCode)
    .task(id: copyRevision) {
      guard copied else { return }
      do { try await Task.sleep(for: .seconds(1.6)) } catch { return }
      copied = false
    }
    .task(id: "\(appearance == .dark)|\(descriptor.id)|\(code.utf8.count)|\(code.hashValue)") {
      guard code.count > 4000 else {
        asyncHighlight = nil
        return
      }
      let dark = appearance == .dark
      let language = descriptor.id
      let source = code
      let styled = await Task.detached(priority: .userInitiated) {
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        return CodeSyntaxHighlighter.joined(CodeSyntaxHighlighter.highlightLines(lines, language: language, isDark: dark))
      }.value
      if !Task.isCancelled { asyncHighlight = styled }
    }
  }

  private func highlightedCode(language: String) -> AttributedString {
    if code.count > 4000 { return asyncHighlight ?? AttributedString(code) }
    return CodeSyntaxHighlighter.highlight(
      code, language: language, isDark: appearance == .dark, prefix: highlightPrefix)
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

  static func joined(_ lines: [AttributedString]) -> AttributedString {
    var result = AttributedString()
    for (index, line) in lines.enumerated() {
      if index > 0 { result.append(AttributedString("\n")) }
      result.append(line)
    }
    return result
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
    .clipShape(RoundedRectangle(cornerRadius: Theme.Metrics.radiusCode, style: .continuous))
    .gHairlineBorder(Theme.Metrics.radiusCode)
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
          .frame(width: max(0, widths[index] - 28), alignment: alignment(for: index))
          .padding(.horizontal, 14).padding(.vertical, 9)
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
  private static let bodyFont = NSFont.systemFont(ofSize: Theme.Typography.bodySize)
  private static let strongFont = NSFont.systemFont(ofSize: Theme.Typography.bodySize, weight: .semibold)

  private func columnWidths(natural: [CGFloat], fitting available: CGFloat) -> [CGFloat] {
    let total = natural.reduce(0, +)
    guard available > 0, total > 0, total <= available else { return natural }
    return natural.map { $0 + (available - total) * ($0 / total) }
  }

  private func preparedTable() -> ReplyTableMemo.Content {
    if tableMemo.table == table, tableMemo.workspaceRoot == workspaceRoot,
      let content = tableMemo.content { return content }
    let body = Self.bodyFont
    let strong = Self.strongFont
    var natural = Array(repeating: Self.minColumn, count: table.headers.count)
    func measure(_ value: String, column: Int, font: NSFont) -> AttributedString {
      let parsed = inlineText(value)
      let line = ReplyMarkdown.preview(value, limit: 10_000)
      let width = ceil((line as NSString).size(withAttributes: [.font: font]).width) + 28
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
    scroll.updateCachedHeight(next.height)
  }
}

private final class PreferVerticalOuterScrollView: NSScrollView {
  // When the table fits, forward all wheel input to the transcript.
  var forwardsAllWheels = true
  private var cachedHeight: CGFloat = 1

  func updateCachedHeight(_ height: CGFloat) {
    let next = max(1, ceil(height))
    guard abs(cachedHeight - next) > 0.5 else { return }
    cachedHeight = next
    invalidateIntrinsicContentSize()
  }

  override var intrinsicContentSize: NSSize {
    NSSize(width: NSView.noIntrinsicMetric, height: cachedHeight)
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
