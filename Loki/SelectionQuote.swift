import AppKit
import SwiftUI

struct QuoteSelection: Equatable {
  var text: String
  var rect: CGRect
  var container: CGSize
}

struct TranscriptSelectionProbe: NSViewRepresentable {
  let onChange: (QuoteSelection?) -> Void

  func makeNSView(context: Context) -> Probe { Probe() }

  func updateNSView(_ view: Probe, context: Context) {
    view.onChange = onChange
    view.connect()
  }

  static func dismantleNSView(_ view: Probe, coordinator: ()) { view.disconnect() }

  final class Probe: NSView {
    var onChange: ((QuoteSelection?) -> Void)?
    private var watcher: SelectionWatcher?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      connect()
      if watcher == nil, window != nil { DispatchQueue.main.async { [weak self] in self?.connect() } }
    }

    override func viewDidMoveToSuperview() {
      super.viewDidMoveToSuperview()
      connect()
    }

    override func layout() {
      super.layout()
      if watcher == nil { connect() }
    }

    func connect() {
      guard window != nil, let scroll = enclosingScrollView else {
        disconnect()
        return
      }
      if watcher?.transcript !== scroll {
        disconnect()
        watcher = SelectionWatcher(transcript: scroll)
        watcher?.start()
      }
      watcher?.onChange = onChange
    }

    func disconnect() {
      watcher?.stop()
      watcher = nil
    }
  }
}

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
    if let clip = transcript?.contentView {
      clip.postsBoundsChangedNotifications = true
      NotificationCenter.default.addObserver(
        self, selector: #selector(viewportChanged), name: NSView.boundsDidChangeNotification,
        object: clip)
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

  @objc private func viewportChanged() {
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
      // Track selection while AppKit’s drag loop bypasses the event monitor.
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
    if let responder = window.firstResponder as? NSView,
      responder === root || responder.isDescendant(of: root)
    {
      found = Self.selection(in: responder, window: window)
    }
    guard var selection = found ?? Self.scan(root, window: window) else { return report(nil) }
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

  // Both SwiftUI Text and NSTextView can expose accessibility selection.
  private static func scan(_ view: NSView, window: NSWindow) -> QuoteSelection? {
    selection(in: view, window: window) ?? view.subviews.lazy.compactMap { scan($0, window: window) }.first
  }

  private static func selection(in view: NSView, window: NSWindow) -> QuoteSelection? {
    guard view.responds(to: #selector(NSAccessibilityProtocol.accessibilitySelectedText)),
      let text = view.accessibilitySelectedText(),
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return QuoteSelection(text: text, rect: screenRect(in: view, window: window), container: .zero)
  }

  // Use the view bounds when a per-range accessibility frame is unavailable.
  private static func screenRect(in view: NSView, window: NSWindow) -> CGRect {
    let range = view.accessibilitySelectedTextRange()
    if range.length > 0, let line = view as? NSAccessibilityNavigableStaticText {
      let frame = line.accessibilityFrame(for: range)
      if frame.width > 0.5 || frame.height > 0.5 { return frame }
    }
    if range.length > 0, let textView = view as? NSTextView,
      let container = textView.textContainer {
      let glyphRange = textView.layoutManager?.glyphRange(
        forCharacterRange: range, actualCharacterRange: nil) ?? range
      let rect = textView.layoutManager?.boundingRect(
        forGlyphRange: glyphRange, in: container) ?? .zero
      if rect.width > 0.5 || rect.height > 0.5 {
        let inWindow = textView.convert(rect, to: nil)
        return window.convertToScreen(inWindow)
      }
    }
    return window.convertToScreen(view.convert(view.bounds, to: nil))
  }
}

struct AddToChatPill: View {
  let add: () -> Void

  var body: some View {
    Button(action: add) {
      HStack(spacing: 6) {
        Text("引用").font(Theme.Typography.byline).foregroundStyle(Theme.Palette.textPrimary)
        Text("⌘L").font(Theme.Typography.micro).foregroundStyle(Theme.Palette.textSecondary)
          .padding(.horizontal, 4).padding(.vertical, 1)
          .background(Theme.Palette.surface, in: RoundedRectangle(cornerRadius: 4))
          .overlay(RoundedRectangle(cornerRadius: 4)
              .strokeBorder(Theme.Palette.hairline, lineWidth: 1))
      }
      .padding(.horizontal, 10).padding(.vertical, 6)
      .contentShape(Capsule())
      .glassEffect(.regular.tint(Theme.Palette.glassTint).interactive(), in: .capsule)
      .shadow(color: Theme.Palette.composerShadow, radius: 6, y: 2)
    }
    .buttonStyle(PressableButtonStyle(scale: 0.96)).accessibilityLabel("引用选中内容到输入框").help("将选中内容引用到输入框（⌘L）")
  }
}

struct LocalKeyMonitor: NSViewRepresentable {
  struct Paste {
    let accept: () -> Bool
    let hasImage: () -> Bool
  }
  var paste: Paste? = nil
  let handle: (NSEvent, NSWindow) -> Bool

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    context.coordinator.start(host: view)
    return view
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func updateNSView(_ view: NSView, context: Context) {
    let coordinator = context.coordinator
    coordinator.handle = handle
    let wasEnabled = coordinator.paste != nil
    coordinator.paste = paste
    if paste == nil { coordinator.restoreMenu() }
    else if !wasEnabled { coordinator.retarget(NSApp.mainMenu) }
  }

  static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.stop() }

  @MainActor final class Coordinator: NSObject {
    private weak var host: NSView?
    private var monitor: Any?
    private var pasteItems: [PasteItem] = []
    var paste: Paste?
    var handle: ((NSEvent, NSWindow) -> Bool)?

    func start(host: NSView) {
      self.host = host
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        let handled = MainActor.assumeIsolated {
          guard let window = self?.host?.window, NSApp.keyWindow === window,
            event.window == nil || event.window === window else { return false }
          return self?.handle?(event, window) == true
        }
        return handled ? nil : event
      }
      let center = NotificationCenter.default
      center.addObserver(self, selector: #selector(menuBegan(_:)),
        name: NSMenu.didBeginTrackingNotification, object: nil)
      center.addObserver(self, selector: #selector(menuEnded),
        name: NSMenu.didEndTrackingNotification, object: nil)
    }

    func stop() {
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      NotificationCenter.default.removeObserver(self)
      restoreMenu()
    }

    @objc private func menuBegan(_ note: Notification) { retarget(note.object as? NSMenu) }
    @objc private func menuEnded() {
      restoreMenu()
      retarget(NSApp.mainMenu)
    }

    // Edit > Paste must validate even when the field editor only accepts text.
    func retarget(_ menu: NSMenu?) {
      guard let paste, let window = host?.window, NSApp.keyWindow === window, let menu else { return }
      for item in menu.items {
        if item.action == #selector(NSText.paste(_:)) {
          pasteItems.append(PasteItem(item: item, target: item.target,
            action: item.action, enabled: item.isEnabled))
          item.target = self
          item.action = #selector(pasteFromMenu(_:))
        }
        if item.target === self, item.action == #selector(pasteFromMenu(_:)), paste.hasImage() {
          item.isEnabled = true
        }
        retarget(item.submenu)
      }
    }

    func restoreMenu() {
      for saved in pasteItems {
        guard let item = saved.item, item.target === self else { continue }
        item.target = saved.target
        item.action = saved.action
        item.isEnabled = saved.enabled
      }
      pasteItems.removeAll()
    }

    @objc private func pasteFromMenu(_ sender: Any?) {
      if host?.window === NSApp.keyWindow, paste?.accept() == true { return }
      NSApp.sendAction(#selector(NSText.paste(_:)), to: NSApp.keyWindow?.firstResponder, from: sender)
    }

    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
      if host?.window === NSApp.keyWindow, paste?.hasImage() == true { return true }
      return NSPasteboard.general.availableType(from: [.string, .rtf, .rtfd]) != nil
    }

    private struct PasteItem {
      weak var item: NSMenuItem?
      let target: AnyObject?
      let action: Selector?
      let enabled: Bool
    }
  }
}
