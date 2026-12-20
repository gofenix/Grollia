import Foundation
import SwiftData

/// In-memory turn overrides. They are never written to Wiki or Skill records.
@MainActor
enum KnowledgeTurnOverrides {
  static var values: [UUID: String] = [:]
}

extension SessionStore {
  /// Magpie is optional. Assign an adapter before bootstrap to enable replica sync.
  public var knowledgeMagpie: (any MagpieMemoryAdapting)? {
    get { KnowledgeRuntime.magpie(for: self) }
    set { KnowledgeRuntime.setMagpie(newValue, for: self) }
  }

  public func knowledgeAvailable() -> Bool { knowledgeEngine().available }

  public func knowledgeFlags() -> KnowledgeFlags { knowledgeEngine().flags() }

  @discardableResult
  public func setKnowledgeFlags(_ flags: KnowledgeFlags) -> Bool {
    let engine = knowledgeEngine()
    engine.setFlags(flags)
    return save()
  }

  @discardableResult
  public func rememberWikiFact(_ draft: WikiDraft) -> WikiFactSnapshot? {
    do {
      let snapshot = try knowledgeEngine().remember(draft)
      return save() ? snapshot : nil
    } catch {
      errorMessage = knowledgeError(error)
      return nil
    }
  }

  @discardableResult
  public func confirmWikiFact(_ id: UUID) -> WikiFactSnapshot? {
    do {
      let snapshot = try knowledgeEngine().confirm(factID: id)
      return save() ? snapshot : nil
    } catch {
      errorMessage = knowledgeError(error)
      return nil
    }
  }

  @discardableResult
  public func correctWikiFact(_ id: UUID, value: String, sourceID: String = "user", excerpt: String = "")
    -> WikiFactSnapshot?
  {
    do {
      let snapshot = try knowledgeEngine().correct(
        factID: id, value: value, sourceID: sourceID, excerpt: excerpt)
      return save() ? snapshot : nil
    } catch {
      errorMessage = knowledgeError(error)
      return nil
    }
  }

  /// Persist a tombstone, wipe derived wiki state, retire native sessions, and isolate late runs.
  @discardableResult
  public func forgetWikiFact(_ id: UUID) -> WikiForgetReport? {
    do {
      let messages = (try? context.fetch(FetchDescriptor<Message>())) ?? []
      let report = try knowledgeEngine().forget(factID: id, messages: messages)
      if let fact = try? context.fetch(FetchDescriptor<WikiFact>()).first(where: { $0.id == id }),
        let botID = fact.botID
      {
        knowledgeEngine().retireSkillForForgottenPreference(botID: botID, key: report.key)
      }
      applyForgetLifecycle(report)
      return save() ? report : nil
    } catch {
      errorMessage = knowledgeError(error)
      return nil
    }
  }

  public func searchWiki(query: String, scope: WikiQueryScope) -> [WikiFactSnapshot] {
    (try? knowledgeEngine().search(query: query, scope: scope)) ?? []
  }

  public func wikiProvenance(for id: UUID) -> [WikiVersionSnapshot] {
    (try? knowledgeEngine().provenance(factID: id)) ?? []
  }

  public func rebuildWikiIndex() -> Bool {
    knowledgeEngine().rebuildIndex()
    return save()
  }

  /// UI / worker / lifecycle: build the prompt fragment for this turn.
  public func knowledgeTurnInjection(
    agent: Agent, thread: ChatThread, query: String, resident: Bool, visitorID: String? = nil,
    sessionID: String? = nil
  ) -> WikiTurnInjection {
    let scope = WikiQueryScope(
      projectID: thread.workingDirectory, botID: agent.id, visitorID: visitorID)
    return (try? knowledgeEngine().injection(
      scope: scope, query: query, threadID: thread.id,
      sessionID: sessionID ?? thread.cliSessionID ?? "",
      resident: resident)) ?? .empty
  }

  /// Call after the host actually sends the fragment to a Run.
  @discardableResult
  public func recordKnowledgeInjection(
    _ injection: WikiTurnInjection, run: Run, thread: ChatThread, agent: Agent,
    sessionID: String? = nil
  ) -> Bool {
    knowledgeEngine().recordInjection(
      injection, runID: run.id, threadID: thread.id, botID: agent.id,
      sessionID: sessionID ?? thread.cliSessionID ?? run.cliSessionID ?? "")
    return save()
  }

  /// Completion receipts rewrite the native session that actually received the fragment.
  @discardableResult
  public func bindKnowledgeInjectionSession(run: Run, thread: ChatThread, sessionID: String? = nil)
    -> Bool
  {
    let resolved = sessionID ?? run.cliSessionID ?? thread.cliSessionID ?? ""
    guard !resolved.isEmpty else { return true }
    let records =
      ((try? context.fetch(FetchDescriptor<WikiInjectionRecord>())) ?? []).filter { $0.runID == run.id }
    guard !records.isEmpty else { return true }
    for record in records { record.sessionID = resolved }
    let cursors = ((try? context.fetch(FetchDescriptor<WikiSessionCursor>())) ?? []).filter {
      $0.threadID == thread.id && ($0.sessionID == run.id.uuidString || $0.sessionID == resolved)
    }
    if let empty = cursors.first(where: { $0.sessionID == run.id.uuidString }),
      cursors.contains(where: { $0.sessionID == resolved && $0.botID == empty.botID }) == false
    {
      empty.sessionID = resolved
    }
    return save()
  }

  public func knowledgeSystemInstructions(for agent: Agent) -> String {
    if knowledgeAvailable(), knowledgeFlags().wikiEnabled {
      return BotPrompt.stableSystem(soul: agent.instructions)
    }
    return BotPrompt.instructions(soul: agent.instructions, memory: agent.memory)
  }

  public func knowledgeRedactedPrompt(_ text: String, messages: [Message]) -> String {
    var result = text
    for message in messages {
      let safe = knowledgeSafeHandoffBody(message)
      if safe != message.text, !message.text.isEmpty {
        result = result.replacingOccurrences(of: message.text, with: safe)
      }
    }
    return result
  }

  func knowledgeRedactedPlan(_ plan: ContextHandoff.Plan, messages: [Message])
    -> ContextHandoff.Plan
  {
    var plan = plan
    plan.selected = plan.selected.map { knowledgeRedactedItem($0, messages: messages) }
    plan.omitted = plan.omitted.map { knowledgeRedactedItem($0, messages: messages) }
    plan.inline = knowledgeRedactedPrompt(plan.inline, messages: messages)
    plan.context = knowledgeRedactedPrompt(plan.context, messages: messages)
    return plan
  }

  public func knowledgeAttachTurn(
    _ input: String, agent: Agent, thread: ChatThread, run: Run, query: String, resident: Bool,
    skills: Bool, visitorID: String? = nil, sessionID: String? = nil
  ) -> String {
    let injection = knowledgeTurnInjection(
      agent: agent, thread: thread, query: query, resident: resident, visitorID: visitorID,
      sessionID: sessionID)
    let skillText =
      skills
      ? ((try? knowledgeEngine().skillPrompt(
        botID: agent.id, query: query, temporaryOverride: KnowledgeTurnOverrides.values[run.id])) ?? "")
      : ""
    guard injection.mode != .none || !skillText.isEmpty else { return input }
    if injection.mode != .none && !recordKnowledgeInjection(
      injection, run: run, thread: thread, agent: agent, sessionID: sessionID) { return input }
    return BotPrompt.turnPrompt(userText: input, injection: injection, skills: skillText)
  }

  private func knowledgeRedactedItem(_ item: ContextHandoff.Item, messages: [Message])
    -> ContextHandoff.Item
  {
    var item = item
    let rawID = item.id.split(separator: ":").first.map(String.init) ?? item.id
    guard let message = messages.first(where: { $0.id.uuidString == rawID }) else { return item }
    let safe = knowledgeSafeHandoffBody(message)
    if safe != message.text { item.text = safe }
    return item
  }

  public func knowledgeSafeHandoffBody(_ message: Message) -> String {
    knowledgeEngine().filteredHandoffBody(message)
  }

  public func knowledgeSafeTranscript(_ messages: [Message]) -> String {
    messages.filter { !$0.hidden }.map { message in
      let body = knowledgeSafeHandoffBody(message)
      let reaction = message.reaction.map { " 〔主人回应：\($0)〕" } ?? ""
      let state = message.run.map { " (" + $0.status.rawValue + ")" } ?? ""
      return
        "[\(message.sequence) \(message.senderName ?? message.role.rawValue)\(state)] \(body)\(reaction)"
    }.joined(separator: "\n")
  }

  /// Worker prompt: wiki notes plus enabled skills. Temporary overrides stay in memory for this turn.
  public func knowledgeWorkerPreamble(
    agent: Agent, thread: ChatThread, query: String, runID: UUID, temporaryOverride: String? = nil
  ) -> String {
    if let temporaryOverride { KnowledgeTurnOverrides.values[runID] = temporaryOverride }
    let injection = knowledgeTurnInjection(
      agent: agent, thread: thread, query: query, resident: false)
    let skills =
      (try? knowledgeEngine().skillPrompt(
        botID: agent.id, query: query, temporaryOverride: KnowledgeTurnOverrides.values[runID])) ?? ""
    return [injection.promptSuffix, skills].filter { !$0.isEmpty }.joined(separator: "\n\n")
  }

  public func clearKnowledgeTurnOverride(runID: UUID) {
    KnowledgeTurnOverrides.values.removeValue(forKey: runID)
  }

  @discardableResult
  public func proposeSkill(_ draft: SkillDraft) -> SkillSnapshot? {
    do {
      let snapshot = try knowledgeEngine().proposeSkill(draft)
      return save() ? snapshot : nil
    } catch {
      errorMessage = knowledgeError(error)
      return nil
    }
  }

  @discardableResult
  public func addSkillVersion(_ skillID: UUID, draft: SkillDraft) -> SkillSnapshot? {
    do {
      let snapshot = try knowledgeEngine().addSkillVersion(skillID: skillID, draft: draft)
      return save() ? snapshot : nil
    } catch {
      errorMessage = knowledgeError(error)
      return nil
    }
  }

  @discardableResult
  public func confirmSkill(_ skillID: UUID, version: Int) -> SkillSnapshot? {
    do {
      let snapshot = try knowledgeEngine().confirmSkill(skillID: skillID, version: version)
      return save() ? snapshot : nil
    } catch {
      errorMessage = knowledgeError(error)
      return nil
    }
  }

  @discardableResult
  public func verifySkill(_ skillID: UUID, version: Int, runID: UUID, evidence: String) -> SkillSnapshot? {
    do {
      let snapshot = try knowledgeEngine().verifySkill(
        skillID: skillID, version: version, runID: runID, evidence: evidence)
      return save() ? snapshot : nil
    } catch {
      errorMessage = knowledgeError(error)
      return nil
    }
  }

  public func skillVerificationCandidates(_ skillID: UUID, version: Int) -> [SkillVerificationCandidate] {
    knowledgeEngine().skillVerificationCandidates(skillID: skillID, version: version)
  }

  @discardableResult
  public func enableSkill(_ skillID: UUID, version: Int) -> SkillSnapshot? {
    do {
      let snapshot = try knowledgeEngine().enableSkill(skillID: skillID, version: version)
      return save() ? snapshot : nil
    } catch {
      errorMessage = knowledgeError(error)
      return nil
    }
  }

  @discardableResult
  public func disableSkill(_ skillID: UUID) -> SkillSnapshot? {
    do {
      let snapshot = try knowledgeEngine().disableSkill(skillID: skillID)
      return save() ? snapshot : nil
    } catch {
      errorMessage = knowledgeError(error)
      return nil
    }
  }

  public func authorizeSkillExecution(
    skillID: UUID, botID: UUID, inputs: [String: String], grantedTools: [String],
    satisfiedPreconditions: [String]
  ) -> SkillAuthorization {
    (try? knowledgeEngine().authorizeSkill(
      skillID: skillID, botID: botID, inputs: inputs, grantedTools: grantedTools,
      satisfiedPreconditions: satisfiedPreconditions)) ?? .deny("skills unavailable")
  }

  @discardableResult
  public func recordSkillExecution(
    skillID: UUID, version: Int, runID: UUID, botID: UUID, succeeded: Bool, evidence: String
  ) -> SkillSnapshot? {
    do {
      let snapshot = try knowledgeEngine().recordSkillResult(
        skillID: skillID, version: version, runID: runID, botID: botID, succeeded: succeeded,
        evidence: evidence)
      clearKnowledgeTurnOverride(runID: runID)
      return save() ? snapshot : nil
    } catch {
      errorMessage = knowledgeError(error)
      return nil
    }
  }

  /// Lifecycle: replay tombstones, rebuild the derived index, retry Magpie deletes.
  @discardableResult
  public func bootstrapKnowledge() -> Bool {
    knowledgeEngine().magpie = knowledgeMagpie
    knowledgeEngine().bootstrap()
    if let agents = try? context.fetch(FetchDescriptor<Agent>()) {
      for agent in agents where !agent.memory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        try? knowledgeEngine().importLegacyMemory(agent.memory, botID: agent.id)
      }
    }
    return save()
  }

  public func exportWikiTombstones() -> [WikiTombstoneExport] {
    knowledgeEngine().exportTombstones()
  }

  /// Restore path: preserve latest tombstones before opening an older backup.
  @discardableResult
  public func replayWikiTombstones(_ exported: [WikiTombstoneExport]) -> Bool {
    let messages = (try? context.fetch(FetchDescriptor<Message>())) ?? []
    knowledgeEngine().replayTombstones(exported, messages: messages)
    knowledgeEngine().rebuildIndex()
    return save()
  }

  @discardableResult
  public func lockScopesMissingTombstones(_ exported: [WikiTombstoneExport]) -> [WikiScope] {
    let locked = knowledgeEngine().verifyTombstoneCompleteness(exported)
    _ = save()
    return locked
  }

  public func retryMagpieDeletes() -> Bool {
    knowledgeEngine().magpie = knowledgeMagpie
    knowledgeEngine().retryPendingMagpieDeletes()
    return save()
  }

  /// Host restore still lives outside this file:
  /// Before restoring an older store, persist `exportWikiTombstones()`, then `replayWikiTombstones`
  /// and `lockScopesMissingTombstones` before scheduling.
  /// Skill execution in workers must call `authorizeSkillExecution` and `recordSkillExecution`.

  private func knowledgeEngine() -> KnowledgeEngine {
    let engine = KnowledgeRuntime.engine(for: self)
    engine.magpie = knowledgeMagpie
    return engine
  }

  private func knowledgeError(_ error: Error) -> String {
    switch error {
    case KnowledgeEngineError.wikiDisabled: return "个人 Wiki 已停用。"
    case KnowledgeEngineError.skillsDisabled: return "技能执行已停用。"
    case KnowledgeEngineError.unavailable: return "知识库尚未接入当前存储。"
    case KnowledgeEngineError.scopeLocked: return "该范围因删除标记不完整已停用。"
    case KnowledgeEngineError.rejected(let reason): return reason
    default: return error.localizedDescription
    }
  }

  private func applyForgetLifecycle(_ report: WikiForgetReport) {
    let threads = (try? context.fetch(FetchDescriptor<ChatThread>())) ?? []
    let affected = Set(report.affectedThreadIDs)
    for thread in threads where affected.contains(thread.id) || thread.messages.contains(where: {
      report.redactedMessageIDs.contains($0.id)
    }) {
      discardResident(thread)
      if let runtime = thread.sessionRuntime { thread.removeRuntimeSession(runtime) }
      for record in thread.runtimeSessionRecords() {
        thread.removeRuntimeSession(record.runtime)
      }
      thread.cliSessionID = nil
      thread.contextCursor = -1
      thread.sessionRuntime = nil
      for member in thread.members {
        member.sessionID = nil
        member.cursor = -1
      }
      for reply in thread.messages where report.affectedRunIDs.contains(reply.run?.id ?? UUID()) {
        if reply.run?.status == .running {
          if reply.isWorkerTask {
            markWorkerStopped(reply)
            stopWorkerProcess(reply.id)
          } else if let run = reply.run {
            finishRun(run, reply: reply, in: thread, status: .cancelled)
          }
        } else if let run = reply.run, run.status == .completed {
          // Late output from a revoked run must not be treated as current knowledge.
          run.errorMessage = (run.errorMessage ?? "") + " [knowledge-revoked]"
        }
      }
    }
  }
}

/// SessionStore cannot gain stored properties in an extension, so runtime wiki state is keyed here.
/// Engines are not cached: ObjectIdentifier reuse after a test releases SessionStore would
/// otherwise hand the next store a dangling ModelContext.
@MainActor
enum KnowledgeRuntime {
  private static var magpies: [ObjectIdentifier: any MagpieMemoryAdapting] = [:]

  static func engine(for store: SessionStore) -> KnowledgeEngine {
    KnowledgeEngine(context: store.context, magpie: magpie(for: store))
  }

  static func magpie(for store: SessionStore) -> (any MagpieMemoryAdapting)? {
    magpies[ObjectIdentifier(store)]
  }

  static func setMagpie(_ adapter: (any MagpieMemoryAdapting)?, for store: SessionStore) {
    let key = ObjectIdentifier(store)
    if let adapter {
      magpies[key] = adapter
    } else {
      magpies.removeValue(forKey: key)
    }
  }
}
