import Foundation

/// A deliberately bounded, read-only chat Markdown subset. Unsupported syntax stays text.
public enum ReplyBlock: Equatable, Sendable {
  case paragraph(String)
  case heading(level: Int, text: String)
  case quote(String)
  case code(language: String?, text: String, closed: Bool)
  case list([ReplyListItem])
  case table(headers: [String], alignment: [ReplyAlignment], rows: [[String]])
}
public struct ReplyListItem: Equatable, Sendable {
  public let indent: Int
  public let marker: String
  public let text: String
}
public enum ReplyAlignment: Equatable, Sendable { case left, center, right }

public enum ReplyMarkdown {
  private struct Line {
    let text: String
    let raw: String
  }
  public static func parse(_ source: String) -> [ReplyBlock] {
    let pieces = source.components(separatedBy: "\n")
    let lines = pieces.enumerated().map { index, text in
      Line(text: text.hasSuffix("\r") ? String(text.dropLast()) : text,
        raw: text + (index < pieces.count - 1 ? "\n" : ""))
    }
    var blocks: [ReplyBlock] = []
    var index = 0
    while index < lines.count {
      let line = lines[index].text
      if line.trimmingCharacters(in: .whitespaces).isEmpty { index += 1; continue }
      if let fence = openingFence(line) {
        index += 1
        var code = ""
        while index < lines.count && !closes(lines[index].text, fence: fence) {
          code += lines[index].raw
          index += 1
        }
        let closed = index < lines.count
        if closed { index += 1 }
        blocks.append(.code(language: fence.language, text: code, closed: closed))
        continue
      }
      if index + 1 < lines.count, line.contains("|"),
        let header = cells(line), let separators = cells(lines[index + 1].text),
        header.count == separators.count, !header.isEmpty,
        separators.allSatisfy({ $0.wholeMatch(of: /:?-{3,}:?/) != nil })
      {
        let alignment: [ReplyAlignment] = separators.map {
          $0.hasSuffix(":") ? ($0.hasPrefix(":") ? .center : .right) : .left
        }
        index += 2
        var rows: [[String]] = []
        while index < lines.count, lines[index].text.contains("|"),
          let row = cells(lines[index].text), row.count == header.count {
          rows.append(row)
          index += 1
        }
        blocks.append(.table(headers: header, alignment: alignment, rows: rows))
        continue
      }
      if let item = listItem(line) {
        var items = [item]
        index += 1
        while index < lines.count {
          if let next = listItem(lines[index].text) {
            items.append(next); index += 1
          } else if !lines[index].text.trimmingCharacters(in: .whitespaces).isEmpty,
            let last = items.last, indentation(lines[index].text) > last.indent,
            openingFence(lines[index].text) == nil {
            items[items.count - 1] = ReplyListItem(indent: last.indent, marker: last.marker,
              text: last.text + "\n" + lines[index].text.trimmingCharacters(in: .whitespaces))
            index += 1
          } else { break }
        }
        blocks.append(.list(items)); continue
      }
      if let heading = line.firstMatch(of: /^ {0,3}(#{1,6})[ \t]+(.*)$/) {
        blocks.append(.heading(level: heading.1.count, text: String(heading.2)))
        index += 1; continue
      }
      if line.hasPrefix("> ") || line == ">" {
        var quote: [String] = []
        while index < lines.count && (lines[index].text.hasPrefix("> ") || lines[index].text == ">") {
          quote.append(String(lines[index].text.dropFirst(min(2, lines[index].text.count))))
          index += 1
        }
        blocks.append(.quote(quote.joined(separator: "\n"))); continue
      }
      // Keep paragraph boundaries without swallowing a following structural block.
      var paragraph = [line]
      index += 1
      while index < lines.count {
        let next = lines[index].text
        if next.trimmingCharacters(in: .whitespaces).isEmpty || openingFence(next) != nil
          || listItem(next) != nil || next.hasPrefix(">") || next.hasPrefix("#")
          || (index + 1 < lines.count && next.contains("|") && cells(lines[index + 1].text)?.allSatisfy({ $0.wholeMatch(of: /:?-{3,}:?/) != nil }) == true) {
          break
        }
        paragraph.append(next); index += 1
      }
      blocks.append(.paragraph(paragraph.joined(separator: "\n")))
    }
    return blocks
  }

  private struct Fence { let character: Character; let count: Int; let language: String? }
  private static func openingFence(_ line: String) -> Fence? {
    guard indentation(line) <= 3 else { return nil }
    let trimmed = line.drop(while: { $0 == " " })
    guard let character = trimmed.first, character == "`" || character == "~" else { return nil }
    let count = trimmed.prefix(while: { $0 == character }).count
    guard count >= 3 else { return nil }
    let info = trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces)
    guard character != "`" || !info.contains("`") else { return nil }
    return Fence(character: character, count: count,
      language: info.split(whereSeparator: \.isWhitespace).first.map(String.init))
  }
  private static func closes(_ line: String, fence: Fence) -> Bool {
    guard indentation(line) <= 3 else { return false }
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    return trimmed.count >= fence.count && trimmed.allSatisfy { $0 == fence.character }
  }
  private static func indentation(_ text: String) -> Int {
    text.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
  }
  private static func listItem(_ text: String) -> ReplyListItem? {
    guard let match = text.firstMatch(of: /^([ \t]*)([-+*]|[0-9]{1,9}[.)])[ \t]+(.*)$/) else { return nil }
    return ReplyListItem(indent: indentation(String(match.1)), marker: String(match.2), text: String(match.3))
  }
  /// Splits only unescaped pipes outside inline code. Invalid syntax remains text.
  private static func cells(_ text: String) -> [String]? {
    let value = text.trimmingCharacters(in: .whitespaces)
    var result: [String] = []
    var cell = ""
    var codeTicks = 0
    var escaped = false
    var trailingSeparator = false
    let chars = Array(value)
    var index = 0
    while index < chars.count {
      let character = chars[index]
      if escaped { cell.append(character); escaped = false; index += 1; continue }
      if character == "\\" { cell.append(character); escaped = true; index += 1; continue }
      if character == "`" {
        var count = 1
        while index + count < chars.count && chars[index + count] == "`" { count += 1 }
        if codeTicks == 0 { codeTicks = count } else if codeTicks == count { codeTicks = 0 }
        cell += String(repeating: "`", count: count); index += count; continue
      }
      if character == "|" && codeTicks == 0 {
        result.append(cell.trimmingCharacters(in: .whitespaces)); cell = ""
        trailingSeparator = index == chars.count - 1
      } else { cell.append(character) }
      index += 1
    }
    result.append(cell.trimmingCharacters(in: .whitespaces))
    if value.hasPrefix("|") { result.removeFirst() }
    if trailingSeparator { result.removeLast() }
    return result.isEmpty ? nil : result
  }

  /// Foundation handles inline Markdown only. Raw HTML remains visible literal text.
  public static func inline(_ text: String) -> AttributedString {
    guard text.range(of: #"<[!/?A-Za-z]"#, options: .regularExpression) == nil,
      var value = try? AttributedString(markdown: text,
        options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    else { return AttributedString(text) }
    for run in value.runs {
      if let url = run.link, !isAllowedLink(url) { value[run.range].link = nil }
    }
    return value
  }
  public static func isAllowedLink(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), ["https", "http", "mailto"].contains(scheme) else { return false }
    return scheme == "mailto" || url.host?.isEmpty == false
  }
}
