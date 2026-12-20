import AppKit
import LokiCore
import SwiftUI

struct AvatarView: View {
  let style: AvatarStyle
  var size: CGFloat = 28
  @Environment(\.colorScheme) private var appearance
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    let mark = style.shape.characterChoice
    let plate = RoundedRectangle(cornerRadius: size * 0.32, style: .continuous)
    let rim = style.color == .black && appearance == .dark ? AvatarPlate.graphiteRim : AvatarPlate.specularRim
    ZStack {
      plate.fill(AvatarPlate.fill(style.color, appearance: appearance))
      CharacterSilhouette(shape: mark)
        .fill(Color.white).frame(width: size * 0.56, height: size * 0.56)
        .shadow(color: .black.opacity(0.14), radius: size * 0.06, y: size * 0.03)
    }
    .frame(width: size, height: size)
    .overlay(plate.strokeBorder(rim, lineWidth: Theme.Metrics.hairlineWidth(at: displayScale)))
    .accessibilityHidden(true)
  }
}

private enum AvatarPlate {
  static let specularRim = vertical([.white.opacity(0.22), .black.opacity(0.10)])
  static let graphiteRim = vertical([.white.opacity(0.18), .white.opacity(0.18)])
  private static let graphite = vertical([Color(nsColor: NSColor(srgb: 0x2B2C2F)),
    Color(nsColor: NSColor(srgb: 0x1E1F22))])
  private static let colors = Dictionary(uniqueKeysWithValues: AvatarColor.allCases.map { color in
    let base = NSColor(color)
    let top = base.blended(withFraction: 0.08, of: .white) ?? base
    let bottom = base.blended(withFraction: 0.06, of: .black) ?? base
    return (color, vertical([Color(nsColor: top), Color(nsColor: base), Color(nsColor: bottom)]))
  })

  static func fill(_ color: AvatarColor, appearance: ColorScheme) -> LinearGradient {
    if color == .black && appearance == .dark { return graphite }
    return colors[color] ?? graphite
  }

  private static func vertical(_ colors: [Color]) -> LinearGradient {
    LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
  }
}

private func characterTransform(in rect: CGRect) -> CGAffineTransform {
  let scale = min(rect.width, rect.height) / 100
  return CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
    tx: rect.midX - 50 * scale, ty: rect.midY - 50 * scale)
}

private struct CharacterSilhouette: Shape {
  var shape: AvatarShape

  func path(in rect: CGRect) -> Path {
    var path = Path()
    func move(_ x: CGFloat, _ y: CGFloat) { path.move(to: CGPoint(x: x, y: y)) }
    func line(_ x: CGFloat, _ y: CGFloat) { path.addLine(to: CGPoint(x: x, y: y)) }
    func curve(_ x: CGFloat, _ y: CGFloat, _ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) {
      path.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: a, y: b), control2: CGPoint(x: c, y: d))
    }
    func quad(_ x: CGFloat, _ y: CGFloat, _ a: CGFloat, _ b: CGFloat) {
      path.addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: a, y: b))
    }
    switch shape {
    case .blob, .circle:
      move(8, 61); curve(23, 26, 4, 47, 12, 36); curve(57, 11, 35, 14, 43, 9)
      curve(87, 33, 73, 12, 82, 22); curve(89, 73, 96, 50, 98, 61)
      curve(52, 92, 81, 87, 67, 94); curve(8, 61, 31, 91, 13, 84)
    case .cloud:
      move(26, 78); curve(7, 58, 15, 78, 7, 70); curve(25, 36, 7, 47, 15, 39)
      curve(46, 18, 27, 25, 35, 18); curve(69, 34, 58, 18, 66, 24)
      curve(92, 54, 81, 32, 92, 42); curve(72, 80, 94, 67, 84, 80)
      curve(26, 78, 57, 83, 38, 81)
    case .square:
      path.addRoundedRect(in: CGRect(x: 12, y: 13, width: 76, height: 76), cornerSize: CGSize(width: 19, height: 19))
    case .sparkle, .diamond, .bolt:
      move(46, 14); quad(54, 14, 50, 5); quad(63, 36, 58, 29); quad(86, 46, 70, 43)
      quad(86, 54, 95, 50); quad(64, 64, 70, 59); quad(54, 88, 59, 72)
      quad(46, 88, 50, 97); quad(36, 64, 42, 73); quad(13, 54, 29, 59)
      quad(13, 46, 5, 50); quad(37, 36, 30, 42); quad(46, 14, 43, 29)
    case .clover:
      move(50, 27); curve(82, 26, 58, 8, 77, 8); curve(74, 47, 87, 35, 81, 44)
      curve(87, 77, 92, 51, 95, 68); curve(50, 75, 77, 88, 62, 88)
      curve(13, 78, 39, 88, 22, 88); curve(27, 47, 4, 68, 10, 53)
      curve(18, 25, 19, 43, 13, 34); curve(50, 27, 23, 8, 43, 10)
    case .heart:
      move(50, 30); curve(85, 23, 59, 17, 75, 14); curve(84, 60, 96, 31, 94, 47)
      curve(54, 88, 75, 73, 64, 84); quad(46, 88, 50, 92)
      curve(15, 58, 35, 81, 23, 70); curve(18, 22, 5, 45, 6, 30)
      curve(50, 30, 28, 15, 42, 17)
    case .flower, .seal:
      move(35, 24); curve(63, 24, 39, 9, 56, 8); curve(83, 40, 75, 18, 88, 27)
      curve(84, 64, 97, 43, 97, 58); curve(64, 80, 88, 78, 75, 87)
      curve(38, 82, 57, 95, 45, 96); curve(17, 65, 26, 87, 12, 80)
      curve(18, 40, 4, 58, 4, 44); curve(35, 24, 14, 27, 23, 19)
    case .teardrop, .drop, .leaf, .flame:
      move(67, 11); curve(85, 55, 78, 21, 88, 41); curve(67, 82, 82, 68, 78, 75)
      curve(28, 83, 57, 89, 40, 89); curve(15, 51, 15, 77, 10, 65)
      curve(43, 27, 20, 39, 34, 32); curve(59, 10, 50, 22, 55, 16)
      quad(67, 11, 63, 5)
    case .tablet, .capsule:
      path.addRoundedRect(in: CGRect(x: 21, y: 9, width: 58, height: 82), cornerSize: CGSize(width: 26, height: 26))
    case .wedge, .shield:
      move(17, 70); curve(35, 21, 20, 56, 26, 36); quad(52, 19, 41, 10)
      curve(88, 54, 65, 27, 78, 41); quad(81, 71, 96, 63)
      curve(28, 86, 70, 77, 47, 86); quad(17, 70, 13, 86)
    case .house, .pentagon:
      move(16, 47); line(42, 19); quad(58, 18, 49, 10); line(84, 45)
      quad(87, 56, 87, 49); line(85, 76); quad(74, 87, 84, 87); line(27, 87)
      quad(15, 75, 15, 87); line(13, 56); quad(16, 47, 13, 50)
    case .star:
      move(44, 16); quad(55, 16, 50, 5); line(65, 36); line(87, 39)
      quad(89, 50, 98, 41); line(74, 66); line(77, 84); quad(67, 91, 78, 96)
      line(50, 82); line(31, 91); quad(23, 84, 21, 96); line(26, 65)
      line(10, 50); quad(13, 39, 1, 41); line(35, 35); line(44, 16)
    case .hex, .hexagon, .octagon:
      move(31, 15); curve(66, 12, 43, 12, 57, 11); quad(78, 19, 74, 13)
      curve(92, 43, 83, 27, 88, 35); quad(91, 58, 96, 51)
      curve(76, 82, 86, 66, 80, 77); quad(64, 88, 72, 87)
      curve(32, 88, 54, 90, 43, 89); quad(20, 80, 24, 87)
      curve(8, 59, 15, 73, 11, 66); quad(9, 45, 4, 52)
      curve(21, 23, 13, 37, 17, 29); quad(31, 15, 25, 17)
    }
    path.closeSubpath()
    return path.applying(characterTransform(in: rect))
  }
}

struct RoomMark: View {
  let styles: [AvatarStyle]
  var size: CGFloat = 22

  init(members: [WorkspaceMember], agents: [WorkspaceAgent], size: CGFloat = 22) {
    let byID = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })
    self.styles = Array(members.sorted { $0.position < $1.position }
      .compactMap { $0.agentID.flatMap { byID[$0]?.avatarStyle } }.prefix(4))
    self.size = size
  }

  init(styles: [AvatarStyle], size: CGFloat = 22) {
    self.styles = Array(styles.prefix(4))
    self.size = size
  }

  var body: some View {
    let styles = styles
    Group {
      if styles.isEmpty {
        Image(systemName: "person.2.fill").font(.system(size: size * 0.43))
          .foregroundStyle(Theme.Palette.textSecondary)
      } else if styles.count == 1, let style = styles.first {
        AvatarView(style: style, size: size)
      } else {
        stack(styles)
      }
    }
    .frame(width: size, height: size)
    .accessibilityHidden(true)
  }

  private func stack(_ styles: [AvatarStyle]) -> some View {
    let slots: [CGPoint] = switch styles.count {
    case 2: [CGPoint(x: -0.19, y: -0.18), CGPoint(x: 0.19, y: 0.18)]
    case 3: [CGPoint(x: 0, y: -0.25), CGPoint(x: -0.24, y: 0.20), CGPoint(x: 0.24, y: 0.20)]
    default: [CGPoint(x: -0.24, y: -0.24), CGPoint(x: 0.24, y: -0.24),
      CGPoint(x: -0.24, y: 0.24), CGPoint(x: 0.24, y: 0.24)]
    }
    let diameter = size * (styles.count == 2 ? 0.64 : 0.52)
    let gap: CGFloat = 1.5
    return ZStack {
      ForEach(styles.indices, id: \.self) { index in
        let slot = slots[index]
        if index > 0 {
          // Erase only the earlier avatars so the actual backing surface shows through.
          RoundedRectangle(cornerRadius: diameter * 0.32 + gap, style: .continuous)
            .fill(.black).frame(width: diameter + 2 * gap, height: diameter + 2 * gap)
            .offset(x: size * slot.x, y: size * slot.y)
            .blendMode(.destinationOut)
        }
        AvatarView(style: styles[index], size: diameter)
          .offset(x: size * slot.x, y: size * slot.y)
      }
    }
    .compositingGroup()
  }
}

struct LokiMark: View {
  let size: CGFloat

  var body: some View {
    LokiMarkSilhouette()
      .fill(Theme.Palette.textPrimary.opacity(0.82))
      .overlay { LokiMarkSilhouette(eyesOnly: true).fill(Theme.Palette.canvas) }
      .frame(width: size, height: size)
      .accessibilityHidden(true)
  }
}

private struct LokiMarkSilhouette: Shape {
  var eyesOnly = false

  func path(in rect: CGRect) -> Path {
    var path = Path()
    func move(_ x: CGFloat, _ y: CGFloat) { path.move(to: CGPoint(x: x, y: y)) }
    func curve(_ x: CGFloat, _ y: CGFloat, _ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) {
      path.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: a, y: b), control2: CGPoint(x: c, y: d))
    }

    if !eyesOnly {
      move(16, 36)
      curve(15, 16, 19, 29, 13, 26)
      curve(24, 9, 16, 9, 19, 6)
      curve(38, 24, 29, 11, 34, 17)
      curve(47, 24, 40, 27, 43, 25)
      curve(61, 24, 53, 22, 57, 26)
      curve(75, 11, 65, 19, 70, 12)
      curve(81, 17, 79, 10, 81, 13)
      curve(77, 37, 83, 25, 76, 32)
      curve(81, 59, 82, 45, 82, 52)
      curve(78, 69, 80, 63, 76, 66)
      curve(93, 65, 81, 73, 87, 69)
      curve(96, 68, 96, 63, 98, 65)
      curve(72, 87, 92, 78, 83, 84)
      curve(31, 89, 58, 93, 45, 93)
      curve(5, 72, 18, 87, 8, 80)
      curve(16, 36, 0, 60, 6, 49)
      path.closeSubpath()

      return path.applying(characterTransform(in: rect))
    }
    move(29, 45)
    curve(39, 48, 31, 40, 41, 41)
    path.addLine(to: CGPoint(x: 37, y: 57))
    curve(27, 54, 35, 63, 25, 60)
    path.closeSubpath()

    move(47, 50)
    curve(66, 48, 52, 42, 61, 42)
    curve(62, 52, 69, 51, 65, 55)
    curve(52, 53, 59, 49, 55, 49)
    curve(47, 50, 49, 56, 45, 54)
    path.closeSubpath()

    return path.applying(characterTransform(in: rect))
  }
}

extension Color {
  init(_ color: AvatarColor) {
    self.init(nsColor: NSColor(color))
  }
}

extension NSColor {
  convenience init(_ color: AvatarColor) {
    let rgb = color.rgb
    self.init(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
  }
}

struct BotAvatarPicker: View {
  let bot: WorkspaceAgent
  let store: SessionStore

  var body: some View {
    AvatarPicker(
      shape: Binding(get: { bot.avatarStyle.shape }, set: { shape in
        _ = store.workspaceClient.apply(.updateBot(
          agentID: bot.id,
          settings: .init(avatarShape: shape.rawValue, avatarColor: bot.avatarStyle.color.rawValue)))
      }),
      color: Binding(get: { bot.avatarStyle.color }, set: { color in
        _ = store.workspaceClient.apply(.updateBot(
          agentID: bot.id,
          settings: .init(avatarShape: bot.avatarStyle.shape.rawValue, avatarColor: color.rawValue)))
      }),
      previewSize: 0
    )
  }
}

struct AvatarPickerPreview: View {
  @Binding var shape: AvatarShape
  @Binding var color: AvatarColor
  let size: CGFloat

  var body: some View {
    AvatarView(style: AvatarStyle(shape: shape, color: color), size: size)
      .frame(maxWidth: .infinity)
  }
}

struct AvatarPicker: View {
  @Binding var shape: AvatarShape
  @Binding var color: AvatarColor
  var previewSize: CGFloat = 64
  @Environment(\.colorScheme) private var appearance

  private let columns = Array(repeating: GridItem(.fixed(36), spacing: 6), count: 7)

  var body: some View {
    VStack(spacing: 18) {
      if previewSize > 0 {
        AvatarPickerPreview(shape: $shape, color: $color, size: previewSize)
      }

      LazyVGrid(columns: columns, spacing: 6) {
        ForEach(AvatarShape.characterChoices, id: \.self) { option in
          let selected = option == shape.characterChoice
          Button {
            guard !selected else { return }
            Theme.Haptics.tap()
            shape = option
          } label: {
            AvatarView(style: AvatarStyle(shape: option, color: color), size: 28)
              .frame(width: 36, height: 36)
          }
          .buttonStyle(AvatarSwatchStyle(selected: selected,
            outline: RoundedRectangle(cornerRadius: 9, style: .continuous))).help(option.label)
          .accessibilityLabel("形状：\(option.label)")
          .accessibilityAddTraits(selected ? .isSelected : [])
        }
      }
      .accessibilityElement(children: .contain).accessibilityLabel("头像形状")

      HStack(spacing: 6) {
        ForEach(AvatarColor.characterChoices, id: \.self) { option in
          let selected = option == color.characterChoice
          Button {
            guard !selected else { return }
            Theme.Haptics.tap()
            color = option
          } label: {
            Circle()
              .fill(AvatarPlate.fill(option, appearance: appearance)).frame(width: 19, height: 19).padding(2)
          }
          .buttonStyle(AvatarSwatchStyle(selected: selected, outline: Circle())).help(option.label)
          .accessibilityLabel("颜色：\(option.label)")
          .accessibilityAddTraits(selected ? .isSelected : [])
        }
      }
      .accessibilityElement(children: .contain).accessibilityLabel("头像颜色")
    }
  }
}

private struct AvatarSwatchStyle<Outline: InsettableShape>: ButtonStyle {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var hovering = false
  let selected: Bool
  let outline: Outline

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .background(selected ? Theme.Palette.selection : (hovering ? Theme.Palette.rowHover : .clear), in: outline)
      .overlay {
        outline.strokeBorder(selected ? Theme.Palette.textPrimary : (hovering ? Theme.Palette.hairlineStrong : .clear),
          lineWidth: selected ? 1.5 : 1).allowsHitTesting(false)
      }
      .contentShape(outline)
      .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? 0.94 : (selected || hovering ? 1.04 : 1)))
      .onHover { hovering = $0 }
      .gAnimation(Theme.Motion.pop, value: selected)
      .gAnimation(Theme.Motion.snappy, value: hovering)
      .gAnimation(Theme.Motion.pop, value: configuration.isPressed)
  }
}
