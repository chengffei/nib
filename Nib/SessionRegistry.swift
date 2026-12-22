import Foundation

/// One agent session that ran in a Nib terminal, kept for resuming after its tab is gone (12-14). The list is a task
/// list, not an archive: the user's note and pin mark the sessions to come back to, and a session is removed by hand when
/// its task is done. Foundation only; checked by scripts/unit/run.sh.
struct SessionEntry: Codable, Equatable, Identifiable {
    /// The agent's own session id (what `claude --resume` takes).
    var id: String
    var agent: AgentKind
    /// The folder the shell was in when the session started: the tab that resumes it starts there.
    var directory: String
    /// The agent's own name for the session (Claude Code's ai-title, Codex's terminal title).
    var title: String?
    /// The user's name for the session, shown in place of the title and on the tab it runs in (12-22; was a note of the
    /// list's own, the stored key is kept).
    var note: String?
    /// Marked to follow up (12-21; was "pinned", the stored key is kept): listed in its own group above the rest.
    var pinned = false
    /// When it was marked; the follow-up group runs oldest first. Nil for sessions pinned before 12-21.
    var markedAt: Date?
    /// The next step, written as it was marked; shown under the name in the follow-up group.
    var next: String?
    /// Prompts sent: a session with only a few was a quick question, not a task to come back to.
    var turns = 0
    var started: Date
    /// When the agent last reported on it.
    var seen: Date
    /// The transcript file, as the agent reported it.
    var transcript: String?

    /// What the row is called: the user's name, else the agent's title, else the folder.
    var label: String {
        if let note, !note.isEmpty { return note }
        if let title, !title.isEmpty { return title }
        return SessionRegistry.folderName(directory)
    }
}

/// The name the user gave a terminal tab, and the session it names. A session has one name, shown on its tab and in the
/// list; the tab only remembers whose it is, so a session started later in the same tab (/clear) does not take it.
struct TabName: Equatable {
    var text: String?
    /// Nil for a name given while no session ran: the next session in the tab takes it.
    var session: String?
}

/// The sessions and what the popover makes of them. Saved as Application Support/Nib/sessions.json.
struct SessionRegistry: Codable, Equatable {
    var version = 1
    var entries: [SessionEntry] = []
    /// Sessions alive when Nib last quit, offered as "Resume all" at the next launch until resumed or dismissed.
    var lastQuit: [String] = []
    var lastQuitAt: Date?

    /// The popover shows at most this many ended sessions; the rest are under "Show all" (12-22: 8 made it scroll).
    static let shownLimit = 3
    /// A session not pinned, running or noted is shown only this long after its last report, and only with enough turns.
    static let recentDays = 7
    /// "Show all" goes this far back; older sessions are found by its search. Pinned, noted and running ones are always listed.
    static let listedDays = 14
    static let fewTurns = 5
    /// How close to its deletion a transcript is called out.
    static let warnDays = 7

    func entry(_ id: String) -> SessionEntry? { entries.first { $0.id == id } }

    private mutating func update(_ id: String, _ change: (inout SessionEntry) -> Void) -> Bool {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return false }
        change(&entries[index])
        return true
    }

    /// A session started (or came back) in a tab: listed if it is new, else seen now.
    mutating func started(_ id: String, agent: AgentKind, directory: String, transcript: String?, now: Date = Date()) {
        if update(id, { $0.seen = now; if let transcript { $0.transcript = transcript } }) { return }
        entries.append(SessionEntry(id: id, agent: agent, directory: directory, started: now, seen: now, transcript: transcript))
    }

    /// Any report on a session; `turn` when the user sent a prompt.
    mutating func seen(_ id: String, turn: Bool, transcript: String?, now: Date = Date()) {
        _ = update(id) { entry in
            entry.seen = now
            if turn { entry.turns += 1 }
            if let transcript { entry.transcript = transcript }
        }
    }

    mutating func title(_ id: String, _ title: String) { _ = update(id) { $0.title = title } }

    mutating func note(_ id: String, _ note: String?) {
        let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = update(id) { $0.note = trimmed.flatMap { $0.isEmpty ? nil : $0 } }
    }

    // MARK: One name for a session and its tab

    /// The tab was renamed, with `running` in it (nil: no session).
    mutating func renameTab(_ tab: inout TabName, to name: String?, running: String?) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        tab = TabName(text: trimmed.flatMap { $0.isEmpty ? nil : $0 }, session: running)
        if let running { note(running, tab.text) }
    }

    /// The session was renamed in the list; `tab` is the one it runs in.
    mutating func renameSession(_ id: String, to name: String?, tab: inout TabName) {
        note(id, name)
        if let name = entry(id)?.note { tab = TabName(text: name, session: id) }
        else if tab.session == id { tab = TabName() }
    }

    /// A session started in a tab: its own name goes on the tab; an unnamed one takes the tab's name unless that names
    /// another session. `resuming` is the session the tab was told to resume, which can come back under a new id.
    mutating func began(_ id: String, in tab: inout TabName, resuming: String?) {
        if let name = entry(id)?.note { tab = TabName(text: name, session: id); return }
        guard let text = tab.text, tab.session == nil || tab.session == id || tab.session == resuming else { return }
        tab.session = id
        note(id, text)
    }

    /// A saved tab comes back with its session. Tabs saved before 12-22 do not say whose their name is: it is taken as
    /// the session's, over a different one in the list.
    mutating func restored(_ id: String, in tab: inout TabName) {
        if let text = tab.text, tab.session == nil || tab.session == id {
            tab.session = id
            note(id, text)
        } else if let name = entry(id)?.note {
            tab = TabName(text: name, session: id)
        }
    }

    /// Mark to follow up, or unmark (which also drops its next step).
    mutating func pin(_ id: String, _ pinned: Bool, now: Date = Date()) {
        _ = update(id) { entry in
            entry.pinned = pinned
            entry.markedAt = pinned ? now : nil
            if !pinned { entry.next = nil }
        }
    }

    mutating func setNext(_ id: String, _ next: String?) {
        let trimmed = next?.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = update(id) { $0.next = trimmed.flatMap { $0.isEmpty ? nil : $0 } }
    }

    /// The follow-up group: every marked session, the one marked longest ago first (the oldest debt on top). Also those
    /// whose transcript is gone: they cannot resume, but the task is still there until it is unmarked or removed.
    func followUps() -> [SessionEntry] {
        entries.filter(\.pinned).sorted { ($0.markedAt ?? $0.started) < ($1.markedAt ?? $1.started) }
    }

    mutating func remove(_ id: String) {
        entries.removeAll { $0.id == id }
        lastQuit.removeAll { $0 == id }
    }

    /// A resumed session that came back under a new id: its entry moves to the new id with the user's marks.
    mutating func replace(_ old: String, with new: String, now: Date = Date()) {
        guard old != new, let index = entries.firstIndex(where: { $0.id == old }) else { return }
        entries.removeAll { $0.id == new }
        entries[index].id = new
        entries[index].seen = now
        lastQuit.removeAll { $0 == old }
    }

    /// Below the follow-up group: the last week's ended sessions that have a name or more than a few turns, latest first,
    /// at most `limit`. Running ones are `listed` with the open tabs above; one that is not (a restored tab not looked at
    /// yet) comes first here, uncounted. Sessions whose transcript is gone are left out.
    func shown(live: Set<String>, listed: Set<String> = [], missing: Set<String> = [], now: Date = Date(), limit: Int = shownLimit) -> [SessionEntry] {
        let usable = entries.filter { !missing.contains($0.id) && !listed.contains($0.id) && !$0.pinned }.sorted { $0.seen > $1.seen }
        let running = usable.filter { live.contains($0.id) }
        let cutoff = now.addingTimeInterval(-Double(Self.recentDays) * 86_400)
        let recent = usable.filter { entry in
            !live.contains(entry.id) && entry.seen >= cutoff && (entry.note != nil || entry.turns >= Self.fewTurns)
        }
        return running + recent.prefix(limit)
    }

    /// Sessions that can be gone back to: the transcript is there, or the session still runs.
    func usable(live: Set<String>, missing: Set<String>) -> [SessionEntry] {
        entries.filter { live.contains($0.id) || !missing.contains($0.id) }
    }

    /// For "Show all": the last two weeks' sessions, grouped by folder, the group with the latest session first. A search
    /// looks through every session kept.
    func grouped(matching query: String = "", live: Set<String> = [], missing: Set<String> = [], now: Date = Date()) -> [(folder: String, entries: [SessionEntry])] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        let cutoff = now.addingTimeInterval(-Double(Self.listedDays) * 86_400)
        let matching = usable(live: live, missing: missing).filter { entry in
            if needle.isEmpty { return entry.seen >= cutoff || entry.pinned || entry.note != nil || live.contains(entry.id) }
            return entry.label.lowercased().contains(needle) || (entry.title ?? "").lowercased().contains(needle)
                || entry.directory.lowercased().contains(needle)
        }
        var groups: [String: [SessionEntry]] = [:]
        for entry in matching { groups[entry.directory, default: []].append(entry) }
        return groups.map { (folder: $0.key, entries: $0.value.sorted { $0.seen > $1.seen }) }
            .sorted { ($0.entries.first?.seen ?? .distantPast) > ($1.entries.first?.seen ?? .distantPast) }
    }

    /// Sessions from the last quit that are not running now and can still resume.
    func pendingFromLastQuit(live: Set<String>, missing: Set<String>) -> [SessionEntry] {
        lastQuit.compactMap(entry).filter { !live.contains($0.id) && !missing.contains($0.id) }
    }

    /// Forget sessions whose transcript is gone and that were last seen more than `keepDays` ago: the agent deleted them.
    mutating func prune(keepDays: Int, now: Date = Date(), exists: (SessionEntry) -> Bool) {
        let cutoff = now.addingTimeInterval(-Double(keepDays) * 86_400)
        // Marked ones stay: the task is still to do, the row says the session expired.
        entries.removeAll { $0.seen < cutoff && !$0.pinned && !exists($0) }
        let kept = Set(entries.map(\.id))
        lastQuit.removeAll { !kept.contains($0) }
    }

    /// Days until the agent deletes the transcript (Claude Code's cleanupPeriodDays, counted from the last activity);
    /// nil for agents that keep them.
    static func daysLeft(_ entry: SessionEntry, keepDays: Int?, now: Date = Date()) -> Int? {
        guard let keepDays else { return nil }
        let left = Double(keepDays) - now.timeIntervalSince(entry.seen) / 86_400
        return Int(left.rounded(.down))
    }

    /// "~" for the home folder, else its last component.
    static func folderName(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home || path.isEmpty { return "~" }
        return (path as NSString).lastPathComponent
    }
}
