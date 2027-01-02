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
  private var canvases: [SkydivePulsePanel] = []
  private var orbHosting: NSHostingView<SkydiveOverlayView>?
  private var model: SkydiveViewModel?
  private var pulseHideTask: Task<Void, Never>?
  private var lastFlashedPulseID: UUID?
  private var userMovedOrb = false
  private var isProgrammaticMove = false
  private var trackingGeneration = 0
  private var screenObserver: NSObjectProtocol?

  /// Window IDs of all overlay panels so ScreenCaptureKit can exclude Loki chrome.
  var excludedWindowIDs: Set<CGWindowID> {
    var ids = Set<CGWindowID>()
    if let orbPanel, orbPanel.windowNumber > 0 {
      ids.insert(CGWindowID(orbPanel.windowNumber))
    }
    for pulsePanel in canvases where pulsePanel.windowNumber > 0 {
      ids.insert(CGWindowID(pulsePanel.windowNumber))
    }
    return ids
  }

  func show(model: SkydiveViewModel) {
    self.model = model
    ensureOrbPanel(model: model)
    layoutOrbPanel(resetToDefault: !userMovedOrb)
    layoutPulsePanel()
    orbPanel?.orderFrontRegardless()
    if model.canvasVisible { canvases.forEach { $0.orderFrontRegardless() } }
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
    canvases.forEach { $0.orderOut(nil) }
    canvases.removeAll()
    orbPanel?.orderOut(nil)
    stopScreenObservation()
  }

  func flashActionPulse(_ pulse: SkydiveActionPulse) {
    model?.activePulse = pulse
    layoutPulsePanel()
    lastFlashedPulseID = pulse.id
    canvases.forEach { $0.orderFrontRegardless() }
    pulseHideTask?.cancel()
    pulseHideTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(900))
      guard let self, !Task.isCancelled else { return }
      if self.model?.activePulse?.id == pulse.id {
        self.model?.activePulse = nil
      }
      self.syncCanvasVisibility()
    }
  }

  func animateCursor(to position: CGPoint, label: String, isClick: Bool) {
    guard let model else { return }
    var state = model.cursorState
      ?? SkydiveCursorOverlayState(position: position, label: label, visible: true)
    state.position = position
    state.label = label
    state.visible = true
    if isClick { state.clickRippleToken = UUID() }
    model.cursorState = state
    layoutPulsePanel()
    canvases.forEach { $0.orderFrontRegardless() }
  }

  func showAnnotation(_ annotation: SkydiveAnnotationOverlay) {
    guard let model else { return }
    model.annotations.removeAll { $0.id == annotation.id }
    model.annotations.append(annotation)
    layoutPulsePanel()
    canvases.forEach { $0.orderFrontRegardless() }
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

  private func makeCanvas(frame: CGRect, model: SkydiveViewModel) -> SkydivePulsePanel {
    let panel = SkydivePulsePanel(
      contentRect: frame,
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

    panel.setFrame(frame, display: false)
    let hosting = NSHostingView(rootView: SkydiveScreenCanvasView(model: model, screenFrame: frame))
    hosting.sizingOptions = []
    hosting.safeAreaRegions = []
    hosting.wantsLayer = true
    hosting.layer?.backgroundColor = NSColor.clear.cgColor
    panel.contentView = hosting
    return panel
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

  // With separate Spaces, WindowServer can move a spanning panel entirely onto a secondary display.
  private func layoutPulsePanel() {
    guard let model else { return }
    let frames = NSScreen.screens.map(\.frame)
    guard canvases.map(\.frame) != frames else { return }
    canvases.forEach { $0.orderOut(nil) }
    canvases = frames.map { makeCanvas(frame: $0, model: model) }
    syncCanvasVisibility()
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
      _ = model.previewCanvasActive
      _ = model.userCaption
      _ = model.agentCaption
      _ = model.currentActionSummary
      _ = model.voiceOnlyNotice
      _ = model.errorMessage
      _ = model.isMuted
      _ = model.controlMode
      _ = model.showScreenBorder
      _ = model.showAnimatedCursor
      _ = model.scopedBundleID
      _ = model.annotations
      _ = model.cursorState
      _ = model.backgroundJobs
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
    layoutPulsePanel()
    if let pulse = model.activePulse, pulse.id != lastFlashedPulseID {
      flashActionPulse(pulse)
    }
    if model.pendingConfirmation != nil {
      orbPanel?.makeKey()
    }
    if model.canvasVisible || model.isSessionActive {
      orbPanel?.orderFrontRegardless()
    }
    syncCanvasVisibility()
  }

  private func syncCanvasVisibility() {
    guard let model else { return }
    if model.canvasVisible || model.activePulse != nil {
      canvases.forEach { $0.orderFrontRegardless() }
    } else {
      canvases.forEach { $0.orderOut(nil) }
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

@MainActor
private final class SkydiveOrbPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}

@MainActor
private final class SkydivePulsePanel: NSPanel {
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}
