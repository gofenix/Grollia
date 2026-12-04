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
    static let canvas = adaptive(light: 0xFFFFFF, dark: 0x121212)
    /// The roster's own plane, one step away from the canvas.
    static let sidebar = adaptive(light: 0xF5F5F5, dark: 0x0E0E0E)
    /// Code, quotes, trace groups, cards: anything that reads as an inset block.
    static let surface = adaptive(light: 0xF5F5F5, dark: 0x191919)
    /// The composer and anything that sits above the surface.
    static let surfaceRaised = adaptive(light: 0xFCFCFC, dark: 0x1F1F1F)
    /// Inline code, from Grok Bot's sand ink (`#1c1c1c` / `#f5f5f5`) at the
    /// alphas in its theme table: text/secondary is 68% light and 66% dark,
    /// and the mark behind it (bg/quaternary, the same mix as a code plate)
    /// is 4% light and 2% dark. The alpha stays in the colour so it composites
    /// over the reply, the way the stylesheet does.
    static let inlineCodeText = adaptive(
      light: NSColor(srgbRed: 0x1c / 255, green: 0x1c / 255, blue: 0x1c / 255, alpha: 0.68),
      dark: NSColor(srgbRed: 0xf5 / 255, green: 0xf5 / 255, blue: 0xf5 / 255, alpha: 0.66))
    static let inlineCodeFill = adaptive(
      light: NSColor(srgbRed: 0x1c / 255, green: 0x1c / 255, blue: 0x1c / 255, alpha: 0.04),
      dark: NSColor(srgbRed: 0xf5 / 255, green: 0xf5 / 255, blue: 0xf5 / 255, alpha: 0.02))
    /// Roster selection: one quiet step off the sidebar plane, so the row reads
    /// as picked without turning into a plate. Every row sets its own text
    /// colour, which is what lets the fill stay pale.
    static let selection = adaptive(light: 0xE2E2E2, dark: 0x222222)
    /// The window's accent: achromatic, so no system blue leaks into focus
    /// rings, menu highlights or pickers. Kept darker than `selection` because
    /// an accent also has to be visible as a 1 pt ring.
    static let accent = adaptive(light: 0x5A6067, dark: 0x9AA1A9)
    /// A row's fill under the pointer, before it is selected.
    static let rowHover = adaptive(light: 0x000000, dark: 0xFFFFFF).opacity(0.05)
    /// Grok Bot menu selection (`#ECEBE8` light). A real wash plate, not a 6% tint.
    static let menuSelection = adaptive(light: 0xECEBE8, dark: 0x2A2A2A)
    /// Elevated menu / popover shadow — ambient then contact, matching Grok's
    /// `--grok-elevation-menu` more than the composer's short lift.
    static let menuShadowAmbient = adaptive(
      light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.10),
      dark: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.42))
    static let menuShadowContact = adaptive(
      light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.06),
      dark: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.28))
    /// The reader's own message. Near-black on light; on the near-black floor it
    /// steps *up* instead, because a darker bubble there would disappear into
    /// the canvas. Text on it is always near-white, so both values stay dark
    /// enough for that to hold (9.8:1 dark, 16.9:1 light).
    static let bubbleUser = adaptive(light: 0x1C1E22, dark: 0x2F343B)
    /// A reply. Grok Bot's `fill/bubble-agent` is the same ink at 6% in light
    /// and 4% in dark, with no border. Opaque greys read as a panel; this is
    /// the wash the transcript actually paints.
    static let bubbleAssistant = adaptive(
      light: NSColor(srgbRed: 0x1c / 255, green: 0x1c / 255, blue: 0x1c / 255, alpha: 0.06),
      dark: NSColor(srgbRed: 0xf5 / 255, green: 0xf5 / 255, blue: 0xf5 / 255, alpha: 0.04))
    /// The composer's own plane: a crisp raised sheet in light mode, one quiet
    /// step above the canvas in dark mode.
    static let composer = adaptive(light: 0xFCFCFC, dark: 0x1F1F1F)
    /// Short soft lift, closer to Grok's `shadow-control` than a floating card.
    static let composerShadow = adaptive(
      light: NSColor(srgbRed: 0x1c / 255, green: 0x1c / 255, blue: 0x1c / 255, alpha: 0.12),
      dark: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.36))
    /// Hairline specular on the top edge of the composer sheet.
    static let composerSpecular = adaptive(
      light: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.56),
      dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08))
    /// Resting composer rim: quieter than a full hairline so the sheet reads as
    /// raised fill, not a sketched outline.
    static let composerRestingBorder = adaptive(
      light: NSColor(srgbRed: 0x1c / 255, green: 0x1c / 255, blue: 0x1c / 255, alpha: 0.06),
      dark: NSColor(srgbRed: 0xf5 / 255, green: 0xf5 / 255, blue: 0xf5 / 255, alpha: 0.08))
    static let onBubble = Color(red: 0.97, green: 0.97, blue: 0.98)

    /// 1 pt separators and resting borders.
    static let hairline = adaptive(
      light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.08),
      dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08))
    /// Frames and focus: the line that has to be seen.
    static let hairlineStrong = adaptive(
      light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14),
      dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14))

    static let textPrimary = adaptive(light: 0x1C1C1C, dark: 0xF5F5F5)
    static let textSecondary = adaptive(
      light: NSColor(srgbRed: 0x1c / 255, green: 0x1c / 255, blue: 0x1c / 255, alpha: 0.68),
      dark: NSColor(srgbRed: 0xf5 / 255, green: 0xf5 / 255, blue: 0xf5 / 255, alpha: 0.66))
    static let textTertiary = adaptive(light: 0x707070, dark: 0x858585)

    static let link = adaptive(light: 0x1D6FD0, dark: 0x4C9EFF)
    /// The unread mark on a roster row. Grok Bot's blue dot: the one bit of
    /// colour in the roster, so "something new is waiting" is legible at a
    /// glance without reading every preview line.
    static let unread = adaptive(light: 0x1D6FD0, dark: 0x4C9EFF)
    static let danger = adaptive(light: 0xC8352F, dark: 0xFF6B6B)
    static let warning = adaptive(light: 0x965A00, dark: 0xE3B341)

    /// The primary action reads as an inversion of the page, not as a colour.
    static let actionFill = textPrimary
    static let actionGlyph = canvas

    /// The reader's own message. Uses ink fills (`AvatarColor.bubbleRGB`) aligned
    /// with Grok Bot's `fill-*-bubble-user`, not the brighter avatar pigments.
    /// Only enough black is mixed in for near-white text to clear 4.5:1.
    static func readerBubble(_ color: AvatarColor?) -> Color {
      let base: NSColor
      if let color {
        let rgb = color.bubbleRGB
        base = NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
      } else {
        base = NSColor(srgbRed: 0xd2 / 255, green: 0x55 / 255, blue: 0x0a / 255, alpha: 1)
      }
      let fraction = whiteTextBlend(for: base)
      let fill = fraction > 0 ? (base.blended(withFraction: fraction, of: .black) ?? base) : base
      return Color(nsColor: fill)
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
    /// The air between wrapped lines of a reply. Grok transcript is 15/24.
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
    static let mono = Font.system(size: 12.5, design: .monospaced)
    static let monoSmall = Font.system(size: 11.5, design: .monospaced)
    /// Fenced code in Grok Bot is 13 px. Inline code is 0.93 em of the 15 px body.
    static let codeSize: CGFloat = 13
    static let inlineCodeSize: CGFloat = bodySize * 0.93
    static let code = Font.system(size: codeSize, design: .monospaced)
  }

  enum Metrics {
    static let gutter: CGFloat = 16
    static let readingWidth: CGFloat = 1000
    static let composerWidth: CGFloat = 1000
    static let bubbleMax: CGFloat = 620
    /// A reply stops with the words. Grok Bot caps the turn near 640 pt.
    static let replyMax: CGFloat = 640
    static let structuredReplyMax: CGFloat = 780
    /// A reply's mark, sized to sit beside a 12.5 pt byline without crowding it.
    static let avatar: CGFloat = 26
    static let rosterAvatar: CGFloat = 34
    /// The roster collapsed to marks only, for a small window. Measured from
    /// Grok Bot's compact rail: 84 pt wide, a 40 pt mark, controls 34 pt apart.
    static let rosterCompactWidth: CGFloat = 84
    static let rosterCompactAvatar: CGFloat = 40
    /// One row per control at the foot of the rail, 34 pt apart as in Grok Bot.
    static let rosterCompactControlPitch: CGFloat = 34
    /// Grok Bot's rail sets its marks about 58 pt apart. A 40 pt mark with this
    /// padding measures 58 pt per row in the running app.
    static let rosterCompactRowPadding: CGFloat = 5

    /// The list row inset the roster uses. The row's own background has to pad
    /// back out by this much to cover the list's highlight.
    static let rosterInset: CGFloat = 8

    static let radiusChip: CGFloat = 6
    static let radiusRow: CGFloat = 9
    static let radiusBlock: CGFloat = 10
    static let radiusCard: CGFloat = 12
    /// A one-line user turn in Grok Bot is a pill. 22 pt keeps a short line
    /// rounded and a longer one from turning into a square card.
    static let radiusBubble: CGFloat = 22
    /// Grok Bot's transcript turn is 14 px. Inline code is 4 px, a fence is 8 px.
    static let radiusReply: CGFloat = 14
    static let radiusInlineCode: CGFloat = 4
    static let radiusCode: CGFloat = 8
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

    /// Grok Bot: show the hover tray after `hoverIntent`, then fade for `hoverReveal`.
    static let hoverIntent: Double = 0.10
    static let hoverReveal: Double = 0.10
    /// After-collapse and activity stage: 120 ms, cubic-bezier(.23, 1, .32, 1).
    static let collapse: Double = 0.12
    /// Composer first appearance: 160 ms ease-out, scale `composerScale` to 1.
    static let composerIn: Double = 0.16
    static let composerScale: CGFloat = 0.96
    /// Live dot: opacity .35 to 1 and back in one 1.6 s ease-in-out cycle.
    static let dot: Double = 1.6

    /// Transient controls fade without shifting the transcript.
    static let pill = Animation.easeOut(duration: 0.12)

    static func ease(_ duration: Double) -> Animation { .easeOut(duration: duration) }

    static func settle(_ duration: Double) -> Animation {
      .timingCurve(0.23, 1, 0.32, 1, duration: duration)
    }

    /// Tool-trace height. Open is 240 ms, close is 300 ms, cubic-bezier(0.2, 0, 0, 1).
    static let traceOpen: Double = 0.24
    static let traceClose: Double = 0.30

    static func trace(opening: Bool) -> Animation {
      .timingCurve(0.2, 0, 0, 1, duration: opening ? traceOpen : traceClose)
    }

    /// Sidebar conversation rows: 120 ms opacity, the measured linear() sample.
    static let rosterFadeDuration: Double = 0.12
    static var rosterFade: Animation {
      Animation(RosterSampleAnimation(duration: rosterFadeDuration))
    }
  }
}

/// CSS `linear(0, .01588 2%, .05618 4%, .11201 6%, .1768 8%, .2458 10%, .31562 12%, .38392 14%, .44914 16%, .51029 18%, .56683 20%, .61852 22%, .66534 24%, .70743 26%, .74501 28%, .77838 30%, .80788 32%, .83383 34%, .85658 36%, .87645 38%, .89376 40%, .92183 44%, .94282 48%, .95838 52%, .96984 56%, .97823 60%, .98435 64%, .98878 68%, .99198 72%, .99594 80%, .99829 90%, 1 100%)`.
private struct RosterSampleAnimation: CustomAnimation {
  var duration: TimeInterval

  private static let stops: [(Double, Double)] = [
    (0.00, 0),
    (0.02, 0.01588),
    (0.04, 0.05618),
    (0.06, 0.11201),
    (0.08, 0.1768),
    (0.10, 0.2458),
    (0.12, 0.31562),
    (0.14, 0.38392),
    (0.16, 0.44914),
    (0.18, 0.51029),
    (0.20, 0.56683),
    (0.22, 0.61852),
    (0.24, 0.66534),
    (0.26, 0.70743),
    (0.28, 0.74501),
    (0.30, 0.77838),
    (0.32, 0.80788),
    (0.34, 0.83383),
    (0.36, 0.85658),
    (0.38, 0.87645),
    (0.40, 0.89376),
    (0.44, 0.92183),
    (0.48, 0.94282),
    (0.52, 0.95838),
    (0.56, 0.96984),
    (0.60, 0.97823),
    (0.64, 0.98435),
    (0.68, 0.98878),
    (0.72, 0.99198),
    (0.80, 0.99594),
    (0.90, 0.99829),
    (1.00, 1),
  ]

  func animate<V: VectorArithmetic>(
    value: V, time: TimeInterval, context: inout AnimationContext<V>
  ) -> V? {
    guard time < duration else { return nil }
    return value.scaled(by: Self.progress(time / duration))
  }

  private static func progress(_ time: Double) -> Double {
    let time = min(max(time, 0), 1)
    let stops = Self.stops
    if time <= stops[0].0 { return stops[0].1 }
    for index in 1..<stops.count {
      let (end, endValue) = stops[index]
      if time <= end {
        let (start, startValue) = stops[index - 1]
        let span = end - start
        if span <= 0 { return endValue }
        return startValue + (endValue - startValue) * ((time - start) / span)
      }
    }
    return 1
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

  /// A reply's plate: Grok Bot's turn is 12×10 padding, a 14 px corner, and the
  /// agent wash. No border and no shadow.
  func replyBubble() -> some View {
    padding(.horizontal, 12).padding(.vertical, 10)
      .background(
        Theme.Palette.bubbleAssistant,
        in: RoundedRectangle(cornerRadius: Theme.Metrics.radiusReply, style: .continuous))
      // Keep any AppKit overdraw (inline-code plates, last-line glyphs) inside
      // the grey plate instead of painting onto the canvas.
      .clipShape(
        RoundedRectangle(cornerRadius: Theme.Metrics.radiusReply, style: .continuous))
  }
}

private struct ReducedMotionAnimation<V: Equatable>: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let animation: Animation
  let value: V

  func body(content: Content) -> some View {
    content.animation(reduceMotion ? nil : animation, value: value)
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
    @Environment(\.isEnabled) private var isEnabled
    let configuration: Configuration
    let compact: Bool

    var body: some View {
      configuration.label
        .font(Theme.Typography.metaMedium)
        .foregroundStyle(Theme.Palette.actionGlyph)
        .padding(.horizontal, compact ? 10 : 14)
        .padding(.vertical, compact ? 5 : 7)
        .background(Theme.Palette.actionFill, in: RoundedRectangle(cornerRadius: 8))
        .opacity(configuration.isPressed ? 0.82 : (isEnabled ? 1 : 0.35))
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
