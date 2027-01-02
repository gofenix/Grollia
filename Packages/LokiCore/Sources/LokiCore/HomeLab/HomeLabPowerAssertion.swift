import Foundation
import IOKit.pwr_mgt
import Synchronization

/// Prevent idle system sleep only. The display can still power down.
public final class HomeLabPowerAssertion: Sendable {
  private let identifier = Mutex<IOPMAssertionID?>(nil)
  private let acquire: @Sendable () -> IOPMAssertionID?
  private let release: @Sendable (IOPMAssertionID) -> Void

  public convenience init() {
    self.init(acquire: {
      var id: IOPMAssertionID = 0
      let status = IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn), "Loki Home Lab" as CFString, &id)
      return status == kIOReturnSuccess ? id : nil
    }, release: { _ = IOPMAssertionRelease($0) })
  }

  init(acquire: @escaping @Sendable () -> IOPMAssertionID?,
       release: @escaping @Sendable (IOPMAssertionID) -> Void) {
    self.acquire = acquire
    self.release = release
  }

  @discardableResult public func enable() -> Bool {
    identifier.withLock { id in
      if id == nil { id = acquire() }
      return id != nil
    }
  }

  public func disable() {
    identifier.withLock { id in
      if let current = id { release(current) }
      id = nil
    }
  }

  deinit { disable() }
}
