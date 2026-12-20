import Foundation
import SwiftData

/// Stage 5 owner of an independent ModelContext after the exclusive lock is held.
@ModelActor
actor HostModelActor {
  func ping() -> Bool { true }

  func agentCount() throws -> Int {
    try modelContext.fetchCount(FetchDescriptor<Agent>())
  }
}

public enum HostPersistence {
  /// Opens the production SessionStore schema. Call only after `HostLock.acquire`.
  @MainActor
  public static func makeContainer(at url: URL) throws -> ModelContainer {
    try Persistence.makeContainer(at: url)
  }
}
