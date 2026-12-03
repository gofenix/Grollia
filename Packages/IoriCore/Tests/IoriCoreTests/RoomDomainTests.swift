import Foundation
import SwiftData
import Testing

@testable import IoriCore

@MainActor struct RoomDomainTests {
  @Test func chineseDomainKeywordsMatchWithoutSpaces() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let review = Agent(name: "审阅", runtime: .claude)
    review.domain = "review 审阅 风险 测试"
    let design = Agent(name: "设计", runtime: .claude)
    design.domain = "design 设计 UI"
    container.mainContext.insert(review)
    container.mainContext.insert(design)
    let room = try #require(store.createRoom(title: "群", agents: [review, design]))

    let ordered = RoomPolicy.select("帮我审阅这段改动的风险", members: room.members)
    #expect(ordered.first?.agent?.id == review.id)
  }
}
