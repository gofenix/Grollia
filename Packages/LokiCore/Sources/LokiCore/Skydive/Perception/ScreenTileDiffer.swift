import Foundation

public struct TileDiffResult: Sendable, Equatable {
  public let hasMeaningfulChange: Bool
  public let changedTileCount: Int
  public let changeRatio: Double
  public let changedNormalizedRect: CGRect?
  public let frameHash: String
}

/// Samples up to 16×16 pixels per tile. Keep a fixed channel order between frames.
/// The first frame establishes a baseline and counts as a full change.
public struct ScreenTileDiffer: Sendable {
  public static let menuBar = CGRect(x: 0, y: 0, width: 1, height: 0.032)
  public var excludedNormalizedRects: [CGRect]
  private var previousMasks: [CGRect] = []
  private let columns, rows: Int
  private var previous: [UInt64] = []
  private var size = CGSize.zero

  public init(columns: Int = 16, rows: Int = 10,
              excludedNormalizedRects: [CGRect] = [Self.menuBar]) {
    self.columns = min(256, max(1, columns))
    self.rows = min(256, max(1, rows))
    self.excludedNormalizedRects = excludedNormalizedRects
  }

  public mutating func compare(_ bytes: UnsafeRawBufferPointer, width: Int, height: Int,
                               bytesPerRow: Int) -> TileDiffResult? {
    guard width > 0, height > 0, bytesPerRow > 0, width <= bytesPerRow / 4,
          height <= bytes.count / bytesPerRow, let base = bytes.baseAddress else { return nil }
    let newSize = CGSize(width: width, height: height)
    if size != newSize { previous = []; size = newSize }
    let nx = min(width, columns), ny = min(height, rows)
    let masks = excludedNormalizedRects.map {
      $0.applying(.init(scaleX: CGFloat(width), y: CGFloat(height))).integral
    }
    var next = [UInt64]()
    next.reserveCapacity(nx * ny)
    var count = 0, rect = CGRect.null
    var hash: UInt64 = 14695981039346656037
    for y in 0..<ny {
      let top = y * height / ny, bottom = (y + 1) * height / ny
      for x in 0..<nx {
        let left = x * width / nx, right = (x + 1) * width / nx
        let tile = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        let masked = masks.contains { $0.intersects(tile) }
        var signature: UInt64 = 14695981039346656037
        let dx = (right - left + 15) / 16, dy = (bottom - top + 15) / 16
        for j in stride(from: top + dy / 2, to: bottom, by: dy) {
          let row = base.advanced(by: j * bytesPerRow)
          for i in stride(from: left + dx / 2, to: right, by: dx) {
            if masked && masks.contains(where: { $0.contains(CGPoint(x: i, y: j)) }) { continue }
            let rgb = row.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self) & 0xffffff
            signature = (signature ^ UInt64(rgb)) &* 1099511628211
          }
        }
        // A moved exclusion changes which samples participate, not the underlying UI.
        let rebase = masks != previousMasks && (masked || previousMasks.contains { $0.intersects(tile) })
        if previous.isEmpty || (!rebase && previous[next.count] != signature) {
          count += 1
          rect = rect.union(CGRect(x: x, y: y, width: 1, height: 1))
        }
        next.append(signature)
        hash = (hash ^ signature) &* 1099511628211
      }
    }
    previousMasks = masks
    previous = next
    let normalized = CGRect(x: rect.minX / CGFloat(nx), y: rect.minY / CGFloat(ny),
                            width: rect.width / CGFloat(nx), height: rect.height / CGFloat(ny))
    return .init(hasMeaningfulChange: count > 0, changedTileCount: count,
                 changeRatio: Double(count) / Double(next.count),
                 changedNormalizedRect: count > 0 ? normalized : nil, frameHash: String(hash, radix: 16))
  }
}

extension TileDiffResult {
  func visionCrop(sparseAX: Bool) -> CGRect? {
    let display = CGRect(x: 0, y: 0, width: 1, height: 1)
    guard let rect = changedNormalizedRect else { return sparseAX ? display : nil }
    guard sparseAX || changeRatio < 0.45 else { return nil }
    return rect.insetBy(dx: -rect.width * 0.08, dy: -rect.height * 0.08).intersection(display)
  }
}
