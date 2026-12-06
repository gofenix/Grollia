import Foundation

public enum ToolSummary {
  public static func displayName(_ name: String) -> String {
    switch name {
    case "commandExecution": return "命令"
    case "fileChange": return "编辑"
    case "mcpToolCall", "Tool": return "工具"
    default: return name
    }
  }
  public static func line(_ summary: String, limit: Int = 100) -> String {
    let flat = summary.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !flat.isEmpty else { return "" }
    let picked = fields(from: flat) ?? flat
    return shorten(picked.replacingOccurrences(of: "\n", with: " "), limit: limit)
  }
  /// Pick a readable field from JSON instead of showing the complete payload.
  private static func fields(from payload: String) -> String? {
    guard let data = payload.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data),
      let dictionary = object as? [String: Any] else { return nil }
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
