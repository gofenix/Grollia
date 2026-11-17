import Testing

@testable import GrolliaCore

@Suite("Quoted text")
struct QuotedTextTests {
  @Test func oneLineBecomesOneQuotedLine() {
    #expect(QuotedText.blockquote("沿着这条线继续做") == "> 沿着这条线继续做\n\n")
  }

  @Test func everyLineCarriesItsOwnMarker() {
    let text = "first\nsecond\nthird"
    #expect(QuotedText.blockquote(text) == "> first\n> second\n> third\n\n")
  }

  @Test func blankLinesKeepTheirMarker() {
    #expect(QuotedText.blockquote("first\n\nsecond") == "> first\n> \n> second\n\n")
  }

  @Test func surroundingWhitespaceIsTrimmed() {
    #expect(QuotedText.blockquote("\n  selected words  \n") == "> selected words\n\n")
  }

  @Test func emptySelectionProducesNothing() {
    #expect(QuotedText.blockquote("") == "")
    #expect(QuotedText.blockquote(" \n\t ") == "")
  }
}
