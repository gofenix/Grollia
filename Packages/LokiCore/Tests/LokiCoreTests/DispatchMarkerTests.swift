import Foundation
import Testing

@testable import LokiCore

/// The bot answers in its own words and hands the work to a background worker.
/// Reading that hand-off out of the reply is what keeps the conversation free.
@MainActor struct DispatchMarkerTests {
  @Test func aMarkerBecomesATaskAndLeavesTheReply() {
    let result = DispatchMarker.parse(
      #"On it.⟦dispatch⟧{"task": "查下周三的日历"}"# + "⟦/dispatch⟧")
    #expect(result.tasks.map(\.task) == ["查下周三的日历"])
    #expect(result.text == "On it.")
  }

  /// A reply that is only a marker still needs words: an empty bubble reads as
  /// a bot that said nothing.
  @Test func aMarkerAloneLeavesNoText() {
    let result = DispatchMarker.parse(
      #"⟦dispatch⟧{"task": "查日历"}⟦/dispatch⟧"#)
    #expect(result.tasks.count == 1)
    #expect(result.text.isEmpty)
  }

  @Test func severalMarkersBecomeSeveralTasks() {
    let result = DispatchMarker.parse(
      #"Looking.⟦dispatch⟧{"task": "A"}⟦/dispatch⟧⟦dispatch⟧{"task": "B"}⟦/dispatch⟧"#)
    #expect(result.tasks.map(\.task) == ["A", "B"])
    #expect(result.text == "Looking.")
  }

  /// The marker is protocol, never something the reader should see — including
  /// when the model was cut off before it closed the tag.
  @Test func anUnclosedMarkerIsStillRemoved() {
    let result = DispatchMarker.parse(#"On it.⟦dispatch⟧{"task": "查日历"}"#)
    #expect(result.text == "On it.")
    #expect(result.tasks.isEmpty)
  }

  /// A model that writes prose instead of JSON is still understood: the task is
  /// the text, not a parse failure.
  @Test func aProsePayloadIsStillATask() {
    let result = DispatchMarker.parse("⟦dispatch⟧查下周三的日历⟦/dispatch⟧")
    #expect(result.tasks.map(\.task) == ["查下周三的日历"])
  }

  @Test func anEmptyPayloadIsNotATask() {
    #expect(DispatchMarker.parse("⟦dispatch⟧⟦/dispatch⟧").tasks.isEmpty)
    #expect(DispatchMarker.parse(#"⟦dispatch⟧{"task": "  "}⟦/dispatch⟧"#).tasks.isEmpty)
  }

  /// Ordinary replies are untouched: no marker, no work.
  @Test func aPlainReplyPassesThrough() {
    let result = DispatchMarker.parse("你好，有什么可以帮你的？")
    #expect(result.text == "你好，有什么可以帮你的？")
    #expect(result.tasks.isEmpty)
  }

  @Test func routeBlockParsesReplyAndActions() throws {
    let id = UUID()
    let decision = try RouterDecision.parse(
      "⟦route⟧{\"reply\":\"已改派\",\"actions\":[{\"kind\":\"revise\",\"taskID\":\"\(id.uuidString)\",\"task\":\"新任务\"}]}⟦/route⟧")
    #expect(decision.reply == "已改派")
    #expect(decision.actions?.count == 1)
    #expect(decision.actions?.first?.kind == .revise)
    #expect(decision.actions?.first?.taskID == id)
    #expect(decision.actions?.first?.task == "新任务")
  }

  @Test func routeBlockParsesSteerAction() throws {
    let id = UUID()
    let decision = try RouterDecision.parse(
      "⟦route⟧{\"reply\":\"收到，已同步\",\"actions\":[{\"kind\":\"steer\",\"taskID\":\"\(id.uuidString)\",\"note\":\"X 上很热门的人\"}]}⟦/route⟧")
    #expect(decision.reply == "收到，已同步")
    #expect(decision.actions?.count == 1)
    #expect(decision.actions?.first?.kind == .steer)
    #expect(decision.actions?.first?.taskID == id)
    #expect(decision.actions?.first?.note == "X 上很热门的人")
  }

  @Test func proseThenTrailingRouteUsesSpokenText() throws {
    let decision = try RouterDecision.parse(
      #"我先去查一下。⟦route⟧{"actions":[{"kind":"start","task":"查日历"}]}⟦/route⟧"#)
    #expect(decision.reply == "我先去查一下。")
    #expect(decision.actions?.count == 1)
    #expect(decision.actions?.first?.kind == .start)
    #expect(decision.actions?.first?.task == "查日历")
  }

  @Test func trailingProseWinsOverJSONReply() throws {
    let decision = try RouterDecision.parse(
      #"已经在查了。⟦route⟧{"reply":"会被覆盖","actions":[]}⟦/route⟧"#)
    #expect(decision.reply == "已经在查了。")
    #expect(decision.actions?.isEmpty == true)
  }
}

/// Revisions replace running tasks immediately without confirmation prompts, and
/// Router replies stay visible.
@MainActor struct RouterConfirmationTests {
  @Test func reviseReplacesWorkerImmediatelyWithoutConfirmation() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.routerEvidenceOverride = .init(runtime: .claude, versionText: "2.1.0",
      helpText: "--tools", protocolZeroTools: true)
    let agent = Agent(name: "Router", runtime: .claude)
    container.mainContext.insert(agent)
    let thread = try #require(store.createThread(agent: agent))

    let previous = Message(role: .assistant, text: "", sequence: 0)
    previous.kind = .workerTask
    previous.dispatchedTask = "旧任务"
    previous.senderName = agent.name
    previous.senderRuntime = agent.runtime.rawValue
    previous.senderAgentID = agent.id
    let previousRun = Run(status: .running)
    previousRun.steps.append(
      ToolStep(callID: "c1", name: "WebSearch", summary: "ls", duration: 0.1, sequence: 0))
    previous.run = previousRun
    thread.messages.append(previous)

    let reply = Message(role: .assistant, text: "", sequence: 1)
    reply.senderName = agent.name
    reply.senderRuntime = agent.runtime.rawValue
    reply.senderAgentID = agent.id
    reply.sourceMessageIDs = []
    reply.run = Run(status: .running)
    thread.messages.append(reply)
    #expect(store.save())

    let decision = RouterDecision(
      reply: "已改派",
      actions: [
        .init(kind: .revise, task: "新任务", note: nil, taskID: previous.id, sources: nil)
      ])
    let result = try store.applyRouterDecisionForTesting(decision, to: reply, in: thread)

    #expect(result.stopped == [previous.id])
    #expect(previous.run?.status == .cancelled)
    #expect(previous.hidden)
    let replacement = try #require(
      thread.orderedMessages.last {
        $0.dispatchedTask == "新任务" && $0.previousWorkerID == previous.id
      })
    #expect(replacement.run == nil)
    #expect(reply.text == "已改派")
  }

  @Test func steerActionUpdatesQueuedWorkerAndQueuesRunningSteer() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.routerEvidenceOverride = .init(runtime: .claude, versionText: "2.1.0",
      helpText: "--tools", protocolZeroTools: true)
    let agent = Agent(name: "Router", runtime: .claude)
    container.mainContext.insert(agent)
    let thread = try #require(store.createThread(agent: agent))

    let queued = Message(role: .assistant, text: "", sequence: 0)
    queued.kind = .workerTask
    queued.dispatchedTask = "查一下土豆姐"
    let running = Message(role: .assistant, text: "", sequence: 1)
    running.kind = .workerTask
    running.dispatchedTask = "查一下 APEC"
    running.run = Run(status: .running)
    let reply = Message(role: .assistant, text: "", sequence: 2)
    reply.senderName = agent.name
    reply.senderRuntime = agent.runtime.rawValue
    reply.senderAgentID = agent.id
    reply.sourceMessageIDs = []
    reply.run = Run(status: .running)
    thread.messages = [queued, running, reply]
    #expect(store.save())

    let decision = RouterDecision(
      reply: "已把两项补充同步过去",
      actions: [
        .init(kind: .steer, task: nil, note: "是 X 上很热门的人", taskID: queued.id, sources: nil),
        .init(kind: .steer, task: nil, note: "聚焦中美俄表态", taskID: running.id, sources: nil),
      ])
    let result = try store.applyRouterDecisionForTesting(decision, to: reply, in: thread)

    #expect(result.stopped.isEmpty)
    #expect(queued.dispatchedTask?.contains("是 X 上很热门的人") == true)
    #expect(result.steered.count == 1)
    #expect(result.steered.first?.worker.id == running.id)
    #expect(result.steered.first?.note == "聚焦中美俄表态")
    #expect(reply.text == "已把两项补充同步过去")
  }

  @Test func ordinaryReplyStillShowsWhenNoConfirmationIsNeeded() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.routerEvidenceOverride = .init(runtime: .claude, versionText: "2.1.0",
      helpText: "--tools", protocolZeroTools: true)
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
    #expect(store.save())

    let decision = RouterDecision(reply: "这是直接回答", actions: nil)
    _ = try store.applyRouterDecisionForTesting(decision, to: reply, in: thread)
    #expect(reply.text == "这是直接回答")
  }

  @Test func routerStreamsPlainRepliesAndBuffersRouteBlocks() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.routerEvidenceOverride = .init(runtime: .claude, versionText: "2.1.0",
      helpText: "--tools", protocolZeroTools: true)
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
    #expect(routeReply.text.isEmpty)
    store.apply(.text("⟧{\"protocol_version\":2,\"route_revision\":1,\"reply\":\"已安排\",\"actions\":[{\"kind\":\"start\",\"task\":\"查日志\"}]}"),
      reply: routeReply, thread: thread)
    #expect(routeReply.text.isEmpty)
    store.apply(.text("⟦/route⟧"), reply: routeReply, thread: thread)
    #expect(routeReply.text.isEmpty)
    store.apply(.done, reply: routeReply, thread: thread)
    #expect(routeReply.text == "已安排")
    #expect(thread.orderedMessages.contains { $0.isWorkerTask && $0.dispatchedTask == "查日志" })
  }

  @Test func routerStreamsProseBeforeTrailingActions() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.routerEvidenceOverride = .init(runtime: .claude, versionText: "2.1.0",
      helpText: "--tools", protocolZeroTools: true)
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
    #expect(reply.text == "我去查一下日历。")
    store.apply(.done, reply: reply, thread: thread)
    #expect(reply.text == "我去查一下日历。")
    #expect(thread.orderedMessages.contains {
      $0.isWorkerTask && $0.dispatchedTask == "查下周三日历"
    })
  }

  @Test func startActionAcceptsPriorTurnUserMessageSources() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    defer { withExtendedLifetime(container) {} }
    let store = SessionStore(context: container.mainContext)
    store.routerEvidenceOverride = .init(runtime: .claude, versionText: "2.1.0",
      helpText: "--tools", protocolZeroTools: true)
    let agent = Agent(name: "Router", runtime: .claude)
    container.mainContext.insert(agent)
    let thread = try #require(store.createThread(agent: agent))

    let priorUser = Message(role: .user, text: "这次中美俄都讲了啥", sequence: 0)
    let oldWorker = Message(role: .assistant, text: "", sequence: 1)
    oldWorker.kind = .workerTask
    oldWorker.dispatchedTask = "查一下 APEC 最近的消息"
    oldWorker.run = Run(status: .running)
    let currentUser = Message(role: .user, text: "嗯", sequence: 2)
    let reply = Message(role: .assistant, text: "", sequence: 3)
    reply.senderName = agent.name
    reply.senderRuntime = agent.runtime.rawValue
    reply.senderAgentID = agent.id
    reply.sourceMessageIDs = [currentUser.id]
    reply.run = Run(status: .running)
    thread.messages = [priorUser, oldWorker, currentUser, reply]
    #expect(store.save())

    let decision = RouterDecision(
      reply: "好，已停掉旧任务并重派",
      actions: [
        .init(kind: .stop, task: nil, note: nil, taskID: oldWorker.id, sources: nil),
        .init(
          kind: .start, task: "聚焦检索三方表态", note: nil, taskID: nil,
          sources: [priorUser.id, currentUser.id]),
        .init(
          kind: .start, task: "回退来源测试", note: nil, taskID: nil,
          sources: [UUID()]),
      ])
    let result = try store.applyRouterDecisionForTesting(decision, to: reply, in: thread)

    #expect(result.stopped == [oldWorker.id])
    #expect(oldWorker.run?.status == .cancelled)
    #expect(reply.text == "好，已停掉旧任务并重派")
    let focused = try #require(
      thread.orderedMessages.first { $0.isWorkerTask && $0.dispatchedTask == "聚焦检索三方表态" })
    #expect(focused.sourceMessageIDs == [priorUser.id, currentUser.id])
    let fallback = try #require(
      thread.orderedMessages.first { $0.isWorkerTask && $0.dispatchedTask == "回退来源测试" })
    #expect(fallback.sourceMessageIDs == [currentUser.id])
  }
}
