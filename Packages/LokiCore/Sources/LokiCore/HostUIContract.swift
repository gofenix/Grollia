import Foundation

/// UI migration talks to Host through snapshots, cursors and identified commands.
/// Parallel workspace DTOs live in `SessionStore+WorkspaceModels.swift`.
@MainActor
public protocol HostWorkspaceServing: AnyObject {
  var cursor: WorkspaceCursor { get }
  func handoff() throws -> WorkspaceHandoff
  func catalog() throws -> WorkspaceCatalog
  func conversation(threadID: UUID) throws -> WorkspaceConversation
  func deltas(after cursor: WorkspaceCursor) throws -> WorkspaceDeltaBatch
  func submit(_ command: WorkspaceCommand) throws -> WorkspaceCommandResult
  func recover(from cursor: WorkspaceCursor) throws -> WorkspaceHandoff
}

public struct HostHello: Codable, Equatable, Sendable {
  public var pid: Int32
  public var role: HostRole
  public var cursor: WorkspaceCursor
  public var storePath: String
  public var claiming: Bool
}

public enum HostRequest: Codable, Equatable, Sendable {
  case hello
  case handoff
  case catalog
  case conversation(UUID)
  case deltas(WorkspaceCursor)
  case recover(WorkspaceCursor)
  case submit(WorkspaceCommand)
  case callback(DelegationCallback)
  case checkInitiative
  case resumePendingWork
  case stop
}

public enum HostResponse: Codable, Equatable, Sendable {
  case hello(HostHello)
  case handoff(WorkspaceHandoff)
  case catalog(WorkspaceCatalog)
  case conversation(WorkspaceConversation)
  case deltas(WorkspaceDeltaBatch)
  case command(WorkspaceCommandResult)
  case callback(duplicate: Bool)
  case ok
  case failed(String)
}
