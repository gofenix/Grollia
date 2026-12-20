import AppKit
import Foundation

/// Entry point used by the login-item helper. Does not register itself.
@MainActor
public enum HostProcess {
  public static func runIndependentHost(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) throws -> (runtime: HostRuntime, service: HostXPCService) {
    let launchedForHandoff = environment["LOKI_HOST_ROLE"] == HostRole.independent.rawValue
      || environment["LOKI_INDEPENDENT_HOST"] == "1"
    var configuration: HostConfiguration
    if launchedForHandoff {
      configuration = try HostConfiguration.fromEnvironment(environment)
      configuration.role = .independent
      configuration.allowLoginItemRegistration = false
    } else {
      guard Bundle.main.bundleIdentifier == HostConfiguration.defaultHostBundleIdentifier else {
        throw HostError.registrationDisabled
      }
      configuration = try loginConfiguration(
        storeURL: HostConfiguration.resolvedStoreURL(environment: [:], defaultToUserStore: true))
    }
    let runtime = HostRuntime(configuration: configuration)
    try runtime.start(seed: true, runBackground: true)
    let service: HostXPCService
    if !launchedForHandoff || environment["LOKI_HOST_XPC"] == "anonymous" {
      service = HostXPCService.anonymous(runtime: runtime, configuration: configuration)
    } else {
      service = HostXPCService.machService(runtime: runtime, configuration: configuration)
    }
    service.resume()
    return (runtime, service)
  }

  static func loginConfiguration(storeURL: URL, service: (any HostLoginService)? = nil) throws
    -> HostConfiguration {
    let configuration = HostConfiguration(storeURL: storeURL, role: .independent)
    guard HostLoginItem.status(configuration: configuration, service: service).registered else {
      throw HostError.registrationDisabled
    }
    return configuration
  }
}
