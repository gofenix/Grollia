import AppKit
import Observation
import SwiftUI

/// Live AppKit display frame for the click-through canvas. Mutating `rect` keeps
/// cursor spring / ripple identity intact across display changes.
@MainActor @Observable
final class SkydiveCanvasScreenFrame {
  var rect: CGRect

  init(rect: CGRect) {
    self.rect = rect
  }
}

/// Full-screen click-through Skydive canvas: edge glow, AI cursor, annotations, and pulse.
struct SkydiveScreenCanvasView: View {
  @Bindable var model: SkydiveViewModel
  @Bindable var screen: SkydiveCanvasScreenFrame

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var now = Date()

  init(model: SkydiveViewModel, screenFrame: CGRect) {
    self.model = model
    self.screen = SkydiveCanvasScreenFrame(rect: screenFrame)
  }

  init(model: SkydiveViewModel, screen: SkydiveCanvasScreenFrame) {
    self.model = model
    self.screen = screen
  }

  private var screenFrame: CGRect { screen.rect }

  var body: some View {
    canvas(now: now)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      .task(id: model.annotations) {
        while let expiry = model.annotations.map(\.expiresAt).min(), !Task.isCancelled {
          try? await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
          guard !Task.isCancelled else { return }
          now = Date()
          model.annotations.removeAll { $0.expiresAt <= now }
        }
      }
  }

  private func canvas(now: Date) -> some View {
    ZStack(alignment: .topLeading) {
      Color.clear
      if showsBorder {
        SkydiveScreenEdgeGlow(phase: glowPhase, reduceMotion: reduceMotion)
      }
      ForEach(model.annotations.filter { $0.expiresAt > now && localRect(fromQuartz: $0.screenRect).intersects(CGRect(origin: .zero, size: canvasSize)) }) { annotation in
        SkydiveAnnotationMark(
          annotation: annotation, localRect: localRect(fromQuartz: annotation.screenRect),
          canvasSize: canvasSize)
      }
      if showsCursor, let cursor = model.cursorState, cursor.visible {
        SkydiveAICursorView(
          localPoint: localPoint(fromQuartz: cursor.position),
          label: cursor.label.isEmpty ? "Loki" : cursor.label,
          rippleToken: cursor.clickRippleToken,
          reduceMotion: reduceMotion)
      }
      if let pulse = model.activePulse {
        SkydiveActionPulseView(
          localRect: localRect(fromQuartz: pulse.screenRect), label: pulse.label, token: pulse.id)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var canvasSize: CGSize {
    CGSize(width: max(screenFrame.width, 1), height: max(screenFrame.height, 1))
  }

  private var showsBorder: Bool {
    model.previewCanvasActive || model.voiceOnlyNotice == nil && model.phase != .connecting && model.phase != .error && model.showScreenBorder && model.canvasVisible && model.phase != .humanHeld
  }

  private var showsCursor: Bool {
    model.previewCanvasActive || model.voiceOnlyNotice == nil && model.showAnimatedCursor && model.controlMode == .fullControl && model.phase != .humanHeld
      && model.canvasVisible
  }

  private var glowPhase: SkydivePhase {
    if model.previewCanvasActive, !model.isSessionActive { return .listening }
    return model.phase == .idle ? .listening : model.phase
  }

  private func localRect(fromQuartz quartz: CGRect) -> CGRect {
    let appKit = SkydiveScreenCoordinates.appKitRect(fromQuartz: quartz)
    return SkydiveScreenCoordinates.localTopLeftRect(appKitScreenRect: appKit, in: screenFrame)
  }

  private func localPoint(fromQuartz quartz: CGPoint) -> CGPoint {
    localRect(fromQuartz: CGRect(origin: quartz, size: .zero)).origin
  }
}

// MARK: - Edge glow

private struct SkydiveScreenEdgeGlow: View {
  var phase: SkydivePhase
  var reduceMotion: Bool

  var body: some View {
    SwiftUI.TimelineView(
      .animation(minimumInterval: reduceMotion ? 1 : 1.0 / 24.0, paused: reduceMotion)
    ) { timeline in
      let t = timeline.date.timeIntervalSinceReferenceDate
      glow(time: t)
    }
    .allowsHitTesting(false)
  }

  private func glow(time: TimeInterval) -> some View {
    let breath = reduceMotion ? 0.72 : (0.58 + 0.18 * (0.5 + 0.5 * sin(time * breathSpeed)))
    let shimmer = reduceMotion ? 0.0 : (0.08 * sin(time * shimmerSpeed))
    return ZStack {
      RoundedRectangle(cornerRadius: 0)
        .strokeBorder(edgeColor.opacity(0.22 * breath), lineWidth: 18)
        .blur(radius: 16)
      RoundedRectangle(cornerRadius: 0)
        .strokeBorder(edgeColor.opacity(0.38 * breath + shimmer), lineWidth: 8)
        .blur(radius: 7)
      RoundedRectangle(cornerRadius: 0)
        .strokeBorder(edgeColor.opacity(0.78 * breath), lineWidth: 3.5)
        .blur(radius: 0.4)
    }
    .padding(1)
  }

  private var breathSpeed: Double {
    switch phase {
    case .speaking: 2.8
    case .acting: 3.4
    case .confirming: 4.2
    default: 1.7
    }
  }

  private var shimmerSpeed: Double {
    phase == .acting ? 7.2 : 2.2
  }

  /// Restrained phase tints: cool silver-blue at rest, slightly warmer only for hold/confirm.
  private var edgeColor: Color {
    switch phase {
    case .listening, .connecting, .idle:
      Color(nsColor: NSColor(srgb: 0x8FB4C9))
    case .speaking:
      Color(nsColor: NSColor(srgb: 0x7AA8B0))
    case .acting:
      Color(nsColor: NSColor(srgb: 0x8A93C4))
    case .softHeld:
      Theme.Palette.warning
    case .confirming:
      Color(nsColor: NSColor(srgb: 0xC49A62))
    case .error:
      Theme.Palette.danger
    case .humanHeld:
      Color.clear
    }
  }
}

// MARK: - AI cursor

private struct SkydiveAICursorView: View {
  var localPoint: CGPoint
  var label: String
  var rippleToken: UUID?
  var reduceMotion: Bool

  @State private var rippleExpanded = false

  var body: some View {
    ZStack(alignment: .topLeading) {
      if rippleToken != nil {
        Circle()
          .strokeBorder(Theme.Palette.textPrimary.opacity(rippleExpanded ? 0 : 0.42), lineWidth: 1.5)
          .frame(width: rippleExpanded && !reduceMotion ? 46 : 12, height: rippleExpanded && !reduceMotion ? 46 : 12)
        Circle()
          .strokeBorder(Theme.Palette.textPrimary.opacity(rippleExpanded ? 0 : 0.22), lineWidth: 1)
          .frame(width: rippleExpanded && !reduceMotion ? 68 : 12, height: rippleExpanded && !reduceMotion ? 68 : 12)
      }
      SkydivePointerShape()
        .fill(Theme.Palette.canvas)
        .overlay(SkydivePointerShape().stroke(Theme.Palette.textPrimary.opacity(0.88), lineWidth: 1))
        .frame(width: 18, height: 24)
        .shadow(color: Theme.Palette.menuShadowAmbient, radius: 5, y: 1)
        .offset(x: -1, y: -1)
      Text(label)
        .font(Theme.Typography.micro)
        .foregroundStyle(Theme.Palette.textPrimary)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background {
          Capsule()
            .fill(Theme.Palette.composer)
            .glassEffect(.regular.tint(Theme.Palette.glassTint), in: Capsule())
        }
        .gHairlineBorder(999, color: Theme.Palette.composerRestingBorder)
        .offset(x: 16, y: 16)
    }
    .frame(width: 18, height: 24, alignment: .topLeading)
    .position(x: localPoint.x + 10, y: localPoint.y + 12)
    .gAnimation(.spring(response: 0.24, dampingFraction: 0.82), value: localPoint)
    .onAppear { fireRipple() }
    .onChange(of: rippleToken) { _, _ in fireRipple() }
  }

  private func fireRipple() {
    guard rippleToken != nil else { return }
    rippleExpanded = false
    guard !reduceMotion else { return }
    withAnimation(Theme.Motion.ease(0.42)) { rippleExpanded = true }
  }
}

private struct SkydivePointerShape: Shape {
  func path(in rect: CGRect) -> Path {
    var path = Path()
    path.move(to: CGPoint(x: rect.minX, y: rect.minY))
    path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.86))
    path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.28, y: rect.minY + rect.height * 0.64))
    path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.46, y: rect.maxY))
    path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.60, y: rect.minY + rect.height * 0.94))
    path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.40, y: rect.minY + rect.height * 0.58))
    path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.78, y: rect.minY + rect.height * 0.58))
    path.closeSubpath()
    return path
  }
}

// MARK: - Annotations

private struct SkydiveAnnotationMark: View {
  var annotation: SkydiveAnnotationOverlay
  var localRect: CGRect
  var canvasSize: CGSize

  var body: some View {
    let frame = inflated(localRect)
    ZStack(alignment: .topLeading) {
      if annotation.style == .spotlight {
        Color.black.opacity(0.10)
          .reverseMask {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .frame(width: frame.width, height: frame.height)
              .position(x: frame.midX, y: frame.midY)
          }
      }
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(Theme.Palette.textPrimary.opacity(0.78), lineWidth: 1.5)
        .background(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Theme.Palette.textPrimary.opacity(annotation.style == .spotlight ? 0.04 : 0.03)))
        .frame(width: frame.width, height: frame.height)
        .shadow(color: Theme.Palette.textPrimary.opacity(0.16), radius: 10)
        .position(x: frame.midX, y: frame.midY)
      if annotation.style == .arrow {
        Image(systemName: "arrowtriangle.down.fill")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(Theme.Palette.textPrimary.opacity(0.78))
          .position(x: frame.midX, y: max(10, frame.minY - 8))
      }
      if let step = annotation.stepNumber {
        Text("\(step)")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(Theme.Palette.canvas)
          .frame(width: 18, height: 18)
          .background(Theme.Palette.textPrimary, in: Circle())
          .position(x: frame.minX + 2, y: frame.minY + 2)
      }
      callout(around: frame)
    }
  }

  private func inflated(_ rect: CGRect) -> CGRect {
    let minSide: CGFloat = 28
    let width = max(rect.width, minSide)
    let height = max(rect.height, minSide)
    return CGRect(
      x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
  }

  @ViewBuilder
  private func callout(around frame: CGRect) -> some View {
    if !annotation.label.isEmpty {
      let placeAbove = frame.minY > 42
      let y = placeAbove ? max(16, frame.minY - 22) : min(canvasSize.height - 16, frame.maxY + 22)
      let x = min(max(frame.midX, 88), canvasSize.width - 88)
      Text(annotation.label)
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(Theme.Palette.textPrimary)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background {
          Capsule()
            .fill(Theme.Palette.composer)
            .glassEffect(.regular.tint(Theme.Palette.glassTint), in: Capsule())
        }
        .gHairlineBorder(999, color: Theme.Palette.composerRestingBorder)
        .shadow(color: Theme.Palette.composerShadow, radius: 6, y: 2)
        .position(x: x, y: y)
    }
  }
}

private extension View {
  func reverseMask<Mask: View>(@ViewBuilder _ mask: () -> Mask) -> some View {
    self.mask {
      Rectangle()
        .overlay { mask().blendMode(.destinationOut) }
        .compositingGroup()
    }
  }
}
