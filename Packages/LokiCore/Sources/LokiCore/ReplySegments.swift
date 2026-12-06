import Foundation

public struct ReplyTable: Equatable, Sendable {
  public enum ColumnAlignment: Equatable, Sendable {
    case leading, center, trailing
  }
  public var headers: [String]
  /// One per column. A column with no marker is `leading`, as in CommonMark.
  public var alignments: [ColumnAlignment]
  public var rows: [[String]]
  public init(headers: [String], alignments: [ColumnAlignment], rows: [[String]]) {
    self.headers = headers
    self.alignments = alignments
    self.rows = rows
  }
}

public enum ReplySegment: Equatable, Sendable {
  case markdown(String)
  case table(ReplyTable)
}

public enum ReplySegments {
  public static func split(_ source: String) -> [ReplySegment] {
    let lines = source.components(separatedBy: "\n")
    var segments: [ReplySegment] = []
    var buffer: [String] = []
    var inFence = false
    var index = 0
    func flush() {
      let text = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
      if !text.isEmpty { segments.append(.markdown(text)) }
      buffer.removeAll()
    }
    while index < lines.count {
      let line = lines[index]
      if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
        inFence.toggle()
        buffer.append(line)
        index += 1
        continue
      }
      if !inFence, let found = table(at: index, in: lines) {
        flush()
        segments.append(.table(found.table))
        index = found.end
        continue
      }
      buffer.append(line)
      index += 1
    }
    flush()
    return segments
  }

  private static func table(at index: Int, in lines: [String]) -> (table: ReplyTable, end: Int)? {
    guard index + 1 < lines.count else { return nil }
    let header = lines[index]
    guard header.contains("|"), !header.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
    guard let alignments = alignments(of: lines[index + 1], columns: cells(header).count) else { return nil }
    let headers = cells(header)
    guard headers.count == alignments.count else { return nil }
    var rows: [[String]] = []
    var cursor = index + 2
    while cursor < lines.count {
      let line = lines[cursor]
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty, trimmed.contains("|"), !trimmed.hasPrefix("```") else { break }
      // A delimiter can begin a new table after a blank separator.
      var row = cells(line)
      // Match ragged rows to the header width.
      if row.count < headers.count {
        row.append(contentsOf: Array(repeating: "", count: headers.count - row.count))
      } else if row.count > headers.count {
        row = Array(row.prefix(headers.count))
      }
      rows.append(row)
      cursor += 1
    }
    return (ReplyTable(headers: headers, alignments: alignments, rows: rows), cursor)
  }

  private static func alignments(of line: String, columns: Int) -> [ReplyTable.ColumnAlignment]? {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard trimmed.contains("-"), trimmed.contains("|") || columns == 1 else { return nil }
    let markers = cells(line)
    guard markers.count == columns else { return nil }
    var result: [ReplyTable.ColumnAlignment] = []
    for marker in markers {
      let value = marker.trimmingCharacters(in: .whitespaces)
      guard !value.isEmpty, value.allSatisfy({ $0 == "-" || $0 == ":" }) else { return nil }
      let core = value.filter { $0 == "-" }
      guard !core.isEmpty else { return nil }
      let leading = value.hasPrefix(":")
      let trailing = value.hasSuffix(":")
      switch (leading, trailing) {
      case (true, true): result.append(.center)
      case (false, true): result.append(.trailing)
      default: result.append(.leading)
      }
    }
    return result
  }

  /// An escaped pipe stays in its cell and outer pipes are optional.
  static func cells(_ line: String) -> [String] {
    var trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.hasPrefix("|") { trimmed.removeFirst() }
    if trimmed.hasSuffix("|"), !trimmed.hasSuffix("\\|") { trimmed.removeLast() }
    var result: [String] = []
    var current = ""
    var escaped = false
    for character in trimmed {
      if escaped {
        // Only a pipe or a backslash was escaped; anything else keeps its slash.
        if character == "|" || character == "\\" { current.append(character) } else {
          current.append("\\")
          current.append(character)
        }
        escaped = false
        continue
      }
      if character == "\\" {
        escaped = true
        continue
      }
      if character == "|" {
        result.append(current.trimmingCharacters(in: .whitespaces))
        current = ""
        continue
      }
      current.append(character)
    }
    if escaped { current.append("\\") }
    result.append(current.trimmingCharacters(in: .whitespaces))
    return result
  }
}
