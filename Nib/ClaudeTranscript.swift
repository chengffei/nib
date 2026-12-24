import Foundation

/// The lines of a file's bytes, last first, empty ones left out. A session's file runs to 100 MB and what is wanted sits
/// near its end: only the lines asked for are read (12-24: decoding all of it took 0.8 s and 53 MB for a 52 MB file).
struct LinesFromEnd: Sequence, IteratorProtocol {
    private var rest: Data

    init(_ data: Data) { rest = data }

    mutating func next() -> Data? {
        while !rest.isEmpty {
            let start = rest.lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? rest.startIndex
            let line = rest[start...]
            rest = rest[..<Swift.max(start - 1, rest.startIndex)]
            if !line.isEmpty { return line }
        }
        return nil
    }
}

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

    /// The image last sent as "[Image #N]", as kept in the transcript, and its file extension.
    static func image(_ number: Int, in transcript: Data) -> (data: Data, type: String)? {
        let marker = Data("\"imagePasteIds\"".utf8)
        for line in LinesFromEnd(transcript) where line.range(of: marker) != nil {
            guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let index = (entry["imagePasteIds"] as? [Int])?.firstIndex(of: number),
                  let content = (entry["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            let images = content.filter { $0["type"] as? String == "image" }
            guard images.indices.contains(index), let source = images[index]["source"] as? [String: Any],
                  let data = (source["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else { continue }
            let type = (source["media_type"] as? String)?.split(separator: "/").last.map(String.init) ?? "png"
            return (data, type)
        }
        return nil
    }

    /// Where Claude Code keeps what is pasted into it, sent or not: <temporary folder>/<project>/<session>/images/N.png.
    /// Gone after a restart of the Mac; the transcript still has what was sent.
    static func pastedImage(_ number: Int, transcript: URL, temporary: String = "/private/tmp/claude-\(getuid())") -> URL? {
        let project = transcript.deletingLastPathComponent().lastPathComponent
        let folder = URL(fileURLWithPath: temporary).appendingPathComponent(project)
            .appendingPathComponent(transcript.deletingPathExtension().lastPathComponent).appendingPathComponent("images")
        return (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
            .first { $0.deletingPathExtension().lastPathComponent == String(number) }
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
    static func lastAnswer(_ transcript: Data) -> String? {
        let marker = Data("\"assistant\"".utf8)
        var messageID: String?
        var parts: [String] = []
        for line in LinesFromEnd(transcript) {
            guard line.range(of: marker) != nil,
                  let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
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
