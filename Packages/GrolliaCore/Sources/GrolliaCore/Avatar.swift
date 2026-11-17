import Foundation

/// A bot's identity mark: one shape and one colour.
///
/// Empty stored values mean "derive it from the name", so every bot that existed
/// before avatars were stored gets a stable mark without rewriting rows.
public enum AvatarShape: String, Codable, CaseIterable, Sendable {
  case circle, capsule, square, hexagon, seal, diamond, star, drop
  case cloud, heart, leaf, octagon, pentagon, shield, bolt, flame

  /// SF Symbol name. The app draws this shape filled with the avatar colour.
  public var symbol: String {
    switch self {
    case .circle: "circle.fill"
    case .capsule: "capsule.fill"
    case .square: "square.fill"
    case .hexagon: "hexagon.fill"
    case .seal: "seal.fill"
    case .diamond: "diamond.fill"
    case .star: "star.fill"
    case .drop: "drop.fill"
    case .cloud: "cloud.fill"
    case .heart: "heart.fill"
    case .leaf: "leaf.fill"
    case .octagon: "octagon.fill"
    case .pentagon: "pentagon.fill"
    case .shield: "shield.fill"
    case .bolt: "bolt.fill"
    case .flame: "flame.fill"
    }
  }

  public var label: String { rawValue.capitalized }
}

/// The avatar palette. Values are fixed RGB triples so a saved choice renders the
/// same on every appearance; the app decides how to treat them in dark mode.
public enum AvatarColor: String, Codable, CaseIterable, Sendable {
  case moss, teal, sky, indigo, violet, orchid, rose, coral, amber, lime, slate, cocoa

  public var rgb: (red: Double, green: Double, blue: Double) {
    switch self {
    case .moss: (0.23, 0.43, 0.32)
    case .teal: (0.11, 0.50, 0.52)
    case .sky: (0.18, 0.44, 0.71)
    case .indigo: (0.30, 0.35, 0.74)
    case .violet: (0.49, 0.34, 0.74)
    case .orchid: (0.67, 0.34, 0.71)
    case .rose: (0.79, 0.29, 0.44)
    case .coral: (0.84, 0.41, 0.31)
    case .amber: (0.81, 0.59, 0.17)
    case .lime: (0.44, 0.61, 0.21)
    case .slate: (0.37, 0.41, 0.47)
    case .cocoa: (0.54, 0.41, 0.31)
    }
  }

  public var label: String { rawValue.capitalized }
}

public struct AvatarStyle: Equatable, Sendable {
  public var shape: AvatarShape
  public var color: AvatarColor

  public init(shape: AvatarShape, color: AvatarColor) {
    self.shape = shape
    self.color = color
  }

  /// Stored values win when they parse; anything missing or unknown is derived
  /// from the name, so a renamed bot without a chosen mark keeps a stable one.
  public static func resolve(name: String, shape: String, color: String) -> AvatarStyle {
    let mark = fingerprint(of: name.lowercased())
    let shapes = AvatarShape.allCases
    let colors = AvatarColor.allCases
    let derivedShape = shapes[Int(mark % UInt64(shapes.count))]
    let derivedColor = colors[Int((mark >> 17) % UInt64(colors.count))]
    return AvatarStyle(
      shape: AvatarShape(rawValue: shape) ?? derivedShape,
      color: AvatarColor(rawValue: color) ?? derivedColor)
  }

  /// FNV-1a over the UTF-8 bytes: stable across launches, unlike `Hasher`, which
  /// is seeded per process and would repaint every avatar on restart.
  static func fingerprint(of text: String) -> UInt64 {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in text.utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 0x0000_0100_0000_01b3
    }
    return hash
  }
}
