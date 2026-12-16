import Foundation

/// Claude Code's last answer in a session, read from its transcript (~/.claude/projects/<folder>/<session id>.jsonl):
/// the text of the last assistant message, as /copy gives it. Foundation only; checked by scripts/unit/run.sh.
enum ClaudeTranscript {
    /// The transcript file of a session: the path its hooks reported, else the one file of that name under ~/.claude/projects.
    static func file(sessionID: String, reported: String?, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let fm = FileManager.default
        if let reported, fm.fileExists(atPath: reported) { return URL(fileURLWithPath: reported) }
        guard sessionID.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil else { return nil }
        let projects = home.appendingPathComponent(".claude/projects", isDirectory: true)
        for folder in (try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [] {
            let candidate = folder.appendingPathComponent(sessionID + ".jsonl")
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    /// The session's latest title, the one Claude Code writes as it goes ({"type":"ai-title","aiTitle":…}); Otty shows it on
    /// tabs. Searched from the end of the raw bytes, so a long transcript is not parsed line by line.
    static func lastTitle(_ data: Data) -> String? {
        guard let marker = "\"type\":\"ai-title\"".data(using: .utf8),
              let hit = data.range(of: marker, options: .backwards) else { return nil }
        let newline = UInt8(ascii: "\n")
        let start = data[..<hit.lowerBound].lastIndex(of: newline).map { $0 + 1 } ?? data.startIndex
        let end = data[hit.upperBound...].firstIndex(of: newline) ?? data.endIndex
        guard let entry = try? JSONSerialization.jsonObject(with: data[start..<end]) as? [String: Any],
              let title = (entry["aiTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        return title
    }

    /// The whole conversation as Markdown (12-15): the prompts and answers in order, under "You" and "Claude" headings;
    /// thinking, tool calls and results, sub-agent lines and slash-command echoes left out. `header` goes under the title.
    static func markdown(_ jsonl: String, title: String, header: [String], you: String = "You", claude: String = "Claude") -> String {
        var out = "# \(title)\n\n" + header.map { "- \($0)" }.joined(separator: "\n") + "\n"
        var lastRole = ""
        var lastMessageID = ""
        for line in jsonl.split(separator: "\n", omittingEmptySubsequences: true) {
            guard line.contains("\"message\""),
                  let entry = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let role = entry["type"] as? String, role == "user" || role == "assistant",
                  entry["isSidechain"] as? Bool != true, entry["isMeta"] as? Bool != true,
                  let message = entry["message"] as? [String: Any] else { continue }
            var texts: [String] = []
            if let text = message["content"] as? String { texts = [text] }
            else if let blocks = message["content"] as? [[String: Any]] {
                texts = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            }
            texts = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("<command-") && !$0.hasPrefix("<local-command") && !$0.hasPrefix("[Request interrupted") }
            guard !texts.isEmpty else { continue }
            let messageID = message["id"] as? String ?? ""
            // One answer is written as several lines with the same message id: one heading for all of them.
            if role != lastRole || role == "user" || messageID != lastMessageID {
                out += "\n## \(role == "user" ? you : claude)\n\n"
            }
            out += texts.joined(separator: "\n\n") + "\n"
            lastRole = role
            lastMessageID = messageID
        }
        return out
    }

    /// The text blocks of the last assistant message that has any text (sub-agent lines left out), joined by blank lines.
    /// One message is written as several lines (thinking, text, tool use), all with the same message id.
    static func lastAnswer(_ jsonl: String) -> String? {
        var messageID: String?
        var parts: [String] = []
        for line in jsonl.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
            guard line.contains("\"assistant\""),
                  let entry = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  entry["type"] as? String == "assistant", entry["isSidechain"] as? Bool != true,
                  let message = entry["message"] as? [String: Any] else { continue }
            let id = message["id"] as? String ?? ""
            if let messageID, id != messageID { break }
            let texts = ((message["content"] as? [[String: Any]]) ?? []).compactMap { block -> String? in
                block["type"] as? String == "text" ? block["text"] as? String : nil
            }
            if texts.isEmpty && messageID == nil { continue }
            messageID = id
            parts.insert(contentsOf: texts, at: 0)
        }
        let text = parts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
