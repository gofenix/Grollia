import AppKit
import ApplicationServices

/// Resolved elements stay local to a synchronous section of the executor's worker task.
public protocol BackgroundAXTarget {
  var context: DesktopTargetContext { get }
  func perform(_ action: String) -> AXError
  func setValue(_ text: String) -> AXError
  func readValue() -> String?
}

public protocol BackgroundAXProviding: Sendable {
  func resolve(_ command: DesktopCommand) -> (any BackgroundAXTarget)?
}

public struct BackgroundAXExecutor: DesktopActionExecuting {
  private let provider: any BackgroundAXProviding

  public init(provider: (any BackgroundAXProviding)? = nil) {
    self.provider = provider ?? SystemBackgroundAXProvider()
  }

  @concurrent public func target(for command: DesktopCommand) async -> DesktopTargetContext? {
    guard command.kind.supportsBackgroundAX else { return nil }
    return provider.resolve(command)?.context
  }

  @concurrent public func execute(_ command: DesktopCommand, context: DesktopTargetContext,
    permit: DesktopDispatchPermit
  ) async -> DesktopReceiptStatus {
    guard permit.isValid else { return .cancelled }
    guard permit.mode != .guideOnly, command.kind.supportsBackgroundAX else { return .rejected }
    guard let target = provider.resolve(command), target.context == context else { return .staleObservation }
    guard permit.isValid else { return .cancelled }
    let result: AXError
    switch command.kind {
    case .axClick: result = target.perform(kAXPressAction)
    case .axShowMenu: result = target.perform(kAXShowMenuAction)
    case .axScroll:
      guard let delta = command.scrollDeltaY, delta.isFinite, delta != 0 else { return .rejected }
      result = target.perform(delta > 0 ? "AXScrollUpByPage" : "AXScrollDownByPage")
    case .axSetText:
      guard let text = command.text else { return .rejected }
      result = target.setValue(text)
      if result == .success && target.readValue() != text { return .outcomeUnknown }
    default: return .rejected
    }
    return result == .success ? .executed : result == .cannotComplete ? .outcomeUnknown : .rejected
  }
}

extension DesktopActionKind {
  var supportsBackgroundAX: Bool {
    switch self {
    case .axClick, .axShowMenu, .axScroll, .axSetText: true
    default: false
    }
  }
}

private struct SystemBackgroundAXTarget: BackgroundAXTarget {
  let context: DesktopTargetContext
  let element: AXUIElement

  func perform(_ action: String) -> AXError {
    AXUIElementPerformAction(element, action as CFString)
  }

  func setValue(_ text: String) -> AXError {
    AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString)
  }

  func readValue() -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success else { return nil }
    return value as? String
  }
}

private struct SystemBackgroundAXProvider: BackgroundAXProviding {
  func resolve(_ command: DesktopCommand) -> (any BackgroundAXTarget)? {
    guard AXIsProcessTrusted(), command.nodeID?.isEmpty == false || command.expectedLabel?.isEmpty == false
      || command.targetBounds?.count == 4 else { return nil }
    let app: NSRunningApplication?
    if let pid = command.targetPID {
      guard pid > 0 else { return nil }
      app = NSRunningApplication(processIdentifier: pid)
    } else if let bundle = command.targetBundleID {
      let matches = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
      guard matches.count == 1 else { return nil }
      app = matches.first
    } else {
      app = NSWorkspace.shared.frontmostApplication
    }
    guard let app, !app.isTerminated, command.targetBundleID == nil || app.bundleIdentifier == command.targetBundleID
    else { return nil }
    let pid = app.processIdentifier
    let root = AXUIElementCreateApplication(pid)
    let inspector = AXTargetInspector(deadline: .now.advanced(by: .milliseconds(500)))
    guard var stack = inspector.attribute(root, kAXWindowsAttribute) as? [AXUIElement],
      stack.count <= 512 else { return nil }
    var remaining = 512
    var match: AXUIElement?
    while let node = stack.popLast() {
      guard remaining > 0, inspector.available else { return nil }
      remaining -= 1
      if matches(command, node, inspector) {
        guard match == nil else { return nil }
        match = node
      }
      if let children = inspector.attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
        guard children.count + stack.count <= remaining else { return nil }
        stack.append(contentsOf: children)
      }
    }
    var actual: pid_t = 0
    guard let match, inspector.available, AXUIElementGetPid(match, &actual) == .success, actual == pid,
      let context = inspector.context(command, node: match), inspector.available else { return nil }
    return SystemBackgroundAXTarget(context: context, element: match)
  }

  private func matches(_ command: DesktopCommand, _ node: AXUIElement, _ inspector: AXTargetInspector) -> Bool {
    if let id = command.nodeID, inspector.attribute(node, kAXIdentifierAttribute) as? String != id { return false }
    if let label = command.expectedLabel,
      inspector.attribute(node, kAXTitleAttribute) as? String != label,
      inspector.attribute(node, kAXDescriptionAttribute) as? String != label { return false }
    if let frame = command.targetBounds, inspector.bounds(node) != frame { return false }
    return true
  }
}
