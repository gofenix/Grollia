import Foundation
import SwiftData

/// Registers subscription models without editing Persistence in SessionStore.swift.
@MainActor public enum SubscriptionPersistence {
  public static let modelTypes: [any PersistentModel.Type] = [
    InitiativePolicy.self, Subscription.self, SourceCursor.self, SourceInboxItem.self,
    InitiativeDecision.self, SubscriptionOutboxItem.self, ObserveCandidate.self,
    OneShotCommitment.self,
  ]

  /// Test helper schema. Includes models currently required by SessionStore so
  /// subscription tests keep working after other stages extend Persistence.
  public static var schema: Schema {
    Schema([
      Agent.self, ChatThread.self, Message.self, Run.self, ToolStep.self, TraceSegment.self,
      RoomMember.self, Attachment.self, DelegationTask.self, DelegationAttempt.self,
      DelegationCheckpoint.self, DelegationEffect.self, DelegationOutbox.self, DelegationInbox.self,
      KnowledgeControl.self, WikiFact.self, WikiFactVersion.self, WikiTombstone.self,
      WikiIndexEntry.self, WikiInjectionRecord.self, WikiSessionCursor.self, WikiRedaction.self,
      WikiScopeLock.self, MagpieMapping.self, SkillRecord.self, SkillVersion.self, SkillExecution.self,
      InitiativePolicy.self, Subscription.self, SourceCursor.self, SourceInboxItem.self,
      InitiativeDecision.self, SubscriptionOutboxItem.self, ObserveCandidate.self,
      OneShotCommitment.self,
    ])
  }

  public static func isRegistered(in context: ModelContext) -> Bool {
    context.container.schema.entities.contains { $0.name == "Subscription" }
  }

  public static func makeContainer(at url: URL? = nil, inMemory: Bool = false) throws
    -> ModelContainer {
    let configuration: ModelConfiguration
    if inMemory {
      configuration = ModelConfiguration(
        schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
    } else {
      let storeURL = url ?? FileManager.default.temporaryDirectory
        .appending(path: "loki-subscription-\(UUID().uuidString).store")
      try FileManager.default.createDirectory(
        at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      configuration = ModelConfiguration(schema: schema, url: storeURL, cloudKitDatabase: .none)
    }
    let container = try ModelContainer(for: schema, configurations: [configuration])
    container.mainContext.autosaveEnabled = false
    return container
  }
}
