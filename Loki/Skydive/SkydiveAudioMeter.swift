import Foundation
import Observation

/// Isolated 20 Hz meter state. Overlay chrome, chat header, and composer must
/// not observe this object — only the tiny voice orb should redraw.
@MainActor @Observable
final class SkydiveAudioMeter {
  var micLevel: Double = 0
  var speakerLevel: Double = 0

  /// Writes a channel only when it actually moved. Quiet/idle frames then
  /// produce zero SwiftUI invalidations.
  func update(mic: Double, speaker: Double) {
    writeIfMoved(micLevel, to: Self.sanitized(mic)) { micLevel = $0 }
    writeIfMoved(speakerLevel, to: Self.sanitized(speaker)) { speakerLevel = $0 }
  }

  private func writeIfMoved(_ current: Double, to next: Double, assign: (Double) -> Void) {
    guard abs(next - current) >= Self.writeThreshold else { return }
    assign(next)
  }

  private static let writeThreshold = 0.01

  private static func sanitized(_ value: Double) -> Double {
    guard value.isFinite else { return 0 }
    return min(1, max(0, value))
  }
}
