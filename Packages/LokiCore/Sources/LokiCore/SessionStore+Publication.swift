import Foundation
import SwiftData

public struct PublicationChange: Identifiable, Sendable {
  public let id: String
  public let externalID: String
  public let title: String
  public let status: String
  public let prID: String?
  public let patchHash: String?
  public let destination: String?
  public let due: Date?
}

private struct PublicationPermit: Codable {
  var plan: ManagedPublicationPlan
  let patchHash: String
  let destination: String
  var status = "draft"
  var prID: String?
  var reported = false
}

extension SessionStore {
  private func candidates(_ id: UUID) -> [SourceInboxItem] {
    let query = FetchDescriptor<SourceInboxItem>(predicate: #Predicate { $0.subscriptionID == id })
    return (try? context.fetch(query)) ?? []
  }

  public func publicationChanges(subscriptionID: UUID) -> [PublicationChange] {
    candidates(subscriptionID).filter { !$0.cancelled }.sorted { $0.receivedAt > $1.receivedAt }.map { item in
      let permit = item.publicationData.flatMap { try? JSONDecoder().decode(PublicationPermit.self, from: $0) }
      return PublicationChange(id: item.dedupeKey, externalID: item.externalID, title: item.title,
        status: permit?.status ?? "new", prID: permit?.prID, patchHash: permit?.patchHash,
        destination: permit.map { $0.destination + " → " + $0.plan.authorization.targetBranch },
        due: permit?.plan.publishAt)
    }
  }

  private func publicationSource(_ item: SourceInboxItem) throws -> Subscription {
    guard !shuttingDown else { throw ManagedPublicationError.frozen("Host stopped") }
    let id = item.subscriptionID
    guard !item.cancelled,
      let source = try context.fetch(FetchDescriptor<Subscription>(predicate: #Predicate { $0.id == id })).first,
      source.enabled, source.botID == item.botID, !source.cancelledChangeIDs.contains(item.externalID)
    else { throw ManagedPublicationError.unauthorized("Inactive subscription") }
    return source
  }

  private func publicationEngine(_ item: SourceInboxItem, now: Date) throws -> ManagedPublicationEngine {
    let root = publicationRoot ?? context.container.configurations.first.flatMap {
      $0.isStoredInMemoryOnly ? nil : $0.url.appendingPathExtension("publications")
    }
    guard let root else { throw ManagedPublicationError.persistence("No durable workspace") }
    return try ManagedPublicationEngine(
      storeDirectory: root.appending(path: ManagedPublicationHash.sha256(item.dedupeKey)),
      forge: publicationForge ?? ManagedPublicationLiveForge(allowExternalWrites: true), now: { now })
  }

  private func destination(_ auth: ManagedPublicationAuthorization) throws -> String {
    if publicationForge != nil { return "fixture" }
    return try ManagedPublicationLiveForge().githubRepository(auth.repository)
  }

  private func persistPermit(_ permit: PublicationPermit, for item: SourceInboxItem) throws {
    guard !shuttingDown else { throw ManagedPublicationError.frozen("Host stopped") }
    item.publicationData = try JSONEncoder().encode(permit)
    do { try context.save() } catch { context.rollback(); throw error }
  }

  public func preparePublication(subscriptionID: UUID, authorization: ManagedPublicationAuthorization,
    analysis: String, publishAt: Date) async throws -> ManagedPublicationDraft {
    guard let item = candidates(subscriptionID).first(where: { $0.externalID == authorization.changeID }),
      item.publicationData == nil, publishing[item.dedupeKey] == nil,
      !authorization.allowedPathPrefixes.isEmpty, authorization.repository.hasPrefix("/"),
      authorization.targetBranch.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_./-]*$"#, options: .regularExpression) != nil
    else { throw ManagedPublicationError.unauthorized("Unknown or already bound change") }
    _ = try publicationSource(item)
    let target = try destination(authorization)
    let engine = try publicationEngine(item, now: .now)
    let diff = try engine.ingestIsolatedAnalysis(analysis)
    guard diff.sourceID == subscriptionID.uuidString else { throw ManagedPublicationError.invalidSchema("Wrong source") }
    var auth = authorization
    auth.allowedActions = []
    let plan = ManagedPublicationPlan(subscriptionID: subscriptionID.uuidString, authorization: auth, publishAt: publishAt)
    let key = item.dedupeKey
    publishing[key] = engine
    defer { publishing[key] = nil }
    engine.bind(plan)
    let draft = try await engine.prepareDraft(subscriptionID: plan.subscriptionID, analysisBody: analysis)
    _ = try publicationSource(item)
    guard draft.status == .waiting, draft.tests?.passed == true else {
      throw ManagedPublicationError.validationFailed(draft.rejection ?? "Validation failed")
    }
    try persistPermit(.init(plan: plan, patchHash: draft.patchHash, destination: target), for: item)
    return draft
  }

  public func approvePublication(subscriptionID: UUID, changeID: String, patchHash: String) throws {
    guard let item = candidates(subscriptionID).first(where: { $0.externalID == changeID }),
      let data = item.publicationData,
      var permit = try? JSONDecoder().decode(PublicationPermit.self, from: data),
      permit.status == "draft", permit.patchHash == patchHash,
      try destination(permit.plan.authorization) == permit.destination
    else { throw ManagedPublicationError.unauthorized("Stale draft") }
    _ = try publicationSource(item)
    permit.plan.authorization.allowedActions = [.push, .createPR]
    permit.status = "scheduled"
    try persistPermit(permit, for: item)
  }

  public func revokePublications(_ id: UUID, changes: Set<String> = []) {
    for item in candidates(id) where changes.isEmpty || changes.contains(item.externalID) {
      publishing[item.dedupeKey]?.stopWriting()
      guard let data = item.publicationData,
        var permit = try? JSONDecoder().decode(PublicationPermit.self, from: data) else { continue }
      permit.status = "cancelled"
      permit.plan.authorization.allowedActions = []
      do { try persistPermit(permit, for: item) } catch { errorMessage = error.localizedDescription }
    }
  }

  public func tickPublications(now: Date = .now) async {
    guard !shuttingDown, SubscriptionPersistence.isRegistered(in: context),
      let items = try? context.fetch(FetchDescriptor<SourceInboxItem>(predicate: #Predicate { $0.publicationData != nil }))
    else { return }
    for item in items {
      guard !shuttingDown else { return }
      guard publishing[item.dedupeKey] == nil, let data = item.publicationData,
        var permit = try? JSONDecoder().decode(PublicationPermit.self, from: data),
        ["scheduled", "publishing", "waitingForCI"].contains(permit.status),
        let date = permit.plan.publishAt, date <= now, let source = try? publicationSource(item),
        fetchAgent(source.botID)?.runtime != .local else { continue }
      do {
        let engine = try publicationEngine(item, now: now)
        guard try destination(permit.plan.authorization) == permit.destination,
          try engine.listDrafts().last?.patchHash == permit.patchHash else {
          throw ManagedPublicationError.unauthorized("Repository or patch changed")
        }
        let key = item.dedupeKey
        publishing[key] = engine
        defer { publishing[key] = nil }
        engine.bind(permit.plan)
        if permit.status == "scheduled" {
          permit.status = "publishing"
          try persistPermit(permit, for: item)
          _ = try await engine.publishDue(subscriptionID: permit.plan.subscriptionID)
        } else if permit.status == "publishing" {
          _ = try await engine.recover(allowNewPR: false)
        } else { try await engine.pollCI() }
        guard !shuttingDown else { return }
        _ = try publicationSource(item)
        guard let record = try engine.listPublications().last else {
          throw ManagedPublicationError.frozen("No receipt")
        }
        guard let current = item.publicationData,
          try JSONDecoder().decode(PublicationPermit.self, from: current).status != "cancelled" else { continue }
        permit.status = record.status.rawValue
        permit.prID = record.pullRequestID
        if let id = record.pullRequestID, !permit.reported {
          context.insert(SubscriptionOutboxItem(dedupeKey: "publication|" + item.dedupeKey,
            subscriptionID: source.id, botID: source.botID, threadID: source.threadID,
            body: "\(item.externalID) · PR \(id)", changeIDs: [], now: now))
          permit.reported = true
        }
        try persistPermit(permit, for: item)
      } catch is ManagedPublicationSimulatedCrash {
        return
      } catch {
        guard !shuttingDown else { return }
        errorMessage = String(describing: error)
        guard item.publicationData == data else { continue }
        permit.status = "frozen"
        try? persistPermit(permit, for: item)
      }
    }
  }
}

extension SessionStore {
  /// Construct a reviewable diff from immutable Git objects. No commit messages, patches
  /// from the network, Git filters or worktree commands are interpreted here.
  public func publicationAnalysis(subscriptionID: UUID, changeID: String, repository: String,
    baseline: String, allowedPaths: [String]) async throws -> String {
    guard let item = candidates(subscriptionID).first(where: { $0.externalID == changeID }),
      item.processed, item.publicationData == nil else {
      throw ManagedPublicationError.unauthorized("请先选择已记录且尚未发布的变更。")
    }
    let source = try publicationSource(item)
    guard source.sourceKind == .localGit else {
      throw ManagedPublicationError.unauthorized("仅支持本机 Git 来源。")
    }
    let path = source.locator
    let payload = try await Task.detached(priority: .utility) {
      try LocalPublicationDiff.build(sourceID: subscriptionID.uuidString, source: path,
        change: changeID, target: repository, baseline: baseline, paths: allowedPaths)
    }.value
    guard !shuttingDown, try publicationSource(item).locator == path, item.publicationData == nil
    else { throw ManagedPublicationError.unauthorized("变更已失效。") }
    return payload
  }
}

enum LocalPublicationDiff {
  static func build(sourceID: String, source: String, change: String, target: String,
    baseline: String, paths: [String]) throws -> String {
    let invalid = ManagedPublicationError.validationFailed("仅接受单父提交中白名单内的普通 UTF-8 文本变更，且目标基线必须与旧文件一致。")
    func sha(_ id: String) -> Bool {
      (id.count == 40 || id.count == 64) && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    guard source.hasPrefix("/"), target.hasPrefix("/"), sha(change), sha(baseline),
      !paths.isEmpty else { throw invalid }
    func git(_ repo: String, _ arguments: [String]) throws -> String {
      try ManagedPublicationGit.run(["--no-replace-objects", "--literal-pathspecs"] + arguments,
        directory: repo, gitBinary: "/usr/bin/git",
        environment: ["PATH": "/usr/bin:/bin", "HOME": "/var/empty", "GIT_CONFIG_NOSYSTEM": "1",
          "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": ""])
    }
    let history = try git(source, ["rev-list", "--parents", "-1", change]).split(whereSeparator: \.isWhitespace)
    guard history.count == 2, history[0] == change, sha(String(history[1])),
      try git(target, ["rev-parse", "--verify", "HEAD"]).trimmingCharacters(in: .newlines) == baseline else { throw invalid }
    let raw = try git(source, ["diff-tree", "--raw", "-z", "--no-abbrev", "--no-renames",
      "--no-ext-diff", "--no-textconv", "-r", String(history[1]), change])
    let entries = raw.split(separator: "\0")
    guard entries.count.isMultiple(of: 2), (2...32).contains(entries.count) else { throw invalid }
    var files: [ManagedPublicationFileChange] = []
    var remaining = 1_048_576
    func blob(_ id: String) throws -> String {
      guard sha(id), let count = Int(try git(source, ["cat-file", "-s", id]).trimmingCharacters(in: .newlines)),
        count <= min(262_144, remaining) else { throw invalid }
      let text = try git(source, ["cat-file", "blob", id])
      guard text.utf8.count == count, !text.contains("\0") else { throw invalid }
      remaining -= count
      return text
    }
    for i in stride(from: 0, to: entries.count, by: 2) {
      let fields = entries[i].split(separator: " ").map(String.init)
      let path = String(entries[i+1])
      guard fields.count == 5, ManagedPublicationPath.normalized(path) == path,
        ManagedPublicationPath.isAllowed(path, prefixes: paths),
        path.rangeOfCharacter(from: .controlCharacters) == nil,
        !path.lowercased().split(separator: "/").contains(".git") else { throw invalid }
      let old = try git(target, ["ls-tree", "-z", baseline, "--", path])
      let action: ManagedPublicationFileChange.Action
      switch (fields[0], fields[1], fields[4]) {
      case (":000000", "100644", "A"):
        guard old.isEmpty else { throw invalid }
        action = .add
      case (":100644", "100644", "M"), (":100644", "000000", "D"):
        guard old == "100644 blob \(fields[2])\t\(path)\0" else { throw invalid }
        _ = try blob(fields[2])
        action = fields[4] == "M" ? .modify : .delete
      default: throw invalid
      }
      files.append(.init(path: path, action: action, contents: action == .delete ? nil : try blob(fields[3])))
    }
    // A remove/add pair can be a rename, even if its content changed enough to defeat Git's heuristic.
    guard !files.contains(where: { $0.action == .add }) || !files.contains(where: { $0.action == .delete })
    else { throw invalid }
    let diff = ManagedPublicationDiff(changeID: change, sourceID: sourceID,
      title: "Git " + String(change.prefix(12)), summary: files.map(\.path).joined(separator: "\n"),
      files: files, evidence: [.init(kind: "commit", locator: change, detail: String(history[1]))])
    return String(decoding: try JSONEncoder().encode(diff), as: UTF8.self)
  }
}
