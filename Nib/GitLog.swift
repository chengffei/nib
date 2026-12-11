import Foundation

/// Commit history as `git log` prints it, and the lanes of its graph. Foundation only, checked by scripts/unit.
enum GitLog {
    struct Commit: Identifiable, Equatable {
        var sha: String
        var short: String
        var author: String
        var time: Date
        var refs: [String]
        var parents: [String]
        var subject: String
        var body: String
        var id: String { sha }

        /// The body without trailers such as Co-Authored-By, for the hover summary.
        var bodyWithoutTrailers: String {
            body.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { line in
                    let lower = line.trimmingCharacters(in: .whitespaces).lowercased()
                    return !["co-authored-by:", "signed-off-by:", "reviewed-by:", "change-id:"].contains { lower.hasPrefix($0) }
                }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    struct Ref: Equatable {
        enum Kind { case local, remote, tag }
        var name: String
        var kind: Kind
    }

    /// One row of the graph: the commit's lane, the lanes running into the row from above and out of it below
    /// (each holds the sha it waits for), and the lanes a merge commit opens for its other parents.
    struct Lanes: Equatable {
        var column: Int
        var before: [String?]
        var after: [String?]
        var merges: [Int]
        var width: Int { max(before.count, after.count, column + 1) }
    }

    static let unitSeparator = "\u{1f}"
    static let recordSeparator = "\u{1e}"
    /// The format passed to `git log --format=`: fields split by the unit separator, records by the record separator.
    static let format = ["%H", "%h", "%an", "%at", "%D", "%P", "%s", "%b"].joined(separator: unitSeparator) + recordSeparator

    static func parse(_ output: String) -> [Commit] {
        output.components(separatedBy: recordSeparator).compactMap { record in
            let trimmed = record.trimmingCharacters(in: .newlines)
            guard !trimmed.isEmpty else { return nil }
            let f = trimmed.components(separatedBy: unitSeparator)
            guard f.count >= 8 else { return nil }
            return Commit(sha: f[0], short: f[1], author: f[2], time: Date(timeIntervalSince1970: TimeInterval(f[3]) ?? 0),
                          refs: f[4].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                          parents: f[5].split(separator: " ").map(String.init), subject: f[6],
                          body: f[7...].joined(separator: unitSeparator).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// Branch and tag labels for a commit's refs: "HEAD -> main" is main, remote HEAD pointers are left out.
    static func labels(_ refs: [String]) -> [Ref] {
        refs.compactMap { raw in
            if raw.hasPrefix("tag: ") { return Ref(name: String(raw.dropFirst(5)), kind: .tag) }
            let name = raw.hasPrefix("HEAD -> ") ? String(raw.dropFirst(8)) : raw
            if name == "HEAD" || name.hasSuffix("/HEAD") { return nil }
            return Ref(name: name, kind: name.contains("/") ? .remote : .local)
        }
    }

    /// The labels of a row: a local branch and its remote copy on the same commit make one label, "main ⇄ origin" (12-11):
    /// two pills side by side pushed the subject out of the row.
    static func rowLabels(_ refs: [String]) -> [Ref] {
        var labels = labels(refs)
        for index in labels.indices where labels[index].kind == .local {
            let name = labels[index].name
            guard let remote = labels.firstIndex(where: { $0.kind == .remote && $0.name.hasSuffix("/" + name) }) else { continue }
            let remoteName = String(labels[remote].name.dropLast(name.count + 1))
            labels[index].name = "\(name) ⇄ \(remoteName)"
            labels[remote].name = ""
        }
        return labels.filter { !$0.name.isEmpty }
    }

    /// "1 file changed, 189 insertions(+), 3 deletions(-)" (git show --shortstat) as numbers.
    static func shortStat(_ stat: String) -> (files: Int, insertions: Int, deletions: Int)? {
        func number(before word: String) -> Int? {
            guard let range = stat.range(of: #"(\d+) "# + word, options: .regularExpression) else { return nil }
            return Int(stat[range].prefix { $0.isNumber })
        }
        guard let files = number(before: "file") else { return nil }
        return (files, number(before: "insertion") ?? 0, number(before: "deletion") ?? 0)
    }

    /// Simple lane assignment: each commit takes its lane (or the first free one), its first parent carries on in that lane,
    /// further parents open lanes of their own. The same as the Otty git-graph page.
    static func lanes(_ commits: [Commit]) -> [Lanes] {
        var lanes: [String?] = []
        return commits.map { commit in
            var column = lanes.firstIndex(of: commit.sha) ?? -1
            if column < 0 {
                if let free = lanes.firstIndex(of: nil) { column = free } else { column = lanes.count; lanes.append(nil) }
            }
            let before = lanes
            lanes = lanes.enumerated().map { index, sha in sha == commit.sha && index != column ? nil : sha }
            lanes[column] = commit.parents.first
            var merges: [Int] = []
            for parent in commit.parents.dropFirst() {
                var lane = lanes.firstIndex(of: parent) ?? -1
                if lane < 0 {
                    if let free = lanes.firstIndex(of: nil) { lane = free } else { lane = lanes.count; lanes.append(nil) }
                    lanes[lane] = parent
                }
                merges.append(lane)
            }
            while let last = lanes.last, last == nil { lanes.removeLast() }
            return Lanes(column: column, before: before, after: lanes, merges: merges)
        }
    }

    /// One file changed by a commit, from `git show --name-status -M`.
    struct FileChange: Identifiable, Equatable {
        var status: String
        var path: String
        var from: String?
        var id: String { path }
        var name: String { (path as NSString).lastPathComponent }
        var folder: String { (path as NSString).deletingLastPathComponent }
    }

    static func parseNameStatus(_ output: String) -> [FileChange] {
        output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t").map(String.init)
            guard parts.count >= 2, let status = parts[0].first else { return nil }
            return FileChange(status: String(status), path: parts[parts.count - 1], from: parts.count == 3 ? parts[1] : nil)
        }
    }

    /// The repository's web page from its origin remote, for "Open on GitHub": SSH and HTTPS forms, aliases such as
    /// github-personal (an SSH host alias for a second account) read as github.com.
    static func webURL(remote: String) -> URL? {
        var text = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasSuffix(".git") { text.removeLast(4) }
        if let range = text.range(of: #"^[\w.-]+@([\w.-]+):"#, options: .regularExpression) {
            let host = String(text[range]).split(separator: "@")[1].dropLast()
            let path = text[range.upperBound...]
            let resolved = host.hasPrefix("github") ? "github.com" : String(host)
            return URL(string: "https://\(resolved)/\(path)")
        }
        if text.hasPrefix("https://") || text.hasPrefix("http://") { return URL(string: text) }
        return nil
    }
}
