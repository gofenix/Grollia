import AppKit
import Observation
import SwiftUI

/// Converts between Quartz/CGEvent/AX global space and AppKit screen space.
///
/// Quartz, `CGEvent`, and Accessibility frames use a **top-left** origin on the
/// primary display (the menu-bar screen), with Y increasing **downward**.
/// LokiCore AX bounds are `[left, top, right, bottom]` in that space.
///
/// AppKit `NSScreen.frame` and `NSWindow` frames use a **bottom-left** origin on
/// the same primary display, with Y increasing **upward**. The primary screen's
/// `frame.maxY` is the shared flip height, including for secondary displays
/// whose Quartz Y may be negative.
@MainActor
enum SkydiveScreenCoordinates {
  static func primaryFlipHeight(screens: [NSScreen] = NSScreen.screens) -> CGFloat {
    screens.first(where: { $0.frame.origin == .zero })?.frame.maxY
      ?? screens.first?.frame.maxY
      ?? 0
  }

  static func appKitRect(fromQuartz quartz: CGRect, screens: [NSScreen] = NSScreen.screens) -> CGRect {
    let height = quartz.height
    return CGRect(
      x: quartz.origin.x,
      y: primaryFlipHeight(screens: screens) - quartz.origin.y - height,
      width: quartz.width,
      height: height)
  }

  static func quartzRect(fromAppKit appKit: CGRect, screens: [NSScreen] = NSScreen.screens) -> CGRect {
    let height = appKit.height
    return CGRect(
      x: appKit.origin.x,
      y: primaryFlipHeight(screens: screens) - appKit.origin.y - height,
      width: appKit.width,
      height: height)
  }

  /// SwiftUI layout inside an AppKit window uses a top-left origin.
  static func localTopLeftRect(appKitScreenRect: CGRect, in panelFrame: CGRect) -> CGRect {
    CGRect(
      x: appKitScreenRect.minX - panelFrame.minX,
      y: panelFrame.maxY - appKitScreenRect.maxY,
      width: appKitScreenRect.width,
      height: appKitScreenRect.height)
  }

  static func unionFrame(screens: [NSScreen] = NSScreen.screens) -> CGRect {
    screens.reduce(into: CGRect.null) { $0 = $0.union($1.frame) }
  }
}

@MainActor
final class SkydiveOverlayController: NSObject, NSWindowDelegate {
  private var orbPanel: SkydiveOrbPanel?
  private var pulsePanel: SkydivePulsePanel?
  private var orbHosting: NSHostingView<SkydiveOverlayView>?
  private var pulseHosting: NSHostingView<SkydivePulseHostView>?
  private var model: SkydiveViewModel?
  private let pulsePresentation = SkydivePulsePresentation()
  private var pulseHideTask: Task<Void, Never>?
  private var lastFlashedPulseID: UUID?
  private var userMovedOrb = false
  private var isProgrammaticMove = false
  private var trackingGeneration = 0
  private var screenObserver: NSObjectProtocol?

  /// Window IDs of both overlay panels so ScreenCaptureKit can exclude Loki chrome.
  var excludedWindowIDs: Set<CGWindowID> {
    var ids = Set<CGWindowID>()
    if let orbPanel, orbPanel.windowNumber > 0 {
      ids.insert(CGWindowID(orbPanel.windowNumber))
    }
    if let pulsePanel, pulsePanel.windowNumber > 0 {
      ids.insert(CGWindowID(pulsePanel.windowNumber))
    }
    return ids
  }

  func show(model: SkydiveViewModel) {
    self.model = model
    ensureOrbPanel(model: model)
    ensurePulsePanel()
    layoutOrbPanel(resetToDefault: !userMovedOrb)
    layoutPulsePanel()
    orbPanel?.orderFrontRegardless()
    startTracking()
    startScreenObservation()
    if let pulse = model.activePulse { flashActionPulse(pulse) }
    if model.pendingConfirmation != nil { orbPanel?.makeKey() }
  }

  func hide() {
    trackingGeneration += 1
    pulseHideTask?.cancel()
    pulseHideTask = nil
    lastFlashedPulseID = nil
    pulsePresentation.clear()
    pulsePanel?.orderOut(nil)
    orbPanel?.orderOut(nil)
    stopScreenObservation()
  }

  func flashActionPulse(_ pulse: SkydiveActionPulse) {
    ensurePulsePanel()
    layoutPulsePanel()
    guard let pulsePanel else { return }
    let appKit = SkydiveScreenCoordinates.appKitRect(fromQuartz: pulse.screenRect)
    let local = SkydiveScreenCoordinates.localTopLeftRect(
      appKitScreenRect: appKit, in: pulsePanel.frame)
    pulsePresentation.show(localRect: local, label: pulse.label, token: pulse.id)
    lastFlashedPulseID = pulse.id
    pulsePanel.orderFrontRegardless()
    pulseHideTask?.cancel()
    pulseHideTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(900))
      guard let self, !Task.isCancelled else { return }
      self.pulsePresentation.clear()
      self.pulsePanel?.orderOut(nil)
      if self.model?.activePulse?.id == pulse.id {
        self.model?.activePulse = nil
      }
    }
  }

  func windowDidMove(_ notification: Notification) {
    guard !isProgrammaticMove else { return }
    guard let window = notification.object as? NSWindow, window === orbPanel else { return }
    userMovedOrb = true
  }

  private func ensureOrbPanel(model: SkydiveViewModel) {
    if let orbHosting {
      orbHosting.rootView = SkydiveOverlayView(model: model)
      return
    }
    let panel = SkydiveOrbPanel(
      contentRect: NSRect(x: 0, y: 0, width: 420, height: 96),
      styleMask: [.nonactivatingPanel, .borderless],
      backing: .buffered, defer: false)
    panel.isFloatingPanel = true
    panel.becomesKeyOnlyIfNeeded = true
    panel.hidesOnDeactivate = false
    panel.isMovableByWindowBackground = true
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.isReleasedWhenClosed = false
    panel.delegate = self
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true

    let hosting = NSHostingView(rootView: SkydiveOverlayView(model: model))
    hosting.sizingOptions = [.intrinsicContentSize]
    hosting.safeAreaRegions = []
    hosting.wantsLayer = true
    hosting.layer?.backgroundColor = NSColor.clear.cgColor
    panel.contentView = hosting
    orbPanel = panel
    orbHosting = hosting
  }

  private func ensurePulsePanel() {
    if pulsePanel != nil { return }
    let frame = SkydiveScreenCoordinates.unionFrame()
    let panel = SkydivePulsePanel(
      contentRect: frame.isNull ? NSRect(x: 0, y: 0, width: 800, height: 600) : frame,
      styleMask: [.nonactivatingPanel, .borderless],
      backing: .buffered, defer: false)
    panel.isFloatingPanel = true
    panel.becomesKeyOnlyIfNeeded = true
    panel.hidesOnDeactivate = false
    panel.ignoresMouseEvents = true
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.isReleasedWhenClosed = false
    panel.titleVisibility = .hidden

    let hosting = NSHostingView(rootView: SkydivePulseHostView(presentation: pulsePresentation))
    hosting.sizingOptions = []
    hosting.safeAreaRegions = []
    hosting.wantsLayer = true
    hosting.layer?.backgroundColor = NSColor.clear.cgColor
    panel.contentView = hosting
    pulsePanel = panel
    pulseHosting = hosting
  }

  private func layoutOrbPanel(resetToDefault: Bool) {
    guard let panel = orbPanel, let hosting = orbHosting else { return }
    hosting.layoutSubtreeIfNeeded()
    var size = hosting.fittingSize
    if size.width < 8 || size.height < 8 { size = NSSize(width: 420, height: 96) }
    size.width = min(440, max(320, size.width))
    size.height = max(72, size.height)

    let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first
    let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
    var frame = panel.frame
    frame.size = size
    if resetToDefault || !userMovedOrb {
      frame.origin = NSPoint(
        x: visible.midX - size.width / 2,
        y: visible.minY + 28)
    } else {
      frame.origin.y = min(max(frame.origin.y, visible.minY + 8), visible.maxY - size.height - 8)
      frame.origin.x = min(max(frame.origin.x, visible.minX + 8), visible.maxX - size.width - 8)
    }
    isProgrammaticMove = true
    panel.setFrame(frame, display: true)
    isProgrammaticMove = false
  }

  private func layoutPulsePanel() {
    guard let panel = pulsePanel else { return }
    let union = SkydiveScreenCoordinates.unionFrame()
    guard !union.isNull else { return }
    panel.setFrame(union, display: true)
  }

  private func startTracking() {
    trackingGeneration += 1
    let generation = trackingGeneration
    observe(generation: generation)
  }

  private func observe(generation: Int) {
    guard generation == trackingGeneration, let model else { return }
    withObservationTracking {
      _ = model.activePulse
      _ = model.pendingConfirmation
      _ = model.phase
      _ = model.isSessionActive
      _ = model.userCaption
      _ = model.agentCaption
      _ = model.currentActionSummary
      _ = model.errorMessage
      _ = model.isMuted
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self, generation == self.trackingGeneration else { return }
        self.syncFromModel()
        self.observe(generation: generation)
      }
    }
  }

  private func syncFromModel() {
    guard let model else { return }
    layoutOrbPanel(resetToDefault: false)
    if let pulse = model.activePulse, pulse.id != lastFlashedPulseID {
      flashActionPulse(pulse)
    }
    if model.pendingConfirmation != nil {
      orbPanel?.makeKey()
    }
  }

  private func startScreenObservation() {
    guard screenObserver == nil else { return }
    screenObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.layoutPulsePanel()
        self?.layoutOrbPanel(resetToDefault: false)
      }
    }
  }

  private func stopScreenObservation() {
    if let screenObserver {
      NotificationCenter.default.removeObserver(screenObserver)
      self.screenObserver = nil
    }
  }
}

@MainActor @Observable
private final class SkydivePulsePresentation {
  var localRect = CGRect.zero
  var label = ""
  var token = UUID()
  var visible = false

  func show(localRect: CGRect, label: String, token: UUID) {
    self.localRect = localRect
    self.label = label
    self.token = token
    visible = true
  }

  func clear() {
    visible = false
    label = ""
    localRect = .zero
  }
}

private struct SkydivePulseHostView: View {
  var presentation: SkydivePulsePresentation

  var body: some View {
    ZStack {
      Color.clear
      if presentation.visible {
        SkydiveActionPulseView(
          localRect: presentation.localRect, label: presentation.label, token: presentation.token)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .allowsHitTesting(false)
  }
}

@MainActor
private final class SkydiveOrbPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

@MainActor
private final class SkydivePulsePanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}
