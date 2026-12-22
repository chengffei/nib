import AppKit

/// Terminal tabs survive a restart: names, folders, and the Claude Code session each tab was running, which is resumed
/// (`claude --resume <id>`). Saved to Application Support/Nib/terminals.json a moment after any change and at quit.
/// The programs themselves cannot outlive Nib; only what is needed to start them again is kept.
@MainActor
enum TerminalRestore {
    struct Tab: Codable {
        var id: UUID
        var name: String?
        /// The session the name belongs to (TabName); absent in files from before 12-22.
        var nameSession: String?
        var directory: String
        /// The agent session id, when a session was alive in the tab (reported by its adapter, see Agents). The key keeps
        /// its first name so files saved by earlier versions still restore.
        var claudeSession: String?
        /// Which agent ran it; absent in files from before other agents (then Claude Code).
        var agent: AgentKind?
    }

    struct Owner: Codable {
        var open: Bool
        var selected: Int
        var tabs: [Tab]
    }

    private struct File: Codable {
        var version = 1
        var owners: [Owner]
    }

    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Nib", isDirectory: true).appendingPathComponent("terminals.json")
    }

    private static var pending: DispatchWorkItem?
    /// Nothing is saved before the saved tabs were brought back: an empty store would overwrite them.
    private static var restored = false

    static func scheduleSave() {
        guard restored, !TerminalStore.shared.quitting else { return }
        pending?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { save() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// At quit, before the shells end, so the folders and sessions are the live ones.
    static func save() {
        guard restored, !TerminalStore.shared.quitting else { return }
        pending?.cancel()
        let file = File(owners: TerminalStore.shared.snapshot())
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(file)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            NibApp.log("terminal restore: save failed \(error)")
        }
    }

    /// At launch, once the document windows the system restores are up: the tabs go into the frontmost document window,
    /// or into a terminal window if no document opened.
    static func restoreAtLaunch() {
        // A debug instance driving the terminal must not resume (or overwrite) the tabs of the Nib in use.
        // (12-09: one without NIB_ACTION resumed the very Claude Code session that was testing it.) Never in a debug launch.
        if NibApp.debug { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            MainActor.assumeIsolated {
                defer { restored = true }
                guard AppSettings.shared.restoreTerminals, let data = try? Data(contentsOf: fileURL),
                      let file = try? JSONDecoder().decode(File.self, from: data), !file.owners.isEmpty else { return }
                let documentWindow = NSApp.orderedWindows.first { NSDocumentController.shared.document(for: $0) != nil }
                TerminalStore.shared.restore(file.owners, into: documentWindow)
                // The sessions came back with their tabs: nothing left to offer as "Resume all" (SessionList).
                SessionList.shared.dismissLastQuit()
                NibApp.log("terminal restore: \(file.owners.map(\.tabs.count)) tabs")
            }
        }
    }
}
