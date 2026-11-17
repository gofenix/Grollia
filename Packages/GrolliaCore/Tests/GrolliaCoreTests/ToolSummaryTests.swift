import Foundation
import Testing

@testable import GrolliaCore

@Suite("Tool summary lines")
struct ToolSummaryTests {
  @Test func commandPayloadReadsAsItsCommand() {
    let line = ToolSummary.line(
      #"{"command":"ls /Users/bytedance","description":"List working directory contents"}"#)
    // `description` is the human sentence, so it wins over the raw command.
    #expect(line == "List working directory contents")
  }

  @Test func payloadWithoutDescriptionFallsBackToTheCommand() {
    let line = ToolSummary.line(#"{"command":"ls -la"}"#)
    #expect(line == "ls -la")
  }

  @Test func longPathsAreShortened() {
    let line = ToolSummary.line(#"{"file_path":"/Users/a/b/c/Sources/main.swift"}"#)
    #expect(line == ".../Sources/main.swift")
  }

  @Test func shortPathsStayWhole() {
    let line = ToolSummary.line(#"{"path":"/tmp/work"}"#)
    #expect(line == "/tmp/work")
  }

  @Test func plainTextPassesThrough() {
    #expect(ToolSummary.line("alpha.txt\nbeta.txt") == "alpha.txt beta.txt")
  }

  @Test func emptyPayloadProducesNoLine() {
    #expect(ToolSummary.line("   \n ") == "")
  }

  @Test func longLinesAreTruncatedWithAnEllipsis() {
    let line = ToolSummary.line(String(repeating: "a", count: 300), limit: 20)
    #expect(line.count == 21)
    #expect(line.hasSuffix("…"))
  }

  @Test func unknownPayloadFallsBackToAShortValue() {
    let line = ToolSummary.line(#"{"slug":"some-tool"}"#)
    #expect(line == "some-tool")
  }

  @Test func runtimeItemTypesGetPlainNames() {
    #expect(ToolSummary.displayName("commandExecution") == "Command")
    #expect(ToolSummary.displayName("fileChange") == "Edit")
    #expect(ToolSummary.displayName("mcpToolCall") == "Tool")
    #expect(ToolSummary.displayName("Bash") == "Bash")
  }
}
