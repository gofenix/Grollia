import AppKit
import IoriCore
import SwiftUI

/// One place for colour, type, spacing and motion.
///
/// Views ask for a role (`Theme.Palette.canvas`), never a literal, so the light
/// and dark appearances stay in step and a later change lands everywhere at once.
/// Every colour resolves through `NSColor`'s appearance provider rather than a
/// `colorScheme` branch, which keeps SwiftUI from re-laying out on an appearance
/// switch and lets sheets and menus inherit the same values.
enum Theme {
  enum Palette {
    /// The conversation surface and the window floor.
    static let canvas = adaptive(light: 0xFAFAFA, dark: 0x0A0A0B)
    /// The roster's own plane, one step away from the canvas.
    static let sidebar = adaptive(light: 0xF5F5F7, dark: 0x0C0D10)
    /// Code, quotes, trace groups, cards: anything that reads as an inset block.
    static let surface = adaptive(light: 0xF1F2F4, dark: 0x131417)
    /// The composer and anything that sits above the surface.
    static let surfaceRaised = adaptive(light: 0xFFFFFF, dark: 0x191C20)
    /// Roster selection: one quiet step off the sidebar plane, so the row reads
    /// as picked without turning into a plate. Every row sets its own text
    /// colour, which is what lets the fill stay pale.
    static let selection = adaptive(light: 0xE5E7EB, dark: 0x24272C)
    /// The window's accent: achromatic, so no system blue leaks into focus
    /// rings, menu highlights or pickers. Kept darker than `selection` because
    /// an accent also has to be visible as a 1 pt ring.
    static let accent = adaptive(light: 0x5A6067, dark: 0x9AA1A9)
    /// A row's fill under the pointer, before it is selected.
    static let rowHover = adaptive(light: 0x000000, dark: 0xFFFFFF).opacity(0.05)
    /// The reader's own message. Near-black on light; on the near-black floor it
    /// steps *up* instead, because a darker bubble there would disappear into
    /// the canvas. Text on it is always near-white, so both values stay dark
    /// enough for that to hold (9.8:1 dark, 16.9:1 light).
    static let bubbleUser = adaptive(light: 0x1C1E22, dark: 0x2F343B)
    /// A reply: one clear step above the canvas, no border and no shadow. The
    /// fill alone separates it from the page, so the step has to be wide enough
    /// to see on a near-black floor — a 12-level difference vanished there.
    static let bubbleAssistant = adaptive(light: 0xEDEEF1, dark: 0x1F2226)
    /// The composer's own plane: a crisp raised sheet in light mode, one quiet
    /// step above the canvas in dark mode.
    static let composer = adaptive(light: 0xFFFFFF, dark: 0x15171A)
    static let composerShadow = adaptive(
      light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.045),
      dark: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.28))
    static let onBubble = Color(red: 0.97, green: 0.97, blue: 0.98)

    /// 1 pt separators and resting borders.
    static let hairline = adaptive(
      light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.08),
      dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08))
    /// Frames and focus: the line that has to be seen.
    static let hairlineStrong = adaptive(
      light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14),
      dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14))

    static let textPrimary = adaptive(light: 0x0D0E10, dark: 0xF2F3F5)
    static let textSecondary = adaptive(light: 0x55595F, dark: 0x9BA0A6)
    static let textTertiary = adaptive(light: 0x6F747A, dark: 0x7A7F85)

    static let link = adaptive(light: 0x1D6FD0, dark: 0x4C9EFF)
    static let danger = adaptive(light: 0xC8352F, dark: 0xFF6B6B)
    static let warning = adaptive(light: 0x965A00, dark: 0xE3B341)

    /// The primary action reads as an inversion of the page, not as a colour.
    static let actionFill = textPrimary
    static let actionGlyph = canvas

    /// The reader's own message: neutral graphite by default, or subtly tinted
    /// toward their chosen hue while keeping near-white text comfortably readable.
    static func readerBubble(_ color: AvatarColor?) -> Color {
      guard let color else { return bubbleUser }
      let rgb = color.rgb
      let base = NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
      let charcoal = NSColor(srgbRed: 0.14, green: 0.15, blue: 0.18, alpha: 1)
      let toned = base.blended(withFraction: 0.28, of: charcoal) ?? base
      // The minimum blend that puts white text at 4.5:1, measured per hue rather
      // than guessed once for all twelve.
      let lightFraction = whiteTextBlend(for: toned)
      return adaptive(
        light: toned.blended(withFraction: lightFraction, of: .black) ?? toned,
        dark: toned.blended(withFraction: 0.48, of: .black) ?? toned)
    }

    /// How much black a colour needs before near-white text on it reaches 4.5:1.
    private static func whiteTextBlend(for base: NSColor) -> CGFloat {
      let white = 0.95
      for step in 0...100 {
        let fraction = CGFloat(step) / 100
        guard let candidate = base.blended(withFraction: fraction, of: .black),
          let srgb = candidate.usingColorSpace(.sRGB)
        else { continue }
        if contrast(srgb, white) >= 4.5 { return fraction }
      }
      return 1
    }

    /// WCAG relative-luminance contrast between a colour and a grey level.
    ///
    /// The components are read in sRGB: a colour resolved through a dynamic
    /// provider can arrive in another space, where `redComponent` is not the
    /// sRGB channel and the ratio would be wrong.
    private static func contrast(_ color: NSColor, _ grey: Double) -> Double {
      guard let srgb = color.usingColorSpace(.sRGB) else { return 0 }
      func channel(_ value: Double) -> Double {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
      }
      let luminance =
        0.2126 * channel(srgb.redComponent) + 0.7152 * channel(srgb.greenComponent)
        + 0.0722 * channel(srgb.blueComponent)
      let white = channel(grey)
      return (white + 0.05) / (luminance + 0.05)
    }

    /// A sender's name in colour: the same palette, pushed further than the
    /// avatar so 12.5 pt text clears 4.5:1 on both floors (worst case 5.3:1 light,
    /// 6.8:1 dark).
    static func byline(_ color: AvatarColor) -> Color {
      let rgb = color.rgb
      let base = NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
      return adaptive(
        light: base.blended(withFraction: 0.35, of: .black) ?? base,
        dark: base.blended(withFraction: 0.35, of: .white) ?? base)
    }

    /// A bot's mark, nudged so the same palette works on either floor: softly
    /// muted on the light canvas, lifted on the near-black one.
    static func avatar(_ color: AvatarColor) -> Color {
      let rgb = color.rgb
      let base = NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
      let slate = NSColor(srgbRed: 0.22, green: 0.24, blue: 0.28, alpha: 1)
      return adaptive(
        light: base.blended(withFraction: 0.14, of: slate) ?? base,
        dark: base.blended(withFraction: 0.24, of: .white) ?? base)
    }

    /// The wash behind an avatar glyph, quiet enough to read as a mark, not a chip.
    static func avatarWash(_ color: AvatarColor) -> Color {
      avatar(color).opacity(0.12)
    }
  }

  enum Typography {
    /// The reading size. Larger than a form's body text because a reply is read,
    /// not scanned, and 15 pt is where a 700 pt column stops feeling cramped.
    static let bodySize: CGFloat = 15
    /// The air between wrapped lines of a reply.
    static let bodyLineSpacing: CGFloat = 7

    static let h1 = Font.system(size: 20, weight: .semibold)
    static let h2 = Font.system(size: 16, weight: .semibold)
    static let h3 = Font.system(size: 14.5, weight: .semibold)
    static let headerTitle = Font.system(size: 13.5, weight: .semibold)
    static let body = Font.system(size: bodySize)
    static let byline = Font.system(size: 12.5, weight: .medium)
    static let meta = Font.system(size: 11.5)
    static let metaMedium = Font.system(size: 11.5, weight: .medium)
    static let micro = Font.system(size: 10.5, weight: .medium)
    static let mono = Font.system(size: 12.5, design: .monospaced)
    static let monoSmall = Font.system(size: 11.5, design: .monospaced)
  }

  enum Metrics {
    static let gutter: CGFloat = 32
    static let readingWidth: CGFloat = 740
    static let composerWidth: CGFloat = 760
    static let bubbleMax: CGFloat = 540
    /// A reply's plate stops short of the reading column. A wall-to-wall grey
    /// slab behind one answer reads as a panel, not as a message; the words keep
    /// the full column, only the fill is narrower.
    static let replyBubbleMax: CGFloat = 530
    /// A reply's mark, sized to sit beside a 12.5 pt byline without crowding it.
    static let avatar: CGFloat = 26

    /// The list row inset the roster uses. The row's own background has to pad
    /// back out by this much to cover the list's highlight.
    static let rosterInset: CGFloat = 8

    static let radiusChip: CGFloat = 6
    static let radiusRow: CGFloat = 9
    static let radiusBlock: CGFloat = 10
    static let radiusCard: CGFloat = 12
    static let radiusBubble: CGFloat = 16
    static let radiusComposer: CGFloat = 20

    /// Between turns and between consecutive messages from the same speaker.
    static let turnSpacing: CGFloat = 24
    static let sameSenderSpacing: CGFloat = 6
    static let consecutiveReplySpacing: CGFloat = 12
    static let bubbleSpacing: CGFloat = 14
  }

  enum Motion {
    static let quick: Double = 0.12
    static let standard: Double = 0.18
    static let emphasis: Double = 0.22
    static let press: Double = 0.08

    /// A message arriving, a pill appearing.
    static let snappy = Animation.spring(response: 0.28, dampingFraction: 0.86)
    static let pill = Animation.spring(response: 0.24, dampingFraction: 0.9)

    static func ease(_ duration: Double) -> Animation { .easeOut(duration: duration) }
  }
}

// MARK: - Appearance-aware colours

/// One colour with a value per appearance.
///
/// The provider is asked again whenever the effective appearance changes, so a
/// window that flips from light to dark repaints without a view rebuild.
private func adaptive(light: UInt32, dark: UInt32) -> Color {
  adaptive(light: NSColor(srgb: light), dark: NSColor(srgb: dark))
}

private func adaptive(light: NSColor, dark: NSColor) -> Color {
  Color(
    nsColor: NSColor(name: nil) { appearance in
      let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
      return isDark ? dark : light
    })
}

extension NSColor {
  fileprivate convenience init(srgb hex: UInt32) {
    self.init(
      srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
      green: CGFloat((hex >> 8) & 0xFF) / 255,
      blue: CGFloat(hex & 0xFF) / 255,
      alpha: 1)
  }
}

// MARK: - Small shared pieces

/// A roster row's fill: nothing at rest, one quiet step under the pointer.
///
/// Selection is drawn by `RosterSelectionPlate` in the row's background instead,
/// because a sidebar list's own highlight is the system accent and cannot be
/// recoloured.
extension View {
  /// The roster's selection plate, painted over the list's own highlight.
  ///
  /// A sidebar `List` draws its selected-row highlight *above* whatever
  /// `listRowBackground` returns and *below* the row's content, using the system
  /// accent — blue — and turning the row's default label white. Neither `.tint`
  /// nor a row background can change that, so the plate is painted on the
  /// content itself, opaque, and covers the accent instead of sitting under it.
  ///
  /// This is the row's *only* background: hover and selection are one shape with
  /// one fill. Drawing them as two overlapping plates left a visible seam where
  /// the hover ring and the selection plate disagreed about their inset.
  func rosterRow(selected: Bool) -> some View {
    modifier(RosterRowStyle(selected: selected))
  }
}

private struct RosterRowStyle: ViewModifier {
  let selected: Bool
  @State private var hovering = false

  func body(content: Content) -> some View {
    content
      .background {
        ZStack {
          // The system paints its own selection behind this, as a rounded plate
          // the full width of the cell. Covering it needs the same rounded shape
          // at the same size — a plain rectangle leaves the corners showing as a
          // dark rim around the plate, which reads as a shadow.
          RoundedRectangle(cornerRadius: Theme.Metrics.radiusRow)
            .fill(Theme.Palette.sidebar)
            .padding(-Theme.Metrics.rosterInset)
          // The plate runs out to the cell edge, past the inset the content
          // carries, so the fill surrounds the text with air instead of starting
          // where the text starts.
          RoundedRectangle(cornerRadius: Theme.Metrics.radiusRow)
            .fill(fill)
            .padding(.horizontal, -6)
            .padding(.vertical, -1)
        }
      }
      .onHover { hovering = $0 }
      .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: fill)
  }

  /// Selection wins over hover, so the pointer moving across a selected row
  /// does not lighten it.
  private var fill: Color {
    selected ? Theme.Palette.selection : (hovering ? Theme.Palette.rowHover : .clear)
  }
}

/// A 1 pt rule in the hairline colour.
struct Hairline: View {
  var vertical = false

  var body: some View {
    Rectangle()
      .fill(Theme.Palette.hairline)
      .frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
  }
}

extension View {
  /// Animates only when the reader has not asked for reduced motion, and drops
  /// to an instant change when they have.
  func gAnimation<V: Equatable>(_ animation: Animation, value: V) -> some View {
    modifier(ReducedMotionAnimation(animation: animation, value: value))
  }

  /// A block that reads as inset: surface fill and a hairline frame.
  /// A radius past half the height clamps to a capsule, so `.capsuleRadius`
  /// gives a pill from the same call.
  func gSurface(_ radius: CGFloat) -> some View {
    background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: min(radius, 999)))
  }

  func gHairlineBorder(_ radius: CGFloat, color: Color? = nil) -> some View {
    overlay(
      RoundedRectangle(cornerRadius: radius).strokeBorder(
        color ?? Theme.Palette.hairline, lineWidth: 1))
  }

  /// A reply's plate: fill only, no border and no shadow, so the words sit on a
  /// slightly raised surface and the separation comes from the fill alone.
  ///
  /// The bubble is what makes a transcript read as a conversation rather than a
  /// document. It hugs its content, so a one-line answer is a small bubble and a
  /// long one grows to the reading column instead of to the window.
  func replyBubble() -> some View {
    padding(.horizontal, 16).padding(.vertical, 12)
      .background(
        Theme.Palette.bubbleAssistant,
        in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusBubble))
  }
}

/// The small rise a new message makes as it lands.
///
/// Only fresh content animates: a message older than `window` appears in place,
/// so scrolling back through a long conversation never replays the entrance.
struct EntranceMotion: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var entered = false
  let active: Bool
  let rise: CGFloat
  let scale: CGFloat

  func body(content: Content) -> some View {
    content
      .opacity(entered || !active ? 1 : 0)
      .offset(y: reduceMotion || entered || !active ? 0 : rise)
      .scaleEffect(reduceMotion || entered || !active ? 1 : scale, anchor: .bottom)
      .onAppear {
        guard active, !entered else { return }
        withAnimation(Theme.Motion.snappy) { entered = true }
      }
  }
}

extension View {
  /// - Parameters:
  ///   - active: false leaves the content fully shown and unanimated.
  ///   - rise: how far it travels, in points.
  func gEntrance(active: Bool, rise: CGFloat = 6, scale: CGFloat = 0.99) -> some View {
    modifier(EntranceMotion(active: active, rise: rise, scale: scale))
  }
}

private struct ReducedMotionAnimation<V: Equatable>: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let animation: Animation
  let value: V

  func body(content: Content) -> some View {
    content.animation(reduceMotion ? .easeOut(duration: 0.01) : animation, value: value)
  }
}

// MARK: - Button styles

/// The page inverted: a near-black plate in light mode, a near-white one in dark.
struct PrimaryButtonStyle: ButtonStyle {
  var compact = false

  func makeBody(configuration: Configuration) -> some View {
    PlateLabel(configuration: configuration, compact: compact)
  }

  private struct PlateLabel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let configuration: Configuration
    let compact: Bool

    var body: some View {
      configuration.label
        .font(Theme.Typography.metaMedium)
        .foregroundStyle(Theme.Palette.actionGlyph)
        .padding(.horizontal, compact ? 10 : 14)
        .padding(.vertical, compact ? 5 : 7)
        .background(Theme.Palette.actionFill, in: RoundedRectangle(cornerRadius: 8))
        .opacity(configuration.isPressed ? 0.82 : 1)
        .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? 0.98 : 1))
        .animation(Theme.Motion.ease(Theme.Motion.press), value: configuration.isPressed)
    }
  }
}

/// A quiet chip: surface fill, hairline frame, one step brighter under the pointer.
struct QuietChipStyle: ButtonStyle {
  var radius: CGFloat? = nil

  func makeBody(configuration: Configuration) -> some View {
    ChipLabel(configuration: configuration, radius: radius)
  }

  private struct ChipLabel: View {
    @State private var hovering = false
    let configuration: Configuration
    let radius: CGFloat?

    var body: some View {
      configuration.label
        .font(Theme.Typography.meta)
        .foregroundStyle(Theme.Palette.textSecondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
          hovering ? Theme.Palette.surfaceRaised : Theme.Palette.surface,
          in: shape
        )
        .overlay(shape.strokeBorder(Theme.Palette.hairline, lineWidth: 1))
        .opacity(configuration.isPressed ? 0.8 : 1)
        .contentShape(shape)
        .onHover { hovering = $0 }
        .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovering)
    }

    /// A rounded rectangle clamps its radius to half the shorter side, so this
    /// finite value is the same shape as a capsule without a second type.
    private var shape: RoundedRectangle {
      RoundedRectangle(cornerRadius: radius ?? 999)
    }
  }
}

/// A round icon control that only shows its plate under the pointer.
///
/// The roster's top row uses two of these instead of a permanent search field:
/// a control that is idle most of the time should not own a strip of the window.
struct CircleGlyphButton: View {
  let symbol: String
  let label: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      CircleGlyphLabel(symbol: symbol)
    }
    .buttonStyle(CircleGlyphStyle())
    .accessibilityLabel(label)
    .help(label)
  }
}

/// The same plate, for a label that has to live inside a `Menu`.
struct CircleGlyphLabel: View {
  let symbol: String

  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: 12.5, weight: .medium))
      .foregroundStyle(Theme.Palette.textSecondary)
      .frame(width: 28, height: 28)
      .contentShape(Circle())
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
      .symbolRenderingMode(.hierarchical)
      .font(.system(size: size * 0.49, weight: .semibold))
      .foregroundStyle(Theme.Palette.byline(color))
      .frame(width: size, height: size)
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
    CircleGlyphPress(configuration: configuration)
  }

  private struct CircleGlyphPress: View {
    @State private var hovering = false
    let configuration: Configuration

    var body: some View {
      configuration.label
        .background(
          hovering ? Theme.Palette.surface : .clear, in: Circle()
        )
        .overlay(
          Circle().strokeBorder(hovering ? Theme.Palette.hairline : .clear, lineWidth: 1)
        )
        .opacity(configuration.isPressed ? 0.75 : 1)
        .onHover { hovering = $0 }
        .gAnimation(Theme.Motion.ease(Theme.Motion.quick), value: hovering)
    }
  }
}

/// Press feedback for controls that draw themselves.
struct PressableButtonStyle: ButtonStyle {
  var scale: CGFloat = 0.97

  func makeBody(configuration: Configuration) -> some View {
    PressLabel(configuration: configuration, scale: scale)
  }

  private struct PressLabel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let configuration: Configuration
    let scale: CGFloat

    var body: some View {
      configuration.label
        .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? scale : 1))
        .opacity(configuration.isPressed ? 0.85 : 1)
        .animation(Theme.Motion.ease(Theme.Motion.press), value: configuration.isPressed)
    }
  }
}
