import Foundation
import Testing
@testable import LokiCore

struct ContextHandoffTests {
  private func item(_ id: String, _ role: String, _ text: String, _ sequence: Int) -> ContextHandoff.Item {
    ContextHandoff.Item(
      id: id, role: role, kind: role == "user" ? "user_message" : "assistant_message",
      text: text, sequence: sequence, status: nil)
  }

  @Test func pinsTheEndsAndOmitsWhatDoesNotFit() {
    let body = { (mark: String) in String(repeating: mark, count: 1_000) }
    let items = [
      item("a", "user", body("A"), 0),
      item("b", "assistant", body("B"), 1),
      item("c", "user", body("C"), 2),
      item("d", "assistant", body("D"), 3),
      item("e", "user", body("E"), 4),
      item("f", "assistant", body("F"), 5),
    ]
    let rendered = ContextHandoff.prompt(
      items: items, strategy: "full_thread_summary", coveredFrom: 0, coveredTo: 5, budget: 4_500)
    #expect(rendered.contains(body("A")))
    #expect(rendered.contains(body("E")))
    #expect(rendered.contains(body("F")))
    #expect(!rendered.contains(body("B")))
    #expect(rendered.contains("omitted"))
    #expect(rendered.contains("full_thread_summary"))
    #expect(rendered.utf8.count <= 4_500)
  }

  @Test func aSingleOversizedItemIsOmittedWhole() {
    let huge = String(repeating: "Z", count: 20_000)
    let rendered = ContextHandoff.prompt(
      items: [item("z", "assistant", huge, 1)],
      strategy: "full_thread_summary", coveredFrom: 1, coveredTo: 1, budget: 2_000)
    #expect(!rendered.contains(huge))
    #expect(rendered.utf8.count <= 2_000)
  }

  @Test func budgetLeavesRoomForTheTurn() {
    #expect(ContextHandoff.budget(currentBytes: 100) == 16_000)
    #expect(ContextHandoff.budget(window: 32_000, usedTokens: 20_000, currentBytes: 1_000) < 16_000)
    #expect(ContextHandoff.allowance(images: 1, files: 1) == 12_288)
  }

  @Test func aLongNonASCIIHistoryRespectsTheByteBudget() {
    let history = (0..<320).map { index in
      item("id-\(index)", index.isMultiple(of: 2) ? "user" : "assistant",
        "回合-\(index)\n" + String(repeating: "本地上下文", count: 250), index)
    }
    let limit = ContextHandoff.budget(window: 48_000, usedTokens: 17_000, currentBytes: 1_000)
    let handoff = ContextHandoff.prompt(items: history, strategy: "delta_since_target_last_seen",
      coveredFrom: 0, coveredTo: 319, budget: limit)
    #expect(handoff.utf8.count <= limit)
    #expect(handoff.contains("回合-0\n"))
    #expect(handoff.contains("回合-319\n"))
    #expect(!handoff.contains("回合-150\n"))
    #expect(handoff.contains("omitted"))
  }

  @Test func nativePlanKeepsRolesAndFiltersPreviouslyDeliveredItems() throws {
    let old = Message(role: .user, text: "old", sequence: 0)
    let input = Message(role: .user, text: "question", sequence: 1)
    let answer = Message(role: .assistant, text: "answer", sequence: 2)
    let history = [old, input, answer, input]
    let plan = try #require(ContextHandoff.plan(history: history, request: "next", resumed: true,
      images: 0, files: 0, excluding: [old.id.uuidString], canRead: true))
    #expect(plan.selected.map(\.id) == [input.id.uuidString, answer.id.uuidString])
    #expect(plan.responseItems.compactMap { $0["role"] as? String } == ["user", "user", "assistant"])
    #expect(plan.context.contains("delta_since_target_last_seen"))
    #expect(plan.omitted.isEmpty)
    #expect(ContextHandoff.plan(history: history, request: "next", resumed: true, images: 0, files: 0,
      excluding: Set(history.map { $0.id.uuidString }), canRead: true) == nil)
  }

  @Test func omittedItemsCanBeReadByPageWithoutExposingOtherMessages() throws {
    let long = String(repeating: "字👩🏽‍💻", count: 4_001)
    let past = Message(role: .assistant, text: long, sequence: 0)
    let recent = Message(role: .user, text: "recent", sequence: 1)
    let plan = try #require(ContextHandoff.plan(history: [past, recent], request: "next", resumed: false,
      images: 0, files: 0, excluding: [], canRead: true))
    let id = past.id.uuidString
    #expect(plan.read(itemId: "index", textOffset: 0)?.contains(id) == true)
    #expect(plan.read(itemId: id, textOffset: -1) == nil)
    #expect(plan.read(itemId: id, textOffset: Int.max) == nil)
    #expect(plan.read(itemId: recent.id.uuidString, textOffset: 0) == nil)
    #expect(plan.read(itemId: UUID().uuidString, textOffset: 0) == nil)
    func page(_ offset: Int) throws -> [String: Any] {
      let text = try #require(plan.read(itemId: id, textOffset: offset))
      return try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }
    let first = try page(0)
    let second = try page(try #require(first["nextTextOffset"] as? Int))
    let start = try #require(first["text"] as? String)
    #expect(start.count == 4_000)
    let third = try page(try #require(second["nextTextOffset"] as? Int))
    let rest = (second["text"] as? String ?? "") + (third["text"] as? String ?? "")
    #expect(start + rest == long)
    #expect(third["nextTextOffset"] is NSNull)
    #expect(plan.inline.contains("loki_thread_read"))
    #expect(!plan.withoutReadTool.inline.contains("loki_thread_read"))
    #expect(!plan.withoutReadTool.context.contains("loki_thread_read"))
  }

  @Test func escapedHistoryFitsWireBudgetAndIndexesOlderOmissions() throws {
    let history = (0..<60).map { Message(role: .assistant,
      text: String(repeating: "\n\"\\中文", count: 400), sequence: $0) }
    let plan = try #require(ContextHandoff.plan(history: history, request: "", resumed: false,
      images: 0, files: 0, excluding: [], canRead: true))
    #expect(plan.omitted.count > 20)
    #expect(plan.selected.count > 0)
    #expect(plan.inline.utf8.count <= ContextHandoff.byteCap)
    let wire = try JSONSerialization.data(withJSONObject: plan.responseItems)
    #expect(wire.count <= ContextHandoff.byteCap)
    #expect(wire.count > ContextHandoff.defaultTokenCap)
    let earliest = try #require(plan.omitted.first)
    #expect(plan.read(itemId: "index", textOffset: 0)?.contains(earliest.id) == true)
  }

  @Test func exhaustedBudgetStillProvidesRecoveryMetadata() throws {
    let past = Message(role: .user, text: "earlier prompt", sequence: 0)
    let plan = try #require(ContextHandoff.plan(history: [past], request: "", resumed: true,
      images: 12, files: 0, excluding: [], canRead: true))
    #expect(plan.selected.isEmpty)
    #expect(plan.omitted.map(\.id) == [past.id.uuidString])
    #expect(plan.responseItems.count == 1)
    #expect(plan.context.contains("loki_thread_read"))
    #expect(!plan.inline.contains(past.text))
  }
}
