import AppKit
import Combine
import CoreServices
import Foundation

/// Change marks in the sidebar for workspace folders inside a git repository, as in VS Code: a letter and a tinted name,
/// M modified (orange), U new (green), D deleted (red, listed as a struck-through row where the file was); a folder holding
/// changes gets a dot in the colour of its most important change and a tooltip counting them (12-09: dots alone did not say which). Read-only: runs `git status --no-optional-locks` so it never takes the index lock
/// a commit in the terminal might need at the same moment.
///
/// When it runs: only while the sidebar is shown and the workspace has folders. An FSEvents stream per repository
/// reports file changes and commits made elsewhere (terminal, other editors); events are collected for 0.3 s, then
/// one `git status` (20 to 50 ms on a 5000-file repository) runs in the background. No polling.
@MainActor
final class GitStatus: ObservableObject {
    static let shared = GitStatus()

    enum Change: Int, Comparable {
        // Order of importance, for a folder's dot.
        case added, deleted, modified
        static func < (a: Change, b: Change) -> Bool { a.rawValue < b.rawValue }
    }

    /// Changes below a folder, counted.
    struct Summary: Equatable {
        var modified = 0, added = 0, deleted = 0
        var top: Change { modified > 0 ? .modified : deleted > 0 ? .deleted : .added }
        mutating func add(_ change: Change) {
            switch change {
            case .modified: modified += 1
            case .added: added += 1
            case .deleted: deleted += 1
            }
        }
    }

    /// Absolute path → change, for files.
    @Published private(set) var files: [String: Change] = [:]
    /// Absolute paths of folders that contain a change somewhere below, with the changes counted.
    @Published private(set) var folders: [String: Summary] = [:]
    /// Existing folder → names of deleted files (or of folders gone with them) that were directly inside it.
    @Published private(set) var ghosts: [String: [(name: String, isFolder: Bool)]] = [:]

    /// Workspace folder → its repository root (nil: not in a repository). Looked up once per folder.
    private var repositories: [String: String?] = [:]
    private var streams: [String: FSEventStreamRef] = [:]
    private var pending: DispatchWorkItem?
    private var generation = 0
    private var bag: Set<AnyCancellable> = []

    private init() {
        let settings = AppSettings.shared
        settings.$showSidebar.combineLatest(settings.$workspaceFolders)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] show, folders in
                MainActor.assumeIsolated { self?.configure(show: show, folders: folders) }
            }
            .store(in: &bag)
    }

    func change(of url: URL) -> Change? { files[url.standardizedFileURL.path] }
    func summary(of folder: URL) -> Summary? { folders[folder.standardizedFileURL.path] }
    func ghosts(in folder: URL) -> [(name: String, isFolder: Bool)] { ghosts[folder.standardizedFileURL.path] ?? [] }

    /// Called when Nib becomes active or saves: catches anything the event stream could not (e.g. a repository created later).
    func refresh() { schedule(delay: 0) }

    private func configure(show: Bool, folders: [String]) {
        guard show, !folders.isEmpty, Git.executable != nil else {
            stopAll()
            files = [:]
            self.folders = [:]
            ghosts = [:]
            return
        }
        let wanted = Set(folders)
        repositories = repositories.filter { wanted.contains($0.key) }
        schedule(delay: 0)
    }

    private func stopAll() {
        for stream in streams.values {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        streams = [:]
        pending?.cancel()
    }

    private func schedule(delay: Double) {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.run() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func run() {
        let settings = AppSettings.shared
        guard settings.showSidebar, !settings.workspaceFolders.isEmpty else { return }
        // Nib stays running with no windows; nobody sees the dots then. Refreshed again when a document opens.
        guard !NSDocumentController.shared.documents.isEmpty else { return }
        generation += 1
        let current = generation
        let folders = settings.workspaceFolders
        let known = repositories
        Task.detached(priority: .utility) {
            var lookup = known
            for folder in folders where lookup[folder] == nil {
                lookup[folder] = .some(Git.repositoryRoot(of: folder))
            }
            let roots = Set(lookup.values.compactMap { $0 })
            var files: [String: Change] = [:]
            for root in roots { files.merge(Git.status(of: root)) { a, _ in a } }
            // Git reports real paths; a workspace folder reached through a symlink lists its files under the link path.
            for folder in folders {
                let real = URL(fileURLWithPath: folder).resolvingSymlinksInPath().path
                guard real != folder else { continue }
                for (path, change) in files where path.hasPrefix(real + "/") {
                    files[folder + path.dropFirst(real.count)] = change
                }
            }
            var parents: [String: Summary] = [:]
            let tops = roots.union(folders)
            for (path, change) in files {
                var folder = (path as NSString).deletingLastPathComponent
                while let root = tops.first(where: { folder == $0 || folder.hasPrefix($0 + "/") }), folder.count >= root.count {
                    parents[folder, default: Summary()].add(change)
                    if folder == root { break }
                    folder = (folder as NSString).deletingLastPathComponent
                }
            }
            // A deleted file shows in the nearest folder that still exists: as itself, or as the folder that went with it.
            var ghostSets: [String: [String: Bool]] = [:]
            let fm = FileManager.default
            for (path, change) in files where change == .deleted {
                var child = path
                var parent = (path as NSString).deletingLastPathComponent
                while !fm.fileExists(atPath: parent), parent.count > 1 {
                    child = parent
                    parent = (parent as NSString).deletingLastPathComponent
                }
                ghostSets[parent, default: [:]][(child as NSString).lastPathComponent] = child != path
            }
            let ghosts = ghostSets.mapValues { names in
                names.map { (name: $0.key, isFolder: $0.value) }.sorted { a, b in
                    a.isFolder != b.isFolder ? a.isFolder : a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
            }
            await MainActor.run {
                guard current == self.generation else { return }
                self.repositories = lookup
                self.watch(roots)
                if self.files != files { self.files = files }
                if self.folders != parents { self.folders = parents }
                if !Self.same(self.ghosts, ghosts) { self.ghosts = ghosts }
            }
        }
    }

    private static func same(_ a: [String: [(name: String, isFolder: Bool)]], _ b: [String: [(name: String, isFolder: Bool)]]) -> Bool {
        a.count == b.count && a.allSatisfy { key, list in
            guard let other = b[key], other.count == list.count else { return false }
            return zip(list, other).allSatisfy { $0.name == $1.name && $0.isFolder == $1.isFolder }
        }
    }

    // MARK: Watching

    private func watch(_ roots: Set<String>) {
        for (root, stream) in streams where !roots.contains(root) {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            streams[root] = nil
        }
        for root in roots where streams[root] == nil {
            var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                               retain: nil, release: nil, copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
                guard let info else { return }
                let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
                let status = Unmanaged<GitStatus>.fromOpaque(info).takeUnretainedValue()
                MainActor.assumeIsolated { status.events(Array(list.prefix(count))) }
            }
            guard let stream = FSEventStreamCreate(nil, callback, &context, [root] as CFArray,
                                                   FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3,
                                                   UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer))
            else { continue }
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
            streams[root] = stream
        }
    }

    /// Changes inside .git matter only for the index, HEAD and refs (commit, checkout, reset); objects and logs are noise.
    private func events(_ paths: [String]) {
        let relevant = paths.contains { path in
            guard let range = path.range(of: "/.git") else { return true }
            let inside = path[range.upperBound...]
            return inside.isEmpty || inside == "/" || inside.hasPrefix("/refs")
        }
        guard relevant else { return }
        schedule(delay: 0.3)
        // The sidebar re-reads the folders that changed, so files created elsewhere appear without switching apps. Only those:
        // every window's sidebar re-listed every folder it had shown on each batch of events, on the main thread (12-11).
        let folders = Set(paths.filter { !$0.contains("/.git/") && !$0.hasSuffix("/.git") }.map(FileTree.key))
        if !folders.isEmpty { NotificationCenter.default.post(name: .nibFilesChanged, object: nil, userInfo: ["folders": folders]) }
    }
}

extension Notification.Name {
    static let nibFilesChanged = Notification.Name("NibFilesChanged")
}

/// Runs git without ever triggering the "install command line developer tools" prompt on Macs that lack them.
enum Git {
    static let executable: String? = {
        let fm = FileManager.default
        for path in ["/opt/homebrew/bin/git", "/usr/local/bin/git"] where fm.isExecutableFile(atPath: path) { return path }
        // /usr/bin/git is a shim: without Xcode or the command line tools it pops an install dialog. Check first.
        guard let developer = run("/usr/bin/xcode-select", ["-p"]), !developer.isEmpty,
              fm.fileExists(atPath: developer.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return "/usr/bin/git"
    }()

    static func repositoryRoot(of folder: String) -> String? {
        guard let git = executable, let out = run(git, ["-C", folder, "rev-parse", "--show-toplevel"]) else { return nil }
        let root = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return root.isEmpty ? nil : URL(fileURLWithPath: root).standardizedFileURL.path
    }

    static func status(of root: String) -> [String: GitStatus.Change] {
        guard let git = executable,
              let out = run(git, ["--no-optional-locks", "-C", root, "status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all"])
        else { return [:] }
        var result: [String: GitStatus.Change] = [:]
        for record in out.split(separator: "\0") where record.count > 3 {
            let x = record[record.startIndex]
            let y = record[record.index(after: record.startIndex)]
            let path = root + "/" + record.dropFirst(3)
            if x == "D" || y == "D" {
                // Deleted, unless it is back on disk (deleted from the index, still in the folder: untracked again).
                result[path] = FileManager.default.fileExists(atPath: path) ? .added : .deleted
            } else {
                result[path] = (x == "?" || x == "A") ? .added : .modified
            }
        }
        return result
    }

    /// Output on success, nil on failure or after 2 seconds (a huge repository is skipped rather than waited on).
    static func run(_ tool: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: timer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timer.cancel()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
