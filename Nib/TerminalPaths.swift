import Foundation

/// Finds the Markdown file or image named at a clicked place in a terminal, from the text of the rows around it (QuickView).
/// No UI and no terminal here, so it can be checked by scripts/unit/run.sh.
enum TerminalPaths {
    struct Match: Equatable {
        let path: String
        /// From "notes.md:42", 1-based.
        let line: Int?
    }

    /// Characters that end a path in an agent's output. A path holding one of them is not found, and the click goes to the program.
    private static let delimiters = Set<Character>(" \t\u{a0}\"'`()[]{}<>|,;*，。、；：「」『』（）【】《》“”‘’！？…│┃")

    /// `rows` are screen rows, `offset` the clicked character in `rows[row]`. `resolve` turns a path as written into an
    /// existing file's path, or nil: only a file that exists counts, so a wrong guess costs nothing.
    /// Agents wrap long paths themselves, so a path running to the end of a row may go on after the next row's indent;
    /// the row alone is tried first, then joined with up to two rows on either side.
    static func match(rows: [String], row: Int, offset: Int, resolve: (String) -> String?) -> Match? {
        guard rows.indices.contains(row) else { return nil }
        let lines = rows.map { Array($0) }
        let line = lines[row]
        guard line.indices.contains(offset), !delimiters.contains(line[offset]) else { return nil }
        var start = offset, end = offset + 1
        while start > 0, !delimiters.contains(line[start - 1]) { start -= 1 }
        while end < line.count, !delimiters.contains(line[end]) { end += 1 }

        // What the rows above may add in front, and the rows below behind; the first of each is nothing.
        var before = [""], after = [""]
        var above = row - 1
        var open = line[..<start].allSatisfy(\.isWhitespace)
        while open, above >= 0, before.count < 3 {
            let text = trimmedEnd(lines[above])
            let from = (text.lastIndex { delimiters.contains($0) } ?? -1) + 1
            guard from < text.count else { break }
            before.append(String(text[from...]) + before[before.count - 1])
            open = text[..<from].allSatisfy(\.isWhitespace)
            above -= 1
        }
        var below = row + 1
        open = line[end...].allSatisfy(\.isWhitespace)
        while open, below < lines.count, after.count < 3 {
            let text = trimmedEnd(lines[below])
            guard let from = text.firstIndex(where: { !$0.isWhitespace }) else { break }
            let to = text[from...].firstIndex { delimiters.contains($0) } ?? text.count
            guard from < to else { break }
            after.append(after[after.count - 1] + String(text[from..<to]))
            open = to == text.count
            below += 1
        }

        let middle = String(line[start..<end])
        for total in 0...(before.count + after.count - 2) {
            for up in 0...total where up < before.count && total - up < after.count {
                if let match = file(in: before[up] + middle + after[total - up], resolve: resolve) { return match }
            }
        }
        return nil
    }

    /// The N of the "[Image #N]" at the clicked place: how Claude Code shows an image pasted into it. The rows are read as
    /// one line, as it wraps between the two words.
    static func imageNumber(rows: [String], row: Int, offset: Int) -> Int? {
        guard rows.indices.contains(row) else { return nil }
        var text: [Character] = [], clicked: Int?
        for (index, line) in rows.enumerated() {
            let line = trimmedEnd(Array(line)), indent = line.prefix { $0.isWhitespace }.count
            if index == row, offset >= indent, offset < line.count { clicked = text.count + offset - indent }
            text += line[indent...] + [" "]
        }
        guard let clicked else { return nil }
        let joined = String(text)
        for found in joined.matches(of: #/\[Image #(\d+)\]/#) {
            let start = joined.distance(from: joined.startIndex, to: found.range.lowerBound)
            if (start..<start + found.output.0.count).contains(clicked) { return Int(found.output.1) }
        }
        return nil
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "svg"]

    private static func trimmedEnd(_ line: [Character]) -> [Character] {
        var line = line
        while line.last?.isWhitespace == true { line.removeLast() }
        return line
    }

    private static func file(in token: String, resolve: (String) -> String?) -> Match? {
        let pattern = #/(.+\.(?:md|markdown|mdown|png|jpe?g|gif|webp|heic|tiff|bmp|svg))(?![A-Za-z0-9_\-])(?::(\d+))?/#.ignoresCase()
        guard let found = token.firstMatch(of: pattern) else { return nil }
        let line = found.output.2.flatMap { Int($0) }
        let text = Array(found.output.1)
        // As written first; then without what sits right in front of it: "@notes.md", "see:notes.md", "见notes.md".
        for start in text.indices where start == 0 || "@:=".contains(text[start - 1]) || (!text[start - 1].isASCII && text[start].isASCII) {
            if let path = resolve(String(text[start...])) { return Match(path: path, line: line) }
        }
        return nil
    }

    /// Where a relative path may start: the agent's folder, then the folders above it up to its repository's root.
    static func bases(from directory: String, isRepository: (String) -> Bool) -> [String] {
        var out: [String] = []
        var folder = URL(fileURLWithPath: directory).standardizedFileURL
        while folder.path != "/" {
            out.append(folder.path)
            if isRepository(folder.path) { return out }
            folder.deleteLastPathComponent()
        }
        return [directory]
    }

    static func resolve(_ written: String, directory: String) -> String? {
        let fm = FileManager.default
        func existing(_ path: String) -> String? {
            var isDirectory: ObjCBool = false
            return fm.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue ? path : nil
        }
        if written.hasPrefix("/") { return existing(written) }
        if written.hasPrefix("~") { return existing(NSString(string: written).expandingTildeInPath) }
        return bases(from: directory) { fm.fileExists(atPath: $0 + "/.git") }.lazy
            .compactMap { existing(URL(fileURLWithPath: $0).appendingPathComponent(written).standardizedFileURL.path) }.first
    }
}
