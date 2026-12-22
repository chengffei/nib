import AppKit
import SwiftUI

/// The sessions list (12-14): every agent session that ran in a Nib terminal, kept in Application Support/Nib/sessions.json
/// so a task can be picked up again after its tab closed or Nib was reinstalled, without asking the agent for its resume
/// command. Fed by the same hook reports as the inbox (TerminalStore.agentChanged); shown under the inbox in the bell's
/// popover and from Terminal › Resume Session…. A row resumes the session in a new tab in its folder, or goes to the tab
/// where it still runs.
@MainActor
final class SessionList: ObservableObject {
    static let shared = SessionList()

    @Published private(set) var registry = SessionRegistry()
    /// Sessions whose transcript is no longer on disk (deleted by the agent): they cannot resume. Checked when the popover opens.
    @Published private(set) var missing: Set<String> = []
    /// Terminal › Resume Session…: the inbox button of the window's terminal bar opens its popover. Object: the window.
    static let openRequested = Notification.Name("NibSessionListOpenRequested")

    /// Claude Code deletes transcripts this many days after their last activity (cleanupPeriodDays, default 30).
    private(set) var claudeKeepDays = 30
    private var pending: DispatchWorkItem?
    /// Tabs told to resume a session, by terminal id: a session that comes back under a new id keeps its entry.
    private var resuming: [UUID: String] = [:]

    static var fileURL: URL { Agents.supportFolder.appendingPathComponent("sessions.json") }

    private init() { load() }

    var enabled: Bool { AppSettings.shared.sessionList }

    private func load() {
        claudeKeepDays = ClaudeCode.cleanupPeriodDays
        guard let data = try? Data(contentsOf: Self.fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var loaded = try? decoder.decode(SessionRegistry.self, from: data) else { return }
        loaded.prune(keepDays: claudeKeepDays) { Self.transcriptExists($0) }
        registry = loaded
    }

    private func scheduleSave() {
        pending?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { SessionList.shared.save() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func save() {
        pending?.cancel()
        do {
            try FileManager.default.createDirectory(at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(registry).write(to: Self.fileURL, options: .atomic)
        } catch {
            NibApp.log("sessions: save failed \(error)")
        }
    }

    private static func transcriptExists(_ entry: SessionEntry) -> Bool {
        Agents.adapter(entry.agent).transcriptFile(sessionID: entry.id, reported: entry.transcript) != nil
    }

    /// Looks again which transcripts are still on disk (a few hundred stats at most; the popover is opening).
    func refreshMissing() {
        claudeKeepDays = ClaudeCode.cleanupPeriodDays
        let gone = Set(registry.entries.filter { !Self.transcriptExists($0) }.map(\.id))
        if gone != missing { missing = gone }
    }

    // MARK: Reports

    /// A hook reported on the session in a tab (before the inbox makes anything of it).
    func agentChanged(_ session: TerminalSession, from previous: AgentState?, to state: AgentState) {
        guard enabled else { return }
        if state.alive, previous?.sessionID != state.sessionID {
            // Resumed under a new id (Claude Code forks some resumed sessions): the entry, note and pin move with it.
            if let old = resuming.removeValue(forKey: session.id), old != state.sessionID { registry.replace(old, with: state.sessionID, now: state.updated) }
            let directory = TerminalStore.currentDirectory(of: session) ?? session.workingDirectory
            registry.started(state.sessionID, agent: state.kind, directory: directory, transcript: state.transcript, now: state.updated)
            if let aiTitle = session.aiTitle, aiTitle.session == state.sessionID { registry.title(state.sessionID, aiTitle.title) }
            registry.began(state.sessionID, in: &session.tabName, resuming: session.resuming?.id)
        }
        // A turn: work starting from the prompt (not from an approval, which is the same turn going on).
        let idle: Set<AgentState.Phase> = [.waiting, .finished, .failed]
        let turn = state.phase == .working && previous?.sessionID == state.sessionID && previous.map { idle.contains($0.phase) } == true
        registry.seen(state.sessionID, turn: turn, transcript: state.transcript, now: state.updated)
        scheduleSave()
    }

    /// The agent named (or renamed) a session.
    func titled(_ sessionID: String, _ title: String) {
        guard enabled, registry.entry(sessionID)?.title != title, registry.entry(sessionID) != nil else { return }
        registry.title(sessionID, title)
        scheduleSave()
    }

    /// At quit: the sessions still running, offered as "Resume all" at the next launch.
    func recordQuit(_ sessionIDs: [String]) {
        registry.lastQuit = sessionIDs.filter { registry.entry($0) != nil }
        registry.lastQuitAt = sessionIDs.isEmpty ? nil : Date()
        save()
    }

    func dismissLastQuit() {
        guard !registry.lastQuit.isEmpty else { return }
        registry.lastQuit = []
        registry.lastQuitAt = nil
        scheduleSave()
    }

    // MARK: Reading

    /// Sessions running in a tab now, by id.
    var live: Set<String> { Set(TerminalStore.shared.liveSessionIDs) }

    var shown: [SessionEntry] {
        let listed = Set(TerminalStore.shared.inbox.filter(\.state.alive).map(\.state.sessionID))
        return registry.shown(live: live, listed: listed, missing: missing)
    }

    /// Marked to follow up, oldest mark first (SessionRegistry.followUps).
    var followUps: [SessionEntry] { registry.followUps() }

    /// Marked sessions whose transcript the agent deletes within warnDays (or already did): called out on the group's title.
    var followUpsExpiring: Int {
        followUps.filter { missing.contains($0.id) || (daysLeft($0) ?? .max) <= SessionRegistry.warnDays }.count
    }

    var pendingFromLastQuit: [SessionEntry] { registry.pendingFromLastQuit(live: live, missing: missing) }

    func daysLeft(_ entry: SessionEntry) -> Int? {
        SessionRegistry.daysLeft(entry, keepDays: entry.agent == .claude ? claudeKeepDays : nil)
    }

    // MARK: Actions

    /// Go to the tab where the session runs, else open a tab in its folder and type its resume command.
    func resume(_ entry: SessionEntry, in window: NSWindow?, newWindow: Bool = false) {
        let store = TerminalStore.shared
        if let running = store.session(running: entry.id) { store.reveal(running); return }
        guard let command = Agents.adapter(entry.agent).resumeCommand(sessionID: entry.id) else { return }
        let directory = FileManager.default.fileExists(atPath: entry.directory) ? entry.directory : NSHomeDirectory()
        guard let session = store.openTab(in: newWindow ? nil : window, directory: directory) else { return }
        resuming[session.id] = entry.id
        session.view.sendText(command)
        session.view.pressReturn()
        registry.lastQuit.removeAll { $0 == entry.id }
        NibApp.log("sessions: resume \(entry.agent.rawValue) \(entry.id.prefix(8))")
    }

    /// Every session from the last quit, each in its own tab of this window.
    func resumeAll(in window: NSWindow?) {
        let pending = pendingFromLastQuit
        for entry in pending { resume(entry, in: window) }
        dismissLastQuit()
    }

    func setNote(_ entry: SessionEntry, _ note: String?) {
        if let session = TerminalStore.shared.session(running: entry.id) {
            registry.renameSession(entry.id, to: note, tab: &session.tabName)
            TerminalStore.shared.changed()
        } else {
            registry.note(entry.id, note)
        }
        scheduleSave()
    }

    /// The user renamed a tab: the session in it takes the name.
    func renameTab(_ session: TerminalSession, to name: String) {
        registry.renameTab(&session.tabName, to: name, running: enabled ? session.agentSession?.id : nil)
        scheduleSave()
    }

    /// A saved tab came back, about to resume its session.
    func restored(_ session: TerminalSession) {
        guard enabled, let id = session.resuming?.id else { return }
        registry.restored(id, in: &session.tabName)
        scheduleSave()
    }

    func pin(_ entry: SessionEntry, _ pinned: Bool) {
        registry.pin(entry.id, pinned)
        scheduleSave()
    }

    /// Marks or unmarks to follow up; returns what to edit next: the next step of a session just marked.
    func toggleMark(_ entry: SessionEntry) -> String? {
        pin(entry, !entry.pinned)
        return entry.pinned ? nil : "next:" + entry.id
    }

    func setNext(_ entry: SessionEntry, _ next: String?) {
        registry.setNext(entry.id, next)
        scheduleSave()
    }

    func remove(_ entry: SessionEntry) {
        registry.remove(entry.id)
        scheduleSave()
    }

    /// Saves the conversation as a Markdown file (the folder the session ran in is offered) and opens it in Nib: a
    /// handoff note that outlives the transcript's deletion. Claude Code only; Codex keeps no readable transcript here.
    func exportMarkdown(_ entry: SessionEntry, window: NSWindow?) {
        guard entry.agent == .claude, let file = Agents.adapter(entry.agent).transcriptFile(sessionID: entry.id, reported: entry.transcript) else { return }
        let title = entry.label
        let header = [
            String(format: String(localized: "Folder: %@"), (entry.directory as NSString).abbreviatingWithTildeInPath),
            String(format: String(localized: "Session: %@"), entry.id),
            String(format: String(localized: "Started: %@"), entry.started.formatted(date: .abbreviated, time: .shortened)),
            String(format: String(localized: "Exported: %@"), Date().formatted(date: .abbreviated, time: .shortened)),
        ]
        let you = String(localized: "You"), claude = String(localized: "Claude")
        DispatchQueue.global(qos: .userInitiated).async {
            let jsonl = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            let markdown = ClaudeTranscript.markdown(jsonl, title: title, header: header, you: you, claude: claude)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [.markdownDocument]
                    panel.nameFieldStringValue = Self.fileName(title) + ".md"
                    if FileManager.default.fileExists(atPath: entry.directory) { panel.directoryURL = URL(fileURLWithPath: entry.directory, isDirectory: true) }
                    let finish: (NSApplication.ModalResponse) -> Void = { response in
                        guard response == .OK, let url = panel.url else { return }
                        do {
                            try markdown.write(to: url, atomically: true, encoding: .utf8)
                            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in }
                        } catch {
                            NSApp.presentError(error)
                        }
                    }
                    if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
                }
            }
        }
    }

    /// A file name from a session's label: slashes and colons out, 60 characters at most.
    static func fileName(_ label: String) -> String {
        let cleaned = label.map { "/:\\".contains($0) ? "-" : $0 }
        let trimmed = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(60)).isEmpty ? "session" : String(trimmed.prefix(60))
    }

    func copyCommand(_ entry: SessionEntry) {
        guard let command = Agents.adapter(entry.agent).resumeCommand(sessionID: entry.id) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
    }
}

// MARK: - Views

/// The "Resume" part of the inbox popover: the banner after a quit, the short list or every session, and the count.
struct SessionsSection: View {
    @ObservedObject private var list = SessionList.shared
    @ObservedObject private var store = TerminalStore.shared
    let window: NSWindow?
    /// Closes the popover before a row acts (the terminal moves under it).
    let close: () -> Void
    @State private var all = false
    @State private var query = ""
    /// What is edited in place, here or in the open tabs above (InboxRow).
    @Binding var editing: String?

    var body: some View {
        let pending = list.pendingFromLastQuit
        let shown = list.shown
        let count = list.registry.usable(live: list.live, missing: list.missing).count
        VStack(alignment: .leading, spacing: 0) {
            if !pending.isEmpty { banner(pending) }
            if !list.followUps.isEmpty, !all { followUpGroup }
            HStack {
                Text("Resume").font(.system(size: 11)).foregroundStyle(.tertiary)
                Spacer()
                if count > shown.count || all {
                    Button(all ? "Show fewer" : "Show all…") { all.toggle(); query = "" }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 2)
            if all {
                TextField("Search all sessions", text: $query)
                    .textFieldStyle(.roundedBorder).font(.system(size: 12))
                    .padding(.horizontal, 12).padding(.vertical, 4)
                ForEach(list.registry.grouped(matching: query, live: list.live, missing: list.missing), id: \.folder) { group in
                    Text(verbatim: SessionRegistry.folderName(group.folder)).font(.system(size: 11)).foregroundStyle(.tertiary)
                        .padding(.horizontal, 16).padding(.top, 6)
                    ForEach(group.entries) { entry in row(entry) }
                }
            } else if shown.isEmpty {
                Text(count == 0 ? "No sessions yet. Agent sessions run in Nib’s terminals are listed here."
                                : "Nothing else to come back to. Mark a session with the flag to follow it up.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .padding(.horizontal, 16).padding(.vertical, 8)
            } else {
                ForEach(shown) { entry in row(entry) }
            }
            Text(String(format: String(localized: "%lld sessions · kept %lld days"), count, list.claudeKeepDays))
                .font(.system(size: 11)).foregroundStyle(.tertiary)
                .padding(.horizontal, 16).padding(.top, 8)
        }
        .onAppear { list.refreshMissing() }
    }

    /// Marked to follow up (12-21): above the rest and not counted in their limit, the oldest mark first. Past five rows
    /// the group scrolls on its own, so the popover keeps its height.
    @ViewBuilder private var followUpGroup: some View {
        let entries = list.followUps
        let expiring = list.followUpsExpiring
        HStack(spacing: 6) {
            Text("Follow Up").font(.system(size: 11)).foregroundStyle(.tertiary)
            Text(verbatim: "\(entries.count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary)
            Spacer()
            if expiring > 0 {
                Text(String(format: String(localized: "%lld expiring soon"), expiring))
                    .font(.system(size: 11)).foregroundStyle(.red)
                    .help("Claude Code deletes a session’s record after it has been idle for the kept period; resume it before then.")
            }
        }
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 2)
        if entries.count > Self.followUpRows {
            ScrollView { VStack(alignment: .leading, spacing: 0) { ForEach(entries) { row($0, followUp: true) } } }
                .frame(height: CGFloat(Self.followUpRows) * Self.rowHeight)
        } else {
            ForEach(entries) { row($0, followUp: true) }
        }
        Divider().padding(.horizontal, 16).padding(.top, 6)
    }

    static let followUpRows = 5
    static let rowHeight: CGFloat = 46

    private func row(_ entry: SessionEntry, followUp: Bool = false) -> some View {
        SessionRow(entry: entry, running: store.session(running: entry.id) != nil, missing: list.missing.contains(entry.id),
                   daysLeft: list.daysLeft(entry), followUp: followUp, editing: $editing, window: window, close: close)
            .id(entry.id)
    }

    private func banner(_ pending: [SessionEntry]) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(format: String(localized: "%lld sessions were running when Nib quit"), pending.count))
                    .font(.system(size: 12, weight: .medium))
                if let at = list.registry.lastQuitAt {
                    Text(verbatim: at.formatted(date: .abbreviated, time: .shortened) + " · " + Self.folders(pending))
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button("Resume all") { close(); list.resumeAll(in: window) }
                .controlSize(.small)
            Button { list.dismissLastQuit() } label: { Image(systemName: "xmark").font(.system(size: 10)) }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Dismiss")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.08)))
        .padding(.horizontal, 10).padding(.top, 10)
    }

    /// "product-rebels ×2, nib, Axis"
    private static func folders(_ entries: [SessionEntry]) -> String {
        var counts: [(String, Int)] = []
        for name in entries.map({ SessionRegistry.folderName($0.directory) }) {
            if let index = counts.firstIndex(where: { $0.0 == name }) { counts[index].1 += 1 } else { counts.append((name, 1)) }
        }
        return counts.map { $0.1 > 1 ? "\($0.0) ×\($0.1)" : $0.0 }.joined(separator: ", ")
    }
}

/// What a session's row offers wherever it is listed: among the open tabs or under Resume.
struct SessionMenu: View {
    let entry: SessionEntry
    let missing: Bool
    let window: NSWindow?
    let close: () -> Void
    @Binding var editing: String?
    /// "note:" or "tab:": the row the name is edited in.
    let renameKey: String

    var body: some View {
        let list = SessionList.shared
        Button(entry.pinned ? "Remove from Follow Up" : "Mark to Follow Up") { editing = list.toggleMark(entry) }
        if entry.pinned { Button("Edit next step…") { editing = "next:" + entry.id } }
        Button("Rename…") { editing = renameKey + entry.id }
        Button("Copy resume command") { list.copyCommand(entry) }
        if entry.agent == .claude, !missing {
            Button("Export as Markdown…") { close(); list.exportMarkdown(entry, window: window) }
        }
    }
}

/// Marked: orange flag. A click marks and opens the next-step field; on a marked session it unmarks.
struct SessionFlag: View {
    let entry: SessionEntry
    @Binding var editing: String?

    var body: some View {
        Button { editing = SessionList.shared.toggleMark(entry) } label: {
            Image(systemName: entry.pinned ? "flag.fill" : "flag").font(.system(size: 10, weight: .semibold))
                .frame(width: 22, height: 22)
                .foregroundStyle(entry.pinned ? Color.orange : Color.secondary)
        }
        .buttonStyle(.plain)
        .help(entry.pinned ? "Remove from Follow Up" : "Mark to Follow Up")
        .accessibilityLabel(Text(entry.pinned ? "Remove from Follow Up" : "Mark to Follow Up"))
    }
}

/// One session: a dot (running, ended, gone), its name and folder, and on hover the resume (or go to tab) and remove buttons.
/// A click resumes; the context menu renames, pins, copies the command, resumes in a new window or removes.
private struct SessionRow: View {
    let entry: SessionEntry
    let running: Bool
    let missing: Bool
    let daysLeft: Int?
    /// Shown in the follow-up group: the next step under the name.
    var followUp = false
    /// "note:<id>" or "next:<id>" while one of them is edited in place.
    @Binding var editing: String?
    let window: NSWindow?
    let close: () -> Void
    @State private var hovering = false
    @State private var draft = ""
    /// The note or next-step field takes the keyboard as it appears, so marking and typing are one motion.
    @FocusState private var fieldFocused: Bool
    @ObservedObject private var list = SessionList.shared

    private var isEditing: Bool { editing == "note:" + entry.id || editing == "next:" + entry.id }
    private var editingNext: Bool { editing == "next:" + entry.id }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Circle().fill(running ? Color.green : Color.primary.opacity(missing ? 0.12 : 0.22)).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                if isEditing, !editingNext {
                    TextField("", text: $draft, prompt: Text(verbatim: entry.title ?? ""))
                        .textFieldStyle(.plain).font(.system(size: 13))
                        .onSubmit { list.setNote(entry, draft); editing = nil }
                        .onExitCommand { editing = nil }
                        .focused($fieldFocused)
                        .onAppear {
                            // A beat later: set as the row appears (it just moved into the follow-up group), the focus did not take (12-21).
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { fieldFocused = true }
                        }
                } else {
                    HStack(spacing: 4) {
                        Text(verbatim: entry.label).font(.system(size: 13)).lineLimit(1)
                        if entry.pinned, !followUp { Image(systemName: "flag.fill").font(.system(size: 9)).foregroundStyle(.orange) }
                    }
                }
                if editingNext {
                    // Written as it is marked; Return with nothing typed just keeps the mark.
                    TextField("Next step (optional)", text: $draft)
                        .textFieldStyle(.plain).font(.system(size: 11))
                        .onSubmit { list.setNext(entry, draft); editing = nil }
                        .onExitCommand { editing = nil }
                        .focused($fieldFocused)
                        .onAppear {
                            // A beat later: set as the row appears (it just moved into the follow-up group), the focus did not take (12-21).
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { fieldFocused = true }
                        }
                } else if followUp, let next = entry.next {
                    Text(verbatim: next + " · " + subtitle).font(.system(size: 11)).foregroundStyle(warn || missing ? Color.red : Color.secondary).lineLimit(1)
                } else {
                    Text(verbatim: subtitle).font(.system(size: 11)).foregroundStyle(warn || (followUp && missing) ? Color.red : Color.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if hovering, !isEditing {
                if !missing {
                    iconButton(running ? "arrow.right" : "play.fill", running ? "Go to tab" : "Resume", tinted: true) { act() }
                }
                SessionFlag(entry: entry, editing: $editing)
                iconButton("xmark", "Remove from list") { list.remove(entry) }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .opacity(missing ? 0.5 : 1)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(hovering && !missing ? 0.06 : 0)))
        .contentShape(Rectangle())
        .onTapGesture { if !missing, !isEditing { act() } }
        .padding(.horizontal, 6)
        .onHover { hovering = $0 }
        .help(entry.title ?? entry.directory)
        // Set here, not by who asks: the menu and flag of an open tab's row edit in this one too.
        .onChange(of: editing, initial: true) {
            if editing == "next:" + entry.id { draft = entry.next ?? "" }
            if editing == "note:" + entry.id { draft = entry.note ?? "" }
        }
        .contextMenu {
            SessionMenu(entry: entry, missing: missing, window: window, close: close, editing: $editing, renameKey: "note:")
            if !running, !missing {
                Button("Resume in new window") { close(); list.resume(entry, in: window, newWindow: true) }
            }
            Divider()
            Button("Remove from list") { list.remove(entry) }
        }
    }

    private func act() {
        close()
        list.resume(entry, in: window)
    }

    private var warn: Bool { !running && !missing && (daysLeft ?? .max) <= SessionRegistry.warnDays }

    /// "product-rebels · running", "nib · 2 days ago", "Axis · expires in 5 d", "docs · expired".
    private var subtitle: String {
        let folder = SessionRegistry.folderName(entry.directory)
        let status: String
        if running { status = String(localized: "running") }
        else if missing { status = String(localized: "expired") }
        else if warn { status = String(format: String(localized: "expires in %lld d"), max(daysLeft ?? 0, 0)) }
        else { status = entry.seen.formatted(.relative(presentation: .named)) }
        return "\(folder) · \(status)"
    }

    private func iconButton(_ symbol: String, _ help: LocalizedStringKey, tinted: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(tinted ? Color.accentColor.opacity(0.14) : Color.clear))
                .foregroundStyle(tinted ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(Text(help))
    }
}
