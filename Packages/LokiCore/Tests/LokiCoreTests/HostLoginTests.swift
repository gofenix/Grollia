import Foundation
import Testing

@testable import LokiCore

@MainActor private final class FakeLoginService: HostLoginService {
  var state = HostLoginItemStatus.State.inactive
  var registrations = 0
  var removals = 0
  var fails = false
  func register() throws {
    if fails { throw HostError.registrationDisabled }
    registrations += 1
    state = .awaitingApproval
  }
  func unregister() throws {
    if fails { throw HostError.registrationDisabled }
    removals += 1
    state = .inactive
  }
}

@MainActor struct HostLoginTests {
  let url = URL(filePath: "/tmp/loki-login-never-opened.store")
  @Test func loginRequiresApprovalAndUnregisterStopsSubsequentLaunches() throws {
    let service = FakeLoginService()
    var config = HostConfiguration(storeURL: url)
    #expect(throws: HostError.registrationDisabled) {
      try HostLoginItem.register(configuration: config, service: service)
    }
    #expect(service.registrations == 0)
    config.allowLoginItemRegistration = true
    let status = try HostLoginItem.register(configuration: config, service: service)
    #expect(status.requested && !status.registered)
    #expect(throws: HostError.registrationDisabled) {
      try HostProcess.loginConfiguration(storeURL: url, service: service)
    }
    service.state = .enabled
    let launched = try HostProcess.loginConfiguration(storeURL: url, service: service)
    #expect(launched.role == .independent && !launched.allowLoginItemRegistration)
    try HostLoginItem.unregister(configuration: config, service: service)
    try HostLoginItem.unregister(configuration: config, service: service)
    #expect(service.removals == 1)
    #expect(throws: HostError.registrationDisabled) {
      try HostProcess.loginConfiguration(storeURL: url, service: service)
    }
  }

  @Test func serviceFailurePreservesLastKnownRegistration() {
    let service = FakeLoginService()
    service.fails = true
    let config = HostConfiguration(storeURL: url, allowLoginItemRegistration: true)
    #expect(throws: HostError.registrationDisabled) {
      try HostLoginItem.register(configuration: config, service: service)
    }
    #expect(!HostLoginItem.status(configuration: config, service: service).requested)
    service.state = .enabled
    #expect(throws: HostError.registrationDisabled) {
      try HostLoginItem.unregister(configuration: config, service: service)
    }
    #expect(HostLoginItem.status(configuration: config, service: service).registered)
  }
}
