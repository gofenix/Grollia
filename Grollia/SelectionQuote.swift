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

/// Watches the transcript for a text selection and reports where it sits, so the
/// conversation can offer "Add to chat" over it.
///
/// SwiftUI's `textSelection(.enabled)` keeps its selection private, but it is
/// drawn by an AppKit view (`AppKitTextInteractionView`) that conforms to
/// `NSAccessibilityProtocol` and `NSAccessibilityNavigableStaticText`. Reading
/// the selection through those protocols stays on public API, and polling ten
/// times a second is enough because a selection cannot change without a pointer
/// or a keyboard event.
struct SelectionWatcher: NSViewRepresentable {
  let onChange: (QuoteSelection?) -> Void

  func makeNSView(context: Context) -> WatcherView {
    let view = WatcherView()
    view.onChange = onChange
    view.start()
    return view
  }

  func updateNSView(_ view: WatcherView, context: Context) {
    view.onChange = onChange
  }

  static func dismantleNSView(_ view: WatcherView, coordinator: ()) {
    view.stop()
  }

  final class WatcherView: NSView {
    var onChange: ((QuoteSelection?) -> Void)?

    private var timer: Timer?
    private var last: QuoteSelection?

    /// Match SwiftUI's top-left origin so the reported rect can be used as an
    /// overlay offset directly.
    override var isFlipped: Bool { true }

    func start() {
      let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.poll() }
      }
      RunLoop.main.add(timer, forMode: .common)
      self.timer = timer
    }

    func stop() {
      timer?.invalidate()
      timer = nil
      report(nil)
    }


    private func poll() {
      guard let window, let root = window.contentView else { return report(nil) }
      var found: QuoteSelection?
      Self.scan(root, window: window, into: &found)
      guard var selection = found else { return report(nil) }
      selection.rect = convert(window.convertFromScreen(selection.rect), from: nil)
      selection.container = bounds.size
      report(selection)
    }

    private func report(_ selection: QuoteSelection?) {
      guard selection != last else { return }
      last = selection
      onChange?(selection)
    }

    private static func scan(_ view: NSView, window: NSWindow, into found: inout QuoteSelection?) {
      if found != nil { return }
      if String(describing: type(of: view)).contains("TextInteraction"),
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
      if range.length > 0,
        view.responds(to: Selector(("accessibilityFrameForRange:"))),
        let line = view as? NSAccessibilityNavigableStaticText
      {
        let frame = line.accessibilityFrame(for: range)
        if frame.width > 0.5 || frame.height > 0.5 { return frame }
      }
      return window.convertToScreen(view.convert(view.bounds, to: nil))
    }
  }
}

/// The quote affordance: one small capsule over the selected text.
struct AddToChatPill: View {
  let add: () -> Void

  var body: some View {
    Button(action: add) {
      HStack(spacing: 6) {
        Text("Add to chat").font(.system(size: 12, weight: .medium))
        Text("⌘L")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(.secondary)
          .padding(.horizontal, 4)
          .padding(.vertical, 1)
          .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background(.regularMaterial, in: Capsule())
      .overlay(Capsule().stroke(.primary.opacity(0.12), lineWidth: 1))
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Add selection to chat")
    .help("Quote the selection in the message box (⌘L)")
  }
}
