import Foundation

/// OpenAI Codex CLI's adapter (12-11). Codex runs hooks much as Claude Code does (~/.codex/hooks.json, the same event
/// names and a JSON payload on stdin with hook_event_name, session_id and transcript_path), once [features] hooks is on in
/// ~/.codex/config.toml and the user has trusted them in Codex. It has no status line: its limits and context are read
/// from the session's rollout file, which records them after every model call. Foundation only; checked by scripts/unit/run.sh.
struct Codex: AgentAdapter {
    let kind = AgentKind.codex
    let name = "Codex"

    var configFolder: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true) }

    // MARK: Reading

    func state(from event: [String: Any]) -> AgentState? {
        guard let name = event["hook_event_name"] as? String, let session = event["session_id"] as? String else { return nil }
        var state: AgentState?
        switch name {
        case "SessionStart": state = AgentState(sessionID: session, phase: .waiting, alive: true)
        case "SessionEnd": state = AgentState(sessionID: session, phase: .waiting, alive: false)
        // PreToolUse too: Codex has no "approved" event, and work going on after an approval shows by its next tool.
        case "UserPromptSubmit", "PreToolUse", "PostToolUse": state = AgentState(sessionID: session, phase: .working, alive: true)
        case "PermissionRequest":
            state = AgentState(sessionID: session, phase: .needsApproval, alive: true, approval: ClaudeCode.approvalSummary(event))
        case "Stop": state = AgentState(sessionID: session, phase: .finished, alive: true)
        default: return nil
        }
        state?.kind = .codex
        state?.transcript = event["transcript_path"] as? String
        state?.detail = AgentDetail.of(event)
        return state
    }

    func transcriptFile(sessionID: String, reported: String?) -> URL? {
        guard let reported, FileManager.default.fileExists(atPath: reported) else { return nil }
        return URL(fileURLWithPath: reported)
    }

    /// The last finished turn's answer: task_complete carries it as last_agent_message.
    func lastAnswer(_ transcript: Data) -> String? {
        let marker = Data("\"task_complete\"".utf8)
        for line in LinesFromEnd(transcript) where line.range(of: marker) != nil {
            guard let payload = Self.json(Substring(decoding: line, as: UTF8.self))?["payload"] as? [String: Any], payload["type"] as? String == "task_complete" else { continue }
            if let text = payload["last_agent_message"] as? String, !text.isEmpty { return text }
        }
        return nil
    }

    /// Codex keeps its session names out of the rollout file; the tab takes the name from the terminal title instead.
    func lastTitle(_ transcript: Data) -> String? { nil }

    /// "⠋ Count to 300 slowly | scratchpad": the session's name before the folder, the spinner left out (12-11, Codex 0.172).
    /// Before Codex has named the session the title is the folder alone, which says nothing the tab does not.
    func sessionTitle(fromTerminalTitle title: String) -> String? {
        // "[ ! ] Action Required | Run touch a.txt | folder" while an approval waits: not the session's name.
        if title.hasPrefix("[") { return nil }
        var text = Substring(title)
        if let first = text.unicodeScalars.first, (0x2800...0x28FF).contains(first.value) { text = text.dropFirst().drop { $0 == " " } }
        guard let bar = text.range(of: " | ", options: .backwards) else { return nil }
        let name = text[..<bar.lowerBound].trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    func usage(from report: [String: Any]) -> AgentUsage { AgentUsage() }
    var usageInTranscript: Bool { true }

    /// The latest token_count: the plan's limits (primary and secondary windows, each with its length) and the context.
    func usage(fromTranscript transcript: Data) -> AgentUsage? {
        for line in Self.lines(transcript).reversed() where line.contains("\"token_count\"") {
            guard let payload = Self.json(line)?["payload"] as? [String: Any], payload["type"] as? String == "token_count" else { continue }
            func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
            var usage = AgentUsage()
            let limits = payload["rate_limits"] as? [String: Any]
            usage.limits = ["primary", "secondary"].compactMap { key in
                guard let window = limits?[key] as? [String: Any], let used = number(window["used_percent"]) else { return nil }
                return AgentUsage.Limit(usedPercent: used, resetsAt: number(window["resets_at"]).map { Date(timeIntervalSince1970: $0) },
                                        windowMinutes: number(window["window_minutes"]).map { Int($0) })
            }
            .sorted { ($0.windowMinutes ?? 0) < ($1.windowMinutes ?? 0) }
            if let info = payload["info"] as? [String: Any] {
                let last = info["last_token_usage"] as? [String: Any]
                if let tokens = number(last?["total_tokens"]) { usage.contextTokens = Int(tokens) }
                if let size = number(info["model_context_window"]), size > 0 {
                    usage.contextSize = Int(size)
                    if let tokens = usage.contextTokens { usage.contextPercent = Double(tokens) / size * 100 }
                }
            }
            return usage
        }
        return nil
    }

    func resumeCommand(sessionID: String) -> String? {
        sessionID.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil ? "codex resume \(sessionID)" : nil
    }

    /// Codex turns a braille spinner at the start of the title while it works and drops it at its prompt. Esc sends no
    /// Stop hook, as with Claude Code, so this is how an interrupted turn shows (12-11).
    func isIdleTitle(_ title: String) -> Bool {
        guard let first = title.unicodeScalars.first else { return false }
        return !(0x2800...0x28FF).contains(first.value)
    }
    let usageCommand: String? = nil
    func limits(fromUsageOutput output: String, now: Date) -> [AgentUsage.Limit] { [] }

    private static func lines(_ data: Data) -> [Substring] {
        String(decoding: data, as: UTF8.self).split(separator: "\n")
    }

    private static func json(_ line: Substring) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
    }

    // MARK: Installing (Settings › Terminal)

    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true) }
    private static var hooksURL: URL { home.appendingPathComponent("hooks.json") }
    private static var configURL: URL { home.appendingPathComponent("config.toml") }
    static var hookURL: URL { Agents.supportFolder.appendingPathComponent("codex-hook.sh") }

    private static let events = ["SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest", "Stop"]

    private static let hookScript = """
    #!/bin/sh
    # Installed by Nib (Settings › Terminal). Reports Codex session events to Nib; does nothing outside Nib's terminals.
    [ -n "$NIB_TERMINAL_ID" ] || exit 0
    dir="$HOME/Library/Application Support/Nib/agent"
    mkdir -p "$dir" 2>/dev/null || exit 0
    tmp="$dir/.$NIB_TERMINAL_ID.codex.$$"
    cat > "$tmp" 2>/dev/null && mv -f "$tmp" "$dir/$NIB_TERMINAL_ID.codex.json" 2>/dev/null
    exit 0

    """

    var hooksConnected: Bool {
        guard let hooks = Self.readHooks()?["hooks"] as? [String: Any],
              let config = try? String(contentsOf: Self.configURL, encoding: .utf8), Self.hooksEnabled(in: config) else { return false }
        return Self.events.allSatisfy { ((hooks[$0] as? [[String: Any]]) ?? []).contains(where: Self.isNibGroup) }
    }

    /// Adds one hook group per event to ~/.codex/hooks.json (others' groups, such as Otty's, stay) and turns hooks on in
    /// config.toml. Both files are backed up next to themselves as .nib-backup.
    func connectHooks() throws {
        try AgentFiles.writeScript(Self.hookScript, to: Self.hookURL)
        var file = Self.readHooks() ?? [:]
        var hooks = file["hooks"] as? [String: Any] ?? [:]
        let command = "\"\(Self.hookURL.path)\""
        for event in Self.events {
            var groups = ((hooks[event] as? [[String: Any]]) ?? []).filter { !Self.isNibGroup($0) }
            groups.append(["hooks": [["type": "command", "command": command, "timeout": 5]]])
            hooks[event] = groups
        }
        file["hooks"] = hooks
        try AgentFiles.writeJSON(file, to: Self.hooksURL)
        let config = (try? String(contentsOf: Self.configURL, encoding: .utf8)) ?? ""
        let enabled = Self.enablingHooks(in: config)
        if enabled != config { try AgentFiles.write(enabled, to: Self.configURL) }
    }

    /// Removes Nib's groups. Hooks stay on in config.toml: other tools may use them.
    func disconnectHooks() throws {
        guard var file = Self.readHooks(), var hooks = file["hooks"] as? [String: Any] else { return }
        for event in Self.events {
            let groups = ((hooks[event] as? [[String: Any]]) ?? []).filter { !Self.isNibGroup($0) }
            hooks[event] = groups.isEmpty ? nil : groups
        }
        file["hooks"] = hooks
        try AgentFiles.writeJSON(file, to: Self.hooksURL)
    }

    private static func isNibGroup(_ group: [String: Any]) -> Bool {
        ((group["hooks"] as? [[String: Any]]) ?? []).contains { ($0["command"] as? String)?.contains("Nib/codex-hook.sh") == true }
    }

    private static func readHooks() -> [String: Any]? {
        guard let data = try? Data(contentsOf: hooksURL) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Whether config.toml has `hooks = true` in its [features] table.
    static func hooksEnabled(in toml: String) -> Bool {
        var inFeatures = false
        for line in toml.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("[") { inFeatures = text == "[features]"; continue }
            if inFeatures, let value = Self.value(of: "hooks", in: text) { return value == "true" }
        }
        return false
    }

    /// config.toml with `hooks = true` in [features], changing nothing else: the line is set if present, added under the
    /// table if not, and the table added at the end if there is none.
    static func enablingHooks(in toml: String) -> String {
        if hooksEnabled(in: toml) { return toml }
        var lines = toml.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if let header = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[features]" }) {
            var index = header + 1
            while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("[") {
                if value(of: "hooks", in: lines[index].trimmingCharacters(in: .whitespaces)) != nil {
                    lines[index] = "hooks = true"
                    return lines.joined(separator: "\n")
                }
                index += 1
            }
            lines.insert("hooks = true", at: header + 1)
            return lines.joined(separator: "\n")
        }
        var text = toml
        if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        if !text.isEmpty { text += "\n" }
        return text + "[features]\nhooks = true\n"
    }

    /// The value of `key = value` on a line (comments after # dropped), nil for other lines.
    private static func value(of key: String, in line: String) -> String? {
        let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, parts[0] == key else { return nil }
        return parts[1].split(separator: "#").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }
}

/// Writing other apps' config files: a backup of what was there (name.nib-backup), then the new content atomically.
enum AgentFiles {
    static func writeScript(_ script: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: Agents.supportFolder, withIntermediateDirectories: true)
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    static func writeJSON(_ object: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try write(data, to: url)
    }

    static func write(_ text: String, to url: URL) throws { try write(Data(text.utf8), to: url) }

    static func write(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: url.path) {
            let backup = url.appendingPathExtension("nib-backup")
            try? fm.removeItem(at: backup)
            try fm.copyItem(at: url, to: backup)
        }
        try data.write(to: url, options: .atomic)
    }
}
