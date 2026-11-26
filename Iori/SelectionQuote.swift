import AppKit
import SwiftUI

/// What the reader has selected inside a message, expressed in the coordinate
/// space of the view that carries the watcher.
struct QuoteSelection: Equatable {
  var text: String
  /// The span the selection covers, already moved into the watcher's view.
  var rect: CGRect
  /// Size of that view, so the caller can keep a floating control on screen.
  var container: CGSize
}

/// Observes selection in the mounted transcript rows. SwiftUI selectable
/// Text also exposes its selection through AppKit accessibility, even when it
/// doesn't send NSTextView selection notifications.
@MainActor
final class SelectionWatcher: NSObject {
  weak var transcript: NSScrollView?
  var onChange: ((QuoteSelection?) -> Void)?

  private var monitor: Any?
  private var dragTimer: Timer?
  private var refreshScheduled = false
  private var last: QuoteSelection?

  init(transcript: NSScrollView) {
    self.transcript = transcript
  }

  func start() {
    guard monitor == nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(
      matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .keyDown]
    ) { [weak self] event in
      self?.handle(event)
      return event
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(textSelectionChanged(_:)),
      name: NSTextView.didChangeSelectionNotification, object: nil
    )
  }

  func stop() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    NotificationCenter.default.removeObserver(self)
    dragTimer?.invalidate()
    dragTimer = nil
    last = nil
  }

  func layoutChanged() {
    if last != nil { scheduleRefresh() }
  }

  @objc private func textSelectionChanged(_ notification: Notification) {
    guard let view = notification.object as? NSTextView, contains(view) else { return }
    scheduleRefresh()
  }

  private func contains(_ view: NSView) -> Bool {
    guard let root = transcript?.documentView else { return false }
    return view.isDescendant(of: root)
  }

  private func handle(_ event: NSEvent) {
    guard let transcript, let window = transcript.window, event.window === window else { return }
    if event.type == .keyDown {
      if let responder = window.firstResponder as? NSView, contains(responder) {
        scheduleRefresh()
      } else if last != nil {
        report(nil)
      }
      return
    }

    let viewport = transcript.contentView
    let inside = viewport.bounds.contains(viewport.convert(event.locationInWindow, from: nil))
    let tracking = dragTimer?.isValid == true
    if event.type == .leftMouseDown, inside {
      // AppKit can deliver drag events inside a tracking loop that bypasses
      // the local monitor. Check only for the duration of that gesture.
      dragTimer?.invalidate()
      let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          self.refresh()
          if NSEvent.pressedMouseButtons & 1 == 0 {
            self.dragTimer?.invalidate()
            self.dragTimer = nil
          }
        }
      }
      dragTimer = timer
      RunLoop.main.add(timer, forMode: .common)
    } else if event.type == .leftMouseUp {
      dragTimer?.invalidate()
      dragTimer = nil
    }
    if inside || tracking {
      scheduleRefresh()
    } else if last != nil {
      report(nil)
    }
  }

  private func scheduleRefresh() {
    guard !refreshScheduled else { return }
    refreshScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      refreshScheduled = false
      if monitor != nil { refresh() }
    }
  }

  private func refresh() {
    guard let transcript, let window = transcript.window, let root = transcript.documentView
    else { return report(nil) }
    var found: QuoteSelection?
    Self.scan(root, window: window, into: &found)
    guard var selection = found else { return report(nil) }
    let rect = transcript.convert(window.convertFromScreen(selection.rect), from: nil)
    let bounds = transcript.bounds
    let y = transcript.isFlipped ? rect.minY - bounds.minY : bounds.maxY - rect.maxY
    selection.rect = CGRect(x: rect.minX - bounds.minX, y: y, width: rect.width, height: rect.height)
    selection.container = bounds.size
    report(selection)
  }

  private func report(_ selection: QuoteSelection?) {
    guard selection != last else { return }
    last = selection
    onChange?(selection)
  }

  /// Any view that answers for a text selection, whatever class carries it.
  ///
  /// SwiftUI's own selectable `Text` draws through `AppKitTextInteractionView`,
  /// and the Markdown renderer draws through an `NSTextView` subclass. Matching
  /// on a class name would find only the first, so the test is the capability:
  /// a view that reports selected text is a view the reader selected in.
  private static func scan(_ view: NSView, window: NSWindow, into found: inout QuoteSelection?) {
    if found != nil { return }
    if view.responds(to: #selector(NSAccessibilityProtocol.accessibilitySelectedText)),
      let text = view.accessibilitySelectedText(),
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      found = QuoteSelection(text: text, rect: screenRect(in: view, window: window), container: .zero)
      return
    }
    for sub in view.subviews { scan(sub, window: window, into: &found) }
  }

  /// The span the selection covers, in screen space. Falls back to the whole
  /// text view when the runtime will not answer a per-range query.
  private static func screenRect(in view: NSView, window: NSWindow) -> CGRect {
    let range = view.accessibilitySelectedTextRange()
    if range.length > 0, let line = view as? NSAccessibilityNavigableStaticText {
      let frame = line.accessibilityFrame(for: range)
      if frame.width > 0.5 || frame.height > 0.5 { return frame }
    }
    // An `NSTextView` answers for its selection through `firstRect`, which is
    // in screen space already.
    if range.length > 0, let textView = view as? NSTextView {
      let glyphRange = textView.layoutManager?.glyphRange(
        forCharacterRange: range, actualCharacterRange: nil) ?? range
      let rect = textView.layoutManager?.boundingRect(
        forGlyphRange: glyphRange, in: textView.textContainer!) ?? .zero
      if rect.width > 0.5 || rect.height > 0.5 {
        let inWindow = textView.convert(rect, to: nil)
        return window.convertToScreen(inWindow)
      }
    }
    return window.convertToScreen(view.convert(view.bounds, to: nil))
  }
}

/// The quote affordance: one small capsule over the selected text.
struct AddToChatPill: View {
  let add: () -> Void

  var body: some View {
    Button(action: add) {
      HStack(spacing: 6) {
        Text("Add to chat").font(Theme.Typography.byline)
          .foregroundStyle(Theme.Palette.textPrimary)
        Text("⌘L")
          .font(Theme.Typography.micro)
          .foregroundStyle(Theme.Palette.textSecondary)
          .padding(.horizontal, 4)
          .padding(.vertical, 1)
          .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: 4))
          .overlay(
            RoundedRectangle(cornerRadius: 4)
              .strokeBorder(Theme.Palette.hairline, lineWidth: 1))
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      // A solid plate, not a material: the pill floats over text, and a blur
      // would smear the words it is meant to sit above.
      .background(Theme.Palette.surfaceRaised, in: Capsule())
      .overlay(Capsule().strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1))
      .contentShape(Capsule())
    }
    .buttonStyle(PressableButtonStyle(scale: 0.96))
    .accessibilityLabel("Add selection to chat")
    .help("Quote the selection in the message box (⌘L)")
  }
}
