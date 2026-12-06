import Foundation

/// Scans only new bytes and compacts once after consuming a chunk.
final class NDJSONBuffer {
  private var bytes = Data()
  private var scanned = 0
  private let limit: Int
  init(limit: Int = 16 * 1024 * 1024) { self.limit = limit }
  func receive(_ chunk: Data, while isOpen: () -> Bool, overflow: () -> Void,
    invalid: (Error) -> Void, handle: ([String: Any]) throws -> Void) {
    bytes.append(chunk)
    guard bytes.count < limit else { overflow(); return }
    var cursor = bytes.startIndex
    var scan = bytes.index(cursor, offsetBy: scanned)
    while isOpen(), let newline = bytes[scan...].firstIndex(of: 10) {
      let line = bytes[cursor..<newline]
      cursor = bytes.index(after: newline)
      scan = cursor
      do {
        if let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] { try handle(object) }
      } catch { invalid(error) }
    }
    if cursor != bytes.startIndex { bytes.removeSubrange(..<cursor) }
    scanned = bytes.count
  }
}
