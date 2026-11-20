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

  @Test func splitLeadingQuoteLeavesPlainMessagesUntouched() {
    let result = QuotedText.splitLeadingQuote("Normal question without quote")
    #expect(result.quote == nil)
    #expect(result.body == "Normal question without quote")
  }

  @Test func splitLeadingQuoteExtractsMultilineQuoteAndBody() {
    let raw = "> First quoted line\n> Second quoted line\n\nExplain the second point"
    let result = QuotedText.splitLeadingQuote(raw)
    #expect(result.quote == "First quoted line\nSecond quoted line")
    #expect(result.body == "Explain the second point")
  }

  @Test func splitLeadingQuoteHandlesQuoteOnlyMessage() {
    let raw = "> Just this line\n\n"
    let result = QuotedText.splitLeadingQuote(raw)
    #expect(result.quote == "Just this line")
    #expect(result.body == "")
  }
}
