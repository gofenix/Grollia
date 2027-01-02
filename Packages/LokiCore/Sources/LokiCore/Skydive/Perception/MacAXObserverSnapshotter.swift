import AppKit
import ApplicationServices
import Synchronization

struct AXRawNode: Sendable {
  var role: String
  var subrole = "", title = "", value = "", hint = ""
  var bounds: [Double] = []
  var clickable = false, editable = false, focused = false
  var children: [AXRawNode] = []

  var secure: Bool {
    let label = [role, subrole, title, hint].joined(separator: " ").lowercased()
    return ["securetextfield", "password", "passcode", "one-time", "one time", "onetime",
            "verification code", "security code", "otp", "密码", "验证码"].contains { label.contains($0) }
  }
}

struct AXSnapshot: Sendable {
  var app = "", bundle = "", window = ""
  var nodes: [ScreenAXNode] = []
  var truncated = false, available = false
  var needsVisionFallback: Bool { available && nodes.count < 3 }
}

public enum AXChangeSignal: Sendable { case activation, focus, window, title }

public struct MacAXObserverSnapshotter: Sendable {
  private let busy = ReadGate()
  private final class ReadGate: Sendable { let value = Mutex(false) }
  public init() {}

  /// A blocked IPC call may outlive the deadline. Allow only one outstanding reader.
  func snapshot(targetBundleID: String? = nil, targetPID: Int32? = nil) async -> AXSnapshot {
    await boundedRead { Self.read(targetBundleID, targetPID) }
  }

  func boundedRead(timeout: Duration = .milliseconds(1500),
                   read: @escaping @Sendable () -> AXSnapshot) async -> AXSnapshot {
    guard busy.value.withLock({ if $0 { return false }; $0 = true; return true }) else {
      return AXSnapshot(truncated: true)
    }
    let (stream, output) = AsyncStream<AXSnapshot>.makeStream()
    let timer = Task {
      try await Task.sleep(for: timeout)
      output.finish()
    }
    defer { timer.cancel() }
    DispatchQueue.global(qos: .userInitiated).async {
      let result = read()
      busy.value.withLock { $0 = false }
      output.yield(result)
      output.finish()
    }
    return await stream.first(where: { _ in true }) ?? AXSnapshot(truncated: true)
  }

  static func prune(_ root: AXRawNode) -> AXSnapshot {
    traverse(root, describe: { $0 }, children: { node, _ in node.children })
  }

  private static func traverse<Element>(
    _ root: Element, describe: (Element) -> AXRawNode,
    children: (Element, Int) -> [Element]
  ) -> AXSnapshot {
    let deadline = ContinuousClock.now + .milliseconds(1450)
    var result = AXSnapshot(available: true)
    var remaining = 1500
    func visit(_ element: Element, depth: Int) {
      guard remaining > 0, result.nodes.count < 120, .now < deadline else {
        result.truncated = true
        return
      }
      remaining -= 1
      let n = describe(element)
      let secure = n.secure
      if n.clickable || n.editable || n.focused || secure || !n.title.isEmpty || !n.value.isEmpty {
        result.nodes.append(.init(
          id: "n\(result.nodes.count + 1)", role: n.role, title: String(n.title.prefix(200)),
          value: String(n.value.prefix(300)), bounds: n.bounds, clickable: n.clickable,
          editable: n.editable, focused: n.focused, secureRedacted: secure))
      }
      // Descendant static text can mirror a protected field's contents.
      guard !secure else { return }
      let descendants = children(element, remaining + 1)
      guard depth < 32 else {
        if !descendants.isEmpty { result.truncated = true }
        return
      }
      for child in descendants {
        visit(child, depth: depth + 1)
        if result.truncated && (remaining == 0 || result.nodes.count == 120 || .now >= deadline) {
          break
        }
      }
    }
    visit(root, depth: 0)
    return result
  }

  private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
  }

  fileprivate static func resolve(_ bundle: String?, _ pid: Int32? = nil) -> NSRunningApplication? {
    if let pid {
      guard let app = NSRunningApplication(processIdentifier: pid),
            bundle == nil || app.bundleIdentifier == bundle else { return nil }
      return app
    }
    if let bundle {
      return NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
        .first { !$0.isTerminated && $0.bundleIdentifier == bundle }
    }
    return NSWorkspace.shared.frontmostApplication
  }

  private static func read(_ bundle: String?, _ pid: Int32?) -> AXSnapshot {
    guard let app = resolve(bundle, pid) else { return .init() }
    var result = AXSnapshot(app: app.localizedName ?? "", bundle: app.bundleIdentifier ?? "")
    guard AXIsProcessTrusted() else { return result }
    let application = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(application, 0.15)
    guard let raw = attribute(application, kAXFocusedWindowAttribute)
      ?? attribute(application, kAXMainWindowAttribute)
      ?? (attribute(application, kAXWindowsAttribute) as? [AXUIElement])?.first,
      CFGetTypeID(raw) == AXUIElementGetTypeID() else { return result }
    let window = raw as! AXUIElement
    result.window = attribute(window, kAXTitleAttribute) as? String ?? ""
    let tree = traverse(window, describe: describe) { element, limit in
      var children: CFArray?
      AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, limit, &children)
      return children as? [AXUIElement] ?? []
    }
    result.nodes = tree.nodes
    result.available = true
    result.truncated = tree.truncated
    return result
  }

  private static func describe(_ element: AXUIElement) -> AXRawNode {
    AXUIElementSetMessagingTimeout(element, 0.15)
    let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                 kAXPlaceholderValueAttribute, kAXIdentifierAttribute, kAXFocusedAttribute,
                 kAXPositionAttribute, kAXSizeAttribute, kAXValueAttribute, kAXHelpAttribute]
    var array: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &array) == .success,
          let values = array as? [AnyObject], values.count == names.count else {
      return AXRawNode(role: "")
    }
    func string(_ i: Int) -> String { values[i] as? String ?? "" }
    var n = AXRawNode(role: string(0), subrole: string(1))
    n.title = [string(2), string(3), string(4)].first { !$0.isEmpty } ?? ""
    n.hint = [string(3), string(4), string(5), string(10)].joined(separator: " ")
    n.focused = values[6] as? Bool ?? false
    n.editable = ["AXTextField", "AXTextArea", "AXComboBox", "AXSecureTextField"].contains(n.role)
    n.clickable = ["AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXMenuItem",
                   "AXPopUpButton", "AXMenuButton", "AXTab", "AXSwitch"].contains(n.role)
    if !n.secure { n.value = (values[9] as? NSNumber)?.stringValue ?? string(9) }
    var point = CGPoint.zero, size = CGSize.zero
    if CFGetTypeID(values[7]) == AXValueGetTypeID(), CFGetTypeID(values[8]) == AXValueGetTypeID(),
       AXValueGetValue(values[7] as! AXValue, .cgPoint, &point),
       AXValueGetValue(values[8] as! AXValue, .cgSize, &size) {
      n.bounds = [point.x, point.y, point.x + size.width, point.y + size.height]
    }
    return n
  }

  public func changes() -> AsyncStream<AXChangeSignal> { changes(targetBundleID: nil) }

  func changes(targetBundleID: String?) -> AsyncStream<AXChangeSignal> {
    let (stream, output) = AsyncStream<AXChangeSignal>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let watcher = AXWatcher()
    output.onTermination = { _ in watcher.stopped.withLock { $0 = true } }
    Thread.detachNewThread { watcher.run(output, bundle: targetBundleID) }
    return stream
  }
}

/// AXObserver and its run-loop source live exclusively on the watcher thread.
private final class AXWatcher: Sendable {
  let stopped = Mutex(false)
  private let pending = Mutex<(signal: AXChangeSignal, time: ContinuousClock.Instant)?>(nil)
  private let rebind = Mutex(true)

  private func signal(_ kind: AXChangeSignal) {
    if kind == .activation || kind == .window { rebind.withLock { $0 = true } }
    pending.withLock { $0 = (kind, .now) }
  }

  func run(_ output: AsyncStream<AXChangeSignal>.Continuation, bundle: String?) {
    let center = NSWorkspace.shared.notificationCenter
    let token = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                   object: nil, queue: nil) { [weak self] event in
      if let bundle {
        let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard app?.bundleIdentifier == bundle else { return }
      }
      self?.signal(.activation) }
    defer { center.removeObserver(token); output.finish() }
    var observer: AXObserver?
    func detach() {
      if let observer {
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
      }
      observer = nil
    }
    defer { detach() }
    while !stopped.withLock({ $0 }) {
      autoreleasepool {
        if rebind.withLock({ let old = $0; $0 = false; return old }) {
          detach()
          if AXIsProcessTrusted(), let pid = MacAXObserverSnapshotter.resolve(bundle)?.processIdentifier {
            observer = bind(pid)
          }
        }
        if observer != nil {
          CFRunLoopRunInMode(.defaultMode, 0.05, true)
        } else { Thread.sleep(forTimeInterval: 0.05) }
        if let change = pending.withLock({ item -> AXChangeSignal? in
          guard let current = item, .now - current.time >= .milliseconds(100) else { return nil }
          item = nil
          return current.signal
        }) { output.yield(change) }
      }
    }
  }

  private func bind(_ pid: pid_t) -> AXObserver? {
    var observer: AXObserver?
    let callback: AXObserverCallback = { _, _, name, context in
      guard let context else { return }
      let watcher = Unmanaged<AXWatcher>.fromOpaque(context).takeUnretainedValue()
      switch name as String {
      case kAXFocusedWindowChangedNotification: watcher.signal(.window)
      case kAXTitleChangedNotification: watcher.signal(.title)
      default: watcher.signal(.focus)
      }
    }
    guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return nil }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.15)
    for name in [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification,
                 kAXTitleChangedNotification] {
      AXObserverAddNotification(observer, app, name as CFString, Unmanaged.passUnretained(self).toOpaque())
    }
    CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
    return observer
  }
}
