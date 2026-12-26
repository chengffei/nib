import Foundation

/// Claude Code's adapter. It reports through hooks (code.claude.com/docs/en/hooks) and its status line
/// (code.claude.com/docs/en/statusline): small scripts, installed on request in Settings, that Claude Code runs on each
/// session event and after each answer. Inside a Nib terminal (NIB_TERMINAL_ID is set) they write what they are given to
/// Application Support/Nib/agent/; anywhere else they do nothing. Foundation only; checked by scripts/unit/run.sh.
struct ClaudeCode: AgentAdapter {
    let kind = AgentKind.claude
    let name = "Claude Code"

    // MARK: Reading

    func state(from event: [String: Any]) -> AgentState? {
        guard let name = event["hook_event_name"] as? String, let session = event["session_id"] as? String else { return nil }
        var state = Self.phase(name, session, event)
        state?.transcript = event["transcript_path"] as? String
        state?.detail = AgentDetail.of(event)
        return state
    }

    private static func phase(_ name: String, _ session: String, _ event: [String: Any]) -> AgentState? {
        switch name {
        case "SessionStart": return AgentState(sessionID: session, phase: .waiting, alive: true)
        case "SessionEnd": return AgentState(sessionID: session, phase: .waiting, alive: false)
        case "UserPromptSubmit", "PostToolUse": return AgentState(sessionID: session, phase: .working, alive: true)
        case "PermissionRequest":
            return AgentState(sessionID: session, phase: .needsApproval, alive: true, approval: approvalSummary(event))
        case "Stop":
            return AgentState(sessionID: session, phase: .finished, alive: true, backgroundTasks: workingTasks(event["background_tasks"]))
        case "StopFailure": return AgentState(sessionID: session, phase: .failed, alive: true)
        case "Notification":
            switch event["notification_type"] as? String {
            case "permission_prompt": return AgentState(sessionID: session, phase: .needsApproval, alive: true)
            case "idle_prompt", "agent_needs_input", "elicitation_dialog": return AgentState(sessionID: session, phase: .waiting, alive: true)
            default: return nil
            }
        default: return nil
        }
    }

    /// Background tasks that are work still going on. Monitors are left out: they watch for events (an artifact's live
    /// updates are armed on every publish) and run until the session ends, so a finished answer with one stayed "working"
    /// for good (12-10). Tasks reported as anything but running are left out too.
    static func workingTasks(_ value: Any?) -> Int {
        if let count = value as? Int { return count }
        guard let tasks = value as? [Any] else { return 0 }
        return tasks.filter { task in
            guard let task = task as? [String: Any] else { return true }
            if (task["type"] as? String)?.lowercased() == "monitor" { return false }
            if let status = task["status"] as? String { return status.lowercased() == "running" }
            return true
        }.count
    }

    /// "Bash(git push)": the tool and its command, file or URL, shortened, for the inbox line.
    static func approvalSummary(_ event: [String: Any]) -> String? {
        guard let tool = event["tool_name"] as? String else { return nil }
        let input = event["tool_input"] as? [String: Any] ?? [:]
        let detail = ["command", "file_path", "path", "url", "pattern"].lazy.compactMap { input[$0] as? String }.first
        guard var detail = detail?.replacingOccurrences(of: "\n", with: " ") else { return tool }
        if detail.count > 60 { detail = String(detail.prefix(59)) + "…" }
        return "\(tool)(\(detail))"
    }

    func transcriptFile(sessionID: String, reported: String?) -> URL? {
        ClaudeTranscript.file(sessionID: sessionID, reported: reported)
    }

    func lastAnswer(_ transcript: Data) -> String? {
        ClaudeTranscript.lastAnswer(transcript)
    }

    func lastTitle(_ transcript: Data) -> String? {
        ClaudeTranscript.lastTitle(transcript)
    }

    /// The status line's input: the 5-hour and weekly limits of a Pro / Max plan (absent on other plans and with other
    /// providers, such as DeepSeek through Claude Code) and the session's context.
    func usage(from report: [String: Any]) -> AgentUsage {
        func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
        func limit(_ value: Any?, minutes: Int) -> AgentUsage.Limit? {
            guard let object = value as? [String: Any], let used = number(object["used_percentage"]) else { return nil }
            return AgentUsage.Limit(usedPercent: used, resetsAt: number(object["resets_at"]).map { Date(timeIntervalSince1970: $0) },
                                    windowMinutes: minutes)
        }
        var usage = AgentUsage()
        let limits = report["rate_limits"] as? [String: Any]
        usage.limits = [limit(limits?["five_hour"], minutes: 300), limit(limits?["seven_day"], minutes: 10080)].compactMap { $0 }
        if let context = report["context_window"] as? [String: Any] {
            usage.contextPercent = number(context["used_percentage"])
            usage.contextSize = number(context["context_window_size"]).map { Int($0) }
            if let current = context["current_usage"] as? [String: Any] {
                let parts = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"].compactMap { number(current[$0]) }
                if !parts.isEmpty { usage.contextTokens = Int(parts.reduce(0, +)) }
            } else if let total = number(context["total_input_tokens"]) {
                usage.contextTokens = Int(total)
            }
        }
        usage.costUSD = number((report["cost"] as? [String: Any])?["total_cost_usd"])
        let model = report["model"] as? [String: Any]
        usage.model = ["display_name", "id"].lazy.compactMap { model?[$0] as? String }.first { !$0.isEmpty }
        usage.modelID = model?["id"] as? String
        usage.effort = (report["effort"] as? [String: Any])?["level"] as? String
        return usage
    }

    func resumeCommand(sessionID: String) -> String? {
        sessionID.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil ? "claude --resume \(sessionID)" : nil
    }

    /// Claude Code titles the terminal "✳ <session title>" at its prompt and turns a spinner in place of the ✳ while it
    /// works ("◐ …" in 2.1.345, braille dots in earlier versions). Esc leaves no Stop hook, only the ✳ coming back (12-11).
    func isIdleTitle(_ title: String) -> Bool { title.hasPrefix("✳") }

    /// /usage in print mode answers on this Mac from what Claude Code knows of the plan, with no model turn (5 s, 12-11).
    /// The status line only reports after an answer; this is how the limits catch up with use elsewhere.
    let usageCommand: String? = "claude --model haiku --effort low --no-session-persistence -p /usage"

    /// "Current session: 11% used · resets Dec 11 at 2pm (Asia/Shanghai)" and "Current week (all models): 22% used · …".
    /// Per-model weeks ("Current week (Fable)") are left out, as the status line leaves them out.
    func limits(fromUsageOutput output: String, now: Date) -> [AgentUsage.Limit] {
        var limits: [AgentUsage.Limit] = []
        for line in output.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            let minutes: Int
            if line.hasPrefix("Current session:") { minutes = 300 }
            else if line.hasPrefix("Current week (all models):") || line.hasPrefix("Current week:") { minutes = 10080 }
            else { continue }
            guard let match = line.range(of: #"(\d+(?:\.\d+)?)% used"#, options: .regularExpression),
                  let used = Double(line[match].dropLast(6)) else { continue }
            var resets: Date?
            if let at = line.range(of: "resets ") { resets = Self.resetDate(String(line[at.upperBound...]), now: now) }
            limits.append(AgentUsage.Limit(usedPercent: used, resetsAt: resets, windowMinutes: minutes))
        }
        return limits.sorted { ($0.windowMinutes ?? 0) < ($1.windowMinutes ?? 0) }
    }

    /// "Dec 11 at 2pm (Asia/Shanghai)", "Dec 11 at 2:30pm", "2pm": the next such time from now.
    static func resetDate(_ text: String, now: Date) -> Date? {
        var text = text.trimmingCharacters(in: .whitespaces)
        var zone = TimeZone.current
        if let open = text.lastIndex(of: "("), text.hasSuffix(")") {
            zone = TimeZone(identifier: String(text[text.index(after: open)..<text.index(before: text.endIndex)])) ?? zone
            text = text[..<open].trimmingCharacters(in: .whitespaces)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.amSymbol = "am"
        formatter.pmSymbol = "pm"
        formatter.defaultDate = calendar.startOfDay(for: now)
        for format in ["MMM d 'at' ha", "MMM d 'at' h:mma", "MMM d, ha", "MMM d, h:mma", "ha", "h:mma"] {
            formatter.dateFormat = format
            guard var date = formatter.date(from: text) else { continue }
            let step: Calendar.Component = format.hasPrefix("MMM") ? .year : .day
            while date < now.addingTimeInterval(-3600), let next = calendar.date(byAdding: step, value: 1, to: date) { date = next }
            return date
        }
        return nil
    }

    // MARK: Installing (Settings › Terminal)

    var configFolder: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true) }
    var hooksConnected: Bool { Self.hooksInstalled }
    func connectHooks() throws { try Self.installHooks() }
    func disconnectHooks() throws { try Self.uninstallHooks() }

    static var hookURL: URL { Agents.supportFolder.appendingPathComponent("claude-hook.sh") }
    static var statusLineURL: URL { Agents.supportFolder.appendingPathComponent("claude-statusline.sh") }
    private static var settingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }

    /// The events the hook script is registered for. PermissionRequest fires as the approval prompt appears; PostToolUse
    /// after a tool ran, which is how work resuming after an approval shows (there is no "approved" event).
    private static let events = ["SessionStart", "SessionEnd", "UserPromptSubmit", "PermissionRequest", "PostToolUse", "Notification", "Stop", "StopFailure"]

    private static let hookScript = """
    #!/bin/sh
    # Installed by Nib (Settings › Terminal). Reports Claude Code session events to Nib; does nothing outside Nib's terminals.
    [ -n "$NIB_TERMINAL_ID" ] || exit 0
    dir="$HOME/Library/Application Support/Nib/agent"
    mkdir -p "$dir" 2>/dev/null || exit 0
    tmp="$dir/.$NIB_TERMINAL_ID.$$"
    cat > "$tmp" 2>/dev/null && mv -f "$tmp" "$dir/$NIB_TERMINAL_ID.json" 2>/dev/null
    exit 0

    """

    /// The status line command: inside a Nib terminal it hands the usage to Nib and prints nothing, so the line stays
    /// empty; anywhere else it does nothing at all.
    private static let statusLineScript = """
    #!/bin/sh
    # Installed by Nib (Settings › Terminal). Passes Claude Code's usage to Nib; prints nothing.
    [ -n "$NIB_TERMINAL_ID" ] || exit 0
    dir="$HOME/Library/Application Support/Nib/agent"
    mkdir -p "$dir" 2>/dev/null || exit 0
    tmp="$dir/.$NIB_TERMINAL_ID.usage.$$"
    cat > "$tmp" 2>/dev/null && mv -f "$tmp" "$dir/$NIB_TERMINAL_ID.usage.json" 2>/dev/null
    exit 0

    """

    enum InstallError: LocalizedError {
        case statusLineTaken(String)
        var errorDescription: String? {
            switch self {
            case .statusLineTaken(let command):
                String(format: String(localized: "Claude Code already runs a status line (%@). Nib leaves it as it is."), command)
            }
        }
    }

    /// Whether Claude Code's user settings run Nib's hook script.
    static var hooksInstalled: Bool {
        guard let hooks = readSettings()?["hooks"] as? [String: Any] else { return false }
        return events.allSatisfy { event in ((hooks[event] as? [[String: Any]]) ?? []).contains(where: isNibGroup) }
    }

    /// Connected by an earlier version (some of Nib's hooks there, not all): add the events added since, so the user
    /// does not have to connect again. Nothing happens for a user who never connected. Returns how many were added.
    @discardableResult
    static func upgradeHooksIfConnected() -> Int {
        guard let hooks = readSettings()?["hooks"] as? [String: Any] else { return 0 }
        let present = events.filter { ((hooks[$0] as? [[String: Any]]) ?? []).contains(where: isNibGroup) }
        guard !present.isEmpty, present.count < events.count else { return 0 }
        try? installHooks()
        return events.count - present.count
    }

    /// Writes the script and adds one hook group per event to ~/.claude/settings.json, leaving everything else as it was.
    /// The previous file is kept as settings.json.nib-backup.
    static func installHooks() throws {
        try AgentFiles.writeScript(hookScript, to: hookURL)
        var settings = readSettings() ?? [:]
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        let command = "\"\(hookURL.path)\""
        for event in events {
            var groups = ((hooks[event] as? [[String: Any]]) ?? []).filter { !isNibGroup($0) }
            groups.append(["hooks": [["type": "command", "command": command, "timeout": 5]]])
            hooks[event] = groups
        }
        settings["hooks"] = hooks
        try writeSettings(settings)
    }

    /// Removes Nib's hook groups again (the script file stays; it does nothing on its own).
    static func uninstallHooks() throws {
        guard var settings = readSettings(), var hooks = settings["hooks"] as? [String: Any] else { return }
        for event in events {
            let groups = ((hooks[event] as? [[String: Any]]) ?? []).filter { !isNibGroup($0) }
            hooks[event] = groups.isEmpty ? nil : groups
        }
        settings["hooks"] = hooks.isEmpty ? nil : hooks
        try writeSettings(settings)
    }

    private static func isNibGroup(_ group: [String: Any]) -> Bool {
        ((group["hooks"] as? [[String: Any]]) ?? []).contains { ($0["command"] as? String)?.contains("Nib/claude-hook.sh") == true }
    }

    static var statusLineInstalled: Bool {
        ((readSettings()?["statusLine"] as? [String: Any])?["command"] as? String)?.contains("Nib/claude-statusline.sh") == true
    }

    /// Sets Nib's command as Claude Code's status line. A status line the user already has is never replaced.
    static func installStatusLine() throws {
        var settings = readSettings() ?? [:]
        if let existing = (settings["statusLine"] as? [String: Any])?["command"] as? String, !existing.contains("Nib/claude-statusline.sh") {
            throw InstallError.statusLineTaken(existing)
        }
        try AgentFiles.writeScript(statusLineScript, to: statusLineURL)
        settings["statusLine"] = ["type": "command", "command": "\"\(statusLineURL.path)\"", "padding": 0]
        try writeSettings(settings)
    }

    static func uninstallStatusLine() throws {
        guard var settings = readSettings(), statusLineInstalled else { return }
        settings["statusLine"] = nil
        try writeSettings(settings)
    }

    /// How many days Claude Code keeps a transcript after its last activity (cleanupPeriodDays; 30 unless set): after that
    /// `claude --resume` has nothing to resume. The sessions list says when one is about to go.
    static var cleanupPeriodDays: Int {
        if let days = readSettings()?["cleanupPeriodDays"] as? Int, days > 0 { return days }
        return 30
    }

    private static func readSettings() -> [String: Any]? {
        guard let data = try? Data(contentsOf: settingsURL) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func writeSettings(_ settings: [String: Any]) throws {
        try AgentFiles.writeJSON(settings, to: settingsURL)
    }
}
