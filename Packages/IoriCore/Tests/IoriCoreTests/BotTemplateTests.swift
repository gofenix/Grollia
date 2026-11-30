import Foundation
import SwiftData
import Testing

@testable import IoriCore

@MainActor struct BotTemplateTests {
  @Test func templateIDsAreUniqueAndStable() {
    let ids = BotTemplates.all.map(\.id)
    #expect(ids.count == Set(ids).count)
    #expect(ids.first == BotTemplates.blankID)
    #expect(BotTemplates.all.allSatisfy { !$0.id.isEmpty && $0.version >= 1 })
    for id in ids {
      #expect(BotTemplates.template(id: id)?.id == id)
    }
    #expect(BotTemplates.template(id: "no-such-template") == nil)
  }

  @Test func everyTemplateHasASoulDomainOneLineAndTwoExamples() {
    for template in BotTemplates.all {
      #expect(!template.name.isEmpty)
      #expect(!template.line.isEmpty)
      #expect(!template.firstChat.isEmpty)
      #expect(!template.domain.isEmpty)
      #expect(template.examples.count == 2)
      #expect(template.examples.allSatisfy { !$0.isEmpty })
      if template.id != BotTemplates.blankID {
        #expect(!template.soul.isEmpty)
      }
    }
  }

  @Test func everyCadenceIsOneTheSchedulerKnows() {
    let knownLook = Set(["4h", "2h", "twice", "morning"])
    for template in BotTemplates.all {
      if let look = template.lookAround {
        #expect(knownLook.contains(look.every))
        #expect(!BotSchedule.lookHours(look.every).isEmpty)
      }
      if let tidy = template.tidy {
        #expect(["night", "week"].contains(tidy.every))
      }
    }
  }

  @Test func taskSeedsStayInsideTheDay() {
    for template in BotTemplates.all {
      for task in template.tasks {
        #expect(!task.name.isEmpty)
        #expect(!task.prompt.isEmpty)
        if let minute = task.dailyMinute {
          #expect((0...1439).contains(minute))
        }
      }
    }
  }

  @Test func botFromTemplateCarriesSoulDomainAvatarAndOrigin() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    defer { withExtendedLifetime(container) {} }
    let template = try #require(BotTemplates.template(id: "code-review"))

    let bot = try #require(
      store.createBot(
        name: template.name, runtime: .codex, workdir: "/tmp", template: template))

    #expect(bot.originTemplateID == template.id)
    #expect(bot.originTemplateVersion == template.version)
    #expect(bot.domain == template.domain)
    #expect(bot.avatarShape == template.avatar?.shape.rawValue)
    #expect(bot.avatarColor == template.avatar?.color.rawValue)
    #expect(bot.lookAroundEvery == template.lookAround?.every)
    #expect(bot.lookAroundFocus == template.lookAround?.focus)
    #expect(bot.tidyEvery == template.tidy?.every)
    // A template describes a cadence. Turning the schedules on is the owner's call.
    #expect(!bot.lookAroundOn)
    #expect(!bot.tidyOn)
    #expect(bot.instructions.contains("开局说明"))
    #expect(bot.instructions.contains(template.name))
    let thread = try #require(store.homeThread(for: bot))
    #expect(thread.savedTasks.count == template.tasks.count)
  }

  @Test func blankBotKeepsNoOrigin() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    defer { withExtendedLifetime(container) {} }
    let blank = try #require(BotTemplates.template(id: BotTemplates.blankID))

    let bot = try #require(
      store.createBot(name: "Blank", runtime: .pi, workdir: "/tmp", template: blank))

    #expect(bot.originTemplateID.isEmpty)
    #expect(bot.originTemplateVersion == 0)
    #expect(bot.instructions.isEmpty)
    #expect(bot.lookAroundEvery == "4h")
    #expect(bot.tidyEvery == "night")
    let thread = try #require(store.homeThread(for: bot))
    #expect(thread.savedTasks.isEmpty)
  }

  @Test func duplicateTemplateNameGetsASuffix() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    defer { withExtendedLifetime(container) {} }
    let template = try #require(BotTemplates.template(id: "code-review"))

    let first = try #require(
      store.createBot(name: template.name, runtime: .codex, workdir: "/tmp", template: template))
    let second = try #require(
      store.createBot(name: template.name, runtime: .codex, workdir: "/tmp", template: template))

    #expect(first.name == template.name)
    #expect(second.name == "\(template.name) 2")
    #expect(BotTemplates.freeBotName("Reviewer", taken: ["Reviewer", "Reviewer 2"])
      == "Reviewer 3")
  }
}
