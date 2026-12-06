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
}
