import Foundation
import SwiftData

enum HostSnapshotBuilder {
  @MainActor
  static func handoff(store: SessionStore) -> WorkspaceHandoff {
    store.refreshWorkspaceAfterExternalChange()
    return store.workspaceHandoff()
  }

  @MainActor
  static func catalog(store: SessionStore) -> WorkspaceCatalog {
    store.workspaceCatalog()
  }

  @MainActor
  static func conversation(store: SessionStore, threadID: UUID) -> WorkspaceConversation? {
    store.workspaceConversation(threadID)
  }

  @MainActor
  static func deltas(store: SessionStore, after cursor: WorkspaceCursor) -> WorkspaceDeltaBatch {
    store.workspaceDeltas(since: cursor)
  }
}
