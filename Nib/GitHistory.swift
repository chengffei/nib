import AppKit
import CoreServices

/// The commit history of one repository, for the sidebar's Commits view. git runs off the main thread, only while the view
/// is shown and when the repository changes (FSEvents on .git, no polling). Read-only: nothing here writes to the repository.
@MainActor
final class GitHistory: ObservableObject {
    let repo: URL
    @Published private(set) var commits: [GitLog.Commit] = []
    @Published private(set) var lanes: [GitLog.Lanes] = []
    @Published private(set) var branch = ""
    @Published private(set) var head = ""
    @Published private(set) var webURL: URL?
    @Published private(set) var loading = false
    @Published private(set) var reachedEnd = false
    @Published private(set) var details: [String: Detail] = [:]

    struct Detail: Equatable {
        var files: [GitLog.FileChange]
        var stat: String
    }

    static let page = 200
    private var signature = ""
    private var watcher: GitWatcher?
    private static var cache: [URL: GitHistory] = [:]

    /// One history per repository, shared by the windows and the peeking sidebar.
    static func of(_ repo: URL) -> GitHistory {
        if let history = cache[repo] { return history }
        let history = GitHistory(repo: repo)
        cache[repo] = history
        return history
    }

    private init(repo: URL) {
        self.repo = repo
    }

    /// Start (or keep) watching, and load the first page if nothing is loaded yet.
    func activate() {
        if watcher == nil {
            watcher = GitWatcher(folder: repo.appendingPathComponent(".git").path) { [weak self] in self?.refreshIfChanged() }
        }
        if commits.isEmpty { reload() }
    }

    func reload() {
        load(count: max(Self.page, commits.count), replacing: true)
    }

    func loadMore() {
        guard !loading, !reachedEnd else { return }
        load(count: commits.count + Self.page, replacing: true)
    }

    private func load(count: Int, replacing: Bool) {
        guard let git = Git.executable, !loading else { return }
        loading = true
        let path = repo.path
        Task.detached {
            let log = Git.run(git, ["-C", path, "log", "--all", "--topo-order", "-n\(count)", "--format=\(GitLog.format)"]) ?? ""
            let head = Git.run(git, ["-C", path, "rev-parse", "HEAD"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let branch = Git.run(git, ["-C", path, "branch", "--show-current"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let remote = Git.run(git, ["-C", path, "remote", "get-url", "origin"]) ?? ""
            let signature = Self.signature(git: git, path: path)
            let commits = GitLog.parse(log)
            let lanes = GitLog.lanes(commits)
            await MainActor.run {
                self.commits = commits
                self.lanes = lanes
                self.head = head
                self.branch = branch
                self.webURL = GitLog.webURL(remote: remote)
                self.reachedEnd = commits.count < count
                self.signature = signature
                self.loading = false
            }
        }
    }

    /// HEAD and every ref: when this changes (commit, checkout, fetch), the list reloads.
    nonisolated private static func signature(git: String, path: String) -> String {
        let head = Git.run(git, ["-C", path, "rev-parse", "HEAD"]) ?? ""
        let refs = Git.run(git, ["-C", path, "for-each-ref", "--format=%(refname)%(objectname)"]) ?? ""
        return head + refs
    }

    private func refreshIfChanged() {
        guard let git = Git.executable else { return }
        let path = repo.path
        Task.detached {
            let signature = Self.signature(git: git, path: path)
            await MainActor.run { if signature != self.signature { self.reload() } }
        }
    }

    /// Files and line counts of a commit, loaded once when it is first opened.
    func loadDetail(_ sha: String) {
        guard details[sha] == nil, let git = Git.executable else { return }
        let path = repo.path
        Task.detached {
            let names = Git.run(git, ["-C", path, "show", "--format=", "--name-status", "-M", sha]) ?? ""
            let stat = Git.run(git, ["-C", path, "show", "--format=", "--shortstat", sha])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = Detail(files: GitLog.parseNameStatus(names), stat: stat)
            await MainActor.run { self.details[sha] = detail }
        }
    }

    /// The change a commit made to one file, as a unified diff.
    func diff(_ sha: String, path file: String) async -> String {
        guard let git = Git.executable else { return "" }
        let path = repo.path
        return await Task.detached {
            Git.run(git, ["-C", path, "show", "--format=%h %s%n", "-M", sha, "--", file]) ?? ""
        }.value
    }

    /// Open a file from a commit: the working copy if it still exists (Markdown and text in Nib, others as Finder would);
    /// a file the commit deleted opens as it was before, from a read-only copy.
    func open(_ change: GitLog.FileChange, in sha: String) {
        let url = repo.appendingPathComponent(change.path)
        if FileManager.default.fileExists(atPath: url.path) {
            Self.openFile(url)
            return
        }
        guard let git = Git.executable else { return }
        let path = repo.path
        Task.detached {
            guard let text = Git.run(git, ["-C", path, "show", "\(sha)^:\(change.path)"]) else { return }
            let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Nib/git/\(sha.prefix(8))", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent(change.name)
            try? FileManager.default.removeItem(at: copy)
            try? text.write(to: copy, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: copy.path)
            await MainActor.run { Self.openFile(copy) }
        }
    }

    static func openFile(_ url: URL) {
        if ["md", "markdown", "txt"].contains(url.pathExtension.lowercased()) {
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                if let error { NSApp.presentError(error) }
            }
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Which repository

    /// The repository of the document, else the first workspace folder that is one.
    nonisolated static func repository(for document: URL?, workspace: [String]) -> URL? {
        guard let git = Git.executable else { return nil }
        if let document, let top = Git.run(git, ["-C", document.deletingLastPathComponent().path, "rev-parse", "--show-toplevel"]) {
            return URL(fileURLWithPath: top.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return repositories(in: workspace).first
    }

    /// Workspace folders that are git repositories (the folder itself or the repository it sits in).
    nonisolated static func repositories(in workspace: [String]) -> [URL] {
        guard let git = Git.executable else { return [] }
        var seen = Set<String>()
        return workspace.compactMap { folder in
            guard let top = Git.run(git, ["-C", folder, "rev-parse", "--show-toplevel"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                  seen.insert(top).inserted else { return nil }
            return URL(fileURLWithPath: top)
        }
    }
}

/// FSEvents on a repository's .git folder, coalesced for half a second; calls back on the main thread.
final class GitWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let changed: @MainActor () -> Void

    init(folder: String, changed: @escaping @MainActor () -> Void) {
        self.changed = changed
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<GitWatcher>.fromOpaque(info).takeUnretainedValue()
            DispatchQueue.main.async { MainActor.assumeIsolated { watcher.changed() } }
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, [folder] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
                                               FSEventStreamCreateFlags(kFSEventStreamCreateFlagNone)) else { return }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.global(qos: .utility))
        FSEventStreamStart(stream)
        self.stream = stream
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
