import Foundation
import Testing

@testable import LokiCore

@MainActor struct InertOutputTests {
  @Test func streamsPlainRepliesAndLiteralRouteBlocks() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "Router", runtime: .claude)
    container.mainContext.insert(agent)
    let thread = try #require(store.createThread(agent: agent))

    let plainReply = Message(role: .assistant, text: "", sequence: 0)
    plainReply.senderName = agent.name
    plainReply.senderRuntime = agent.runtime.rawValue
    plainReply.senderAgentID = agent.id
    plainReply.sourceMessageIDs = []
    plainReply.run = Run(status: .running)
    thread.messages.append(plainReply)

    store.apply(.text("你好"), reply: plainReply, thread: thread)
    #expect(plainReply.text == "你好")
    store.apply(.text("，请问有什么需要帮忙？"), reply: plainReply, thread: thread)
    #expect(plainReply.text == "你好，请问有什么需要帮忙？")
    store.apply(.done, reply: plainReply, thread: thread)
    #expect(plainReply.text == "你好，请问有什么需要帮忙？")

    let routeReply = Message(role: .assistant, text: "", sequence: 1)
    routeReply.senderName = agent.name
    routeReply.senderRuntime = agent.runtime.rawValue
    routeReply.senderAgentID = agent.id
    routeReply.sourceMessageIDs = []
    routeReply.run = Run(status: .running)
    thread.messages.append(routeReply)

    store.apply(.text("⟦route"), reply: routeReply, thread: thread)
    #expect(routeReply.text.hasPrefix("⟦route"))
    store.apply(.text("⟧{\"protocol_version\":2,\"route_revision\":1,\"reply\":\"已安排\",\"actions\":[{\"kind\":\"start\",\"task\":\"查日志\"}]}"),
      reply: routeReply, thread: thread)
    #expect(routeReply.text.hasPrefix("⟦route"))
    store.apply(.text("⟦/route⟧"), reply: routeReply, thread: thread)
    #expect(routeReply.text.hasPrefix("⟦route"))
    store.apply(.done, reply: routeReply, thread: thread)
    #expect(routeReply.text.hasSuffix("⟦/route⟧"))
    #expect(!thread.orderedMessages.contains { $0.isWorkerTask })
  }

  @Test func trailingMarkersAreInert() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    let agent = Agent(name: "Router", runtime: .claude)
    container.mainContext.insert(agent)
    let thread = try #require(store.createThread(agent: agent))

    let reply = Message(role: .assistant, text: "", sequence: 0)
    reply.senderName = agent.name
    reply.senderRuntime = agent.runtime.rawValue
    reply.senderAgentID = agent.id
    reply.sourceMessageIDs = []
    reply.run = Run(status: .running)
    thread.messages.append(reply)

    store.apply(.text("我去查一下"), reply: reply, thread: thread)
    #expect(reply.text == "我去查一下")
    store.apply(.text("日历。"), reply: reply, thread: thread)
    #expect(reply.text == "我去查一下日历。")
    store.apply(.text("⟦route⟧{\"protocol_version\":2,\"route_revision\":0,\"actions\":[{\"kind\":\"start\",\"task\":\"查下周三日历\"}]}⟦/route⟧"),
      reply: reply, thread: thread)
    #expect(reply.text.hasSuffix("⟦/route⟧"))
    store.apply(.done, reply: reply, thread: thread)
    #expect(reply.text.hasPrefix("我去查一下日历。⟦route⟧"))
    #expect(!thread.orderedMessages.contains {
      $0.isWorkerTask && $0.dispatchedTask == "查下周三日历"
    })
  }
}
