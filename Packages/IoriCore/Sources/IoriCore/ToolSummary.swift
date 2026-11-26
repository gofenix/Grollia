import Foundation

/// Turns a raw tool payload into the one line a reader needs in a trace row.
///
/// Adapters store whatever the CLI sent, which is usually a JSON object such as
/// `{"command":"ls","description":"List the directory"}`. Printing that verbatim
/// makes the timeline unreadable, so the trace surface picks the human field out
/// of it and falls back to a truncated raw string.
public enum ToolSummary {
  /// A reader-facing name for a runtime's tool type.
  ///
  /// Codex reports item types (`commandExecution`), Claude reports tool names
  /// (`Bash`); both land in the same row, so the internal ones get a plain word.
  public static func displayName(_ name: String) -> String {
    switch name {
    case "commandExecution": return "Command"
    case "fileChange": return "Edit"
    case "mcpToolCall": return "Tool"
    default: return name
    }
  }

  /// One line, no newlines, at most `limit` characters.
  public static func line(_ summary: String, limit: Int = 100) -> String {
    let flat = summary.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !flat.isEmpty else { return "" }
    let picked = fields(from: flat) ?? flat
    return shorten(picked.replacingOccurrences(of: "\n", with: " "), limit: limit)
  }

  /// The first field that means something to a reader, if the payload is JSON.
  ///
  /// Order follows Multica: the specific query/path/pattern fields first, then
  /// the human description a CLI supplies, then the raw command.
  private static func fields(from payload: String) -> String? {
    guard let data = payload.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data),
      let dictionary = object as? [String: Any]
    else { return nil }
    for key in ["query", "file_path", "path", "pattern", "description", "command", "prompt", "url"] {
      guard let value = dictionary[key] as? String else { continue }
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      if key == "file_path" || key == "path" { return shortenPath(trimmed) }
      return trimmed
    }
    // An unfamiliar tool: any short string beats dumping the whole payload.
    for value in dictionary.values {
      guard let text = value as? String else { continue }
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty && trimmed.count < 120 { return trimmed }
    }
    return nil
  }

  /// `~/repos/app/Sources/main.swift` reads better as `…/Sources/main.swift`.
  static func shortenPath(_ path: String) -> String {
    let parts = path.split(separator: "/", omittingEmptySubsequences: true)
    guard parts.count > 3 else { return path }
    return ".../" + parts.suffix(2).joined(separator: "/")
  }

  private static func shorten(_ text: String, limit: Int) -> String {
    guard text.count > limit else { return text }
    return String(text.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
  }
}
