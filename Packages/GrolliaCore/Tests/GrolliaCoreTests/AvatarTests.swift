import Foundation
import Testing

@testable import GrolliaCore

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
