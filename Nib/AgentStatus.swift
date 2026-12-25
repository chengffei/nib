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
        AgentDetails.shared.set(terminalID, nil)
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
            if adapter.usageInTranscript, state.phase == .finished || state.phase == .waiting, let path = state.transcript {
                readUsage(fromTranscript: path, terminal: report.terminal, adapter: adapter)
            }
        }
    }

    /// For agents that record their usage in the transcript (Codex): its end, read off the main thread after a turn ends
    /// or a session starts. Only the last megabyte: the latest record is near the end, and transcripts grow long.
    private static func readUsage(fromTranscript path: String, terminal: UUID, adapter: any AgentAdapter) {
        DispatchQueue.global(qos: .utility).async {
            guard let handle = FileHandle(forReadingAtPath: path) else { return }
            defer { try? handle.close() }
            let size = (try? handle.seekToEnd()) ?? 0
            try? handle.seek(toOffset: size > 1_048_576 ? size - 1_048_576 : 0)
            guard let data = try? handle.readToEnd(), let usage = adapter.usage(fromTranscript: data) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { UsageStore.shared.update(terminal, adapter.kind, usage, at: Date()) }
            }
        }
    }
}

/// What each tab's agent is doing or last said (AgentState.detail), kept apart from TerminalStore: it changes after every
/// tool call, and only the inbox, while open, watches it.
@MainActor
final class AgentDetails: ObservableObject {
    static let shared = AgentDetails()
    @Published private(set) var lines: [UUID: String] = [:]

    func set(_ terminal: UUID, _ line: String?) {
        if lines[terminal] != line { lines[terminal] = line }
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

    /// Agents whose limits are being asked for now (the refresh button turns).
    @Published private(set) var refreshing: Set<AgentKind> = []
    /// The last refresh of an agent failed (not signed in, the command not found, no answer within 30 s).
    @Published private(set) var refreshFailed: Set<AgentKind> = []

    /// Asks the agent for its limits now, through its own command in the user's login shell (so PATH is the one their
    /// terminal has), instead of waiting for the next answer's status line: use elsewhere (the web, another Mac) shows.
    func refresh(_ kind: AgentKind) {
        let adapter = Agents.adapter(kind)
        guard let command = adapter.usageCommand, !refreshing.contains(kind) else { return }
        refreshing.insert(kind)
        refreshFailed.remove(kind)
        DispatchQueue.global(qos: .userInitiated).async {
            let output = Self.run(command)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let limits = output.map { adapter.limits(fromUsageOutput: $0, now: Date()) } ?? []
                    self.refreshing.remove(kind)
                    guard !limits.isEmpty else {
                        self.refreshFailed.insert(kind)
                        NibApp.log("usage refresh failed")
                        return
                    }
                    var usage = self.limits[kind] ?? AgentUsage()
                    usage.limits = limits
                    self.limitsDate[kind] = Date()
                    if self.limits[kind] != usage { self.limits[kind] = usage }
                }
            }
        }
    }

    /// Runs a command in the user's login shell, from the home folder, and returns what it printed; nil after 30 s.
    nonisolated private static func run(_ command: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
        process.arguments = ["-l", "-c", command]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        var environment = ProcessInfo.processInfo.environment
        for key in ["NIB_TERMINAL_ID", "CLAUDE_CODE_SSE_PORT"] { environment[key] = nil }
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return nil }
        // Read while it runs (a full pipe would stall it); a child still holding the pipe cannot keep us waiting past the timeout.
        final class Box: @unchecked Sendable { var data = Data() }
        let box = Box()
        let read = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async { box.data = pipe.fileHandleForReading.readDataToEndOfFile(); read.signal() }
        if finished.wait(timeout: .now() + 30) == .timedOut {
            process.terminate()
            return nil
        }
        guard read.wait(timeout: .now() + 2) == .success else { return nil }
        return String(decoding: box.data, as: UTF8.self)
    }
}
