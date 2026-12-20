import Foundation
import SwiftData
import Testing

@testable import LokiCore

@MainActor private func verificationRun(_ store: SessionStore, _ bot: Agent, _ text: String,
  step: String = "先验证再输出中文摘要") -> UUID {
  let thread = store.homeThread(for: bot)!
  let message = Message(role: .assistant, text: text, sequence: thread.messages.count)
  let run = Run(status: .completed)
  let tool = ToolStep(callID: "verify", name: "Read", summary: step, result: "ok", duration: 1, sequence: 0)
  tool.outcome = .success
  run.steps.append(tool)
  message.run = run
  thread.messages.append(message)
  _ = store.save()
  return run.id
}

@MainActor struct KnowledgeSkillTests {
  @Test func verificationRequiresScopedFreshSuccessfulRun() throws {
    let env = try SkillEnv()
    defer { env.close() }
    let bot = try env.bot()
    let other = try env.bot("other")
    let ready = try #require(env.enableReadySkill(bot: bot))
    for id in [UUID(), verificationRun(env.store, other, "new"), verificationRun(env.store, bot, "new", step: "wrong")] {
      #expect(env.store.verifySkill(ready.skill.id, version: 1, runID: id, evidence: "new") == nil)
    }
    let fresh = verificationRun(env.store, bot, "new")
    #expect(env.store.verifySkill(ready.skill.id, version: 1, runID: fresh, evidence: "new") != nil)
    let replay = verificationRun(env.store, bot, "verified-once")
    #expect(env.store.verifySkill(ready.skill.id, version: 1, runID: replay, evidence: "verified-once") == nil)
  }

  @Test func unconfirmedSkillCannotRun() throws {
    let env = try SkillEnv()
    defer { env.close() }
    let bot = try env.bot()
    let skill = try #require(env.store.proposeSkill(env.draft(bot: bot)))
    #expect(skill.status == .candidate)
    let auth = env.store.authorizeSkillExecution(
      skillID: skill.id, botID: bot.id, inputs: ["text": "diff"], grantedTools: ["Read"],
      satisfiedPreconditions: ["repo clean"])
    #expect(!auth.allowed)
  }

  @Test func confirmedVerifiedSkillRunsInsideGrantedTools() throws {
    let env = try SkillEnv()
    defer { env.close() }
    let bot = try env.bot()
    let skill = try #require(env.enableReadySkill(bot: bot)).skill
    let auth = env.store.authorizeSkillExecution(
      skillID: skill.id, botID: bot.id, inputs: ["text": "diff"], grantedTools: ["Read"],
      satisfiedPreconditions: ["repo clean"])
    #expect(auth.allowed)
    #expect(auth.version == 1)
    #expect(auth.steps.first?.instruction.contains("验证") == true)
  }

  @Test func skillCannotExpandTaskAuthorization() throws {
    let env = try SkillEnv()
    defer { env.close() }
    let bot = try env.bot()
    let skill = try #require(env.enableReadySkill(bot: bot)).skill
    let auth = env.store.authorizeSkillExecution(
      skillID: skill.id, botID: bot.id, inputs: ["text": "diff"], grantedTools: [],
      satisfiedPreconditions: ["repo clean"])
    #expect(!auth.allowed)
    #expect(auth.reason.contains("expand"))
  }

  @Test func skillDoesNotCrossBots() throws {
    let env = try SkillEnv()
    defer { env.close() }
    let alpha = try env.bot("Alpha")
    let beta = try env.bot("Beta")
    let skill = try #require(env.enableReadySkill(bot: alpha)).skill
    let auth = env.store.authorizeSkillExecution(
      skillID: skill.id, botID: beta.id, inputs: ["text": "diff"], grantedTools: ["Read"],
      satisfiedPreconditions: ["repo clean"])
    #expect(!auth.allowed)
  }

  @Test func disabledSkillIsNotInjectedOrAuthorized() throws {
    let env = try SkillEnv()
    defer { env.close() }
    let bot = try env.bot()
    let thread = try #require(env.store.homeThread(for: bot))
    let skill = try #require(env.enableReadySkill(bot: bot)).skill
    #expect(env.store.disableSkill(skill.id)?.status == .disabled)
    let prompt = env.store.knowledgeWorkerPreamble(
      agent: bot, thread: thread, query: "摘要", runID: UUID())
    #expect(!prompt.contains("先验证再输出中文摘要"))
    let auth = env.store.authorizeSkillExecution(
      skillID: skill.id, botID: bot.id, inputs: ["text": "diff"], grantedTools: ["Read"],
      satisfiedPreconditions: ["repo clean"])
    #expect(!auth.allowed)
  }

  @Test func failedExecutionRollsBackToTheLastVerifiedVersionAndRequiresFreshEvidence() throws {
    let env = try SkillEnv()
    defer { env.close() }
    let bot = try env.bot()
    let ready = try #require(env.enableReadySkill(bot: bot))
    let first = ready.skill
    var v2 = env.draft(bot: bot)
    v2.steps = [SkillStep(name: "summarize", instruction: "输出英文摘要", tools: ["Read"])]
    let updated = try #require(env.store.addSkillVersion(first.id, draft: v2))
    #expect(updated.status == .candidate)
    #expect(env.store.confirmSkill(first.id, version: 2) != nil)
    let run2 = verificationRun(env.store, bot, "v2-pass", step: "输出英文摘要")
    #expect(env.store.verifySkill(first.id, version: 2, runID: run2, evidence: "v2-pass") != nil)
    #expect(env.store.enableSkill(first.id, version: 2)?.currentVersion == 2)
    let rolled = try #require(
      env.store.recordSkillExecution(
        skillID: first.id, version: 2, runID: UUID(), botID: bot.id, succeeded: false,
        evidence: "v2-fail"))
    #expect(rolled.currentVersion == 1)
    #expect(rolled.status == .enabled)
    #expect(
      env.store.verifySkill(
        first.id, version: 1, runID: ready.runID, evidence: "verified-once") == nil)
    let fresh = verificationRun(env.store, bot, "reverify-v1")
    #expect(env.store.verifySkill(first.id, version: 1, runID: fresh, evidence: "reverify-v1") != nil)
    let auth = env.store.authorizeSkillExecution(
      skillID: first.id, botID: bot.id, inputs: ["text": "diff"], grantedTools: ["Read"],
      satisfiedPreconditions: ["repo clean"])
    #expect(auth.allowed)
    #expect(auth.steps.first?.instruction.contains("中文") == true)
  }

  @Test func temporaryOverrideIsNotPersistedAsPreferenceOrSkill() throws {
    let env = try SkillEnv()
    defer { env.close() }
    let bot = try env.bot()
    let thread = try #require(env.store.homeThread(for: bot))
    _ = env.store.rememberWikiFact(
      WikiDraft(
        key: "preference.summary", value: "先验证再输出中文摘要", scope: .bot(bot.id), botID: bot.id,
        origin: .userStated, sourceKind: .user, sourceID: "p", confirm: true))
    _ = try #require(env.enableReadySkill(bot: bot)).skill
    let runID = UUID()
    let override = "ZXQ-TEMP-OVERRIDE-ENGLISH-ONLY"
    let once = env.store.knowledgeWorkerPreamble(
      agent: bot, thread: thread, query: "摘要", runID: runID, temporaryOverride: override)
    #expect(once.contains(override))
    env.store.clearKnowledgeTurnOverride(runID: runID)
    let later = env.store.knowledgeWorkerPreamble(
      agent: bot, thread: thread, query: "摘要", runID: UUID())
    #expect(!later.contains(override))
    #expect(later.contains("先验证再输出中文摘要") || later.contains("中文"))
    #expect(env.store.searchWiki(query: override, scope: WikiQueryScope(botID: bot.id)).isEmpty)
    #expect(
      env.store.searchWiki(query: "summary", scope: WikiQueryScope(botID: bot.id)).allSatisfy {
        $0.value != override
      })
  }

  @Test func forgottenPreferenceStopsSkillInjectionAfterReload() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "skill.store")
    let botID: UUID
    do {
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext)
      let bot = try #require(store.createBot(name: "Skill", runtime: .pi, workdir: "/tmp"))
      botID = bot.id
      let fact = try #require(
        store.rememberWikiFact(
          WikiDraft(
            key: "preference.summary", value: "先验证再输出中文摘要", scope: .bot(bot.id), botID: bot.id,
            origin: .userStated, sourceKind: .user, sourceID: "p", confirm: true)))
      let skill = try #require(
        store.proposeSkill(
          SkillDraft(
            name: "preference.summary", botID: bot.id, scope: .bot(bot.id), inputs: ["text"],
            preconditions: ["repo clean"], toolPermissions: ["Read"],
            steps: [SkillStep(name: "go", instruction: "先验证再输出中文摘要", tools: ["Read"])],
            verificationMethod: "check language", source: "user")))
      #expect(store.confirmSkill(skill.id, version: 1) != nil)
      #expect(store.verifySkill(skill.id, version: 1, runID: verificationRun(store, bot, "ok"), evidence: "ok") != nil)
      #expect(store.enableSkill(skill.id, version: 1) != nil)
      #expect(store.forgetWikiFact(fact.id) != nil)
    }
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    defer { withExtendedLifetime(container) {} }
    let bot = try #require(try container.mainContext.fetch(FetchDescriptor<Agent>()).first)
    let thread = try #require(store.homeThread(for: bot))
    #expect(bot.id == botID)
    let prompt = store.knowledgeWorkerPreamble(
      agent: bot, thread: thread, query: "摘要", runID: UUID())
    #expect(!prompt.contains("先验证再输出中文摘要"))
    #expect(store.searchWiki(query: "summary", scope: WikiQueryScope(botID: botID)).isEmpty)
  }

  @Test func disablingSkillsLeavesWikiSearchAvailable() throws {
    let env = try SkillEnv()
    defer { env.close() }
    let bot = try env.bot()
    _ = env.store.rememberWikiFact(
      WikiDraft(
        key: "preference.summary", value: "中文", scope: .bot(bot.id), botID: bot.id,
        origin: .userStated, sourceKind: .user, sourceID: "p", confirm: true))
    #expect(env.store.setKnowledgeFlags(KnowledgeFlags(wikiEnabled: true, skillsEnabled: false)))
    #expect(
      env.store.searchWiki(query: "summary", scope: WikiQueryScope(botID: bot.id)).first?.value
        == "中文")
    #expect(env.store.proposeSkill(env.draft(bot: bot)) == nil)
  }
}

@MainActor private struct SkillEnv {
  let container: ModelContainer
  let store: SessionStore

  init() throws {
    container = try Persistence.makeContainer(inMemory: true)
    store = SessionStore(context: container.mainContext)
  }

  func close() { withExtendedLifetime(container) {} }

  func bot(_ name: String = "SkillBot") throws -> Agent {
    try #require(store.createBot(name: name, runtime: .claude, workdir: "/tmp/loki-skill"))
  }

  func draft(bot: Agent) -> SkillDraft {
    SkillDraft(
      name: "chinese-summary", botID: bot.id, scope: .bot(bot.id), inputs: ["text"],
      preconditions: ["repo clean"], toolPermissions: ["Read"],
      steps: [SkillStep(name: "summarize", instruction: "先验证再输出中文摘要", tools: ["Read"])],
      verificationMethod: "assert Chinese summary", source: "user")
  }

  func enableReadySkill(bot: Agent) -> (skill: SkillSnapshot, runID: UUID)? {
    guard let skill = store.proposeSkill(draft(bot: bot)) else { return nil }
    guard store.confirmSkill(skill.id, version: 1) != nil else { return nil }
    let runID = verificationRun(store, bot, "verified-once")
    guard store.verifySkill(skill.id, version: 1, runID: runID, evidence: "verified-once") != nil
    else { return nil }
    guard let enabled = store.enableSkill(skill.id, version: 1) else { return nil }
    return (enabled, runID)
  }
}
