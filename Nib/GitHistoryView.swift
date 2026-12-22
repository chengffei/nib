import SwiftUI

/// The sidebar's Commits view: the history of the document's repository as a graph, newest first. Click a commit to see
/// its files and details in place; click a file to open it, Diff to see what the commit changed in it. Read-only.
/// Brought over from the git-graph page Felix used in Otty (12-09), as native views.
struct GitHistoryView: View {
    let documentURL: URL?
    @ObservedObject private var settings = AppSettings.shared
    @State private var repositories: [URL] = []
    @State private var chosen: URL?
    @State private var documentRepo: URL?
    /// Git has been asked at least once: before that, "no repository" is not known.
    @State private var located = false
    /// The history on screen. A repository's or a document's list not loaded yet leaves the one before it in place until it
    /// is: the first look at each document's commits blanked the view (12-22).
    @State private var shown: GitHistory?

    /// What git answered last, for a view made anew (the sidebar shown again or sliding out, another window): it starts
    /// from this and git's own answer follows. Starting empty blanked the commits for about 100 ms each time (12-22).
    private struct Located {
        var workspace: [String] = []
        var repositories: [URL] = []
        var latest: URL?
        /// By the document's folder; an empty path stands for no saved document.
        var byFolder: [String: URL] = [:]
    }
    private static var last: Located?
    private static func folder(of document: URL?) -> String { document?.deletingLastPathComponent().path ?? "" }

    init(documentURL: URL?) {
        self.documentURL = documentURL
        guard let last = Self.last, last.workspace == AppSettings.shared.workspaceFolders else { return }
        _repositories = State(initialValue: last.repositories)
        _documentRepo = State(initialValue: last.byFolder[Self.folder(of: documentURL)] ?? last.latest)
        _located = State(initialValue: true)
    }
    /// The header's document button: only the commits that touched the document shown (12-21). Shared by all windows.
    @AppStorage("commitsOfDocument") private var ofDocument = false

    private var repo: URL? { chosen ?? documentRepo ?? repositories.first }

    /// The document's path inside the shown repository; nil when it is not in it (or not saved).
    private var documentPath: String? {
        guard let repo, let documentURL else { return nil }
        let root = repo.resolvingSymlinksInPath().path + "/"
        let file = documentURL.resolvingSymlinksInPath().path
        return file.hasPrefix(root) ? String(file.dropFirst(root.count)) : nil
    }

    var body: some View {
        Group {
            if let repo {
                let wanted = GitHistory.of(repo, file: ofDocument ? documentPath : nil)
                let history = wanted.loaded ? wanted : shown ?? wanted
                GitHistoryList(history: history, repositories: repositories,
                               documentPath: documentPath, ofDocument: $ofDocument) { chosen = $0 }
                    .id(ObjectIdentifier(history))
                    .task(id: ObjectIdentifier(wanted)) {
                        wanted.activate()
                        for await loaded in wanted.$loaded.values where loaded { break }
                        if !Task.isCancelled { shown = wanted }
                    }
            } else if !located {
                Color.clear
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath").font(.system(size: 22, weight: .light)).foregroundStyle(.tertiary)
                    Text("No git repository in the workspace").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: documentURL) { await locate() }
        .task(id: settings.workspaceFolders) { await locate() }
    }

    private func locate() async {
        let document = documentURL, workspace = settings.workspaceFolders
        let (found, all) = await Task.detached {
            (GitHistory.repository(for: document, workspace: workspace), GitHistory.repositories(in: workspace))
        }.value
        // Switched to another document meanwhile: its own look-up answers.
        guard !Task.isCancelled else { return }
        var last = Self.last ?? Located()
        if last.workspace != workspace { last = Located(workspace: workspace) }
        last.repositories = all
        last.latest = found
        last.byFolder[Self.folder(of: document)] = found
        Self.last = last
        documentRepo = found
        repositories = all
        located = true
        // A repository picked by hand gives way when the document moves to another repository.
        if let chosen, chosen != found, documentURL != nil { self.chosen = nil }
    }
}

private struct GitHistoryList: View {
    @ObservedObject var history: GitHistory
    let repositories: [URL]
    let documentPath: String?
    @Binding var ofDocument: Bool
    let choose: (URL) -> Void
    @State private var open: String?
    @ObservedObject private var status = GitStatus.shared
    @AppStorage("uncommittedExpanded") private var uncommittedExpanded = true

    /// What is not committed yet in this repository, from the sidebar's own git status (no extra git run): modified first,
    /// then new, then deleted, each by path.
    private var uncommitted: [GitLog.FileChange] {
        let root = history.repo.resolvingSymlinksInPath().path + "/"
        let order: [GitStatus.Change: Int] = [.modified: 0, .added: 1, .deleted: 2]
        return status.files.compactMap { path, change -> (GitStatus.Change, GitLog.FileChange)? in
            let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            guard real.hasPrefix(root) else { return nil }
            let relative = String(real.dropFirst(root.count))
            if let file = history.file, relative != file { return nil }
            let letter = change == .modified ? "M" : change == .added ? "A" : "D"
            return (change, GitLog.FileChange(status: letter, path: relative, from: nil))
        }
        .reduce(into: [String: (GitStatus.Change, GitLog.FileChange)]()) { $0[$1.1.path] = $1 }.values
        .sorted { (order[$0.0] ?? 3, $0.1.path) < (order[$1.0] ?? 3, $1.1.path) }
        .map(\.1)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let changes = uncommitted
                    if !changes.isEmpty { uncommittedSection(changes) }
                    ForEach(Array(history.commits.enumerated()), id: \.element.id) { index, commit in
                        CommitRow(commit: commit, lanes: index < history.lanes.count ? history.lanes[index] : nil,
                                  isHead: commit.sha == history.head, isOpen: open == commit.sha) {
                            open = open == commit.sha ? nil : commit.sha
                            if open != nil { history.loadDetail(commit.sha) }
                        }
                        if open == commit.sha {
                            CommitDetailView(history: history, commit: commit,
                                             lanes: index < history.lanes.count ? history.lanes[index] : nil)
                        }
                        if index == history.commits.count - 1, !history.reachedEnd {
                            Color.clear.frame(height: 1).onAppear { history.loadMore() }
                        }
                    }
                }
                .padding(.bottom, 8)
            }
            .floatingScrollbar()
        }
        .onAppear { history.activate() }
    }

    private var header: some View {
        HStack(spacing: 4) {
            Menu {
                ForEach(repositories, id: \.self) { repo in
                    Button(repo.lastPathComponent) { choose(repo) }
                }
            } label: {
                Text(verbatim: history.repo.lastPathComponent).fontWeight(.semibold).lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(repositories.count < 2)
            if !history.branch.isEmpty {
                Text(verbatim: "· \(history.branch)").foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            // Only the shown document's commits; greyed out when the document is not in this repository.
            Button { ofDocument.toggle() } label: {
                Image(systemName: ofDocument && documentPath != nil ? "doc.text.fill" : "doc.text")
                    .foregroundStyle(ofDocument && documentPath != nil ? Color.accentColor : Color.secondary)
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(documentPath == nil)
            .help(ofDocument ? "Showing this document’s commits; click for all" : "Only this document’s commits")
            .accessibilityLabel(Text("Only this document’s commits"))
            if history.loading { ProgressView().controlSize(.mini) }
            Button { history.reload() } label: {
                Image(systemName: "arrow.clockwise").frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Refresh")
            .accessibilityLabel(Text("Refresh"))
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .frame(height: 28)
    }
}

extension GitHistoryList {
    /// Uncommitted changes, above the commits (12-21): what an agent just changed and nobody committed yet. Click a file
    /// to open it, Diff to see what changed against the last commit.
    @ViewBuilder func uncommittedSection(_ changes: [GitLog.FileChange]) -> some View {
        Button { withAnimation(.easeOut(duration: 0.15)) { uncommittedExpanded.toggle() } } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(uncommittedExpanded ? 90 : 0))
                Text("Uncommitted Changes").font(.system(size: 11, weight: .semibold))
                Text(verbatim: "\(changes.count)").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        if uncommittedExpanded {
            ForEach(changes) { change in
                FileChangeRow(history: history, change: change, sha: GitHistory.worktree)
                    .padding(.leading, 18).padding(.trailing, 6)
            }
        }
        Divider().padding(.horizontal, 12).padding(.vertical, 4)
    }
}

/// Lane colours: the system's own, so they follow light and dark.
private let laneColors: [Color] = [.accentColor, .purple, .orange, .green, .pink, .teal]

private struct CommitRow: View {
    let commit: GitLog.Commit
    let lanes: GitLog.Lanes?
    let isHead: Bool
    let isOpen: Bool
    let toggle: () -> Void
    @State private var hovering = false
    /// The hover card: the full message, shown after the pointer rests on the row (12-10). The system tooltip it replaces
    /// came late, or not at all inside the list, and cut long messages.
    @State private var card = false
    @State private var pendingCard: DispatchWorkItem?

    nonisolated static let laneWidth: CGFloat = 12
    /// Two lines: the subject, then who, when and the labels (12-11: one dense line of subjects was hard to scan).
    static let height: CGFloat = 40
    /// Where the graph starts in the list: the row's outer and inner leading padding.
    static let graphInset: CGFloat = 10

    /// A plain button, not a tap gesture: VoiceOver and other accessibility clients can open it too.
    var body: some View {
        Button(action: toggle) { row }
            .buttonStyle(.plain)
            .padding(.horizontal, 4)
            .onHover(perform: hover)
            .popover(isPresented: $card, arrowEdge: AppSettings.shared.sidebarSide == .left ? .trailing : .leading) {
                CommitCard(commit: commit)
            }
            .onChange(of: isOpen) { if isOpen { pendingCard?.cancel(); card = false } }
            .accessibilityAddTraits(isOpen ? [.isSelected] : [])
    }

    /// Rest 0.8 s on a row to see its card (12-12: at 0.45 s, moving down the list popped one card after another);
    /// leaving the row, or opening it, puts the card away.
    private func hover(_ inside: Bool) {
        hovering = inside
        pendingCard?.cancel()
        pendingCard = nil
        guard inside, !isOpen else { card = false; return }
        let work = DispatchWorkItem { card = true }
        pendingCard = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    private var row: some View {
        HStack(spacing: 4) {
            if let lanes {
                LaneGraph(lanes: lanes, sha: commit.sha, isHead: isHead)
                    .frame(width: CGFloat(lanes.width) * Self.laneWidth + 6, height: Self.height)
            }
            VStack(alignment: .leading, spacing: 2) {
                // The subject has the first line to itself; the labels moved below it, where they no longer push it out (12-11).
                Text(verbatim: commit.subject)
                    .font(.system(size: 12, weight: isHead ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 4) {
                    // The author gives way before the time (12-12).
                    HStack(spacing: 0) {
                        Text(verbatim: commit.author).lineLimit(1).truncationMode(.tail)
                        Text(verbatim: " · \(GitLog.when(commit.time))").lineLimit(1).fixedSize()
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    // Labels keep their size and the author line gives way: squeezed, a label shrank to an unreadable dot (12-09).
                    // At most two in the row; the rest are in the commit's details.
                    ForEach(Array(GitLog.rowLabels(commit.refs).prefix(2).enumerated()), id: \.offset) { _, ref in
                        RefPill(ref: ref).fixedSize().layoutPriority(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .frame(height: Self.height)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(isOpen ? Color.accentColor.opacity(0.14) : Color.primary.opacity(hovering ? 0.07 : 0)))
        .contentShape(Rectangle())
    }

}

/// The commit's message in full (trailers left out), then who and when, the short hash and every label.
private struct CommitCard: View {
    let commit: GitLog.Commit

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: commit.subject)
                .font(.system(size: 13, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            let body = commit.bodyWithoutTrailers
            if !body.isEmpty {
                Text(verbatim: body)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(20)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(spacing: 6) {
                Text(verbatim: commit.author).fontWeight(.medium)
                Text(verbatim: commit.time.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(verbatim: commit.short).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
            }
            .font(.system(size: 11))
            let labels = GitLog.labels(commit.refs)
            if !labels.isEmpty {
                HStack(spacing: 4) {
                    ForEach(Array(labels.enumerated()), id: \.offset) { _, ref in RefPill(ref: ref).fixedSize() }
                }
            }
        }
        .padding(14)
        .frame(width: 340, alignment: .leading)
    }
}

/// One row of the commit graph: lanes from above curve into the dot when they wait for this commit, lanes below leave it
/// for its parents. A hollow dot marks HEAD.
private struct LaneGraph: View {
    let lanes: GitLog.Lanes
    let sha: String
    let isHead: Bool

    var body: some View {
        Canvas { context, size in
            let mid = size.height / 2
            func x(_ lane: Int) -> CGFloat { CGFloat(lane) * CommitRow.laneWidth + 8 }
            for (lane, waiting) in lanes.before.enumerated() where waiting != nil {
                let to = waiting == sha ? x(lanes.column) : x(lane)
                var path = Path()
                path.move(to: CGPoint(x: x(lane), y: 0))
                path.addCurve(to: CGPoint(x: to, y: mid), control1: CGPoint(x: x(lane), y: mid), control2: CGPoint(x: to, y: 0))
                context.stroke(path, with: .color(laneColors[lane % laneColors.count]), lineWidth: 1.5)
            }
            for (lane, waiting) in lanes.after.enumerated() where waiting != nil {
                let from = lanes.merges.contains(lane) || lane == lanes.column ? x(lanes.column) : x(lane)
                var path = Path()
                path.move(to: CGPoint(x: from, y: mid))
                path.addCurve(to: CGPoint(x: x(lane), y: size.height), control1: CGPoint(x: from, y: size.height), control2: CGPoint(x: x(lane), y: mid))
                context.stroke(path, with: .color(laneColors[lane % laneColors.count]), lineWidth: 1.5)
            }
            let color = laneColors[lanes.column % laneColors.count]
            let center = CGPoint(x: x(lanes.column), y: mid)
            if isHead {
                let ring = Path(ellipseIn: CGRect(x: center.x - 4.5, y: center.y - 4.5, width: 9, height: 9))
                context.fill(ring, with: .color(AppSettings.shared.backgroundColor))
                context.stroke(ring, with: .color(color), lineWidth: 2)
            } else {
                context.fill(Path(ellipseIn: CGRect(x: center.x - 3.5, y: center.y - 3.5, width: 7, height: 7)), with: .color(color))
            }
        }
        .accessibilityHidden(true)
    }
}

private struct RefPill: View {
    let ref: GitLog.Ref
    var body: some View {
        // Outlined and small (12-11): filled pills outweighed the subject they label.
        Text(verbatim: ref.name)
            .font(.system(size: 10, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, 5)
            .frame(height: 14)
            .foregroundStyle(color)
            .overlay(Capsule().strokeBorder(color.opacity(0.6), lineWidth: 1))
            .help(ref.name)
    }

    private var color: Color {
        switch ref.kind {
        case .local: .accentColor
        case .remote: .purple
        case .tag: .gray
        }
    }
}

private struct CommitDetailView: View {
    @ObservedObject var history: GitHistory
    let commit: GitLog.Commit
    let lanes: GitLog.Lanes?
    @State private var copied = false

    private var indent: CGFloat { CGFloat(lanes?.width ?? 1) * CommitRow.laneWidth + CommitRow.graphInset + 10 }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let detail = history.details[commit.sha] {
                HStack(spacing: 6) {
                    Text("Changed Files").font(.system(size: 11, weight: .semibold))
                    Text(verbatim: "\(detail.files.count)").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .padding(.top, 4)
                ForEach(detail.files) { change in
                    FileChangeRow(history: history, change: change, sha: commit.sha)
                }
                if detail.files.isEmpty { Text("No file changes").font(.system(size: 11)).foregroundStyle(.secondary) }
                Text("Commit Details").font(.system(size: 11, weight: .semibold)).padding(.top, 8)
                info(detail)
            } else {
                ProgressView().controlSize(.small).padding(.vertical, 6)
            }
        }
        .padding(.leading, indent)
        .padding(.trailing, 10)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        // The lanes leaving this commit run on beside its details, so the graph does not break where they open (12-11).
        .background(alignment: .leading) {
            if let lanes { PassingLanes(lanes: lanes.after).padding(.leading, CommitRow.graphInset) }
        }
    }

    private func info(_ detail: GitHistory.Detail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(verbatim: commit.author).fontWeight(.semibold)
                Text(verbatim: "· \(GitLog.when(commit.time))").foregroundStyle(.secondary)
            }
            .help(commit.time.formatted(date: .complete, time: .standard))
            // Trailers such as Co-Authored-By are left out, as in the hover card (12-11).
            let body = commit.bodyWithoutTrailers
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: commit.subject).fontWeight(.medium)
                if !body.isEmpty { Text(verbatim: body).foregroundStyle(.secondary) }
            }
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            if let stat = GitLog.shortStat(detail.stat) {
                // "1 file changed, 189 insertions(+)" wrapped over two lines in the sidebar; numbers fit on one (12-11).
                HStack(spacing: 8) {
                    Label { Text(verbatim: "\(stat.files)") } icon: { Image(systemName: "doc") }
                        .foregroundStyle(.secondary)
                    if stat.insertions > 0 { Text(verbatim: "+\(stat.insertions)").foregroundStyle(.green) }
                    if stat.deletions > 0 { Text(verbatim: "−\(stat.deletions)").foregroundStyle(.red) }
                }
                .monospacedDigit()
                .help(detail.stat)
            } else if !detail.stat.isEmpty {
                Text(verbatim: detail.stat).foregroundStyle(.secondary)
            }
            let labels = GitLog.labels(commit.refs)
            if !labels.isEmpty {
                HStack(spacing: 4) { ForEach(Array(labels.enumerated()), id: \.offset) { _, ref in RefPill(ref: ref) } }
            }
            HStack(spacing: 12) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(commit.sha, forType: .string)
                    copied = true
                } label: {
                    Label(copied ? String(localized: "Copied") : commit.short, systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .help("Copy the full SHA")
                if let web = history.webURL {
                    // An icon: the words wrapped over two lines in the sidebar (12-11).
                    Link(destination: web.appendingPathComponent("commit").appendingPathComponent(commit.sha)) {
                        Image(systemName: "arrow.up.right.square")
                    }
                    .help("Open on GitHub")
                    .accessibilityLabel(Text("Open on GitHub"))
                }
            }
            .buttonStyle(.link)
        }
        .font(.system(size: 11.5))
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.04)))
    }
}

/// Straight lanes down the side of an open commit's details, where the graph would otherwise stop.
private struct PassingLanes: View {
    let lanes: [String?]
    var body: some View {
        Canvas { context, size in
            for (lane, waiting) in lanes.enumerated() where waiting != nil {
                let x = CGFloat(lane) * CommitRow.laneWidth + 8
                var path = Path()
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(path, with: .color(laneColors[lane % laneColors.count]), lineWidth: 1.5)
            }
        }
        .frame(width: CGFloat(max(lanes.count, 1)) * CommitRow.laneWidth + 6)
        .accessibilityHidden(true)
    }
}

private struct FileChangeRow: View {
    @ObservedObject var history: GitHistory
    let change: GitLog.FileChange
    let sha: String
    @State private var hovering = false
    @State private var showingDiff = false

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: String(change.name.split(separator: ".").last ?? "").prefix(4).uppercased())
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 13)
                .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.primary.opacity(0.15)))
            // The folder shows whole or not at all, and a long name is cut in the middle (12-21: squeezed, the folder and
            // the status letter shrank to slivers at the edge).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Text(verbatim: change.name).font(.system(size: 12)).lineLimit(1).fixedSize()
                    Text(verbatim: change.folder).font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1).fixedSize()
                }
                Text(verbatim: change.name).font(.system(size: 12)).lineLimit(1).fixedSize()
                Text(verbatim: change.name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Button("Diff") { showingDiff = true }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                    .opacity(hovering ? 1 : 0)
                    .popover(isPresented: $showingDiff, arrowEdge: .trailing) { DiffPanel(history: history, sha: sha, path: change.path) }
                Text(verbatim: change.status)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(statusColor)
                    .help(statusHelp)
            }
            .fixedSize()
        }
        .frame(height: 24)
        .padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(hovering ? 0.07 : 0)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { history.open(change, in: sha) }
        .accessibilityAction { history.open(change, in: sha) }
        .help(change.from.map { "\($0) → \(change.path)" } ?? change.path)
    }

    private var statusColor: Color {
        switch change.status {
        case "A": .green
        case "D": .red
        case "R", "C": .blue
        default: .orange
        }
    }

    private var statusHelp: LocalizedStringKey {
        switch change.status {
        case "A": "Added"
        case "D": "Deleted"
        case "R": "Renamed"
        case "C": "Copied"
        default: "Modified"
        }
    }
}

/// What one commit changed in one file: a read-only unified diff, added lines green, removed lines red.
private struct DiffPanel: View {
    @ObservedObject var history: GitHistory
    let sha: String
    let path: String
    @State private var lines: [Substring]?

    var body: some View {
        Group {
            if let lines {
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            Text(verbatim: line.isEmpty ? " " : String(line))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(color(line))
                                .padding(.horizontal, 10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(background(line))
                        }
                    }
                    .padding(.vertical, 8)
                    .textSelection(.enabled)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 620, height: 460)
        .task {
            let text = await history.diff(sha, path: path)
            lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        }
    }

    private func color(_ line: Substring) -> Color {
        if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") || line.hasPrefix("index ") { return .secondary }
        if line.hasPrefix("@@") { return .purple }
        if line.hasPrefix("+") { return .green }
        if line.hasPrefix("-") { return .red }
        return .primary
    }

    private func background(_ line: Substring) -> Color {
        if line.hasPrefix("+"), !line.hasPrefix("+++") { return Color.green.opacity(0.08) }
        if line.hasPrefix("-"), !line.hasPrefix("---") { return Color.red.opacity(0.08) }
        return .clear
    }
}

extension GitLog {
    /// A commit's time, finer the more recent (12-12: "Yesterday" alone hid which of a day's commits came first):
    /// minutes ago within the hour, the time today, "Yesterday" and the time, the weekday and time within the week,
    /// the day this year, and the full date before that.
    static func when(_ time: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let clock = time.formatted(date: .omitted, time: .shortened)
        let age = now.timeIntervalSince(time)
        if age < 3600 && age >= 0 { return time.formatted(.relative(presentation: .named, unitsStyle: .wide)) }
        if calendar.isDateInToday(time) || age < 0 { return clock }
        if calendar.isDateInYesterday(time) { return String(format: String(localized: "Yesterday %@"), clock) }
        if age < 7 * 86400 { return time.formatted(.dateTime.weekday(.abbreviated).hour().minute()) }
        if calendar.isDate(time, equalTo: now, toGranularity: .year) { return time.formatted(.dateTime.month(.abbreviated).day()) }
        return time.formatted(.dateTime.year().month(.defaultDigits).day())
    }
}
