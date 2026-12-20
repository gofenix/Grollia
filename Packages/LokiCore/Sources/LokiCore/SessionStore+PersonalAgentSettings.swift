import Foundation
import SwiftData

public struct PersonalAgentInitiativeSnapshot: Equatable, Sendable {
  public var mode: InitiativeMode
  public var quietStartMinute: Int?
  public var quietEndMinute: Int?
  public var timeZoneIdentifier: String
  public var dailyHostLimit: Int
  public var hostRequestsToday: Int
  public var subscriptionsAvailable: Bool
  public var knowledgeAvailable: Bool
  public var wikiEnabled: Bool
  public var skillsEnabled: Bool
}

public struct PersonalAgentNoticeSnapshot: Equatable, Sendable, Identifiable {
  public var id: String { dedupeKey }
  public var dedupeKey: String
  public var subscriptionID: UUID
  public var body: String
  public var status: OutboxStatus
  public var read: Bool
}

public struct PersonalAgentObserveSnapshot: Equatable, Sendable, Identifiable {
  public var id: UUID
  public var sourceKind: SubscriptionSourceKind
  public var locator: String
  public var evidence: String
  public var proposedAction: String
  public var createdAt: Date
}

public struct PersonalAgentSkillVersionSnapshot: Equatable, Sendable, Identifiable {
  public var id: Int { version }
  public var version: Int
  public var confirmed: Bool
  public var verified: Bool
  public var verificationMethod: String
  public var source: String
  public var steps: [SkillStep]
}

public struct PersonalAgentSettingsSnapshot: Equatable, Sendable {
  public var agentID: UUID
  public var threadID: UUID
  public var botName: String
  public var workingDirectory: String
  public var archived: Bool
  public var initiative: PersonalAgentInitiativeSnapshot
  public var subscriptions: [SubscriptionSnapshot]
  public var notices: [PersonalAgentNoticeSnapshot]
  public var observeCandidates: [PersonalAgentObserveSnapshot]
  public var wikiFacts: [WikiFactSnapshot]
  public var skills: [SkillSnapshot]
  public var skillVersions: [UUID: [PersonalAgentSkillVersionSnapshot]]
}

extension SessionStore {
  public func personalAgentSettings(
    agentID: UUID, threadID: UUID, wikiQuery: String = "", includeCandidates: Bool = true
  ) -> PersonalAgentSettingsSnapshot? {
    guard let bot = fetchAgent(agentID), let thread = fetchThread(threadID) else { return nil }
    let flags = knowledgeAvailable() ? knowledgeFlags() : KnowledgeFlags(wikiEnabled: false, skillsEnabled: false)
    let policy = initiativePolicyRecord(botID: agentID)
    let skills = personalAgentSkills(agentID: agentID)
    var versions: [UUID: [PersonalAgentSkillVersionSnapshot]] = [:]
    for skill in skills {
      versions[skill.id] = personalAgentSkillVersions(skill.id)
    }
    return PersonalAgentSettingsSnapshot(
      agentID: agentID, threadID: threadID, botName: bot.name,
      workingDirectory: thread.workingDirectory, archived: thread.archived,
      initiative: PersonalAgentInitiativeSnapshot(
        mode: initiativeMode(for: bot),
        quietStartMinute: policy?.quietStartMinute,
        quietEndMinute: policy?.quietEndMinute,
        timeZoneIdentifier: policy?.timeZoneIdentifier ?? "Asia/Shanghai",
        dailyHostLimit: policy?.dailyHostLimit ?? 30,
        hostRequestsToday: policy?.hostRequestsToday ?? 0,
        subscriptionsAvailable: SubscriptionPersistence.isRegistered(in: context),
        knowledgeAvailable: knowledgeAvailable(),
        wikiEnabled: flags.wikiEnabled,
        skillsEnabled: flags.skillsEnabled),
      subscriptions: subscriptionSnapshots(for: bot).sorted {
        $0.locator.localizedStandardCompare($1.locator) == .orderedAscending
      },
      notices: pendingSubscriptionNotices()
        .filter { $0.botID == agentID }
        .map {
          PersonalAgentNoticeSnapshot(
            dedupeKey: $0.dedupeKey, subscriptionID: $0.subscriptionID, body: $0.body,
            status: $0.status, read: $0.read)
        },
      observeCandidates: observeCandidates(for: bot).map {
        PersonalAgentObserveSnapshot(
          id: $0.id,
          sourceKind: SubscriptionSourceKind(rawValue: $0.sourceKindRaw) ?? .synthetic,
          locator: $0.locator, evidence: $0.evidence, proposedAction: $0.proposedAction,
          createdAt: $0.createdAt)
      }.sorted { $0.createdAt > $1.createdAt },
      wikiFacts: browsePersonalAgentWiki(
        agentID: agentID, threadID: threadID, query: wikiQuery, includeCandidates: includeCandidates),
      skills: skills,
      skillVersions: versions)
  }

  public func browsePersonalAgentWiki(
    agentID: UUID, threadID: UUID, query: String, includeCandidates: Bool
  ) -> [WikiFactSnapshot] {
    guard let thread = fetchThread(threadID) else { return [] }
    return searchWiki(
      query: query,
      scope: WikiQueryScope(
        projectID: thread.workingDirectory.isEmpty ? nil : thread.workingDirectory,
        botID: agentID, includeCandidates: includeCandidates))
  }

  @discardableResult
  public func setPersonalAgentInitiativeMode(_ mode: InitiativeMode, agentID: UUID) -> Bool {
    guard let bot = fetchAgent(agentID) else { return false }
    return setInitiativeMode(mode, for: bot)
  }

  @discardableResult
  public func setPersonalAgentQuietHours(
    startMinute: Int?, endMinute: Int?, timeZone: String = "Asia/Shanghai", agentID: UUID
  ) -> Bool {
    guard let bot = fetchAgent(agentID) else { return false }
    return setQuietHours(startMinute: startMinute, endMinute: endMinute, timeZone: timeZone, for: bot)
  }

  @discardableResult
  public func setPersonalAgentDailyHostLimit(_ limit: Int, agentID: UUID) -> Bool {
    guard let bot = fetchAgent(agentID) else { return false }
    return setDailyHostLimit(limit, for: bot)
  }

  @discardableResult
  public func createPersonalAgentSubscription(
    agentID: UUID, threadID: UUID, sourceKind: SubscriptionSourceKind, locator: String,
    impactCriteria: String = "", dailyMinute: Int? = nil
  ) -> UUID? {
    guard let bot = fetchAgent(agentID), let thread = fetchThread(threadID) else { return nil }
    let trimmed = locator.trimmingCharacters(in: .whitespacesAndNewlines)
    switch sourceKind {
    case .localGit:
      let path = URL(filePath: trimmed).standardizedFileURL.path
      guard path.hasPrefix("/") else { return nil }
      return createExplicitSubscription(
        bot: bot, thread: thread, sourceKind: .localGit, locator: path,
        impactCriteria: impactCriteria, dailyMinute: dailyMinute)
    case .githubReleases:
      guard let normalized = GitHubReleaseSource.normalizedLocator(trimmed) else { return nil }
      return createExplicitSubscription(
        bot: bot, thread: thread, sourceKind: .githubReleases, locator: normalized,
        impactCriteria: impactCriteria, dailyMinute: dailyMinute)
    case .synthetic:
      return nil
    }
  }

  @discardableResult
  public func rememberPersonalAgentWikiFact(
    agentID: UUID, threadID: UUID, key: String, value: String, scopeKind: WikiScopeKind
  ) -> WikiFactSnapshot? {
    guard let thread = fetchThread(threadID) else { return nil }
    let scope: WikiScope
    switch scopeKind {
    case .user:
      scope = .user()
    case .project:
      let path = thread.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !path.isEmpty else { return nil }
      scope = .project(path)
    case .bot:
      scope = .bot(agentID)
    case .visitor:
      return nil
    }
    return rememberWikiFact(
      WikiDraft(
        key: key, value: value, scope: scope, botID: agentID, origin: .userStated,
        sourceKind: .user, sourceID: "settings", confirm: true))
  }

  public func personalAgentSkills(agentID: UUID) -> [SkillSnapshot] {
    guard knowledgeAvailable() else { return [] }
    return ((try? context.fetch(FetchDescriptor<SkillRecord>())) ?? [])
      .filter { $0.botID == agentID && $0.status != .retired }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
      .map(\.snapshot)
  }

  public func personalAgentSkillVerificationCandidates(_ skillID: UUID, version: Int)
    -> [SkillVerificationCandidate]
  {
    skillVerificationCandidates(skillID, version: version)
  }

  public func personalAgentSkillVersions(_ skillID: UUID) -> [PersonalAgentSkillVersionSnapshot] {
    ((try? context.fetch(FetchDescriptor<SkillVersion>())) ?? [])
      .filter { $0.skillID == skillID }
      .sorted { $0.version < $1.version }
      .map {
        PersonalAgentSkillVersionSnapshot(
          version: $0.version, confirmed: $0.confirmed, verified: $0.verified,
          verificationMethod: $0.verificationMethod, source: $0.source, steps: $0.steps)
      }
  }

  @discardableResult
  public func proposePersonalAgentSkill(
    agentID: UUID, name: String, instruction: String, verificationMethod: String
  ) -> SkillSnapshot? {
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedMethod = verificationMethod.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty, !trimmedInstruction.isEmpty, !trimmedMethod.isEmpty else { return nil }
    return proposeSkill(
      SkillDraft(
        name: trimmedName, botID: agentID, scope: .bot(agentID),
        steps: [SkillStep(name: "step", instruction: trimmedInstruction)],
        verificationMethod: trimmedMethod, source: "settings"))
  }

  @discardableResult
  public func addPersonalAgentSkillVersion(
    skillID: UUID, agentID: UUID, instruction: String, verificationMethod: String
  ) -> SkillSnapshot? {
    guard let record = ((try? context.fetch(FetchDescriptor<SkillRecord>())) ?? [])
      .first(where: { $0.id == skillID && $0.botID == agentID })
    else { return nil }
    let trimmedInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedMethod = verificationMethod.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedInstruction.isEmpty, !trimmedMethod.isEmpty else { return nil }
    let previous = personalAgentSkillVersions(skillID).last
    return addSkillVersion(
      skillID,
      draft: SkillDraft(
        name: record.name, botID: agentID,
        scope: WikiScope(kind: WikiScopeKind(rawValue: record.scopeKindRaw) ?? .bot, id: record.scopeID),
        steps: [SkillStep(name: "step", instruction: trimmedInstruction)],
        verificationMethod: trimmedMethod, source: previous?.source ?? "settings"))
  }

  /// Engine rollback is not yet wrapped by SessionStore+Knowledge.
  @discardableResult
  public func rollbackSkill(_ skillID: UUID) -> SkillSnapshot? {
    do {
      let engine = KnowledgeRuntime.engine(for: self)
      engine.magpie = knowledgeMagpie
      let snapshot = try engine.rollbackSkill(skillID: skillID)
      return save() ? snapshot : nil
    } catch {
      switch error {
      case KnowledgeEngineError.wikiDisabled: errorMessage = "个人 Wiki 已停用。"
      case KnowledgeEngineError.skillsDisabled: errorMessage = "技能执行已停用。"
      case KnowledgeEngineError.unavailable: errorMessage = "知识库尚未接入当前存储。"
      case KnowledgeEngineError.scopeLocked: errorMessage = "该范围因删除标记不完整已停用。"
      case KnowledgeEngineError.rejected(let reason): errorMessage = reason
      default: errorMessage = error.localizedDescription
      }
      return nil
    }
  }

  private func initiativePolicyRecord(botID: UUID) -> InitiativePolicy? {
    guard SubscriptionPersistence.isRegistered(in: context) else { return nil }
    return ((try? context.fetch(FetchDescriptor<InitiativePolicy>())) ?? [])
      .first { $0.botID == botID }
  }
}
