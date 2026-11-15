import SwiftUI

/// Deliberately small Markdown-ish renderer: headings, paragraphs, lists,
/// blockquotes and fenced code. Inline formatting uses Apple's Markdown parser.
struct MarkdownView: View {
    let source: String
    private enum Kind { case paragraph, h1, h2, h3, bullet, quote, code }
    private struct Block { var kind: Kind; var text: String }

    private var blocks: [Block] {
        var result: [Block] = []
        var code: [String]? = nil
        for line in source.components(separatedBy: "\n") {
            if line.hasPrefix("```") {
                if let lines = code { result.append(Block(kind: .code, text: lines.joined(separator: "\n"))); code = nil }
                else { code = [] }
                continue
            }
            if code != nil { code?.append(line); continue }
            if line.isEmpty { continue }
            let prefixes: [(String, Kind)] = [("### ", .h3), ("## ", .h2), ("# ", .h1), ("- ", .bullet), ("> ", .quote)]
            if let (prefix, kind) = prefixes.first(where: { line.hasPrefix($0.0) }) {
                result.append(Block(kind: kind, text: String(line.dropFirst(prefix.count))))
            } else { result.append(Block(kind: .paragraph, text: line)) }
        }
        if let code { result.append(Block(kind: .code, text: code.joined(separator: "\n"))) }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block.kind {
                case .h1, .h2:
                    inline(block.text).font(.system(size: 23, weight: .semibold)).padding(.top, 3)
                case .h3:
                    inline(block.text).font(.system(size: 16, weight: .semibold)).padding(.top, 5)
                case .bullet:
                    HStack(alignment: .top, spacing: 10) { Text("•"); inline(block.text) }
                case .quote:
                    inline(block.text).foregroundStyle(.secondary).padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                case .code:
                    ScrollView(.horizontal) {
                        Text(block.text).font(.system(size: 12, design: .monospaced)).padding(12)
                    }.background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                case .paragraph: inline(block.text)
                }
            }
        }
        .font(.system(size: 14)).lineSpacing(5).textSelection(.enabled)
    }

    private func inline(_ text: String) -> Text {
        Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
    }
}
