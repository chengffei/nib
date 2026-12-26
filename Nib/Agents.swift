import Foundation

/// The command-line agents Nib knows how to read (12-10). Everything the terminal shows of an agent (working arc, unread
/// dot, inbox, copy button, usage ring, tab title, resume at launch) goes through an adapter, so adding an agent is
/// writing one adapter, not touching the views. Agents without one still get the terminal's own signals: a bell or a
/// desktop notification marks the tab, a running program shows in its label. Foundation only; checked by scripts/unit/run.sh.
enum AgentKind: String, Codable, CaseIterable, Sendable {
    case claude
    case codex
}

/// What an agent session in a terminal tab is doing, as its adapter read it from the agent's own reports.
struct AgentState: Equatable {
    enum Phase { case working, needsApproval, finished, waiting, failed }
    var kind: AgentKind = .claude
    var sessionID: String
    var phase: Phase
    /// False once the session ended (exit; /clear starts a new one).
    var alive: Bool
    /// What waits for approval, e.g. "Bash(git push)".
    var approval: String?
    /// The step it just took, its reply or its error, in one line (AgentDetail).
    var detail: String?
    /// Background tasks still running when the agent stopped answering.
    var backgroundTasks = 0
    /// The session's transcript, as the agent reported it (for copying the last answer and the tab title).
    var transcript: String?
    var updated = Date()
}

/// An agent's usage: its plan's limits (shortest window first) and the session's context.
struct AgentUsage: Equatable {
    struct Limit: Equatable {
        var usedPercent: Double
        var resetsAt: Date?
        /// Length of the window: 300 for Claude's 5-hour limit, 10080 for a week.
        var windowMinutes: Int?
    }

    var limits: [Limit] = []
    /// Share of the context window in use, 0–100.
    var contextPercent: Double?
    /// Tokens in the context now.
    var contextTokens: Int?
    var contextSize: Int?
    var costUSD: Double?
    /// The session's model as the agent names it ("Opus 5.6").
    var model: String?
    /// The model as the agent's command takes it ("claude-opus-5-6").
    var modelID: String?
    /// How hard the model thinks ("medium").
    var effort: String?

    /// The limits as they stand now: one whose window has reset is back at 0%, with its next reset unknown until the
    /// agent reports again (12-13: dropping it hid the 5-hour limit until the next answer).
    static func current(_ limits: [Limit], now: Date = Date()) -> [Limit] {
        limits.map { limit in
            guard isExpired(limit, now: now) else { return limit }
            return Limit(usedPercent: 0, resetsAt: nil, windowMinutes: limit.windowMinutes)
        }
    }

    /// Whether the limit's window has reset since the agent reported it.
    static func isExpired(_ limit: Limit, now: Date = Date()) -> Bool {
        limit.resetsAt.map { $0 <= now } ?? false
    }

    /// The context's size, when the share used is a share of it. Claude Code 2.1.355 reports 1M for Opus 5.6 with a
    /// percentage of about 400k: "132k / 1M · 33%" would contradict itself, so the size is left out then.
    var shownContextSize: Int? {
        guard let size = contextSize, size > 0, let tokens = contextTokens, let percent = contextPercent,
              abs(Double(tokens) / Double(size) * 100 - percent) <= 1 else { return nil }
        return size
    }

    /// How much of the limit's window has passed, 0–1; nil when its reset or its length is unknown.
    static func elapsed(_ limit: Limit, now: Date = Date()) -> Double? {
        guard let resets = limit.resetsAt, let minutes = limit.windowMinutes, minutes > 0, resets > now else { return nil }
        return min(max(1 - resets.timeIntervalSince(now) / (Double(minutes) * 60), 0), 1)
    }

    /// 201k, 1.2M, 1M.
    static func compact(_ tokens: Int) -> String {
        if tokens >= 1_000_000 { return String(format: "%.1fM", Double(tokens) / 1_000_000).replacingOccurrences(of: ".0M", with: "M") }
        if tokens >= 1_000 { return "\(Int((Double(tokens) / 1_000).rounded()))k" }
        return "\(tokens)"
    }
}

/// One agent: how its reports are read. Installing its reporting (hooks and the like) is the adapter's own business,
/// offered in Settings › Terminal.
protocol AgentAdapter: Sendable {
    var kind: AgentKind { get }
    /// The agent's name as the user knows it ("Claude Code").
    var name: String { get }
    /// The state an event from the agent's hooks describes; nil for events that change nothing shown.
    func state(from event: [String: Any]) -> AgentState?
    /// The session's transcript file.
    func transcriptFile(sessionID: String, reported: String?) -> URL?
    /// The last answer in a transcript, as plain text.
    func lastAnswer(_ transcript: Data) -> String?
    /// The title the agent gave the session, if it keeps one.
    func lastTitle(_ transcript: Data) -> String?
    /// Usage from what the agent reported (its status line, its transcript).
    func usage(from report: [String: Any]) -> AgentUsage
    /// The command that resumes a session in a fresh shell, typed at launch for restored tabs.
    func resumeCommand(sessionID: String) -> String?
    /// The terminal title the agent sets while it waits at its prompt. No hook reports a turn the user interrupts, so
    /// this is how a tab learns the agent stopped working.
    func isIdleTitle(_ title: String) -> Bool
    /// A shell command that prints the plan's limits now, for refreshing them between answers; nil if the agent has none.
    var usageCommand: String? { get }
    /// The limits in that command's output.
    func limits(fromUsageOutput output: String, now: Date) -> [AgentUsage.Limit]
    /// Usage read from the session's transcript, for agents that record it there instead of reporting it (Codex).
    func usage(fromTranscript transcript: Data) -> AgentUsage?
    /// The session's name in the terminal title the agent sets, for agents that keep it out of the transcript (Codex).
    func sessionTitle(fromTerminalTitle title: String) -> String?
    /// The agent's own settings folder: Settings offers to connect it only where it exists.
    var configFolder: URL { get }
    /// Whether the agent runs Nib's hooks, and connecting or disconnecting them (Settings › Terminal).
    var hooksConnected: Bool { get }
    func connectHooks() throws
    func disconnectHooks() throws
}

extension AgentAdapter {
    func usage(fromTranscript transcript: Data) -> AgentUsage? { nil }
    var usageInTranscript: Bool { false }
    func sessionTitle(fromTerminalTitle title: String) -> String? { nil }
    var isAvailable: Bool { FileManager.default.fileExists(atPath: configFolder.path) }
}

enum Agents {
    static let all: [any AgentAdapter] = [ClaudeCode(), Codex()]

    static func adapter(_ kind: AgentKind) -> any AgentAdapter {
        all.first { $0.kind == kind } ?? ClaudeCode()
    }

    /// Where reports from agents land: Application Support/Nib/agent/<terminal id>[.<kind>].json, usage as .usage.json.
    static var reportsFolder: URL {
        supportFolder.appendingPathComponent("agent", isDirectory: true)
    }

    static var supportFolder: URL {
        // NIB_SUPPORT=<folder>: a test instance keeps its sessions list and reports apart from the Nib in use (12-21).
        if let path = ProcessInfo.processInfo.environment["NIB_SUPPORT"] { return URL(fileURLWithPath: path, isDirectory: true) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Nib", isDirectory: true)
    }

    /// A report file's terminal and agent: "<uuid>.json" is Claude Code's (the name it always had), "<uuid>.<kind>.json"
    /// another agent's; "usage" before ".json" marks a usage report.
    static func parseReportName(_ name: String) -> (terminal: UUID, kind: AgentKind, usage: Bool)? {
        guard name.hasSuffix(".json") else { return nil }
        var parts = name.dropLast(5).split(separator: ".").map(String.init)
        let usage = parts.last == "usage"
        if usage { parts.removeLast() }
        guard let first = parts.first, let terminal = UUID(uuidString: first), parts.count <= 2 else { return nil }
        let kind = parts.count == 2 ? AgentKind(rawValue: parts[1]) : .claude
        guard let kind else { return nil }
        return (terminal, kind, usage)
    }
}
