import Foundation

enum KnowledgeIndex {
  static func tokens(in text: String) -> [String] {
    let folded = text.lowercased()
    var tokens: [String] = []
    var latin = ""
    func flushLatin() {
      if latin.count >= 2 { tokens.append(latin) }
      latin = ""
    }
    for scalar in folded.unicodeScalars {
      if CharacterSet.alphanumerics.contains(scalar) {
        if scalar.isASCII {
          latin.append(Character(scalar))
        } else {
          flushLatin()
          tokens.append(String(scalar))
        }
      } else {
        flushLatin()
      }
    }
    flushLatin()
    return tokens
  }

  static func joinedTokens(key: String, value: String) -> String {
    Array(Set(tokens(in: key + " " + value))).sorted().joined(separator: " ")
  }

  static func relevance(query: String, key: String, value: String) -> Double {
    let q = Set(tokens(in: query))
    guard !q.isEmpty else { return key.hasPrefix("preference.") ? 1 : 0.35 }
    let hay = Set(tokens(in: key + " " + value))
    let overlap = q.intersection(hay).count
    if overlap == 0 {
      if key.lowercased().contains(query.lowercased()) || value.lowercased().contains(query.lowercased()) {
        return 0.6
      }
      return 0
    }
    return Double(overlap) / Double(q.count)
  }
}
