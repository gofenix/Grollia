import Foundation

/// A table taken out of a reply so it can be laid out as its own view.
///
/// The markdown renderer draws a table as one attachment inside the reply's text
/// view, and an attachment is a single character to selection: a drag across it
/// tints the whole table and a reader cannot pick one meeting's name out of a
/// row. Pulling tables out of the source is what lets them be drawn as real text
/// again, cell by cell.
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

/// A stretch of a reply: either ordinary markdown or one table.
public enum ReplySegment: Equatable, Sendable {
  case markdown(String)
  case table(ReplyTable)
}

/// Splits a reply into the pieces that have to be rendered differently.
///
/// Only top-level tables are taken out. A table inside a quote or a list stays in
/// the markdown, where the renderer's own attachment path still handles it: it is
/// rare, and rewriting list indentation to lift it out would be a worse trade
/// than the coarser selection it keeps.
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

  /// A table starting at `index`, and the index just past its last row.
  private static func table(
    at index: Int, in lines: [String]
  ) -> (table: ReplyTable, end: Int)? {
    guard index + 1 < lines.count else { return nil }
    let header = lines[index]
    guard header.contains("|"), !header.trimmingCharacters(in: .whitespaces).isEmpty else {
      return nil
    }
    guard let alignments = alignments(of: lines[index + 1], columns: cells(header).count) else {
      return nil
    }
    let headers = cells(header)
    guard headers.count == alignments.count else { return nil }

    var rows: [[String]] = []
    var cursor = index + 2
    while cursor < lines.count {
      let line = lines[cursor]
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty, trimmed.contains("|"), !trimmed.hasPrefix("```") else { break }
      // A delimiter row cannot follow a delimiter row, but a second table can
      // follow a blank line; without one this line is still body content.
      var row = cells(line)
      // Ragged rows are padded or clipped to the header's width so the grid
      // never collapses.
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

  /// The column alignments a delimiter row declares, or nil when the line is not
  /// one. Requiring every cell to be dashes is what keeps a body row from being
  /// mistaken for the delimiter.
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

  /// The cells of one table line. `\|` is a literal pipe, and the outer pipes are
  /// optional, so both `| a | b |` and `a | b` read the same.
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
        if character == "|" || character == "\\" {
          current.append(character)
        } else {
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
