import AppKit
import ApplicationServices
import Foundation
import Synchronization

public final class DesktopDispatchPermit: Sendable {
  private let valid = Mutex(true)
  let mode: SkydiveControlMode
  public init(mode: SkydiveControlMode = .fullControl) { self.mode = mode }
  public var isValid: Bool { valid.withLock { $0 } && !Task.isCancelled }
  func invalidate() { valid.withLock { $0 = false } }
  func post(_ body: () -> Void) -> Bool {
    valid.withLock {
      guard $0 && !Task.isCancelled else { return false }
      body()
      return true
    }
  }
}

public protocol DesktopActionExecuting: Sendable {
  func target(for command: DesktopCommand) async -> DesktopTargetContext?
  func execute(
    _ command: DesktopCommand, context: DesktopTargetContext,
    permit: DesktopDispatchPermit
  ) async -> DesktopReceiptStatus
  func releaseAll() -> [String]
}

extension DesktopActionExecuting {
  public func target(for command: DesktopCommand) async -> DesktopTargetContext? { nil }
  public func releaseAll() -> [String] { [] }
}

// Both routes use the same live safety context, including ancestor and sibling labels.
final class AXTargetInspector {
  private let deadline: ContinuousClock.Instant?
  private var failed = false
  init(deadline: ContinuousClock.Instant? = nil) { self.deadline = deadline }
  var available: Bool { !failed && !Task.isCancelled && (deadline.map { .now < $0 } ?? true) }

  func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    if let deadline {
      guard available else { return nil }
      let remaining = ContinuousClock.now.duration(to: deadline).components
      let seconds = Float(remaining.attoseconds) / 1e18
      guard seconds > 0, AXUIElementSetMessagingTimeout(element, min(0.1, seconds)) == .success
      else { failed = true; return nil }
    }
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    if deadline != nil && ![.success, .attributeUnsupported, .noValue].contains(result) { failed = true }
    guard result == .success else { return nil }
    return value
  }

  private func element(_ value: CFTypeRef?) -> AXUIElement? {
    guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
  }

  func bounds(_ node: AXUIElement) -> [Double]? {
    var p = CGPoint.zero
    var s = CGSize.zero
    guard let position = attribute(node, kAXPositionAttribute), let size = attribute(node, kAXSizeAttribute),
      CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
      AXValueGetValue(position as! AXValue, .cgPoint, &p),
      AXValueGetValue(size as! AXValue, .cgSize, &s)
    else { return nil }
    return [p.x, p.y, p.x + s.width, p.y + s.height]
  }

  func point(_ c: DesktopCommand) -> CGPoint? {
    if c.kind == .pointerScroll, c.pointX == nil, c.pointY == nil, c.targetBounds == nil {
      return CGEvent(source: nil)?.location
    }
    if let x = c.pointX, let y = c.pointY, x.isFinite, y.isFinite { return CGPoint(x: x, y: y) }
    guard let b = c.targetBounds, b.count == 4, b.allSatisfy(\.isFinite), b[2] > b[0], b[3] > b[1] else { return nil }
    return CGPoint(x: b[0] / 2 + b[2] / 2, y: b[1] / 2 + b[3] / 2)
  }

  // Native AX identifiers are scoped to the focused window. Refuse ambiguous
  // or excessively large trees instead of guessing which control was meant.
  private func namedNode(_ id: String, system: AXUIElement) -> AXUIElement? {
    guard !id.isEmpty, let app = element(attribute(system, kAXFocusedApplicationAttribute)),
      let window = element(attribute(app, kAXFocusedWindowAttribute))
    else { return nil }
    var stack = [window]
    var result: AXUIElement?
    var remaining = 512
    let deadline = ContinuousClock.now.advanced(by: .seconds(1))
    while let item = stack.popLast() {
      guard remaining > 0, ContinuousClock.now < deadline, !Task.isCancelled else { return nil }
      remaining -= 1
      if attribute(item, kAXIdentifierAttribute) as? String == id {
        guard result == nil else { return nil }
        result = item
      }
      if let children = attribute(item, kAXChildrenAttribute) as? [AXUIElement] {
        guard children.count + stack.count <= remaining else { return nil }
        stack.append(contentsOf: children)
      }
    }
    return result
  }

  func resolve(_ c: DesktopCommand) -> (DesktopTargetContext, AXUIElement?)? {
    guard AXIsProcessTrusted() else { return nil }
    if c.kind == .openApp {
      guard let name = c.appName, !name.isEmpty, !name.hasPrefix("-"), !name.contains("/") else { return nil }
      return (.init(label: name), nil)
    }
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.3)
    var hit: AXUIElement?
    if c.kind == .typeText || c.kind == .keyCombo {
      hit = element(attribute(system, kAXFocusedUIElementAttribute))
    } else if let point = point(c) {
      AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit)
    }
    if hit == nil, let id = c.nodeID, [.axClick, .axShowMenu, .axFocus, .axSetText, .axScroll].contains(c.kind) {
      hit = namedNode(id, system: system)
    }
    guard let node = hit, let context = context(c, node: node) else { return nil }
    return (context, node)
  }

  static func isProtected(roles: [String], bundleID: String?) -> Bool {
    if roles.contains(kAXSecureTextFieldSubrole) { return true }
    switch bundleID?.lowercased() {
    case "com.apple.securityagent", "com.apple.authorizationhost", "com.apple.coreauthui",
      "com.apple.localauthentication.uiagent", "com.apple.loginwindow", "com.apple.netauthagent",
      "com.apple.securityagenthelper.arm64", "com.apple.securityagenthelper.x86_64",
      "com.apple.authorizationhosthelper.arm64", "com.apple.authorizationhosthelper.x86_64": return true
    default: return false
    }
  }

  func context(_ c: DesktopCommand, node: AXUIElement) -> DesktopTargetContext? {
    func strings(_ item: AXUIElement, _ keys: [String]) -> [String] {
      keys.compactMap { attribute(item, $0) as? String }.filter { !$0.isEmpty }
    }
    var pid: pid_t = 0
    guard AXUIElementGetPid(node, &pid) == .success else { return nil }
    let roles = strings(node, [kAXRoleAttribute, kAXSubroleAttribute])
    let protected = Self.isProtected(roles: roles, bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
    let labels = strings(node, [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute])
    var context = labels + roles
    if !protected {
      context += strings(node, [kAXValueAttribute]).map { String($0.prefix(2048)) }
    }
    // Amounts and recipients are often sibling static text in a confirmation dialog.
    if let container = element(attribute(node, kAXParentAttribute)),
      let siblings = attribute(container, kAXChildrenAttribute) as? [AXUIElement], siblings.count <= 32
    {
      for sibling in siblings where attribute(sibling, kAXRoleAttribute) as? String == kAXStaticTextRole {
        context += strings(sibling, [kAXTitleAttribute, kAXValueAttribute]).map { String($0.prefix(512)) }
      }
    }
    var parent = node
    for _ in 0..<5 {
      guard let next = element(attribute(parent, kAXParentAttribute)) else { break }
      context += strings(next, [kAXTitleAttribute, kAXDescriptionAttribute])
      parent = next
    }
    let id = attribute(node, kAXIdentifierAttribute) as? String
    if let requestedID = c.nodeID, requestedID != id { return nil }
    if !protected, let expected = c.expectedLabel, !labels.contains(expected),
      attribute(node, kAXValueAttribute) as? String != expected
    {
      return nil
    }
    let frame = bounds(node)
    if let expected = c.targetBounds, expected != frame { return nil }
    return .init(
      label: labels.first ?? context.first ?? "", containerContext: context.joined(separator: "\n"),
      bounds: frame, nodeID: id, identity: "\(pid):\(CFHash(node))", isProtected: protected)
  }
}

public final class MacDesktopExecutor: DesktopActionExecuting {
  private let tracker = MacInputHoldTracker()
  private let onHighlight: (@Sendable (CGRect, String) -> Void)?

  private let glideHandler: Mutex<(@Sendable (DesktopCursorGlide) -> Void)?>
  func setCursorHandler(_ callback: (@Sendable (DesktopCursorGlide) -> Void)?) {
    glideHandler.withLock { $0 = callback }
  }
  private let background: BackgroundAXExecutor

  public init(onHighlight: (@Sendable (CGRect, String) -> Void)? = nil,
    onCursorGlide: (@Sendable (DesktopCursorGlide) -> Void)? = nil,
    background: BackgroundAXExecutor = .init()
  ) {
    self.background = background
    glideHandler = Mutex(onCursorGlide)
    self.onHighlight = onHighlight
  }

  @concurrent public func target(for command: DesktopCommand) async -> DesktopTargetContext? {
    await target(for: command, mode: .fullControl)
  }

  @concurrent func target(for command: DesktopCommand, mode: SkydiveControlMode) async -> DesktopTargetContext? {
    if command.targetBundleID != nil || command.targetPID != nil ||
      (mode == .backgroundOnly && command.kind != .openApp) {
      return await background.target(for: command)
    }
    return AXTargetInspector().resolve(command)?.0
  }

  private func post(_ event: CGEvent) {
    event.setIntegerValueField(.eventSourceUserData, value: MacSyntheticEventTag)
    event.post(tap: .cghidEventTap)
  }

  public func releaseAll() -> [String] {
    tracker.releaseAll { input in
      let event: CGEvent?
      switch input {
      case .mouse(let button):
        event = CGEvent(
          mouseEventSource: nil, mouseType: button == 0 ? .leftMouseUp : .rightMouseUp,
          mouseCursorPosition: CGEvent(source: nil)?.location ?? .zero, mouseButton: button == 0 ? .left : .right)
      case .modifier(let key), .key(let key):
        event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)
      }
      if let event {
        event.flags = []
        post(event)
      }
    }
  }

  @concurrent public func execute(
    _ c: DesktopCommand, context: DesktopTargetContext,
    permit: DesktopDispatchPermit
  ) async -> DesktopReceiptStatus {
    guard permit.isValid else { return .cancelled }
    guard permit.mode != .guideOnly else { return .rejected }
    if let b = context.bounds, b.count == 4 {
      onHighlight?(CGRect(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1]), context.label)
    }
    if c.targetBundleID != nil || c.targetPID != nil || (permit.mode == .backgroundOnly && c.kind != .openApp) {
      return await background.execute(c, context: context, permit: permit)
    }
    let inspector = AXTargetInspector()
    guard let (current, node) = inspector.resolve(c), current == context else { return .staleObservation }
    var destination: CGPoint?
    if [.pointerClick, .pointerRightClick, .pointerDoubleClick, .pointerScroll].contains(c.kind) {
      guard let point = inspector.point(c), let origin = CGEvent(source: nil)?.location else { return .rejected }
      if c.kind == .pointerScroll {
        guard let delta = c.scrollDeltaY, let amount = Int32(exactly: delta.rounded()), amount != 0 else { return .rejected }
      }
      destination = point
      let glide = DesktopCursorGlide(from: origin, to: point, actionLabel: c.summary ?? context.label,
        isClick: c.kind != .pointerScroll, durationMs: 120)
      glideHandler.withLock { $0 }?(glide)
      if origin != point {
        guard await Self.glide(glide, permit: permit, move: { position in
          guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
            mouseCursorPosition: position, mouseButton: .left) else { return false }
          return permit.post { self.post(event) }
        }) else { return .cancelled }
      }
      // Hover can change the control beneath the pointer.
      guard inspector.resolve(c)?.0 == context else { return .staleObservation }
    }
    guard permit.isValid else { return .cancelled }
    defer { _ = releaseAll() }
    switch c.kind {
    case .openApp:
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
      process.arguments = (permit.mode == .backgroundOnly ? ["-g"] : []) + ["-a", context.label]
      guard permit.isValid else { return .cancelled }
      do { try process.run() } catch { return .rejected }
      process.waitUntilExit()
      return process.terminationStatus == 0 ? .executed : .outcomeUnknown
    case .axClick, .axShowMenu, .axFocus, .axSetText, .axScroll:
      guard let node else { return .rejected }
      let result: AXError
      switch c.kind {
      case .axShowMenu: result = AXUIElementPerformAction(node, kAXShowMenuAction as CFString)
      case .axFocus: result = AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue)
      case .axSetText:
        guard let text = c.text else { return .rejected }
        result = AXUIElementSetAttributeValue(node, kAXValueAttribute as CFString, text as CFString)
      case .axScroll:
        guard let delta = c.scrollDeltaY, delta != 0 else { return .rejected }
        result = AXUIElementPerformAction(node, (delta > 0 ? "AXScrollUpByPage" : "AXScrollDownByPage") as CFString)
      default: result = AXUIElementPerformAction(node, kAXPressAction as CFString)
      }
      return result == .success ? .executed : result == .cannotComplete ? .outcomeUnknown : .rejected
    case .pointerScroll:
      guard let delta = c.scrollDeltaY, let amount = Int32(exactly: delta.rounded()), amount != 0,
        let point = destination,
        let event = CGEvent(
          scrollWheelEvent2Source: nil, units: .pixel,
          wheelCount: 1, wheel1: amount, wheel2: 0, wheel3: 0)
      else { return .rejected }
      event.location = point
      return permit.post({ post(event) }) ? .executed : .cancelled
    case .pointerClick, .pointerDoubleClick, .pointerRightClick:
      guard let point = destination else { return .rejected }
      let right = c.kind == .pointerRightClick
      let input = MacInputHoldTracker.Input.mouse(right ? 1 : 0)
      for count in 1...(c.kind == .pointerDoubleClick ? 2 : 1) {
        guard
          let down = CGEvent(
            mouseEventSource: nil, mouseType: right ? .rightMouseDown : .leftMouseDown,
            mouseCursorPosition: point, mouseButton: right ? .right : .left),
          let up = CGEvent(
            mouseEventSource: nil, mouseType: right ? .rightMouseUp : .leftMouseUp,
            mouseCursorPosition: point, mouseButton: right ? .right : .left)
        else { return .outcomeUnknown }
        for event in [down, up] { event.setIntegerValueField(.mouseEventClickState, value: Int64(count)) }
        guard permit.post({ tracker.down(input) { post(down) } }) else { return .cancelled }
        tracker.up(input) { post(up) }
      }
      return .executed
    case .typeText:
      guard let text = c.text, !text.isEmpty else { return .rejected }
      let completed = Self.forEachUnicodeChunk(text) { chunk in
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
        else { return false }
        for event in [down, up] {
          event.flags = []
          event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
        }
        guard permit.post({ tracker.down(.key(0)) { post(down) } }) else { return false }
        tracker.up(.key(0)) { post(up) }
        return true
      }
      return completed ? .executed : .outcomeUnknown
    case .keyCombo:
      return combo(c.keyCombo ?? [], permit)
    }
  }

  static func glide(_ glide: DesktopCursorGlide, permit: DesktopDispatchPermit,
    move: @Sendable (CGPoint) -> Bool
  ) async -> Bool {
    let start = ContinuousClock.now
    for step in 1...15 {
      guard permit.isValid else { return false }
      do { try await Task.sleep(until: start.advanced(by: .milliseconds(glide.durationMs * step / 15)),
        tolerance: .zero, clock: .continuous) } catch { return false }
      guard permit.isValid else { return false }
      let t = Double(step) / 15
      let progress = t * t * (3 - 2 * t)
      guard move(CGPoint(x: glide.from.x + (glide.to.x - glide.from.x) * progress,
        y: glide.from.y + (glide.to.y - glide.from.y) * progress)) else { return false }
    }
    return true
  }

  // Never divide a UTF-16 surrogate pair between Quartz events.
  static func forEachUnicodeChunk(_ text: String, emit: ([UInt16]) -> Bool) -> Bool {
    var chunk: [UInt16] = []
    for scalar in text.unicodeScalars {
      if chunk.count + scalar.utf16.count > 16 {
        guard emit(chunk) else { return false }
        chunk.removeAll(keepingCapacity: true)
      }
      chunk.append(contentsOf: scalar.utf16)
    }
    return chunk.isEmpty || emit(chunk)
  }

  // ANSI physical key positions, independent of the active text input method.
  static let keys: [String: UInt16] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11,
    "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21,
    "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31,
    "u": 32, "[": 33, "i": 34, "p": 35, "enter": 36, "return": 36, "l": 37, "j": 38, "'": 39,
    "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48,
    "space": 49, "`": 50, "delete": 51, "esc": 53, "escape": 53, "left": 123, "right": 124,
    "down": 125, "up": 126,
  ]

  private func combo(_ names: [String], _ permit: DesktopDispatchPermit) -> DesktopReceiptStatus {
    let modifiers: [String: (UInt16, CGEventFlags)] = [
      "cmd": (55, .maskCommand), "shift": (56, .maskShift),
      "opt": (58, .maskAlternate), "ctrl": (59, .maskControl), "command": (55, .maskCommand),
      "option": (58, .maskAlternate), "control": (59, .maskControl),
    ]
    guard let last = names.last, let code = Self.keys[last.lowercased()],
      names.dropLast().allSatisfy({ modifiers[$0.lowercased()] != nil })
    else { return .rejected }
    var flags: CGEventFlags = []
    for name in names.dropLast() {
      guard let (key, mask) = modifiers[name.lowercased()], !flags.contains(mask),
        let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true)
      else { return .rejected }
      flags.insert(mask)
      event.flags = flags
      guard permit.post({ tracker.down(.modifier(key)) { post(event) } }) else { return .cancelled }
    }
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
      let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
    else { return .rejected }
    down.flags = flags
    up.flags = flags
    guard permit.post({ tracker.down(.key(code)) { post(down) } }) else { return .cancelled }
    tracker.up(.key(code)) { post(up) }
    return .executed
  }
}
