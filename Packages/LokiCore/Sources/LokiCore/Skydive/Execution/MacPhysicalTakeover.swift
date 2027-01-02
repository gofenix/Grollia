import ApplicationServices
import Foundation
import Synchronization

public let MacSyntheticEventTag: Int64 = 0x4C4F4B49_41474E54

public struct InputTakeoverPolicy: Sendable {
  public enum Input: Sendable {
    case move(dx: Double, dy: Double)
    case click
    case keyDown(UInt16)
  }
  private var moves: [(UInt64, Double)] = []
  private var escape: UInt64?
  private var syntheticEscape: UInt64?

  public init() {}

  public mutating func process(
    _ input: Input, at ms: UInt64, source: Int64 = 0,
    active: Bool = true
  ) -> PreemptReason? {
    if source == MacSyntheticEventTag {
      if case .keyDown(53) = input { syntheticEscape = ms }
      return nil
    }
    switch input {
    case .move(let dx, let dy):
      guard active else {
        moves.removeAll()
        return nil
      }
      moves.removeAll { ms &- $0.0 > 250 }
      moves.append((ms, hypot(dx, dy)))
      if moves.count >= 3 && moves.reduce(0, { $0 + $1.1 }) >= 12 {
        moves.removeAll()
        return .humanMouseMove
      }
      return nil
    case .keyDown(53):
      if let syntheticEscape, ms &- syntheticEscape <= 80 { return nil }
      if let escape {
        if ms &- escape < 35 { return nil }
        if ms &- escape <= 500 {
          self.escape = nil
          return .doubleEsc
        }
      }
      guard active else { return nil }
      escape = ms
      return .humanClickOrKey
    case .click, .keyDown:
      return active ? .humanClickOrKey : nil
    }
  }
}

public final class MacInputHoldTracker: Sendable {
  public enum Input: Equatable, Sendable {
    case mouse(UInt32)
    case key(UInt16)
    case modifier(UInt16)
  }
  private let held = Mutex<[Input]>([])
  public init() {}

  public func down(_ input: Input, poster: () -> Void = {}) {
    held.withLock {
      if !$0.contains(input) { $0.append(input) }
      poster()
    }
  }

  public func up(_ input: Input, poster: () -> Void) {
    held.withLock {
      guard let index = $0.firstIndex(of: input) else { return }
      $0.remove(at: index)
      poster()
    }
  }

  @discardableResult public func releaseAll(poster: (Input) -> Void) -> [String] {
    held.withLock { inputs in
      defer { inputs.removeAll() }
      return inputs.reversed().map { input in
        poster(input)
        return String(describing: input)
      }
    }
  }
}

// Only the run-loop thread touches the tap and policy. A weak owner lets the
// loop terminate even if no input arrives after the desktop session closes.
public final class MacPhysicalTakeoverMonitor: Sendable {
  private final class Listener {
    var policy = InputTakeoverPolicy()
    var tap: CFMachPort?
    let callback: @Sendable (PreemptReason) -> Void
    let active: @Sendable () -> Bool
    init(_ active: @escaping @Sendable () -> Bool, _ callback: @escaping @Sendable (PreemptReason) -> Void) {
      self.active = active
      self.callback = callback
    }

    func handle(_ type: CGEventType, _ event: CGEvent) {
      if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        callback(.permissionRevoked)
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        return
      }
      let input: InputTakeoverPolicy.Input
      switch type {
      case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
        input = .move(
          dx: Double(event.getIntegerValueField(.mouseEventDeltaX)),
          dy: Double(event.getIntegerValueField(.mouseEventDeltaY)))
      case .keyDown:
        guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return }
        input = .keyDown(UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)))
      default: input = .click
      }
      if let reason = policy.process(
        input, at: event.timestamp / 1_000_000,
        source: event.getIntegerValueField(.eventSourceUserData), active: active())
      {
        callback(reason)
      }
    }
  }

  private let stopped = Mutex(false)

  public init() {}

  public func stop() { stopped.withLock { $0 = true } }

  public func start(
    active: @escaping @Sendable () -> Bool,
    callback: @escaping @Sendable (PreemptReason) -> Void
  ) async -> Bool {
    await withCheckedContinuation { ready in
      Thread.detachNewThread { [weak self] in
        let listener = Listener(active, callback)
        let types: [CGEventType] = [
          .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
          .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .flagsChanged, .scrollWheel,
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard AXIsProcessTrusted(),
          let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask,
            callback: { _, type, event, info in
              if let info { Unmanaged<Listener>.fromOpaque(info).takeUnretainedValue().handle(type, event) }
              return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(listener).toOpaque()),
          let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        else {
          ready.resume(returning: false)
          return
        }
        listener.tap = tap
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        ready.resume(returning: true)
        withExtendedLifetime(listener) {
          while self?.stopped.withLock({ !$0 }) == true && CFMachPortIsValid(tap) {
            CFRunLoopRunInMode(.defaultMode, 0.5, false)
          }
          CFMachPortInvalidate(tap)
          if self?.stopped.withLock({ !$0 }) == true { callback(.permissionRevoked) }
        }
      }
    }
  }
}
