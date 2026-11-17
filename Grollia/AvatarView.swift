import SwiftUI
import GrolliaCore

/// A bot's mark: a filled SF Symbol shape in its palette colour.
struct AvatarView: View {
  let style: AvatarStyle
  var size: CGFloat = 28

  var body: some View {
    Image(systemName: style.shape.symbol)
      .font(.system(size: size * 0.92))
      .foregroundStyle(Color(style.color))
      .frame(width: size, height: size)
      .accessibilityHidden(true)
  }
}

extension Color {
  init(_ color: AvatarColor) {
    let rgb = color.rgb
    self.init(red: rgb.red, green: rgb.green, blue: rgb.blue)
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
              .foregroundStyle(Color(color))
              .frame(width: 32, height: 32)
              .background(
                Circle().fill(Color.primary.opacity(option == shape ? 0.1 : 0))
              )
              .overlay(
                Circle().stroke(
                  option == shape ? Color.primary.opacity(0.45) : Color.clear, lineWidth: 1.5)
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
              .fill(Color(option))
              .frame(width: 24, height: 24)
              .overlay(
                Circle().stroke(
                  option == color ? Color.primary.opacity(0.55) : Color.clear, lineWidth: 2)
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
