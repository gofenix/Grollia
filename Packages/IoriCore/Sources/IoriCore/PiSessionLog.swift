import Foundation

enum PiSessionLog {
  static var directory: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appending(path: "Grollia/PiSessions", directoryHint: .isDirectory)
  }

  /// Recover a saved answer without inferring whether the entire CLI run settled.
  static func recover(sessionID: String, after start: Date, prefix: String,
    in directory: URL = directory
  ) -> String? {
    guard !prefix.isEmpty, UUID(uuidString: sessionID) != nil,
      let files = try? FileManager.default.contentsOfDirectory(at: directory,
        includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles)
    else { return nil }
    let matches = files.filter {
      $0.lastPathComponent.lowercased().hasSuffix("_" + sessionID.lowercased() + ".jsonl")
    }
    guard matches.count == 1, let file = matches.first,
      let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 32 * 1024 * 1024,
      let log = try? String(contentsOf: file, encoding: .utf8)
    else { return nil }
    let lines = log.split(separator: "\n")
    guard let first = lines.first, let last = lines.last,
      let header = record(first), header["type"] as? String == "session",
      (header["id"] as? String)?.lowercased() == sessionID.lowercased(),
      let entry = record(last), entry["type"] as? String == "message",
      let message = entry["message"] as? [String: Any], message["role"] as? String == "assistant",
      message["stopReason"] as? String == "stop",
      let timestamp = message["timestamp"] as? Double,
      Date(timeIntervalSince1970: timestamp / 1_000) >= start,
      let content = message["content"] as? [[String: Any]]
    else { return nil }
    let text = content.filter { $0["type"] as? String == "text" }
      .compactMap { $0["text"] as? String }.joined()
    return text.count > prefix.count && text.hasPrefix(prefix) ? text : nil
  }

  private static func record(_ line: Substring) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
  }
}
