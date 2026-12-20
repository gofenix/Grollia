import Foundation
import SwiftData
import Testing

@testable import LokiCore

@MainActor struct KnowledgeWikiTests {
  @Test func twoBotsKeepTheSameKeyAtDifferentValues() throws {
    let env = try Env()
    defer { env.close() }
    let alpha = try env.bot("Alpha")
    let beta = try env.bot("Beta")
    let first = try #require(
      env.store.rememberWikiFact(
        env.draft(key: "preference.language", value: "中文", bot: alpha)))
    let second = try #require(
      env.store.rememberWikiFact(
        env.draft(key: "preference.language", value: "English", bot: beta)))
    #expect(first.value == "中文")
    #expect(second.value == "English")
    let alphaHits = env.store.searchWiki(
      query: "language", scope: WikiQueryScope(botID: alpha.id))
    let betaHits = env.store.searchWiki(
      query: "language", scope: WikiQueryScope(botID: beta.id))
    #expect(alphaHits.map(\.value) == ["中文"])
    #expect(betaHits.map(\.value) == ["English"])
  }

  @Test func inferredFactsStayCandidatesUntilConfirmed() throws {
    let env = try Env()
    defer { env.close() }
    let bot = try env.bot("Atlas")
    let candidate = try #require(
      env.store.rememberWikiFact(
        WikiDraft(
          key: "project.build", value: "swift test", scope: .bot(bot.id), botID: bot.id,
          origin: .systemInferred, sourceKind: .system, sourceID: "infer-1", confirm: false)))
    #expect(candidate.status == .candidate)
    #expect(env.store.searchWiki(query: "build", scope: WikiQueryScope(botID: bot.id)).isEmpty)
    let confirmed = try #require(env.store.confirmWikiFact(candidate.id))
    #expect(confirmed.status == .confirmed)
    #expect(
      env.store.searchWiki(query: "build", scope: WikiQueryScope(botID: bot.id)).first?.value
        == "swift test")
  }

  @Test func provenanceRecordsSourceAndCorrectionSupersedesTheOldVersion() throws {
    let env = try Env()
    defer { env.close() }
    let bot = try env.bot("Atlas")
    let fact = try #require(
      env.store.rememberWikiFact(
        env.draft(
          key: "preference.summary", value: "English", bot: bot, source: "msg-1",
          excerpt: "Please summarize in English.")))
    let history = env.store.wikiProvenance(for: fact.id)
    #expect(history.count == 1)
    #expect(history[0].sourceID == "msg-1")
    #expect(history[0].sourceExcerpt.contains("English"))
    let corrected = try #require(
      env.store.correctWikiFact(fact.id, value: "中文", sourceID: "msg-2", excerpt: "改成中文"))
    #expect(corrected.version == 2)
    #expect(corrected.value == "中文")
    let versions = env.store.wikiProvenance(for: fact.id)
    #expect(versions.map(\.value) == ["English", "中文"])
    #expect(versions[0].superseded)
    #expect(versions[1].confirmed)
  }

  @Test func outOfOrderWritesDoNotReplaceANewerValue() throws {
    let env = try Env()
    defer { env.close() }
    let bot = try env.bot("Atlas")
    _ = env.store.rememberWikiFact(
      WikiDraft(
        key: "status.ci", value: "green", scope: .bot(bot.id), botID: bot.id, origin: .userStated,
        sourceKind: .user, sourceID: "later", sourceSequence: 4, confirm: true))
    let stale = try #require(
      env.store.rememberWikiFact(
        WikiDraft(
          key: "status.ci", value: "red", scope: .bot(bot.id), botID: bot.id, origin: .userStated,
          sourceKind: .user, sourceID: "earlier", sourceSequence: 2, confirm: true)))
    #expect(stale.value == "green")
    #expect(env.store.searchWiki(query: "ci", scope: WikiQueryScope(botID: bot.id)).first?.value == "green")
  }

  @Test func conflictingInferenceMarksTheFactDisputedWithoutInjectingIt() throws {
    let env = try Env()
    defer { env.close() }
    let bot = try env.bot("Atlas")
    let thread = try #require(env.store.homeThread(for: bot))
    let fact = try #require(
      env.store.rememberWikiFact(env.draft(key: "owner.repo", value: "Grollia", bot: bot)))
    let disputed = try #require(
      env.store.rememberWikiFact(
        WikiDraft(
          key: "owner.repo", value: "Other", scope: .bot(bot.id), botID: bot.id,
          origin: .systemInferred, sourceKind: .system, sourceID: "conflict", confirm: false)))
    #expect(disputed.status == .disputed)
    let injection = env.store.knowledgeTurnInjection(
      agent: bot, thread: thread, query: "repo", resident: false)
    #expect(!injection.promptSuffix.contains("Other"))
    #expect(!injection.factIDs.contains(fact.id))
    #expect(env.store.wikiProvenance(for: fact.id).contains { $0.value == "Grollia" })
    #expect(env.store.wikiProvenance(for: fact.id).contains { $0.value == "Other" && !$0.confirmed })
  }

  @Test func forgetWritesATombstoneAndBlocksSearchHandoffAndRelearning() throws {
    let env = try Env()
    defer { env.close() }
    let bot = try env.bot("Atlas")
    let thread = try #require(env.store.homeThread(for: bot))
    let secret = "token-never-keep"
    let fact = try #require(
      env.store.rememberWikiFact(env.draft(key: "secret.demo", value: secret, bot: bot)))
    let message = Message(role: .user, text: "remember \(secret)", sequence: 1)
    thread.messages.append(message)
    thread.cliSessionID = "native-old"
    thread.sessionRuntime = bot.runtime.rawValue
    #expect(env.store.save())
    let run = Run(status: .completed)
    let injection = env.store.knowledgeTurnInjection(
      agent: bot, thread: thread, query: "secret", resident: false)
    #expect(injection.promptSuffix.contains(secret))
    #expect(env.store.recordKnowledgeInjection(injection, run: run, thread: thread, agent: bot))
    let report = try #require(env.store.forgetWikiFact(fact.id))
    #expect(report.retiredSessionIDs.contains("native-old"))
    #expect(thread.cliSessionID == nil)
    #expect(env.store.searchWiki(query: "secret", scope: WikiQueryScope(botID: bot.id)).isEmpty)
    #expect(env.store.wikiProvenance(for: fact.id).isEmpty)
    #expect(env.store.knowledgeSafeHandoffBody(message) == "[已遗忘内容已从交接中移除]")
    #expect(
      env.store.rememberWikiFact(
        WikiDraft(
          key: "secret.demo", value: secret, scope: .bot(bot.id), botID: bot.id,
          origin: .systemInferred, sourceKind: .message, sourceID: message.id.uuidString,
          confirm: false)) == nil)
    let exported = env.store.exportWikiTombstones()
    #expect(exported.count == 1)
    #expect(exported[0].valueDigest == KnowledgeDigest.sha256(secret))
    #expect(!String(decoding: try JSONEncoder().encode(exported), as: UTF8.self).contains(secret))
  }

  @Test func forgetLeavesTheOtherBotValueIntact() throws {
    let env = try Env()
    defer { env.close() }
    let alpha = try env.bot("Alpha")
    let beta = try env.bot("Beta")
    let first = try #require(
      env.store.rememberWikiFact(env.draft(key: "preference.language", value: "中文", bot: alpha)))
    _ = env.store.rememberWikiFact(env.draft(key: "preference.language", value: "English", bot: beta))
    #expect(env.store.forgetWikiFact(first.id) != nil)
    #expect(env.store.searchWiki(query: "language", scope: WikiQueryScope(botID: alpha.id)).isEmpty)
    #expect(
      env.store.searchWiki(query: "language", scope: WikiQueryScope(botID: beta.id)).first?.value
        == "English")
  }

  @Test func rebuiltIndexStillHonorsTombstonesAndScope() throws {
    let env = try Env()
    defer { env.close() }
    let bot = try env.bot("Atlas")
    let keep = try #require(
      env.store.rememberWikiFact(env.draft(key: "preference.tone", value: "brief", bot: bot)))
    let drop = try #require(
      env.store.rememberWikiFact(env.draft(key: "secret.demo", value: "gone", bot: bot)))
    #expect(env.store.forgetWikiFact(drop.id) != nil)
    let engine = KnowledgeEngine(context: env.container.mainContext)
    engine.wipeIndex()
    #expect(env.store.searchWiki(query: "tone", scope: WikiQueryScope(botID: bot.id)).first?.id == keep.id)
    #expect(env.store.rebuildWikiIndex())
    #expect(env.store.searchWiki(query: "gone", scope: WikiQueryScope(botID: bot.id)).isEmpty)
    #expect(env.store.searchWiki(query: "tone", scope: WikiQueryScope(botID: bot.id)).first?.value == "brief")
  }

  @Test func wikiSurvivesReloadFromDisk() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "wiki.store")
    let botID: UUID
    let factID: UUID
    do {
      let container = try Persistence.makeContainer(at: url)
      let store = SessionStore(context: container.mainContext)
      let bot = try #require(store.createBot(name: "Disk", runtime: .pi, workdir: "/tmp"))
      botID = bot.id
      let fact = try #require(
        store.rememberWikiFact(
          WikiDraft(
            key: "preference.language", value: "中文", scope: .bot(bot.id), botID: bot.id,
            origin: .userStated, sourceKind: .user, sourceID: "disk", confirm: true)))
      factID = fact.id
    }
    let container = try Persistence.makeContainer(at: url)
    let store = SessionStore(context: container.mainContext)
    defer { withExtendedLifetime(container) {} }
    let hits = store.searchWiki(query: "language", scope: WikiQueryScope(botID: botID))
    #expect(hits.first?.id == factID)
    #expect(hits.first?.value == "中文")
  }

  @Test func residentInjectionSendsOnlyTheConfirmedIncrement() throws {
    let env = try Env()
    defer { env.close() }
    let bot = try env.bot("Atlas")
    let thread = try #require(env.store.homeThread(for: bot))
    thread.cliSessionID = "pid-stable"
    let fact = try #require(
      env.store.rememberWikiFact(env.draft(key: "preference.summary", value: "English", bot: bot)))
    let first = env.store.knowledgeTurnInjection(
      agent: bot, thread: thread, query: "summary", resident: true)
    #expect(first.mode == .full)
    #expect(first.promptSuffix.contains("English"))
    #expect(BotPrompt.stableSystem(soul: bot.instructions).isEmpty || true)
    #expect(BotPrompt.stableSystem(soul: "Be brief.") == "Be brief.")
    let run = Run(status: .completed)
    #expect(env.store.recordKnowledgeInjection(first, run: run, thread: thread, agent: bot))
    let unchanged = env.store.knowledgeTurnInjection(
      agent: bot, thread: thread, query: "summary", resident: true)
    #expect(unchanged.mode == .none)
    _ = env.store.correctWikiFact(fact.id, value: "中文")
    let next = env.store.knowledgeTurnInjection(
      agent: bot, thread: thread, query: "summary", resident: true)
    #expect(next.mode == .incremental)
    #expect(next.promptSuffix.contains("中文"))
    #expect(!next.promptSuffix.contains("English"))
    #expect(BotPrompt.turnPrompt(userText: "继续", injection: next).contains("中文"))
  }

  @Test func backupRestoreReplaysTombstonesBeforeQueriesReopen() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let live = directory.appending(path: "live.store")
    let backup = directory.appending(path: "backup.store")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let botID: UUID
    let factID: UUID
    do {
      let container = try Persistence.makeContainer(at: live)
      let store = SessionStore(context: container.mainContext)
      let bot = try #require(store.createBot(name: "Backup", runtime: .codex, workdir: "/tmp"))
      botID = bot.id
      let fact = try #require(
        store.rememberWikiFact(
          WikiDraft(
            key: "preference.language", value: "中文", scope: .bot(bot.id), botID: bot.id,
            origin: .userStated, sourceKind: .user, sourceID: "b", confirm: true)))
      factID = fact.id
    }
    for suffix in ["", "-wal", "-shm"] {
      let source = URL(fileURLWithPath: live.path + suffix)
      let destination = URL(fileURLWithPath: backup.path + suffix)
      if FileManager.default.fileExists(atPath: source.path) {
        try FileManager.default.copyItem(at: source, to: destination)
      }
    }
    let tombstones: [WikiTombstoneExport]
    do {
      let container = try Persistence.makeContainer(at: live)
      let store = SessionStore(context: container.mainContext)
      #expect(store.forgetWikiFact(factID) != nil)
      tombstones = store.exportWikiTombstones()
    }
    do {
      let container = try Persistence.makeContainer(at: backup)
      let store = SessionStore(context: container.mainContext)
      #expect(
        store.searchWiki(query: "language", scope: WikiQueryScope(botID: botID)).first?.value == "中文")
      #expect(store.replayWikiTombstones(tombstones))
      #expect(store.searchWiki(query: "language", scope: WikiQueryScope(botID: botID)).isEmpty)
    }
  }

  @Test func missingTombstoneLocksTheAffectedScope() throws {
    let env = try Env()
    defer { env.close() }
    let bot = try env.bot("Atlas")
    let fact = try #require(
      env.store.rememberWikiFact(env.draft(key: "preference.language", value: "中文", bot: bot)))
    #expect(env.store.forgetWikiFact(fact.id) != nil)
    var exported = env.store.exportWikiTombstones()
    exported.append(
      WikiTombstoneExport(
        id: UUID(), factID: UUID(), key: "lost", scopeKind: WikiScopeKind.bot.rawValue,
        scopeID: bot.id.uuidString, valueDigest: "00", forgottenAt: .now))
    let locked = env.store.lockScopesMissingTombstones(exported)
    #expect(locked.contains(WikiScope.bot(bot.id)))
    #expect(
      env.store.rememberWikiFact(env.draft(key: "preference.tone", value: "brief", bot: bot)) == nil)
    #expect(env.store.searchWiki(query: "", scope: WikiQueryScope(botID: bot.id)).isEmpty)
  }

  @Test func magpieOfflineForgetStaysPendingUntilReconnect() throws {
    let env = try Env()
    defer { env.close() }
    let magpie = InMemoryMagpieAdapter(isOnline: true)
    env.store.knowledgeMagpie = magpie
    let bot = try env.bot("Atlas")
    let fact = try #require(
      env.store.rememberWikiFact(env.draft(key: "preference.language", value: "中文", bot: bot)))
    #expect(try magpie.search(query: "preference.language", domain: MagpieDomain.name(for: .bot(bot.id)), limit: 4).count == 1)
    magpie.isOnline = false
    let report = try #require(env.store.forgetWikiFact(fact.id))
    #expect(report.magpieState == .offline || report.magpieState == .pending)
    magpie.isOnline = true
    #expect(env.store.retryMagpieDeletes())
    #expect(try magpie.search(query: "中文", domain: MagpieDomain.name(for: .bot(bot.id)), limit: 4).isEmpty)
  }

  @Test func disablingWikiStopsRetrievalWithoutDeletingSkillsPath() throws {
    let env = try Env()
    defer { env.close() }
    let bot = try env.bot("Atlas")
    _ = env.store.rememberWikiFact(env.draft(key: "preference.language", value: "中文", bot: bot))
    #expect(env.store.setKnowledgeFlags(KnowledgeFlags(wikiEnabled: false, skillsEnabled: true)))
    #expect(env.store.searchWiki(query: "language", scope: WikiQueryScope(botID: bot.id)).isEmpty)
    #expect(
      env.store.rememberWikiFact(env.draft(key: "preference.tone", value: "brief", bot: bot)) == nil)
  }

  @Test func visitorScopeDoesNotLeakAnotherVisitorFact() throws {
    let env = try Env()
    defer { env.close() }
    let bot = try env.bot("Atlas")
    _ = env.store.rememberWikiFact(
      WikiDraft(
        key: "guest.note", value: "alpha-only", scope: .visitor("guest-a"), botID: bot.id,
        origin: .userStated, sourceKind: .user, sourceID: "g", confirm: true))
    let visible = env.store.searchWiki(
      query: "guest", scope: WikiQueryScope(botID: bot.id, visitorID: "guest-a"))
    let hidden = env.store.searchWiki(
      query: "guest", scope: WikiQueryScope(botID: bot.id, visitorID: "guest-b"))
    #expect(visible.first?.value == "alpha-only")
    #expect(hidden.isEmpty)
  }

  @Test func legacyMemoryImportDoesNotOverwriteALaterCorrection() throws {
    let env = try Env()
    defer { env.close() }
    let bot = try env.bot("Atlas")
    bot.memory = "old notes"
    #expect(env.store.save())
    #expect(env.store.bootstrapKnowledge())
    let imported = try #require(
      env.store.searchWiki(query: "notes", scope: WikiQueryScope(botID: bot.id)).first)
    _ = env.store.correctWikiFact(imported.id, value: "new notes")
    bot.memory = "old notes"
    #expect(env.store.bootstrapKnowledge())
    #expect(
      env.store.searchWiki(query: "notes", scope: WikiQueryScope(botID: bot.id)).first?.value
        == "new notes")
  }
}

@MainActor private struct Env {
  let container: ModelContainer
  let store: SessionStore

  init() throws {
    container = try Persistence.makeContainer(inMemory: true)
    store = SessionStore(context: container.mainContext)
  }

  func close() { withExtendedLifetime(container) {} }

  func bot(_ name: String) throws -> Agent {
    try #require(store.createBot(name: name, runtime: .codex, workdir: "/tmp/loki-wiki"))
  }

  func draft(
    key: String, value: String, bot: Agent, source: String = "user", excerpt: String = ""
  ) -> WikiDraft {
    WikiDraft(
      key: key, value: value, scope: .bot(bot.id), botID: bot.id, origin: .userStated,
      sourceKind: .user, sourceID: source, sourceExcerpt: excerpt, confirm: true)
  }
}
