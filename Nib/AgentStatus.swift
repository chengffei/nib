import AppKit

/// Watches the reports agents write about the terminal tabs they run in (Application Support/Nib/agent, see Agents) and
/// hands each to its adapter: states to TerminalStore, usage to UsageStore. Bells and desktop notifications only say
/// "something happened"; these reports say which: needs approval, finished, working.
@MainActor
enum AgentStatus {
    static var eventsFolder: URL { Agents.reportsFolder }

    private static var source: DispatchSourceFileSystemObject?
    private static var seen: [String: Date] = [:]

    /// Watch the reports folder. Cheap: one kqueue on a folder; files are read only when the folder changes.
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
        // Usage is not: the limits and a restored tab's context still hold, so those files are read now.
        for file in files() {
            guard let report = Agents.parseReportName(file.lastPathComponent) else { continue }
            if report.usage { read(file, report) } else { seen[file.lastPathComponent] = modified(file) ?? .distantPast }
        }
    }

    /// The tab closed: its report files go too.
    static func forget(_ terminalID: UUID) {
        for file in files() where Agents.parseReportName(file.lastPathComponent)?.terminal == terminalID {
            seen[file.lastPathComponent] = nil
            try? FileManager.default.removeItem(at: file)
        }
        UsageStore.shared.forget(terminalID)
    }

    private static func files() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: eventsFolder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    }

    private static func modified(_ file: URL) -> Date? {
        try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private static func scan() {
        for file in files() {
            guard let report = Agents.parseReportName(file.lastPathComponent) else { continue }
            read(file, report)
        }
    }

    private static func read(_ file: URL, _ report: (terminal: UUID, kind: AgentKind, usage: Bool)) {
        let name = file.lastPathComponent
        guard let date = modified(file) else { return }
        if let last = seen[name], last >= date { return }
        seen[name] = date
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let adapter = Agents.adapter(report.kind)
        if report.usage {
            UsageStore.shared.update(report.terminal, report.kind, adapter.usage(from: json), at: date)
        } else if var state = adapter.state(from: json) {
            state.kind = report.kind
            TerminalStore.shared.agentChanged(report.terminal, state)
        }
    }
}

/// Usage reported by agents, kept apart from TerminalStore: it changes after every answer, and only the usage button
/// watches it. Limits belong to the account, so the latest report of each agent stands for all its tabs; the context
/// belongs to each tab.
@MainActor
final class UsageStore: ObservableObject {
    static let shared = UsageStore()
    @Published private(set) var limits: [AgentKind: AgentUsage] = [:]
    @Published private(set) var sessions: [UUID: AgentUsage] = [:]
    private var limitsDate: [AgentKind: Date] = [:]

    func update(_ terminal: UUID, _ kind: AgentKind, _ usage: AgentUsage, at date: Date) {
        if sessions[terminal] != usage { sessions[terminal] = usage }
        if !usage.limits.isEmpty, date >= limitsDate[kind, default: .distantPast] {
            limitsDate[kind] = date
            if limits[kind] != usage { limits[kind] = usage }
        }
    }

    func forget(_ terminal: UUID) { sessions[terminal] = nil }
}
