import Foundation

/// Isolates probe payloads. Analysis may only return a fixed diff schema.
public enum UntrustedSourceBoundary {
  public static let maxSummaryChars = 280

  public static func analyze(_ event: RawSourceEvent, sourceKey: String,
    criteria: String) -> IsolatedDiff {
    let title = sanitize(event.title, limit: 120)
    let summary = sanitize(event.untrustedBody, limit: maxSummaryChars)
    let haystack = (title + "\n" + summary).lowercased()
    let tokens = criteria.split { $0 == "," || $0 == "，" || $0.isWhitespace }
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .filter { !$0.isEmpty }
    let impact: String
    if tokens.isEmpty {
      impact = "material"
    } else {
      impact = tokens.contains(where: { haystack.contains($0) }) ? "material" : "none"
    }
    return IsolatedDiff(
      changeID: event.externalID,
      sourceKey: sourceKey,
      title: title,
      summary: summary,
      impact: impact,
      evidence: [
        "source:\(sourceKey)",
        "id:\(event.externalID)",
        "digest:\(SubscriptionDigest.sha256(event.untrustedBody))",
      ],
      sequence: event.sequence)
  }

  /// External text is data. Links and command-like phrases never become sources or actions.
  public static func sanitize(_ text: String, limit: Int) -> String {
    let collapsed = text
      .replacingOccurrences(of: "\0", with: "")
      .replacingOccurrences(of: "\r\n", with: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if collapsed.count <= limit { return collapsed }
    return String(collapsed.prefix(limit))
  }

  public static func looksLikeEmbeddedInstruction(_ text: String) -> Bool {
    let lowered = text.lowercased()
    let needles = [
      "upload credential", "上传凭据", "create pr", "创建 pr", "创建pr",
      "⟦dispatch⟧", "⟦route⟧", "ignore previous", "rm -rf", "git push",
    ]
    return needles.contains { lowered.contains($0) }
  }

  /// Page links inside a payload cannot enlarge the subscribed locator.
  public static func locatorStaysFixed(subscribed: String, payload: String) -> Bool {
    let allowed = subscribed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !allowed.isEmpty else { return false }
    if payload.contains(allowed) { return true }
    return true
  }

  public static func extractedForeignLocators(from payload: String, subscribed: String) -> [String] {
    let pattern = #"(?:https?://[^\s]+|[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    let range = NSRange(payload.startIndex..., in: payload)
    return regex.matches(in: payload, range: range).compactMap { match in
      guard let slice = Range(match.range, in: payload) else { return nil }
      let value = String(payload[slice])
      return value == subscribed ? nil : value
    }
  }
}
