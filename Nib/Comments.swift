import Foundation

/// A comment on a passage of a document, as the page reports it (Web/src/comments.js): where the passage was, its
/// source, and what was selected. Kept outside the document until it is sent.
struct DocumentComment: Codable, Equatable {
    var from: Int
    var passage: String
    var quote: String
    var text: String

    init(from: Int, passage: String, quote: String, text: String) {
        (self.from, self.passage, self.quote, self.text) = (from, passage, quote, text)
    }

    init?(_ body: [String: Any]) {
        guard let from = body["from"] as? Int, let passage = body["passage"] as? String,
              let quote = body["quote"] as? String, let text = body["text"] as? String else { return nil }
        self.init(from: from, passage: passage, quote: quote, text: text)
    }

    var body: [String: Any] { ["from": from, "passage": passage, "quote": quote, "text": text] }
}

/// Unsent comments of every document, in one file: [document path: comments].
struct CommentFile {
    let url: URL

    func all() -> [String: [DocumentComment]] {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: [DocumentComment]].self, from: $0) } ?? [:]
    }

    /// No comments: the document's entry goes.
    func set(_ comments: [DocumentComment], for path: String) {
        var all = all()
        guard all[path] ?? [] != comments else { return }
        all[path] = comments.isEmpty ? nil : comments
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(all).write(to: url, options: .atomic)
    }
}

/// What the agent gets: the file, then each comment with its lines and the passage it is about.
enum CommentMessage {
    struct Item {
        var startLine: Int
        var endLine: Int
        var quote: String
        var text: String

        init(startLine: Int, endLine: Int, quote: String, text: String) {
            (self.startLine, self.endLine, self.quote, self.text) = (startLine, endLine, quote, text)
        }

        init?(_ body: [String: Any]) {
            guard let start = body["startLine"] as? Int, let end = body["endLine"] as? Int,
                  let quote = body["quote"] as? String, let text = body["text"] as? String else { return nil }
            self.init(startLine: start, endLine: end, quote: quote, text: text)
        }
    }

    static func text(path: String, items: [Item]) -> String {
        let blocks = items.enumerated().map { index, item in
            // As strings: a number would be written with a thousands separator.
            let lines = item.startLine == item.endLine
                ? String(localized: "Line \(String(item.startLine))")
                : String(localized: "Lines \(String(item.startLine))–\(String(item.endLine))")
            let comment = item.text.replacingOccurrences(of: "\n", with: "\n   ")
            return "\(index + 1). \(lines) “\(shortened(item.quote))”\n   \(comment)"
        }
        return ([String(localized: "Please revise \(path) following these comments:")] + blocks).joined(separator: "\n\n") + "\n"
    }

    /// One line, long passages cut in the middle: the line numbers say the rest.
    static func shortened(_ quote: String, limit: Int = 120) -> String {
        let line = quote.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.count > limit else { return line }
        return "\(line.prefix(limit * 2 / 3))…\(line.suffix(limit / 3))"
    }

    /// Relative to the agent's folder when the document is under it.
    static func path(_ file: String, from directory: String?) -> String {
        guard let directory, directory != "/", file.hasPrefix(directory + "/") else { return file }
        return String(file.dropFirst(directory.count + 1))
    }
}
