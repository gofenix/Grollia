import Foundation
import SwiftData
import Testing
@testable import LokiCore

@MainActor struct HomeLabHistoryTests {
  @Test func scopedSnapshotNeverCrossesModesAndEmptySnapshotHasAnEnd() throws {
    let c = try Persistence.makeContainer(inMemory: true)
    let s = SessionStore(context: c.mainContext)
    let agent = Agent(name: "Test", runtime: .pi)
    c.mainContext.insert(agent)
    let t = try #require(s.homeThread(for: agent))
    let bot = try #require(s.homeLabBots().first)
    let empty = try #require(s.homeLabHistory(bot))
    let pages = empty.pages(since: nil)
    #expect(pages.count == 1 && pages[0].last && pages[0].messages.isEmpty)
    #expect(empty.pages(since: empty).isEmpty)
    var commits: [HomeLabChanges] = []
    s.onHomeLabCommit = { commits.append($0) }
    let cloud = Message(role: .user, text: "test", sequence: 1)
    let local = Message(role: .user, text: "local", sequence: 2)
    local.senderRuntime = RuntimeKind.local.rawValue
    let secret = Message(role: .assistant, text: "secret", sequence: 3)
    secret.hidden = true
    let other = Message(role: .assistant, text: "job internal", sequence: 4)
    other.kind = .workerTask
    let proactive = Message(role: .assistant, text: "reminder", sequence: 5)
    proactive.isProactive = true
    t.messages.append(contentsOf: [cloud, local, secret, other, proactive])
    #expect(s.save())
    let changed = try #require(commits.last?.messages[t.id])
    let snap = try #require(s.homeLabHistory(bot, previous: empty, changed: changed))
    let paged = snap.pages(since: nil, limit: 1)
    #expect(paged.count == 2)
    #expect(paged.flatMap(\.messages).map(\.text) == ["test", "reminder"])
    #expect(paged.map(\.last) == [false,true])
    #expect(try JSONSerialization.jsonObject(with: JSONEncoder().encode(bot)) as? [String: Any] != nil)
    c.mainContext.insert(WikiRedaction(messageID: cloud.id, factID: UUID(), threadID: t.id))
    #expect(s.save())
    let redacted = try #require(s.homeLabHistory(bot, previous: snap, changed: commits.last?.messages[t.id] ?? []))
    #expect(redacted.pages(since: snap).first?.removed == [cloud.id.uuidString.lowercased()])
    agent.runtime = .local
    #expect(s.save())
    #expect(s.homeLabHistory(bot) == nil)
    let localBot = try #require(s.homeLabBots().first)
    let isolated = try #require(s.homeLabHistory(localBot))
    #expect(isolated.lines.values.map(\.text) == ["local"])
    #expect(isolated.jobs.isEmpty)
    #expect(!s.homeLabAccept(.init(requestID: UUID().uuidString, text: "wrong mode", threadID: t.id.uuidString, local: false), in: t))
    t.archived = true
    #expect(s.save())
    #expect(s.homeLabBots().isEmpty)
    #expect(s.homeLabHistory(localBot) == nil)
  }

  @Test func deduplicatesByStableUserIDAndRejectsWrongThread() throws {
    let c = try Persistence.makeContainer(inMemory: true)
    let s = SessionStore(context: c.mainContext)
    let agent = Agent(name: "QA", runtime: .pi)
    c.mainContext.insert(agent)
    let t = try #require(s.homeThread(for: agent))
    let user = Message(role: .user, text: "already sent", sequence: 0)
    t.messages.append(user)
    #expect(s.save())
    let request = HomeLabChatRequest(requestID: user.id.uuidString.lowercased(), text: user.text, threadID: t.id.uuidString)
    #expect(s.homeLabAccept(request, in: t))
    #expect(t.messages.count == 1)
    #expect(!s.homeLabAccept(.init(requestID: user.id.uuidString, text: user.text, threadID: UUID().uuidString), in: t))
    #expect(!s.homeLabControl(.init(action: .start, text: "x", threadID: UUID().uuidString, requestID: UUID().uuidString), in: t))
    #expect(s.colleagueListJobs(in: t).isEmpty)
  }
}
