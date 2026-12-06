import AppKit
import LokiCore
import SwiftUI

enum Theme {
  enum Palette {
    static let canvas = adaptive(light: 0xFFFFFF, dark: 0x121212)
    static let sidebar = adaptive(light: 0xF5F5F5, dark: 0x0E0E0E)
    static let surface = adaptive(light: 0xF5F5F5, dark: 0x191919)
    static let surfaceRaised = adaptive(light: 0xFCFCFC, dark: 0x1F1F1F)
    static var inlineCodeText: Color { textSecondary }
    static let inlineCodeFill = adaptive(light: 0x1C1C1C, dark: 0xF5F5F5, alpha: (0.04, 0.02))
    static let selection = adaptive(light: 0xE2E2E2, dark: 0x222222)
    static let accent = adaptive(light: 0x5A6067, dark: 0x9AA1A9)
    static let rowHover = adaptive(light: 0x000000, dark: 0xFFFFFF).opacity(0.05)
    static let menuSelection = adaptive(light: 0xECEBE8, dark: 0x2A2A2A)
    static let menuShadowAmbient = adaptive(light: 0x000000, dark: 0x000000, alpha: (0.10, 0.42))
    static let menuShadowContact = adaptive(light: 0x000000, dark: 0x000000, alpha: (0.06, 0.28))
    static let bubbleAssistant = adaptive(light: 0x1C1C1C, dark: 0xF5F5F5, alpha: (0.06, 0.04))
    static let composer = surfaceRaised
    static let composerShadow = adaptive(light: 0x1C1C1C, dark: 0x000000, alpha: (0.12, 0.36))
    static let composerSpecular = adaptive(light: 0xFFFFFF, dark: 0xFFFFFF, alpha: (0.56, 0.08))
    static let composerRestingBorder = adaptive(light: 0x1C1C1C, dark: 0xF5F5F5, alpha: (0.06, 0.08))
    static let onBubble = Color(red: 0.97, green: 0.97, blue: 0.98)

    static let hairline = adaptive(light: 0x000000, dark: 0xFFFFFF, alpha: (0.08, 0.08))
    static let hairlineStrong = adaptive(light: 0x000000, dark: 0xFFFFFF, alpha: (0.14, 0.14))

    static let textPrimary = adaptive(light: 0x1C1C1C, dark: 0xF5F5F5)
    static let textSecondary = adaptive(light: 0x1C1C1C, dark: 0xF5F5F5, alpha: (0.68, 0.66))
    static let textTertiary = adaptive(light: 0x707070, dark: 0x858585)

    static let link = adaptive(light: 0x1D6FD0, dark: 0x4C9EFF)
    static let unread = link
    static let danger = adaptive(light: 0xC8352F, dark: 0xFF6B6B)
    static let warning = adaptive(light: 0x965A00, dark: 0xE3B341)

    static let actionFill = textPrimary
    static let actionGlyph = canvas

    private static let readerBubbles: [AvatarColor?: Color] = Dictionary(uniqueKeysWithValues:
      ([nil] + AvatarColor.allCases.map(Optional.some)).map { ($0, makeReaderBubble($0)) })

    static func readerBubble(_ color: AvatarColor?) -> Color { readerBubbles[color] ?? .black }

    private static func makeReaderBubble(_ color: AvatarColor?) -> Color {
      let base = color.map { color in
        let rgb = color.bubbleRGB
        return NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
      } ?? NSColor(srgb: 0xD2550A)
      // Cache the first shade that meets 4.5:1 contrast against near-white text.
      let maxLuminance = (linearSRGB(0.95) + 0.05) / 4.5 - 0.05
      for step in 0...100 {
        guard let fill = base.blended(withFraction: CGFloat(step) / 100, of: .black),
          let rgb = fill.usingColorSpace(.sRGB) else { continue }
        let luminance = 0.2126 * linearSRGB(rgb.redComponent)
          + 0.7152 * linearSRGB(rgb.greenComponent) + 0.0722 * linearSRGB(rgb.blueComponent)
        if luminance <= maxLuminance { return Color(nsColor: step == 0 ? base : fill) }
      }
      return .black
    }

    private static func linearSRGB(_ value: Double) -> Double {
      value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    static func byline(_ color: AvatarColor) -> Color {
      shadedAvatar(color, lightInk: .black, lightBlend: 0.35, darkBlend: 0.35)
    }

    static func avatar(_ color: AvatarColor) -> Color {
      let slate = NSColor(srgbRed: 0.22, green: 0.24, blue: 0.28, alpha: 1)
      return shadedAvatar(color, lightInk: slate, lightBlend: 0.14, darkBlend: 0.24)
    }

    private static func shadedAvatar(_ color: AvatarColor, lightInk: NSColor,
      lightBlend: CGFloat, darkBlend: CGFloat
    ) -> Color {
      let base = NSColor(color)
      return adaptive(light: base.blended(withFraction: lightBlend, of: lightInk) ?? base,
        dark: base.blended(withFraction: darkBlend, of: .white) ?? base)
    }

    static func avatarWash(_ color: AvatarColor) -> Color { avatar(color).opacity(0.12) }
  }

  enum Typography {
    static let bodySize: CGFloat = 15
    static let bodyLineSpacing: CGFloat = 9

    static let h1 = Font.system(size: 20, weight: .semibold)
    static let h2 = Font.system(size: 16, weight: .semibold)
    static let h3 = Font.system(size: 14.5, weight: .semibold)
    static let headerTitle = Font.system(size: 13.5, weight: .semibold)
    static let body = Font.system(size: bodySize)
    static let byline = Font.system(size: 12.5, weight: .medium)
    static let meta = Font.system(size: 11.5)
    static let metaMedium = Font.system(size: 11.5, weight: .medium)
    static let micro = Font.system(size: 10.5, weight: .medium)
    static let monoSmall = Font.system(size: 11.5, design: .monospaced)
    static let codeSize: CGFloat = 13
    static let inlineCodeSize: CGFloat = bodySize * 0.93
  }

  enum Metrics {
    static let gutter: CGFloat = 16
    static let readingWidth: CGFloat = 1000
    static let composerWidth: CGFloat = 1000
    static let bubbleMax: CGFloat = 620
    static let replyMax: CGFloat = 640
    static let structuredReplyMax: CGFloat = 780
    static let avatar: CGFloat = 26
    static let rosterAvatar: CGFloat = 34
    static let rosterCompactWidth: CGFloat = 84
    static let rosterCompactAvatar: CGFloat = 40
    static let rosterCompactControlPitch: CGFloat = 34
    static let rosterCompactRowPadding: CGFloat = 5

    static let rosterInset: CGFloat = 8

    static let radiusChip: CGFloat = 6
    static let radiusRow: CGFloat = 9
    static let radiusBlock: CGFloat = 10
    static let radiusCard: CGFloat = 12
    static let radiusBubble: CGFloat = 22
    static let radiusReply: CGFloat = 14
    static let radiusInlineCode: CGFloat = 4
    static let radiusCode: CGFloat = 8
    static let radiusComposer: CGFloat = 20

    static let turnSpacing: CGFloat = 24
    static let sameSenderSpacing: CGFloat = 6
    static let consecutiveReplySpacing: CGFloat = 12
    static let bubbleSpacing: CGFloat = 14
  }

  enum Motion {
    static let quick: Double = 0.12
    static let standard: Double = 0.18
    static let press: Double = 0.08

    static let hoverIntent: Double = 0.10
    static let hoverReveal: Double = 0.10
    static let collapse: Double = 0.12
    static let composerIn: Double = 0.16
    static let composerScale: CGFloat = 0.96
    static let dot: Double = 1.6

    static let pill = Animation.easeOut(duration: 0.12)

    static func ease(_ duration: Double) -> Animation { .easeOut(duration: duration) }

    static func settle(_ duration: Double) -> Animation {
      .timingCurve(0.23, 1, 0.32, 1, duration: duration)
    }

    static let traceOpen: Double = 0.24
    static let traceClose: Double = 0.30

    static func trace(opening: Bool) -> Animation {
      .timingCurve(0.2, 0, 0, 1, duration: opening ? traceOpen : traceClose)
    }

    static let rosterFadeDuration: Double = 0.12
    static let rosterFade = Animation.easeOut(duration: rosterFadeDuration)
  }
}

private func adaptive(light: UInt32, dark: UInt32, alpha: (CGFloat, CGFloat) = (1, 1)) -> Color {
  adaptive(light: NSColor(srgb: light, alpha: alpha.0), dark: NSColor(srgb: dark, alpha: alpha.1))
}

private func adaptive(light: NSColor, dark: NSColor) -> Color {
  Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
  })
}

extension NSColor {
  fileprivate convenience init(srgb hex: UInt32, alpha: CGFloat = 1) {
    self.init(
      srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
      green: CGFloat((hex >> 8) & 0xFF) / 255,
      blue: CGFloat(hex & 0xFF) / 255,
      alpha: alpha)
  }
}

// MARK: - Small shared pieces

extension View {
  // Cover the system sidebar selection at its own inset.
  func rosterRow(selected: Bool) -> some View { modifier(RosterRowStyle(selected: selected)) }
}

private struct RosterRowStyle: ViewModifier {
  let selected: Bool
  @State private var hovering = false

  func body(content: Content) -> some View {
    content
      .background {
        ZStack {
          RoundedRectangle(cornerRadius: Theme.Metrics.radiusRow)
            .fill(Theme.Palette.sidebar).padding(-Theme.Metrics.rosterInset)
          RoundedRectangle(cornerRadius: Theme.Metrics.radiusRow)
            .fill(fill).padding(.horizontal, -6).padding(.vertical, -1)
        }
      }
      .onHover { hovering = $0 }
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: fill)
  }

  private var fill: Color {
    selected ? Theme.Palette.selection : (hovering ? Theme.Palette.rowHover : .clear)
  }
}

struct Hairline: View {
  var vertical = false

  var body: some View {
    Rectangle()
      .fill(Theme.Palette.hairline).frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
  }
}

extension View {
  func gAnimation<V: Equatable>(_ animation: Animation, value: V) -> some View {
    modifier(ReducedMotionAnimation(animation: animation, value: value))
  }

  func gSurface(_ radius: CGFloat) -> some View {
    background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: min(radius, 999)))
  }

  func insetCard(padding: CGFloat = 10) -> some View {
    self.padding(padding).frame(maxWidth: .infinity, alignment: .leading)
      .gSurface(Theme.Metrics.radiusCard).gHairlineBorder(Theme.Metrics.radiusCard)
  }

  func gHairlineBorder(_ radius: CGFloat, color: Color? = nil) -> some View {
    overlay(
      RoundedRectangle(cornerRadius: radius).strokeBorder(color ?? Theme.Palette.hairline, lineWidth: 1))
  }

  func replyBubble() -> some View {
    padding(.horizontal, 12).padding(.vertical, 10)
      .background(
        Theme.Palette.bubbleAssistant,
        in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusReply, style: .continuous))
      .clipShape(RoundedRectangle(cornerRadius: Theme.Metrics.radiusReply, style: .continuous))
  }
}

private struct ReducedMotionAnimation<V: Equatable>: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let animation: Animation
  let value: V

  func body(content: Content) -> some View { content.animation(reduceMotion ? nil : animation, value: value) }
}

// MARK: - Button styles

struct PrimaryButtonStyle: ButtonStyle {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.isEnabled) private var isEnabled
  var compact = false

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(Theme.Typography.metaMedium).foregroundStyle(Theme.Palette.actionGlyph)
      .padding(.horizontal, compact ? 10 : 14).padding(.vertical, compact ? 5 : 7)
      .background(Theme.Palette.actionFill, in: RoundedRectangle(cornerRadius: 8))
      .opacity(configuration.isPressed ? 0.82 : (isEnabled ? 1 : 0.35))
      .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? 0.98 : 1))
      .animation(Theme.Motion.ease(Theme.Motion.press), value: configuration.isPressed)
  }
}

struct QuietChipStyle: ButtonStyle {
  var radius: CGFloat? = nil

  func makeBody(configuration: Configuration) -> some View {
    let shape = RoundedRectangle(cornerRadius: radius ?? 999)
    HoverButtonLabel { hovering in
      configuration.label.font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textSecondary).padding(.horizontal, 10).padding(.vertical, 5)
        .background(hovering ? Theme.Palette.surfaceRaised : Theme.Palette.surface, in: shape)
        .overlay(shape.strokeBorder(Theme.Palette.hairline, lineWidth: 1))
        .opacity(configuration.isPressed ? 0.8 : 1).contentShape(shape)
    }
  }
}

struct CircleGlyphButton: View {
  let symbol: String
  let label: String
  let action: () -> Void

  var body: some View {
    Button(action: action) { CircleGlyphLabel(symbol: symbol) }
    .buttonStyle(CircleGlyphStyle()).accessibilityLabel(label).help(label)
  }
}

struct CircleGlyphLabel: View {
  let symbol: String

  var body: some View {
    Image(systemName: symbol).font(.system(size: 12.5, weight: .medium))
      .foregroundStyle(Theme.Palette.textSecondary).frame(width: 28, height: 28).contentShape(Circle())
  }
}

struct FeatureGlyph: View {
  let symbol: String
  var color: AvatarColor = .teal
  var size: CGFloat = 28

  var body: some View {
    let tint = Theme.Palette.avatar(color)
    let plate = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
    Image(systemName: symbol)
      .symbolRenderingMode(.hierarchical).font(.system(size: size * 0.49, weight: .semibold))
      .foregroundStyle(Theme.Palette.byline(color)).frame(width: size, height: size)
      .background(
        LinearGradient(colors: [tint.opacity(0.18), Theme.Palette.avatarWash(color)],
          startPoint: .topLeading, endPoint: .bottomTrailing), in: plate)
      .overlay(plate.strokeBorder(tint.opacity(0.16), lineWidth: 1))
      .accessibilityHidden(true)
  }
}

extension ConversationArtifact.Kind {
  var symbol: String { self == .app ? "macwindow" : "doc.richtext.fill" }
  var iconColor: AvatarColor { self == .app ? .violet : .teal }
}

extension Attachment {
  func fileGlyph(size: CGFloat = 28) -> FeatureGlyph {
    if isImage { return FeatureGlyph(symbol: "photo.fill", color: .violet, size: size) }
    if mimeType.hasPrefix("audio/") { return FeatureGlyph(symbol: "waveform", color: .violet, size: size) }
    if mimeType.hasPrefix("video/") { return FeatureGlyph(symbol: "film.fill", color: .violet, size: size) }
    if mimeType == "application/pdf" {
      return FeatureGlyph(symbol: "doc.richtext.fill", color: .coral, size: size)
    }
    return FeatureGlyph(symbol: "doc.fill", color: .sky, size: size)
  }
}

struct CircleGlyphStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    HoverButtonLabel { hovering in
      configuration.label
        .background(hovering ? Theme.Palette.surface : .clear, in: Circle())
        .overlay(Circle().strokeBorder(hovering ? Theme.Palette.hairline : .clear))
        .opacity(configuration.isPressed ? 0.75 : 1)
    }
  }
}

private struct HoverButtonLabel<Label: View>: View {
  @State private var hovering = false
  @ViewBuilder let label: (Bool) -> Label

  var body: some View {
    label(hovering).onHover { hovering = $0 }
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovering)
  }
}

struct PressableButtonStyle: ButtonStyle {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var scale: CGFloat = 0.97

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? scale : 1))
      .opacity(configuration.isPressed ? 0.85 : 1)
      .animation(Theme.Motion.ease(Theme.Motion.press), value: configuration.isPressed)
  }
}

struct SearchField<Content: View>: View {
  var spacing: CGFloat = 8
  var iconFont = Theme.Typography.meta
  @ViewBuilder let content: () -> Content

  var body: some View {
    HStack(spacing: spacing) {
      Image(systemName: "magnifyingglass").font(iconFont)
        .foregroundStyle(Theme.Palette.textTertiary).accessibilityHidden(true)
      content()
    }.textFieldStyle(.plain)
  }
}

struct CloseCircleButton: View {
  var label = "关闭"
  let action: () -> Void

  var body: some View {
    CircleGlyphButton(symbol: "xmark", label: label, action: action).keyboardShortcut(.cancelAction)
      .background(Theme.Palette.surface, in: Circle())
      .overlay { Circle().strokeBorder(Theme.Palette.hairline).allowsHitTesting(false) }
  }
}

extension View {
  func popoverPlate(radius: CGFloat = 14, shadow: CGFloat = 16, lift: CGFloat = 10,
    fill: Color = Theme.Palette.surfaceRaised, rim: Color = Theme.Palette.composerRestingBorder
  ) -> some View {
    let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
    return background(fill, in: shape)
      .overlay(shape.strokeBorder(rim, lineWidth: 1))
      .clipShape(shape)
      .shadow(color: Theme.Palette.menuShadowAmbient, radius: shadow, y: lift)
      .shadow(color: Theme.Palette.menuShadowContact, radius: 2, y: 1)
  }
}
