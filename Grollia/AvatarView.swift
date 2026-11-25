import SwiftUI
import GrolliaCore

/// A bot's mark: a filled SF Symbol shape in its palette colour.
struct AvatarView: View {
  let style: AvatarStyle
  var size: CGFloat = 28

  var body: some View {
    Image(systemName: style.shape.symbol)
      .font(.system(size: size * 0.50, weight: .medium))
      .foregroundStyle(Theme.Palette.avatar(style.color))
      .frame(width: size, height: size)
      .background(Theme.Palette.avatarWash(style.color), in: Circle())
      .overlay(
        Circle().strokeBorder(Theme.Palette.avatar(style.color).opacity(0.14), lineWidth: 1))
      .accessibilityHidden(true)
  }
}

struct RoomMark: View {
  let members: [RoomMember]
  var size: CGFloat = 22

  var body: some View {
    let styles = members.sorted { $0.position < $1.position }.compactMap { $0.agent?.avatarStyle }
    ZStack {
      if styles.count >= 2 {
        AvatarView(style: styles[0], size: size * 0.66).offset(x: -size * 0.16, y: -size * 0.12)
        AvatarView(style: styles[1], size: size * 0.66)
          .background(Theme.Palette.canvas, in: Circle())
          .offset(x: size * 0.16, y: size * 0.12)
      } else {
        Image(systemName: "person.2.fill").font(.system(size: size * 0.43))
          .foregroundStyle(Theme.Palette.textSecondary)
      }
    }
    .frame(width: size, height: size)
    .accessibilityHidden(true)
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

/// Shape grid + colour palette, shared by the New Bot sheet and the bot editor.
struct AvatarPicker: View {
  @Binding var shape: AvatarShape
  @Binding var color: AvatarColor
  /// Zero hides the preview; the editor already shows the mark next to the name.
  var previewSize: CGFloat = 64

  private let columns = Array(repeating: GridItem(.fixed(36), spacing: 6), count: 8)

  var body: some View {
    VStack(spacing: 18) {
      if previewSize > 0 {
        AvatarView(style: AvatarStyle(shape: shape, color: color), size: previewSize)
          .frame(maxWidth: .infinity)
      }

      LazyVGrid(columns: columns, spacing: 6) {
        ForEach(AvatarShape.allCases, id: \.self) { option in
          Button {
            shape = option
          } label: {
            // Every shape is drawn in the chosen colour, so the grid reads as a
            // set of candidates for this bot rather than a row of grey icons.
            Image(systemName: option.symbol)
              .font(.system(size: 17))
              .foregroundStyle(Theme.Palette.avatar(color))
              .frame(width: 32, height: 32)
              .background(
                Circle().fill(option == shape ? Theme.Palette.surfaceRaised : .clear)
              )
              .overlay(
                Circle().strokeBorder(
                  option == shape ? Theme.Palette.hairlineStrong : .clear, lineWidth: 1.5)
              )
          }
          .buttonStyle(.plain)
          .help(option.label)
          .accessibilityLabel(option.label)
        }
      }

      HStack(spacing: 7) {
        ForEach(AvatarColor.allCases, id: \.self) { option in
          Button {
            color = option
          } label: {
            Circle()
              .fill(Theme.Palette.avatar(option))
              .frame(width: 24, height: 24)
              .overlay(
                Circle().strokeBorder(
                  option == color ? Theme.Palette.textPrimary : .clear, lineWidth: 2)
                  .padding(-3)
              )
          }
          .buttonStyle(.plain)
          .help(option.label)
          .accessibilityLabel(option.label)
        }
      }
    }
  }
}
