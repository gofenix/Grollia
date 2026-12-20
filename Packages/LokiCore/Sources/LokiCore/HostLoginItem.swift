import Foundation
import ServiceManagement

public struct HostLoginItemStatus: Equatable, Sendable {
  public enum State: Sendable {
    case inactive, awaitingApproval, enabled, unavailable
  }
  public let state: State
  public let allowed: Bool
  public let identifier: String
  public var registered: Bool { state == .enabled }
  public var requested: Bool { registered || state == .awaitingApproval }
}

@MainActor public protocol HostLoginService {
  var state: HostLoginItemStatus.State { get }
  func register() throws
  func unregister() throws
}

@MainActor private struct SystemLoginService: HostLoginService {
  let service: SMAppService
  var state: HostLoginItemStatus.State {
    switch service.status {
    case .enabled: .enabled
    case .requiresApproval: .awaitingApproval
    case .notRegistered: .inactive
    case .notFound: .unavailable
    @unknown default: .unavailable
    }
  }
  func register() throws { try service.register() }
  func unregister() throws { try service.unregister() }
}

@MainActor public enum HostLoginItem {
  private static func system(_ configuration: HostConfiguration) -> any HostLoginService {
    SystemLoginService(service: .loginItem(identifier: configuration.hostBundleIdentifier))
  }

  public static func status(configuration: HostConfiguration, service: (any HostLoginService)? = nil)
    -> HostLoginItemStatus {
    let service = service ?? system(configuration)
    return HostLoginItemStatus(state: service.state, allowed: configuration.allowLoginItemRegistration,
      identifier: configuration.hostBundleIdentifier)
  }

  @discardableResult
  public static func register(configuration: HostConfiguration, service: (any HostLoginService)? = nil) throws
    -> HostLoginItemStatus {
    guard configuration.allowLoginItemRegistration else { throw HostError.registrationDisabled }
    let service = service ?? system(configuration)
    if !status(configuration: configuration, service: service).requested { try service.register() }
    let current = status(configuration: configuration, service: service)
    guard current.requested else { throw HostError.commandRejected("无法启用登录项，请检查应用安装位置。") }
    return current
  }

  public static func unregister(configuration: HostConfiguration, service: (any HostLoginService)? = nil) throws {
    guard configuration.allowLoginItemRegistration else { throw HostError.registrationDisabled }
    let service = service ?? system(configuration)
    if status(configuration: configuration, service: service).requested {
      try service.unregister()
      guard !status(configuration: configuration, service: service).requested else {
        throw HostError.commandRejected("登录项尚未关闭，请在系统设置中检查。")
      }
    }
  }
}
