import Foundation

/// A Claude Code session as a conversation: what the chat view shows, built from the lines of the session's transcript as
/// they are written. Foundation only; checked by scripts/unit/run.sh.
struct ChatItem: Equatable {
    enum Kind: String {
        case prompt, answer, step
        /// What a local command (/context) or ! printed.
        case output
        case interrupted, compacted
        /// "Set model to Opus 5.6": a setting changed, in small print.
        case setting
    }

    var id: String
    var kind: Kind
    var text: String
    /// A step's command or file, shown when the steps are unfolded.
    var detail: String?
    var done = true
    var failed = false
    /// What a step did, to sum several up in one line: command, read, edit, search, agent or tool.
    var tool: String?
    /// The start of what a step printed.
    var printed: String?
    /// An edit's detail is its removed and added lines, marked "- " and "+ ".
    var isDiff = false
    /// When it was written, in seconds.
    var at: Double?

    var json: [String: Any] {
        ["id": id, "kind": kind.rawValue, "text": text, "detail": detail ?? "", "done": done, "failed": failed,
         "tool": tool ?? "", "printed": printed ?? "", "diff": isDiff, "at": at ?? 0]
    }
}

struct ChatLog {
    private(set) var items: [ChatItem] = []
    /// Sent while Claude works and not taken up yet.
    var queued: [String] { queue.filter { !$0.hasPrefix("<") } }
    /// Everything waiting, notifications of background tasks included: they are taken up in order.
    private var queue: [String] = []

    /// Lines already read, by uuid, with the number of items there were after each: a prompt whose parent is far back was
    /// sent after rewinding, and what lay between is no longer part of the conversation.
    private var after: [String: Int] = [:]
    private var steps: [String: Int] = [:]

    var prompts: Int { items.reduce(0) { $0 + ($1.kind == .prompt ? 1 : 0) } }

    /// The types that say something, looked for in the raw line first: most of a transcript's bytes are in other lines.
    private static let markers = [#""type":"user""#, #""type":"assistant""#, #""type":"queue-operation""#, #""type":"system""#, #""queued_command""#]
        .map { Data($0.utf8) }

    mutating func read(_ line: Data) {
        guard Self.markers.contains(where: { line.range(of: $0) != nil }),
              let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              entry["isSidechain"] as? Bool != true else { return }
        let id = entry["uuid"] as? String ?? ""
        if !id.isEmpty, after[id] != nil { return }
        switch entry["type"] as? String {
        case "user": user(entry, id)
        case "assistant": assistant(entry, id)
        case "queue-operation": queueChanged(entry)
        case "attachment":
            guard let attachment = entry["attachment"] as? [String: Any], attachment["type"] as? String == "queued_command",
                  attachment["commandMode"] as? String == "prompt", Self.isHuman(attachment) else { break }
            for text in Self.texts(attachment["prompt"]) { prompt(text, id, at: (entry["timestamp"] as? String).flatMap(Self.seconds)) }
        case "system":
            if entry["subtype"] as? String == "compact_boundary" { add(ChatItem(id: id, kind: .compacted, text: "")) }
            if entry["subtype"] as? String == "local_command", let text = entry["content"] as? String { output(text, id) }
        default: break
        }
        if !id.isEmpty { after[id] = items.count }
    }

    private mutating func add(_ item: ChatItem) { items.append(item) }

    private mutating func user(_ entry: [String: Any], _ id: String) {
        let content = (entry["message"] as? [String: Any])?["content"]
        for block in content as? [[String: Any]] ?? [] where block["type"] as? String == "tool_result" {
            guard let tool = block["tool_use_id"] as? String, let index = steps[tool], items.indices.contains(index) else { continue }
            items[index].done = true
            items[index].failed = block["is_error"] as? Bool == true
            let printed = Self.texts(block["content"]).joined(separator: "\n")
            if !printed.isEmpty, items[index].tool != "read" || items[index].failed { items[index].printed = Self.start(printed) }
        }
        guard entry["isMeta"] as? Bool != true, entry["isCompactSummary"] as? Bool != true, Self.isHuman(entry) else { return }
        for text in Self.texts(content) {
            if text.hasPrefix("[Request interrupted") { add(ChatItem(id: id, kind: .interrupted, text: "")); continue }
            if text.hasPrefix("<local-command-") || text.hasPrefix("<bash-stdout>") || text.hasPrefix("<bash-stderr>") { output(text, id); continue }
            if let parent = entry["parentUuid"] as? String, let count = after[parent], count < items.count,
               items[count...].contains(where: { $0.kind == .prompt }) {
                items.removeSubrange(count...)
                steps = steps.filter { $0.value < count }
            }
            prompt(text, id, at: (entry["timestamp"] as? String).flatMap(Self.seconds))
        }
    }

    private mutating func prompt(_ text: String, _ id: String, at: Double?) {
        var text = text
        if let name = Self.tag("command-name", in: text) {
            // Changing the model is not part of what is said: its outcome is noted (output).
            if Self.settings.contains(name) { return }
            text = [name, Self.tag("command-args", in: text) ?? ""].joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let command = Self.tag("bash-input", in: text) {
            text = "! " + command
        } else if ["<task-notification", "<system-reminder", "<artifact-content"].contains(where: text.hasPrefix) {
            return
        }
        // A long paste is kept between marks of its own.
        text = text.replacingOccurrences(of: #"</?pasted_content[^>]*>\n?"#, with: "", options: .regularExpression)
        add(ChatItem(id: id, kind: .prompt, text: text.trimmingCharacters(in: .whitespacesAndNewlines), at: at))
    }

    private static let settings = ["/model", "/effort"]

    private mutating func output(_ text: String, _ id: String) {
        let printed = ["local-command-stdout", "local-command-stderr", "bash-stdout", "bash-stderr"].compactMap { Self.tag($0, in: text) }
            .joined(separator: "\n")
            .replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !printed.isEmpty else { return }
        if printed.hasPrefix("Kept model as") || printed.hasPrefix("Kept effort") { return }
        if printed.hasPrefix("Set model to") || printed.hasPrefix("Set effort") {
            let note = ChatItem(id: id, kind: .setting, text: printed.replacingOccurrences(of: "`", with: "").components(separatedBy: "): ")[0] + (printed.contains("): ") ? ")" : ""))
            // Tried one after another: the last one counts.
            if let last = items.last, last.kind == .setting, last.text.prefix(9) == note.text.prefix(9) { items.removeLast() }
            add(note)
            return
        }
        add(ChatItem(id: id, kind: .output, text: printed))
    }

    private mutating func assistant(_ entry: [String: Any], _ id: String) {
        let at = (entry["timestamp"] as? String).flatMap(Self.seconds)
        for block in (entry["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? [] {
            switch block["type"] as? String {
            case "text":
                let text = (block["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { add(ChatItem(id: id, kind: .answer, text: text, at: at)) }
            case "tool_use":
                guard let tool = block["id"] as? String, let name = block["name"] as? String else { continue }
                let input = block["input"] as? [String: Any] ?? [:]
                steps[tool] = items.count
                let diff = Self.diff(name, input)
                add(ChatItem(id: tool, kind: .step, text: Self.label(name, input), detail: diff ?? Self.detail(input), done: false,
                             tool: Self.sort(name), isDiff: diff != nil, at: at))
            default: break
            }
        }
    }

    private mutating func queueChanged(_ entry: [String: Any]) {
        let text = entry["content"] as? String ?? ""
        switch entry["operation"] as? String {
        case "enqueue": queue.append(text)
        case "dequeue": if !queue.isEmpty { queue.removeFirst() }
        case "remove": if let index = queue.firstIndex(of: text) { queue.remove(at: index) }
        default: queue = []
        }
    }

    /// After a batch of lines: what was taken up from the queue is in the conversation now.
    mutating func settle() {
        guard !queue.isEmpty else { return }
        let recent = Set(items.suffix(40).filter { $0.kind == .prompt }.map(\.text))
        queue.removeAll { recent.contains($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// "Run the tests" for a command that says what it does, else the tool and what it is for.
    static func label(_ tool: String, _ input: [String: Any]) -> String {
        if tool == "Bash", let text = input["description"] as? String, !text.isEmpty { return text }
        if tool == "AskUserQuestion", let question = (input["questions"] as? [[String: Any]])?.first?["question"] as? String { return question }
        return AgentDetail.step(["tool_name": tool, "tool_input": input]) ?? tool
    }

    private static func detail(_ input: [String: Any]) -> String? {
        ["command", "file_path", "path", "url", "query", "pattern", "prompt"].lazy.compactMap { input[$0] as? String }.first { !$0.isEmpty }
            .map(start)
    }

    private static func start(_ text: String) -> String { text.count > 2000 ? text.prefix(2000) + "…" : text }

    static func sort(_ tool: String) -> String {
        switch tool {
        case "Bash", "BashOutput", "KillShell": return "command"
        case "Read", "NotebookRead": return "read"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": return "edit"
        case "Grep", "Glob", "WebSearch", "WebFetch", "ToolSearch": return "search"
        case "Agent", "Task": return "agent"
        default: return "tool"
        }
    }

    /// The lines an edit takes out and puts in.
    private static func diff(_ tool: String, _ input: [String: Any]) -> String? {
        let edits = tool == "Edit" ? [input] : tool == "MultiEdit" ? input["edits"] as? [[String: Any]] ?? [] : []
        let lines = edits.flatMap { edit in
            [("- ", "old_string"), ("+ ", "new_string")].flatMap { mark, key in
                (edit[key] as? String ?? "").split(separator: "\n", omittingEmptySubsequences: false).map { mark + $0 }
            }
        }
        return lines.isEmpty ? nil : start(lines.joined(separator: "\n"))
    }

    private static func seconds(_ stamp: String) -> Double? {
        (try? Date(stamp, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))?.timeIntervalSince1970
    }

    private static func isHuman(_ entry: [String: Any]) -> Bool {
        guard let kind = (entry["origin"] as? [String: Any])?["kind"] as? String else { return true }
        return kind == "human"
    }

    private static func texts(_ content: Any?) -> [String] {
        let all = (content as? String).map { [$0] }
            ?? (content as? [[String: Any]])?.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil } ?? []
        return all.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func tag(_ name: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(name)>"), let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex) else { return nil }
        return String(text[open.upperBound..<close.lowerBound])
    }
}

/// Claude Code's input box, read from the terminal's rows. What is typed for the user is only sent when the box is there
/// and shows it: a question or a menu in its place takes Return as its answer, and not every one is reported by a hook
/// (12-26: a prompt sent blind chose "Yes" in a dialog that had just come up).
enum ChatInputBox {
    /// What the box holds, without spaces; nil when it is not on screen.
    static func text(_ screen: String) -> String? {
        let rows = screen.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        // The last ❯ on screen: a menu below the box has its own. The list of commands offered while one is typed does
        // not count: Return runs the command.
        guard let first = rows.lastIndex(where: { $0.hasPrefix("❯") && !isOffer($0) }), first > 0, rows[first - 1].hasPrefix("──"),
              let end = rows[first...].firstIndex(where: { $0.hasPrefix("──") }) else { return nil }
        return packed(rows[first..<end].joined().dropFirst())
    }

    /// "❯ /model            Switch model": a command and, well apart from it, what it does. "❯ src/   directory": a folder for one.
    private static func isOffer(_ row: String) -> Bool { row.range(of: #"^❯ (/\S+.*\s{3,}\S|\S.*/\s{2,}directory$)"#, options: .regularExpression) != nil }

    /// Whether the box shows the text just put in it: its start or its end (a long one scrolls), or the stand-in for a long paste.
    static func holds(_ text: String, box: String) -> Bool {
        let text = packed(text)
        return box.contains(text.prefix(12)) || box.contains(text.suffix(12)) || box.contains("[Pastedtext")
    }

    private static func packed(_ text: some StringProtocol) -> String { String(text.filter { !$0.isWhitespace }) }
}

/// A question of Claude Code's with numbered answers (a permission, a choice, /model), read from the terminal's rows so
/// that it can be answered in the chat. Nil for anything else, such as one with boxes to tick: that is answered in the terminal.
struct ChatMenu: Equatable {
    struct Option: Equatable {
        var number: Int
        var label: String
        var detail: String
        /// An answer to be written, not chosen.
        var isWritten: Bool { label.hasPrefix("Type something") }
    }

    var question: String
    /// What the question is about: the command, the lines to change.
    var body: String
    var options: [Option]
    /// The option ❯ stands at. Not part of what is compared: it moves.
    var selected: Int
    /// Answered by its number; without numbers on screen, by going to it (Option.number then counts the lines).
    var isNumbered = true

    static func == (a: Self, b: Self) -> Bool { a.question == b.question && a.body == b.body && a.options == b.options }

    static func read(_ screen: String) -> ChatMenu? {
        guard ChatInputBox.text(screen) == nil else { return nil }
        let raw = screen.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let rows = raw.map { $0.trimmingCharacters(in: .whitespaces) }
        // Not all of it on screen ("↓ 3. No", "+2 more options"): what cannot be read is not offered.
        guard !rows.contains(where: { $0.range(of: #"^([↓↑] \d|\+\d+ more option)"#, options: .regularExpression) != nil }) else { return nil }
        guard let cursor = rows.lastIndex(where: { $0.hasPrefix("❯") }) else { return nil }
        guard let chosen = option(rows[cursor]) else { return unnumbered(raw, rows, cursor) }
        guard let first = rows[...cursor].lastIndex(where: { option($0)?.number == 1 }) else { return nil }
        var options: [Option] = []
        for row in rows[first...] {
            if let next = option(row), next.number == options.count + 1 { options.append(next); continue }
            // A line under an option says more about it; an empty line or a rule may part the last ones from the rest.
            if row.isEmpty || isRule(row) || row.hasPrefix("▸") { continue }
            if row.range(of: #"(?i)\besc\b|\benter\b|ctrl\+|↑|←"#, options: .regularExpression) != nil { break }
            let last = options.count - 1
            options[last].detail += (options[last].detail.isEmpty ? "" : " ") + row
        }
        guard options.count > 1, options.contains(where: { $0.number == chosen.number }),
              !options.contains(where: { $0.label.range(of: #"^(\[.?\]|☐|☑|◯|◉)"#, options: .regularExpression) != nil }) else { return nil }
        let top = rows[..<first].lastIndex(where: { $0.hasPrefix("──") }).map { $0 + 1 } ?? max(0, first - 12)
        var above = Array(raw[top..<first])
        while above.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { above.removeLast() }
        // The question is the line right above the options, or the first one with what it means under it ("Switch model?").
        let start = above.firstIndex { !$0.allSatisfy(\.isWhitespace) }
        let isFirst = above.last?.hasSuffix("?") == false && start.map { above[$0].trimmingCharacters(in: .whitespaces).hasSuffix("?") } == true
        let question = (isFirst ? start.map { above.remove(at: $0) } : above.popLast())?.trimmingCharacters(in: .whitespaces) ?? ""
        let text = above.filter { !isRule($0.trimmingCharacters(in: .whitespaces)) }
        let indent = text.filter { !$0.allSatisfy(\.isWhitespace) }.map { $0.prefix { $0 == " " }.count }.min() ?? 0
        let body = text.map { String($0.dropFirst(indent)).replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression) }.joined(separator: "\n")
        return ChatMenu(question: question, body: body.trimmingCharacters(in: .newlines), options: options, selected: chosen.number)
    }

    /// "❯ No, leave it out" over "  Yes, add it" (/add-dir): lines in one column, and "enter to confirm · esc to cancel" under
    /// them. Its first line says what it is about.
    private static func unnumbered(_ raw: [String], _ rows: [String], _ cursor: Int) -> ChatMenu? {
        let column = raw[cursor].prefix { $0 == " " }.count + 2
        func isOption(_ index: Int) -> Bool { rows.indices.contains(index) && !rows[index].isEmpty && raw[index].prefix { $0 == " " }.count == column }
        var first = cursor, last = cursor
        while isOption(first - 1) { first -= 1 }
        while isOption(last + 1) { last += 1 }
        guard last > first, last - first < 9, rows[(last + 1)...].first(where: { !$0.isEmpty })?.lowercased().hasPrefix("enter to confirm") == true else { return nil }
        let labels = rows[first...last].map { $0.hasPrefix("❯") ? $0.dropFirst().trimmingCharacters(in: .whitespaces) : $0 }
        guard !labels.contains(where: { $0.range(of: #"^(\[.?\]|☐|☑|◯|◉)"#, options: .regularExpression) != nil }),
              let top = rows[..<first].lastIndex(where: { $0.hasPrefix("──") }) else { return nil }
        var above = Array(rows[(top + 1)..<first].drop { $0.isEmpty })
        while above.last?.isEmpty == true { above.removeLast() }
        guard let question = above.first else { return nil }
        return ChatMenu(question: question, body: above.dropFirst().joined(separator: "\n").trimmingCharacters(in: .newlines),
                        options: labels.enumerated().map { Option(number: $0.offset + 1, label: $0.element, detail: "") }, selected: cursor - first + 1, isNumbered: false)
    }

    private static func option(_ row: String) -> Option? {
        guard let match = row.firstMatch(of: #/^(?:❯\s*)?(\d{1,2})\.\s+(\S.*)$/#), let number = Int(match.output.1) else { return nil }
        // "Opus 5.6          For complex work": a name and, in a column of its own, what it is.
        let parts = String(match.output.2).replacing(#/\s{2,}/#, with: "\t", maxReplacements: 1).split(separator: "\t", maxSplits: 1).map(String.init)
        return Option(number: number, label: parts[0], detail: parts.count > 1 ? parts[1] : "")
    }

    private static func isRule(_ row: String) -> Bool { row.count > 2 && row.allSatisfy { "─╌-═".contains($0) } }
}

/// Claude Code's permission mode, from the line under its input box ("⏵⏵ auto mode on (shift+tab to cycle)").
enum ChatMode {
    static func read(_ screen: String) -> String? {
        let rows = screen.split(separator: "\n").suffix(6)
        for name in ["auto mode", "accept edits", "plan mode", "bypass permissions", "manual mode"] where rows.contains(where: { $0.contains(name + " on") }) { return name }
        return nil
    }
}
