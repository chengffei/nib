import Foundation

/// The parts of an agent's answer worth copying on their own (12-23): each run of quoted lines (">") and each fenced code
/// block, in order. Read from the answer's Markdown, so the copy has no quote bar, indent or terminal line wraps in it.
/// Foundation only; checked by scripts/unit/run.sh.
struct AnswerBlock: Equatable {
    enum Kind { case quote, code }
    let kind: Kind
    /// Without the ">" marks or the fences.
    let text: String

    /// The first line with something on it, for the list of blocks.
    var firstLine: String {
        text.split(separator: "\n").lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
    }

    static func blocks(in answer: String) -> [AnswerBlock] {
        var blocks: [AnswerBlock] = []
        var quote: [String] = []
        var code: [String] = []
        /// The open fence: its character, length and indent.
        var fence: (mark: Character, count: Int, indent: Int)?

        func add(_ kind: Kind, _ lines: inout [String]) {
            defer { lines = [] }
            let blank = { (line: String) in line.allSatisfy(\.isWhitespace) }
            guard let first = lines.firstIndex(where: { !blank($0) }), let last = lines.lastIndex(where: { !blank($0) }) else { return }
            blocks.append(AnswerBlock(kind: kind, text: lines[first...last].joined(separator: "\n")))
        }

        for line in answer.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let body = line.drop { $0 == " " || $0 == "\t" }
            let indent = line.count - body.count
            if let open = fence {
                let marks = body.prefix { $0 == open.mark }.count
                if marks >= open.count, body.dropFirst(marks).allSatisfy(\.isWhitespace) {
                    add(.code, &code)
                    fence = nil
                } else {
                    // A fence inside a list is indented: its lines lose that much.
                    code.append(String(line.dropFirst(min(indent, open.indent))))
                }
                continue
            }
            if body.first == ">" {
                var rest = body.dropFirst()
                if rest.first == " " { rest = rest.dropFirst() }
                // Two spaces at the end are Markdown's line break, not text.
                while rest.last == " " { rest = rest.dropLast() }
                quote.append(String(rest))
                continue
            }
            add(.quote, &quote)
            if let mark = body.first, mark == "`" || mark == "~" {
                let marks = body.prefix { $0 == mark }.count
                // ```inline``` on one line is not a fence.
                if marks >= 3, mark == "~" || !body.dropFirst(marks).contains("`") { fence = (mark, marks, indent) }
            }
        }
        add(.quote, &quote)
        add(.code, &code)
        return blocks
    }
}
