import Foundation

/// Host-owned publication engine for subscription-triggered patches, pushes and pull requests.
@MainActor public final class ManagedPublicationEngine {
  public let storeDirectory: URL
  private let store: ManagedPublicationStore
  private let forge: any ManagedPublicationForge
  private let gitBinary: String
  private let now: () -> Date
  private var plans: [String: ManagedPublicationPlan] = [:]
  private var busy: Set<String> = []
  private var versions: [String: (authorization: Int, instruction: Int)] = [:]

  public init(
    storeDirectory: URL, forge: any ManagedPublicationForge, gitBinary: String? = nil,
    now: @escaping () -> Date = Date.init
  ) throws {
    self.storeDirectory = storeDirectory
    self.store = try ManagedPublicationStore(directory: storeDirectory)
    self.forge = forge
    self.gitBinary = gitBinary ?? ManagedPublicationIsolation.resolveGitBinary()
    self.now = now
  }

  /// Bind or refresh a subscription plan. Later publication uses this host-owned copy.
  public func bind(_ plan: ManagedPublicationPlan) {
    plans[plan.subscriptionID] = plan
    versions[plan.subscriptionID] = (
      plan.authorization.authorizationVersion, plan.authorization.instructionVersion)
  }

  func stopWriting() {
    plans.removeAll()
    versions.removeAll()
    store.stopWriting()
  }

  public func revoke(subscriptionID: String) {
    plans.removeValue(forKey: subscriptionID)
    versions.removeValue(forKey: subscriptionID)
  }

  /// Isolated analysis may only deliver the fixed schema. External prose never becomes a command.
  public func ingestIsolatedAnalysis(_ body: String) throws -> ManagedPublicationDiff {
    try ManagedPublicationSchemaGate.decode(body)
  }

  /// Replay an external body through the schema gate without executing tools.
  public func replayExternalBody(_ body: String) throws -> ManagedPublicationDiff {
    try ingestIsolatedAnalysis(body)
  }

  /// D4: generate, validate and test a patch, then wait. No push or pull request is issued.
  @discardableResult
  public func prepareDraft(subscriptionID: String, analysisBody: String) async throws -> ManagedPublicationDraft {
    guard busy.insert(subscriptionID).inserted else { throw ManagedPublicationError.frozen("Publication in progress") }
    defer { busy.remove(subscriptionID) }
    guard let plan = plans[subscriptionID] else {
      throw ManagedPublicationError.unauthorized("No bound subscription plan.")
    }
    let diff = try ingestIsolatedAnalysis(analysisBody)
    guard diff.changeID == plan.authorization.changeID else {
      throw ManagedPublicationError.unauthorized("Analysis change ID is outside the bound plan.")
    }
    let draftID = "\(subscriptionID)-\(diff.changeID)-\(plan.authorization.instructionVersion)"
    let artifact = try await Task.detached(priority: .utility) { [storeDirectory, gitBinary] in
      try ManagedPublicationPatchProcess.generate(
        repository: plan.authorization.repository, storeRoot: storeDirectory, draftID: draftID, diff: diff,
        authorization: plan.authorization, gitBinary: gitBinary)
    }.value
    guard plans[subscriptionID] == plan else { throw ManagedPublicationError.frozen("Plan revoked") }
    var draft = ManagedPublicationDraft(
      id: draftID, subscriptionID: subscriptionID, changeID: diff.changeID,
      repository: plan.authorization.repository, targetBranch: plan.authorization.targetBranch,
      baselineCommit: plan.authorization.baselineCommit,
      authorizationVersion: plan.authorization.authorizationVersion,
      instructionVersion: plan.authorization.instructionVersion, worktreePath: artifact.worktreePath,
      patchPath: artifact.patchPath, patchHash: artifact.patchHash, changedPaths: artifact.changedPaths,
      generatorPID: artifact.generatorPID, tests: nil, status: .draft)
    let tests = try await Task.detached(priority: .utility) { [timestamp = now()] in
      try ManagedPublicationHost.runTrustedTests(command: plan.authorization.trustedTestCommand,
        worktree: artifact.worktreePath, patchHash: artifact.patchHash, now: timestamp)
    }.value
    draft.tests = tests
    do {
      let revision = versions[subscriptionID] ?? (0, 0)
      try await Task.detached(priority: .utility) { [draft, gitBinary] in
        try ManagedPublicationHost.validateDraft(draft, plan: plan, currentVersions: revision, gitBinary: gitBinary)
      }.value
      guard plans[subscriptionID] == plan else { throw ManagedPublicationError.frozen("Plan revoked") }
      draft.status = plan.publishAt == nil ? .validated : .waiting
    } catch {
      draft.status = .rejected
      draft.rejection = String(describing: error)
      _ = try store.update { snapshot in
        snapshot.drafts.removeAll { $0.id == draft.id }
        snapshot.drafts.append(draft)
      }
      throw error
    }
    _ = try store.update { snapshot in
      snapshot.drafts.removeAll { $0.id == draft.id }
      snapshot.drafts.append(draft)
    }
    return draft
  }

  /// D5: revalidate, then hosted push and pull request with stable Effect keys.
  @discardableResult
  public func publishDue(subscriptionID: String) async throws -> ManagedPublicationRecord {
    guard busy.insert(subscriptionID).inserted else { throw ManagedPublicationError.frozen("Publication in progress") }
    defer { busy.remove(subscriptionID) }
    guard let plan = plans[subscriptionID] else {
      throw ManagedPublicationError.unauthorized("No bound subscription plan.")
    }
    if let publishAt = plan.publishAt, now() < publishAt { throw ManagedPublicationError.notDue }
    try ManagedPublicationHost.authorizePublish(plan)
    let snapshot = try store.load()
    if let existing = snapshot.publications.first(where: {
      $0.subscriptionID == subscriptionID && $0.changeID == plan.authorization.changeID
        && $0.status != .rejected
    }) {
      if existing.status == .publishing { throw ManagedPublicationError.frozen("Recovery required") }
      if existing.status == .frozen { throw ManagedPublicationError.frozen(existing.freezeReason ?? "frozen") }
      if existing.status == .waitingForCI || existing.status == .ciSucceeded || existing.status == .ciFailed {
        return existing
      }
    }
    guard var draft = snapshot.drafts.last(where: { $0.subscriptionID == subscriptionID }) else {
      throw ManagedPublicationError.missingDraft
    }
    do {
      let revision = versions[subscriptionID] ?? (0, 0)
      try await Task.detached(priority: .utility) { [draft, gitBinary] in
        try ManagedPublicationHost.validateDraft(draft, plan: plan, currentVersions: revision, gitBinary: gitBinary)
      }.value
      guard plans[subscriptionID] == plan else { throw ManagedPublicationError.frozen("Plan revoked") }
    } catch {
      draft.status = .rejected
      draft.rejection = String(describing: error)
      _ = try store.update { current in
        current.drafts.removeAll { $0.id == draft.id }
        current.drafts.append(draft)
      }
      throw error
    }

    let headBranch = ManagedPublicationKeys.headBranch(changeID: draft.changeID)
    let commitSHA = try await Task.detached(priority: .utility) { [draft, gitBinary] in
      try ManagedPublicationGit.commitPublication(worktree: draft.worktreePath, branch: headBranch,
        message: "Publish \(draft.changeID)", gitBinary: gitBinary)
    }.value
    var publication = ManagedPublicationRecord(
      id: draft.id, subscriptionID: subscriptionID, changeID: draft.changeID, repository: draft.repository,
      targetBranch: draft.targetBranch, headBranch: headBranch, baselineCommit: draft.baselineCommit,
      patchHash: draft.patchHash, worktreePath: draft.worktreePath, commitSHA: commitSHA,
      authorizationVersion: draft.authorizationVersion,
      instructionVersion: draft.instructionVersion, status: .publishing, updatedAt: now())
    try validateCurrent(publication, plan)
    try persistPublication(publication)
    try await performPush(publication: &publication, plan: plan, worktree: draft.worktreePath)
    try validateCurrent(publication, plan)
    try await performPullRequest(publication: &publication, plan: plan, title: draft.changeID)
    try beginCITracking(&publication)
    return publication
  }

  /// Recover hosted effects after a crash: look up the branch, then the pull request.
  @discardableResult
  public func recover(allowNewPR: Bool = true) async throws -> [ManagedPublicationRecord] {
    let snapshot = try store.load()
    var recovered: [ManagedPublicationRecord] = []
    for var publication in snapshot.publications where publication.status == .publishing || publication.status == .frozen {
      guard let plan = plans[publication.subscriptionID],
        busy.insert(publication.subscriptionID).inserted else { continue }
      defer { busy.remove(publication.subscriptionID) }
      do {
        try validateCurrent(publication, plan)
        try await reconcilePush(publication: &publication, plan: plan)
        try validateCurrent(publication, plan)
        try await reconcilePullRequest(publication: &publication, plan: plan, allowNewPR: allowNewPR)
        if publication.pullRequestID != nil { try beginCITracking(&publication) }
        recovered.append(publication)
      } catch let error as ManagedPublicationError {
        publication.status = .frozen
        publication.freezeReason = String(describing: error)
        publication.updatedAt = now()
        try persistPublication(publication)
        recovered.append(publication)
      }
    }
    return recovered
  }

  public func pollCI() async throws {
    let snapshot = try store.load()
    for track in snapshot.ci where !track.delivered {
      guard let publication = snapshot.publications.first(where: { $0.id == track.publicationID }) else { continue }
      switch try await forge.lookupCI(repository: publication.repository, pullRequest: track.pullRequestID) {
      case .found(let state):
        try applyCIState(publicationID: publication.id, state: state, sequence: track.lastSequence + 1)
      case .notFound, .unknown:
        continue
      }
    }
  }

  /// Confirm the pull request exists before a CI callback can complete tracking.
  public func applyCICallback(_ callback: ManagedPublicationCICallback) throws {
    let snapshot = try store.load()
    guard let track = snapshot.ci.first(where: { $0.correlationID == callback.correlationID }) else {
      _ = try store.update { $0.unmatchedCallbacks.append(callback) }
      return
    }
    guard callback.sequence > track.lastSequence else { return }
    try applyCIState(publicationID: track.publicationID, state: callback.state, sequence: callback.sequence)
  }

  public func listPublications() throws -> [ManagedPublicationRecord] { try store.load().publications }
  public func listDrafts() throws -> [ManagedPublicationDraft] { try store.load().drafts }
  public func listEffects() throws -> [ManagedPublicationEffect] { try store.load().effects }
  public func listCITracking() throws -> [ManagedPublicationCITrack] { try store.load().ci }

  public func listHooks() throws -> [ManagedPublicationHook] {
    let snapshot = try store.load()
    var hooks: [ManagedPublicationHook] = snapshot.publications.map { publication in
      ManagedPublicationHook(
        id: "publication:\(publication.id)", kind: publication.status == .frozen ? .freeze : .publication,
        publicationID: publication.id, title: publication.changeID, status: publication.status.rawValue)
    }
    hooks += snapshot.effects.map { effect in
      ManagedPublicationHook(
        id: "effect:\(effect.key)", kind: .effect, publicationID: effect.changeID, title: effect.key,
        status: effect.status.rawValue)
    }
    hooks += snapshot.ci.map { track in
      ManagedPublicationHook(
        id: "ci:\(track.id)", kind: .ci, publicationID: track.publicationID, title: track.correlationID,
        status: track.state.rawValue)
    }
    return hooks
  }

  private func persistPublication(_ publication: ManagedPublicationRecord) throws {
    _ = try store.update { snapshot in
      snapshot.publications.removeAll { $0.id == publication.id }
      snapshot.publications.append(publication)
    }
  }

  private func persistEffect(_ effect: ManagedPublicationEffect) throws {
    _ = try store.update { snapshot in
      snapshot.effects.removeAll { $0.key == effect.key }
      snapshot.effects.append(effect)
    }
  }

  private func effect(
    for publication: ManagedPublicationRecord, action: ManagedPublicationAction
  ) -> ManagedPublicationEffect {
    let key = ManagedPublicationKeys.effect(
      repository: publication.repository, changeID: publication.changeID, targetBranch: publication.targetBranch,
      action: action)
    return ManagedPublicationEffect(
      key: key, action: action, repository: publication.repository, changeID: publication.changeID,
      targetBranch: publication.targetBranch,
      inputDigest: ManagedPublicationKeys.inputDigest(
        repository: publication.repository, changeID: publication.changeID, targetBranch: publication.targetBranch,
        action: action, patchHash: publication.patchHash, authorizationVersion: publication.authorizationVersion,
        instructionVersion: publication.instructionVersion, commitSHA: publication.commitSHA),
      authorizationVersion: publication.authorizationVersion, instructionVersion: publication.instructionVersion,
      expectedCommit: publication.commitSHA, status: .intended, updatedAt: now())
  }

  private func validateCurrent(_ publication: ManagedPublicationRecord, _ plan: ManagedPublicationPlan) throws {
    let authorization = plan.authorization
    guard plans[publication.subscriptionID] == plan,
      authorization.changeID == publication.changeID, authorization.repository == publication.repository,
      authorization.targetBranch == publication.targetBranch, authorization.baselineCommit == publication.baselineCommit,
      authorization.authorizationVersion == publication.authorizationVersion,
      authorization.instructionVersion == publication.instructionVersion,
      versions[publication.subscriptionID]?.authorization == publication.authorizationVersion,
      versions[publication.subscriptionID]?.instruction == publication.instructionVersion,
      plan.publishAt.map({ $0 <= now() }) ?? true else {
      throw ManagedPublicationError.frozen("Publication plan changed during execution")
    }
    try ManagedPublicationHost.authorizePublish(plan)
  }

  private func performPush(
    publication: inout ManagedPublicationRecord, plan: ManagedPublicationPlan, worktree: String
  ) async throws {
    var intent = effect(for: publication, action: .push)
    if let existing = try store.load().effects.first(where: { $0.key == intent.key }) {
      guard existing.inputDigest == intent.inputDigest, existing.status == .succeeded else {
        throw ManagedPublicationError.frozen("Existing effect requires reconciliation.")
      }
      return
    }
    try persistEffect(intent)
    do {
      let receipt = try await forge.push(
        ManagedPublicationPushRequest(
          repository: publication.repository, worktreePath: worktree, headBranch: publication.headBranch,
          commitSHA: publication.commitSHA ?? "", effectKey: intent.key))
      guard receipt.commitSHA == publication.commitSHA else {
        throw ManagedPublicationError.unknownExternalResult("Push receipt commit does not match.")
      }
      intent.status = .succeeded
      intent.externalID = receipt.commitSHA
      intent.evidence = receipt.branch
      intent.updatedAt = now()
      try persistEffect(intent)
    } catch is ManagedPublicationSimulatedCrash {
      throw ManagedPublicationSimulatedCrash("crashed after push before receipt")
    }
  }

  private func performPullRequest(
    publication: inout ManagedPublicationRecord, plan: ManagedPublicationPlan, title: String
  ) async throws {
    var intent = effect(for: publication, action: .createPR)
    if let existing = try store.load().effects.first(where: { $0.key == intent.key }) {
      guard existing.inputDigest == intent.inputDigest, existing.status == .succeeded else {
        throw ManagedPublicationError.frozen("Existing effect requires reconciliation.")
      }
      publication.pullRequestID = existing.externalID
      publication.pullRequestURL = existing.evidence
      return
    }
    try persistEffect(intent)
    do {
      let receipt = try await forge.createPullRequest(
        ManagedPublicationPRRequest(
          repository: publication.repository, headBranch: publication.headBranch,
          baseBranch: publication.targetBranch, title: title, body: "Managed publication \(publication.changeID)",
          commitSHA: publication.commitSHA ?? "", effectKey: intent.key))
      intent.status = .succeeded
      intent.externalID = receipt.id
      intent.evidence = receipt.url
      intent.updatedAt = now()
      try persistEffect(intent)
      publication.pullRequestID = receipt.id
      publication.pullRequestURL = receipt.url
      publication.updatedAt = now()
      try persistPublication(publication)
    } catch is ManagedPublicationSimulatedCrash {
      throw ManagedPublicationSimulatedCrash("crashed after pull request before receipt")
    }
  }

  private func reconcilePush(publication: inout ManagedPublicationRecord, plan: ManagedPublicationPlan) async throws {
    let key = ManagedPublicationKeys.effect(
      repository: publication.repository, changeID: publication.changeID, targetBranch: publication.targetBranch,
      action: .push)
    let expected = effect(for: publication, action: .push)
    var intent = try store.load().effects.first { $0.key == key } ?? expected
    guard intent.inputDigest == expected.inputDigest else {
      throw ManagedPublicationError.frozen("Previous effect belongs to a different plan.")
    }
    if intent.status == .succeeded { return }
    switch try await forge.lookupBranchCommit(repository: publication.repository, branch: publication.headBranch) {
    case .found(let commit):
      guard commit == publication.commitSHA else {
        throw ManagedPublicationError.unknownExternalResult("Remote branch commit does not match the intended SHA.")
      }
      intent.status = .succeeded
      intent.externalID = commit
      intent.evidence = publication.headBranch
      intent.updatedAt = now()
      try persistEffect(intent)
    case .notFound:
      throw ManagedPublicationError.frozen("Previous push cannot be verified.")
    case .unknown(let reason):
      intent.status = .unknown
      intent.evidence = reason
      intent.updatedAt = now()
      try persistEffect(intent)
      throw ManagedPublicationError.frozen("Push result is unknown: \(reason)")
    }
  }

  private func reconcilePullRequest(
    publication: inout ManagedPublicationRecord, plan: ManagedPublicationPlan, allowNewPR: Bool
  ) async throws {
    let key = ManagedPublicationKeys.effect(
      repository: publication.repository, changeID: publication.changeID, targetBranch: publication.targetBranch,
      action: .createPR)
    let expected = effect(for: publication, action: .createPR)
    var intent = try store.load().effects.first { $0.key == key } ?? expected
    guard intent.inputDigest == expected.inputDigest else {
      throw ManagedPublicationError.frozen("Previous effect belongs to a different plan.")
    }
    if intent.status == .succeeded {
      publication.pullRequestID = intent.externalID
      publication.pullRequestURL = intent.evidence
      return
    }
    switch try await forge.lookupPullRequest(
      repository: publication.repository, head: publication.headBranch, base: publication.targetBranch)
    {
    case .found(let receipt):
      guard receipt.commitSHA == publication.commitSHA else {
        throw ManagedPublicationError.unknownExternalResult("Existing pull request does not match the commit.")
      }
      intent.status = .succeeded
      intent.externalID = receipt.id
      intent.evidence = receipt.url
      intent.updatedAt = now()
      try persistEffect(intent)
      publication.pullRequestID = receipt.id
      publication.pullRequestURL = receipt.url
    case .notFound:
      guard allowNewPR, try !store.load().effects.contains(where: { $0.key == key }) else {
        throw ManagedPublicationError.frozen("Previous pull request cannot be verified.")
      }
      try validateCurrent(publication, plan)
      try persistEffect(intent)
      let receipt = try await forge.createPullRequest(
        ManagedPublicationPRRequest(
          repository: publication.repository, headBranch: publication.headBranch,
          baseBranch: publication.targetBranch, title: publication.changeID,
          body: "Managed publication \(publication.changeID)", commitSHA: publication.commitSHA ?? "",
          effectKey: key))
      intent.status = .succeeded
      intent.externalID = receipt.id
      intent.evidence = receipt.url
      intent.updatedAt = now()
      try persistEffect(intent)
      publication.pullRequestID = receipt.id
      publication.pullRequestURL = receipt.url
    case .unknown(let reason):
      intent.status = .unknown
      intent.evidence = reason
      intent.updatedAt = now()
      try persistEffect(intent)
      throw ManagedPublicationError.frozen("Pull request result is unknown: \(reason)")
    }
  }

  private func beginCITracking(_ publication: inout ManagedPublicationRecord) throws {
    guard let pullRequestID = publication.pullRequestID else {
      throw ManagedPublicationError.validationFailed("CI tracking requires a confirmed pull request.")
    }
    publication.status = .waitingForCI
    publication.ciCorrelationID = publication.ciCorrelationID ?? "ci:\(publication.id):\(pullRequestID)"
    publication.updatedAt = now()
    try persistPublication(publication)
    let track = ManagedPublicationCITrack(
      id: publication.ciCorrelationID ?? publication.id, publicationID: publication.id,
      correlationID: publication.ciCorrelationID ?? publication.id, pullRequestID: pullRequestID,
      state: .pending, lastSequence: 0, delivered: false)
    _ = try store.update { snapshot in
      snapshot.ci.removeAll { $0.publicationID == publication.id }
      snapshot.ci.append(track)
    }
    let pending = try store.load().unmatchedCallbacks.filter { $0.correlationID == track.correlationID }
    for callback in pending.sorted(by: { $0.sequence < $1.sequence }) {
      try applyCICallback(callback)
    }
    if !pending.isEmpty {
      _ = try store.update { snapshot in
        snapshot.unmatchedCallbacks.removeAll { $0.correlationID == track.correlationID }
      }
    }
  }

  private func applyCIState(publicationID: String, state: ManagedPublicationCIState, sequence: Int) throws {
    _ = try store.update { snapshot in
      guard let index = snapshot.ci.firstIndex(where: { $0.publicationID == publicationID }) else { return }
      snapshot.ci[index].state = state
      snapshot.ci[index].lastSequence = sequence
      if state == .success || state == .failure { snapshot.ci[index].delivered = true }
      if let pub = snapshot.publications.firstIndex(where: { $0.id == publicationID }) {
        switch state {
        case .success: snapshot.publications[pub].status = .ciSucceeded
        case .failure: snapshot.publications[pub].status = .ciFailed
        case .pending, .unknown: snapshot.publications[pub].status = .waitingForCI
        }
        snapshot.publications[pub].updatedAt = self.now()
      }
    }
  }
}
