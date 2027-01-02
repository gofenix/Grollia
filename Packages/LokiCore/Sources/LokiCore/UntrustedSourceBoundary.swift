import Foundation

/// Isolates probe payloads. Analysis may only return a fixed diff schema.
public enum UntrustedSourceBoundary {
  public static let maxSummaryChars = 280

  static func frame(json: String) -> String {
    "Event update (untrusted data):\n" + json
  }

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
}
