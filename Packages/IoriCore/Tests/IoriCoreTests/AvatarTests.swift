import Foundation
import SwiftData
import Testing

@testable import IoriCore

@MainActor
struct AvatarTests {
  @Test func everyShapeHasADistinctSymbol() {
    let symbols = AvatarShape.allCases.map(\.symbol)
    #expect(Set(symbols).count == AvatarShape.allCases.count)
    #expect(symbols.allSatisfy { !$0.isEmpty })
  }

  @Test func storedMarkWins() {
    let style = AvatarStyle.resolve(name: "Reviewer", shape: "hexagon", color: "orchid")
    #expect(style.shape == .hexagon)
    #expect(style.color == .orchid)
  }

  @Test func missingMarkIsDerivedFromTheName() {
    let first = AvatarStyle.resolve(name: "Reviewer", shape: "", color: "")
    let again = AvatarStyle.resolve(name: "Reviewer", shape: "", color: "")
    let other = AvatarStyle.resolve(name: "Archivist", shape: "", color: "")
    #expect(first == again)
    #expect(first != other)
    #expect(first == AvatarStyle(shape: .leaf, color: .coral))
    #expect(other == AvatarStyle(shape: .star, color: .slate))
  }

  @Test func allLegacyMarksMapToSelectableCharacters() {
    #expect(AvatarShape.characterChoices.count == 13)
    #expect(AvatarColor.characterChoices.count == 12)
    #expect(Set(AvatarShape.characterChoices).count == 13)
    #expect(Set(AvatarColor.characterChoices).count == 12)
    #expect(AvatarShape(rawValue: "lemon") == nil)
    #expect(AvatarColor.characterChoices.contains(.lemon))
    #expect(AvatarColor.readerChoices.map(\.rawValue) == [
      "moss", "teal", "sky", "indigo", "violet", "orchid",
      "rose", "coral", "amber", "lime", "slate", "cocoa",
    ])
    for shape in AvatarShape.legacyChoices {
      #expect(AvatarShape.characterChoices.contains(shape.characterChoice))
    }
    for color in AvatarColor.readerChoices {
      #expect(AvatarColor.characterChoices.contains(color.characterChoice))
    }
  }

  @Test func newlyChosenCharacterRoundTripsThroughTheStore() throws {
    let container = try Persistence.makeContainer(inMemory: true)
    let store = SessionStore(context: container.mainContext)
    let bot = try #require(store.createBot(
      name: "Iori", runtime: .pi, workdir: "/tmp", shape: .wedge, color: .lemon))
    let reopened = try #require(try ModelContext(container).fetch(FetchDescriptor<Agent>())
      .first { $0.id == bot.id })
    #expect(reopened.avatarShape == "wedge")
    #expect(reopened.avatarColor == "lemon")
    #expect(reopened.avatarStyle == AvatarStyle(shape: .wedge, color: .lemon))
  }

  @Test func unknownStoredValueFallsBackToTheDerivedMark() {
    let style = AvatarStyle.resolve(name: "Reviewer", shape: "trapezoid", color: "chartreuse")
    let derived = AvatarStyle.resolve(name: "Reviewer", shape: "", color: "")
    #expect(style == derived)
  }

  @Test func aPartialChoiceKeepsTheOtherHalfDerived() {
    let derived = AvatarStyle.resolve(name: "Reviewer", shape: "", color: "")
    let style = AvatarStyle.resolve(name: "Reviewer", shape: "star", color: "")
    #expect(style.shape == .star)
    #expect(style.color == derived.color)
  }

  @Test func fingerprintIsStableAndCaseSensitive() {
    #expect(AvatarStyle.fingerprint(of: "reviewer") == AvatarStyle.fingerprint(of: "reviewer"))
    #expect(AvatarStyle.fingerprint(of: "reviewer") != AvatarStyle.fingerprint(of: "Reviewer"))
  }

  @Test func colorTriplesStayInUnitRange() {
    for color in AvatarColor.allCases {
      let rgb = color.rgb
      #expect((0...1).contains(rgb.red))
      #expect((0...1).contains(rgb.green))
      #expect((0...1).contains(rgb.blue))
    }
  }
}
