import Foundation

/// A bot's identity mark: one shape and one colour.
///
/// Empty stored values mean "derive it from the name", so every bot that existed
/// before avatars were stored gets a stable mark without rewriting rows.
public enum AvatarShape: String, Codable, CaseIterable, Sendable {
  case circle, capsule, square, hexagon, seal, diamond, star, drop
  case cloud, heart, leaf, octagon, pentagon, shield, bolt, flame
  case blob, sparkle, clover, flower, teardrop, tablet, wedge, house, hex

  public static let characterChoices: [Self] = [
    .blob, .cloud, .square, .sparkle, .clover, .heart, .flower,
    .teardrop, .tablet, .wedge, .house, .star, .hex,
  ]

  // The former picker order is part of the fallback for bots with no stored mark.
  static let legacyChoices: [Self] = [
    .circle, .capsule, .square, .hexagon, .seal, .diamond, .star, .drop,
    .cloud, .heart, .leaf, .octagon, .pentagon, .shield, .bolt, .flame,
  ]

  /// The character drawn for a legacy mark, without changing its stored value.
  public var characterChoice: Self {
    switch self {
    case .circle: .blob
    case .capsule: .tablet
    case .hexagon, .octagon: .hex
    case .seal: .flower
    case .diamond, .bolt: .sparkle
    case .drop, .leaf, .flame: .teardrop
    case .pentagon: .house
    case .shield: .wedge
    default: self
    }
  }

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
    case .blob: "face.smiling.inverse"
    case .sparkle: "sparkle"
    case .clover: "clover.fill"
    case .flower: "camera.macro"
    case .teardrop: "drop.triangle.fill"
    case .tablet: "rectangle.portrait.fill"
    case .wedge: "triangle.fill"
    case .house: "house.fill"
    case .hex: "hexagon"
    }
  }

  public var label: String {
    switch characterChoice {
    case .blob: "圆团"
    case .cloud: "云朵"
    case .square: "方块"
    case .sparkle: "星芒"
    case .clover: "四叶草"
    case .heart: "爱心"
    case .flower: "花朵"
    case .teardrop: "水滴"
    case .tablet: "胶囊"
    case .wedge: "三角"
    case .house: "房子"
    case .star: "星星"
    case .hex: "六边形"
    default: rawValue.capitalized
    }
  }
}

/// The avatar palette. Values are fixed RGB triples so a saved choice renders the
/// same on every appearance; the app decides how to treat them in dark mode.
public enum AvatarColor: String, Codable, CaseIterable, Sendable {
  case moss, teal, sky, indigo, violet, orchid, rose, coral, amber, lime, slate, cocoa
  case black, brown, red, orange, yellow, green, cyan, blue, magenta, gray, lemon

  public static let characterChoices: [Self] = [
    .black, .brown, .red, .orange, .yellow, .lemon, .green, .cyan, .blue, .violet, .magenta, .gray,
  ]

  /// Existing reader colours do not change when the Bot palette grows.
  public static let readerChoices: [Self] = [
    .moss, .teal, .sky, .indigo, .violet, .orchid, .rose, .coral, .amber, .lime, .slate, .cocoa,
  ]

  /// The nearest visible chip for an older hue, while the avatar keeps its saved RGB.
  public var characterChoice: Self {
    switch self {
    case .moss, .lime: .green
    case .teal: .cyan
    case .sky, .indigo: .blue
    case .orchid, .rose: .magenta
    case .coral: .red
    case .amber: .orange
    case .slate: .gray
    case .cocoa: .brown
    default: self
    }
  }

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
    case .black: (0.17, 0.16, 0.19)
    case .brown: (0.68, 0.43, 0.30)
    case .red: (0.93, 0.34, 0.37)
    case .orange: (1.00, 0.49, 0.19)
    case .yellow: (0.98, 0.78, 0.26)
    case .lemon: (1, 212.0 / 255, 0)
    case .green: (0.26, 0.76, 0.48)
    case .cyan: (0.18, 0.76, 0.80)
    case .blue: (0.27, 0.55, 0.96)
    case .magenta: (0.91, 0.38, 0.70)
    case .gray: (0.68, 0.69, 0.73)
    }
  }

  /// Ink used for the reader's message bubble.
  ///
  /// Avatar marks stay bright; bubbles use Grok Bot's darker `fill-*-bubble-user`
  /// pigments so white text sits on ink instead of candy.
  public var bubbleRGB: (red: Double, green: Double, blue: Double) {
    func srgb(_ hex: UInt32) -> (Double, Double, Double) {
      (
        Double((hex >> 16) & 0xFF) / 255,
        Double((hex >> 8) & 0xFF) / 255,
        Double(hex & 0xFF) / 255)
    }
    switch self {
    case .black: return srgb(0x1C1C1C)
    case .gray, .slate: return srgb(0x5A6067)
    case .brown, .cocoa: return srgb(0x86592E)
    case .red, .rose, .coral: return srgb(0xC82532)
    case .orange, .amber: return srgb(0xD2550A)
    case .yellow, .lemon: return srgb(0xC2730B)
    case .green, .moss, .lime: return srgb(0x0D9655)
    case .cyan, .teal: return srgb(0x0D9381)
    case .blue, .sky, .indigo: return srgb(0x126FD4)
    case .violet, .orchid: return srgb(0x7442D1)
    case .magenta: return srgb(0xC82779)
    }
  }

  public var label: String {
    switch characterChoice {
    case .black: "墨黑"
    case .brown, .cocoa: "棕褐"
    case .red, .rose, .coral: "红"
    case .orange, .amber: "橙"
    case .yellow: "黄"
    case .lemon: "柠檬黄"
    case .green, .moss, .lime: "绿"
    case .cyan, .teal: "青"
    case .blue, .sky, .indigo: "蓝"
    case .violet, .orchid: "紫"
    case .magenta: "品红"
    case .gray, .slate: "灰"
    }
  }
}

public struct AvatarStyle: Equatable, Sendable {
  public var shape: AvatarShape
  public var color: AvatarColor

  public init(shape: AvatarShape, color: AvatarColor) {
    self.shape = shape
    self.color = color
  }

  /// Stored values win when they parse. Anything missing or unknown is derived
  /// from the name using the original tables, even as selectable marks change.
  public static func resolve(name: String, shape: String, color: String) -> AvatarStyle {
    let mark = fingerprint(of: name.lowercased())
    let shapes = AvatarShape.legacyChoices
    let colors = AvatarColor.readerChoices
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
