import AppKit

/// What a Claude Code session in a terminal tab is doing, as its hooks report it.
struct AgentState: Equatable {
    enum Phase { case working, needsApproval, finished, waiting, failed }
    var sessionID: String
    var phase: Phase
    /// False once the session ended (exit, /clear starts a new one).
    var alive: Bool
    /// What waits for approval, e.g. "Bash(git push)" (PermissionRequest).
    var approval: String?
    /// Background tasks still running when Claude Code stopped answering (Stop).
    var backgroundTasks = 0
    var updated = Date()
}

/// Claude Code tells Nib what it is doing through hooks (code.claude.com/docs/en/hooks): a small script, installed on request
/// in Settings, that Claude Code runs on each session event. Inside a Nib terminal (NIB_TERMINAL_ID is set) it writes the event
/// to Application Support/Nib/agent/<terminal id>.json; anywhere else it does nothing. Nib watches that folder.
/// Bells and desktop notifications only say "something happened"; the hooks say which: needs approval, finished, working.
@MainActor
enum AgentStatus {
    private static var base: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Nib", isDirectory: true)
    }
    static var eventsFolder: URL { base.appendingPathComponent("agent", isDirectory: true) }
    static var scriptURL: URL { base.appendingPathComponent("claude-hook.sh") }
    private static var claudeSettings: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }

    /// The events the script is registered for. PermissionRequest fires as the approval prompt appears; PostToolUse after
    /// a tool ran, which is how work resuming after an approval shows (there is no "approved" event).
    private static let events = ["SessionStart", "SessionEnd", "UserPromptSubmit", "PermissionRequest", "PostToolUse", "Notification", "Stop", "StopFailure"]

    private static let script = """
    #!/bin/sh
    # Installed by Nib (Settings › Terminal). Reports Claude Code session events to Nib; does nothing outside Nib's terminals.
    [ -n "$NIB_TERMINAL_ID" ] || exit 0
    dir="$HOME/Library/Application Support/Nib/agent"
    mkdir -p "$dir" 2>/dev/null || exit 0
    tmp="$dir/.$NIB_TERMINAL_ID.$$"
    cat > "$tmp" 2>/dev/null && mv -f "$tmp" "$dir/$NIB_TERMINAL_ID.json" 2>/dev/null
    exit 0

    """

    // MARK: Install

    /// Whether Claude Code's user settings run Nib's hook script.
    static var isInstalled: Bool {
        guard let hooks = readSettings()?["hooks"] as? [String: Any] else { return false }
        return events.allSatisfy { event in
            ((hooks[event] as? [[String: Any]]) ?? []).contains(where: isNibGroup)
        }
    }

    /// Connected by an earlier version (some of Nib's hooks there, not all): add the events added since, so the user
    /// does not have to connect again. Nothing happens for a user who never connected.
    static func upgradeIfConnected() {
        guard let hooks = readSettings()?["hooks"] as? [String: Any] else { return }
        let present = events.filter { ((hooks[$0] as? [[String: Any]]) ?? []).contains(where: isNibGroup) }
        guard !present.isEmpty, present.count < events.count else { return }
        try? install()
        NibApp.log("agent hooks: added \(events.count - present.count) events")
    }

    /// Writes the script and adds one hook group per event to ~/.claude/settings.json, leaving everything else as it was.
    /// The previous file is kept as settings.json.nib-backup.
    static func install() throws {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        var settings = readSettings() ?? [:]
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        let command = "\"\(scriptURL.path)\""
        for event in events {
            var groups = ((hooks[event] as? [[String: Any]]) ?? []).filter { !isNibGroup($0) }
            groups.append(["hooks": [["type": "command", "command": command, "timeout": 5]]])
            hooks[event] = groups
        }
        settings["hooks"] = hooks
        try writeSettings(settings)
    }

    /// Removes Nib's hook groups again (the script file stays; it does nothing on its own).
    static func uninstall() throws {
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

    private static func readSettings() -> [String: Any]? {
        guard let data = try? Data(contentsOf: claudeSettings) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func writeSettings(_ settings: [String: Any]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: claudeSettings.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: claudeSettings.path) {
            let backup = claudeSettings.appendingPathExtension("nib-backup")
            try? fm.removeItem(at: backup)
            try fm.copyItem(at: claudeSettings, to: backup)
        }
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: claudeSettings, options: .atomic)
    }

    // MARK: Watching

    private static var source: DispatchSourceFileSystemObject?
    private static var seen: [String: Date] = [:]

    /// Watch the events folder. Cheap: one kqueue on a folder; files are read only when the folder changes.
    static func start() {
        guard source == nil else { return }
        try? FileManager.default.createDirectory(at: eventsFolder, withIntermediateDirectories: true)
        let fd = open(eventsFolder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { scan() } }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
        // Events left from before this launch are history: a restored tab learns its state from the session it resumes.
        for file in (try? FileManager.default.contentsOfDirectory(at: eventsFolder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            seen[file.lastPathComponent] = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
    }

    /// The tab closed: its event file goes too.
    static func forget(_ terminalID: UUID) {
        let name = terminalID.uuidString + ".json"
        seen[name] = nil
        try? FileManager.default.removeItem(at: eventsFolder.appendingPathComponent(name))
    }

    private static func scan() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: eventsFolder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for file in files where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            if let last = seen[file.lastPathComponent], last >= date { continue }
            seen[file.lastPathComponent] = date
            guard let data = try? Data(contentsOf: file),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let state = state(from: event) else { continue }
            TerminalStore.shared.agentChanged(id, state)
        }
    }

    static func state(from event: [String: Any]) -> AgentState? {
        guard let name = event["hook_event_name"] as? String, let session = event["session_id"] as? String else { return nil }
        switch name {
        case "SessionStart": return AgentState(sessionID: session, phase: .waiting, alive: true)
        case "SessionEnd": return AgentState(sessionID: session, phase: .waiting, alive: false)
        case "UserPromptSubmit", "PostToolUse": return AgentState(sessionID: session, phase: .working, alive: true)
        case "PermissionRequest":
            return AgentState(sessionID: session, phase: .needsApproval, alive: true, approval: approvalSummary(event))
        case "Stop":
            let background = (event["background_tasks"] as? [Any])?.count ?? (event["background_tasks"] as? Int) ?? 0
            return AgentState(sessionID: session, phase: .finished, alive: true, backgroundTasks: background)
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

    /// "Bash(git push)": the tool and its command, file or URL, shortened, for the inbox line.
    static func approvalSummary(_ event: [String: Any]) -> String? {
        guard let tool = event["tool_name"] as? String else { return nil }
        let input = event["tool_input"] as? [String: Any] ?? [:]
        let detail = ["command", "file_path", "path", "url", "pattern"].lazy.compactMap { input[$0] as? String }.first
        guard var detail = detail?.replacingOccurrences(of: "\n", with: " ") else { return tool }
        if detail.count > 60 { detail = String(detail.prefix(59)) + "…" }
        return "\(tool)(\(detail))"
    }
}
