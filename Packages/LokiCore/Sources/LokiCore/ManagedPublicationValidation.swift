import Foundation

enum ManagedPublicationHost {
  static func validateDraft(
    _ draft: ManagedPublicationDraft, plan: ManagedPublicationPlan, currentVersions: (authorization: Int, instruction: Int),
    gitBinary: String
  ) throws {
    let authorization = plan.authorization
    guard draft.repository == authorization.repository else {
      throw ManagedPublicationError.validationFailed("Target repository does not match the authorization plan.")
    }
    guard draft.targetBranch == authorization.targetBranch else {
      throw ManagedPublicationError.validationFailed("Target branch does not match the authorization plan.")
    }
    guard draft.changeID == authorization.changeID else {
      throw ManagedPublicationError.validationFailed("Change ID does not match the authorization plan.")
    }
    guard draft.authorizationVersion == authorization.authorizationVersion,
      authorization.authorizationVersion == currentVersions.authorization
    else { throw ManagedPublicationError.validationFailed("Authorization version is stale.") }
    guard draft.instructionVersion == authorization.instructionVersion,
      authorization.instructionVersion == currentVersions.instruction
    else { throw ManagedPublicationError.validationFailed("Instruction version is stale.") }
    guard draft.baselineCommit == authorization.baselineCommit else {
      throw ManagedPublicationError.validationFailed("Draft baseline does not match the authorization plan.")
    }
    let repositoryHead = try ManagedPublicationGit.head(repository: authorization.repository, gitBinary: gitBinary)
    guard repositoryHead == authorization.baselineCommit else {
      throw ManagedPublicationError.validationFailed("Repository baseline drifted.")
    }
    let worktreeHead = try ManagedPublicationGit.head(repository: draft.worktreePath, gitBinary: gitBinary)
    guard worktreeHead == authorization.baselineCommit else {
      throw ManagedPublicationError.validationFailed("Worktree is no longer based on the authorized baseline.")
    }
    let produced = try ManagedPublicationGit.stageAndDiff(worktree: draft.worktreePath, gitBinary: gitBinary)
    let liveHash = ManagedPublicationHash.sha256(produced.patch)
    let stored = try String(contentsOfFile: draft.patchPath, encoding: .utf8)
    guard liveHash == draft.patchHash, ManagedPublicationHash.sha256(stored) == draft.patchHash else {
      throw ManagedPublicationError.validationFailed("Patch digest does not match the recorded hash.")
    }
    guard produced.paths == draft.changedPaths else {
      throw ManagedPublicationError.validationFailed("Changed paths drifted after draft generation.")
    }
    for path in produced.paths {
      guard ManagedPublicationPath.isAllowed(path, prefixes: authorization.allowedPathPrefixes) else {
        throw ManagedPublicationError.validationFailed("Patch touches unauthorized path \(path).")
      }
    }
    guard let tests = draft.tests, tests.passed, tests.command == authorization.trustedTestCommand, tests.patchHash == draft.patchHash else {
      throw ManagedPublicationError.validationFailed("Trusted host tests did not pass for this patch.")
    }
  }

  static func runTrustedTests(
    command: [String], worktree: String, patchHash: String, now: Date
  ) throws -> ManagedPublicationTestEvidence {
    guard let binary = command.first, !binary.isEmpty else {
      throw ManagedPublicationError.validationFailed("Authorization must name a trusted test command.")
    }
    guard binary.hasPrefix("/") else { throw ManagedPublicationError.validationFailed("Absolute test executable required") }
    let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let profile = ManagedPublicationIsolation.sandboxProfile(binary: binary, writable: [scratch.path], readable: [worktree])
    let result = try ManagedPublicationCommand.capture(
      binary: "/usr/bin/sandbox-exec", arguments: ["-p", profile] + command, directory: worktree,
      environment: ManagedPublicationIsolation.sanitizedEnvironment(home: scratch.path, scratch: scratch.path),
      timeout: 30)
    return ManagedPublicationTestEvidence(
      command: command, patchHash: patchHash, exitCode: result.status, passed: result.status == 0, recordedAt: now)
  }

  static func authorizePublish(_ plan: ManagedPublicationPlan) throws {
    let actions = Set(plan.authorization.allowedActions)
    guard actions.contains(.push), actions.contains(.createPR) else {
      throw ManagedPublicationError.unauthorized("Authorization does not allow hosted push and pull request.")
    }
  }
}
