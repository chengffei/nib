import SwiftUI
import UniformTypeIdentifiers

/// File tree sidebar (requirement S2: browse the md files in a folder every week).
/// Lists the workspace folders as sections (see FileSidebar); an empty workspace shows an empty state with an add button.
/// Clicking an md opens it in the current tab group (switching to it if already open); other files are greyed out, and double-click hands them to the system default app.
/// New, rename, move to Trash, reveal in Finder and copy path are in the context menu. Drag-to-move is not done.
@MainActor
final class FileTree: ObservableObject {
    struct Entry: Identifiable, Hashable {
        let url: URL
        let isFolder: Bool
        /// Deleted in git's working tree: shown struck through where it was, not openable.
        var isDeleted = false
        var id: URL { url }
        var name: String { url.lastPathComponent }
        var isMarkdown: Bool { ["md", "markdown", "mdown", "mkd", "txt"].contains(url.pathExtension.lowercased()) }
    }

    @Published private(set) var children: [URL: [Entry]] = [:]
    @Published var expanded = Set<URL>() { didSet { loaded.formUnion(expanded) } }
    /// Folders opened at least once. Their rows stay in the list when they close: collapsing makes AppKit walk the folders
    /// still open inside, and SwiftUI stops the app when a row it asks for is already gone (crash of 12-24).
    private(set) var loaded = Set<URL>()
    let current = CurrentFile()
    private var observer: NSObjectProtocol?
    private var changeObserver: NSObjectProtocol?
    private var reloadScheduled = false

    /// Folders changed since the last re-read (FSEvents reports the folder an item changed in).
    private var changedFolders = Set<String>()

    private func reloadSoon(_ folders: Set<String>) {
        changedFolders.formUnion(folders)
        guard !reloadScheduled else { return }
        reloadScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.reloadScheduled = false
            let folders = self.changedFolders
            self.changedFolders = []
            self.reload(only: folders)
        }
    }

    /// A folder as FSEvents names it: symlinks resolved, no trailing slash.
    nonisolated static func key(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    init() {
        // Re-read when returning to Nib: if files changed in Finder or the terminal, the sidebar catches up.
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reload()
                GitStatus.shared.refresh()
            }
        }
        // Files created, deleted or renamed elsewhere (terminal, Claude) show up while Nib stays in the background.
        changeObserver = NotificationCenter.default.addObserver(forName: .nibFilesChanged, object: nil, queue: .main) { [weak self] note in
            let folders = note.userInfo?["folders"] as? Set<String> ?? []
            MainActor.assumeIsolated { self?.reloadSoon(folders) }
        }
        collapsedObserver = NotificationCenter.default.addObserver(forName: Self.collapsedChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.collapsedRoots != Self.savedCollapsedRoots else { return }
                self.collapsedRoots = Self.savedCollapsedRoots
            }
        }
    }

    func entries(of folder: URL) -> [Entry] {
        if let cached = children[folder] { return cached + ghosts(in: folder) }
        let list = Self.list(folder)
        DispatchQueue.main.async { self.children[folder] = list }
        return list + ghosts(in: folder)
    }

    /// Files deleted since the last commit, after the folder's real entries.
    private func ghosts(in folder: URL) -> [Entry] {
        GitStatus.shared.ghosts(in: folder).map {
            Entry(url: folder.appendingPathComponent($0.name), isFolder: $0.isFolder, isDeleted: true)
        }
    }

    /// Re-read the folders already expanded, leaving the expanded state unchanged.
    /// Re-reads the folders shown (only those named, when given), and publishes only a real change: an unchanged listing
    /// redrew the whole sidebar of every window.
    func reload(only folders: Set<String>? = nil) {
        var next: [URL: [Entry]] = [:]
        for (folder, entries) in children where FileManager.default.fileExists(atPath: folder.path) {
            next[folder] = folders.map { $0.contains(Self.key(folder.path)) } ?? true ? Self.list(folder) : entries
        }
        if next != children { children = next }
    }

    /// Workspace sections are expanded by default; the collapsed ones are recorded here, shared by every window and kept
    /// across launches: each window has its own tree, so a section collapsed in one came back open in the next tab (12-10).
    @Published var collapsedRoots: Set<URL> = FileTree.savedCollapsedRoots {
        didSet {
            UserDefaults.standard.set(collapsedRoots.map(\.path).sorted(), forKey: Self.collapsedKey)
            if Self.savedCollapsedRoots != collapsedRoots { Self.savedCollapsedRoots = collapsedRoots }
        }
    }
    private static let collapsedKey = "collapsedWorkspaceRoots"
    /// The shared copy; trees in other windows follow it when it changes.
    private static var savedCollapsedRoots: Set<URL> = Set((UserDefaults.standard.stringArray(forKey: collapsedKey) ?? [])
        .map { URL(fileURLWithPath: $0, isDirectory: true) }) {
        didSet { NotificationCenter.default.post(name: collapsedChanged, object: nil) }
    }
    private static let collapsedChanged = Notification.Name("NibCollapsedRootsChanged")
    private var collapsedObserver: NSObjectProtocol?

    func isRootExpanded(_ url: URL) -> Binding<Bool> {
        Binding(get: { !self.collapsedRoots.contains(url) }, set: { open in
            if open { self.collapsedRoots.remove(url) } else { self.collapsedRoots.insert(url) }
        })
    }

    func isExpanded(_ url: URL) -> Binding<Bool> {
        Binding(get: { self.expanded.contains(url) }, set: { open in
            if open { self.expanded.insert(url) } else { self.expanded.remove(url) }
        })
    }

    private static func list(_ folder: URL) -> [Entry] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        return urls.map { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return Entry(url: url, isFolder: values?.isDirectory == true && values?.isPackage != true)
        }
        .sorted { a, b in
            if a.isFolder != b.isFolder { return a.isFolder }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    // MARK: File operations

    func open(_ entry: Entry) {
        if entry.isDeleted { return }
        if entry.isFolder {
            if expanded.contains(entry.url) { expanded.remove(entry.url) } else { expanded.insert(entry.url) }
        } else if entry.isMarkdown {
            TerminalSize.makeRoomForDocument()
            NSDocumentController.shared.openDocument(withContentsOf: entry.url, display: true) { _, _, error in
                if let error { NSApp.presentError(error) }
            }
        } else {
            NSWorkspace.shared.open(entry.url)
        }
    }

    /// Create an "Untitled.md" in the folder (adding a number if the name is taken) and open it; to rename, click the file name on the title bar.
    func newFile(in folder: URL) {
        let base = String(localized: "Untitled")
        var url = folder.appendingPathComponent("\(base).md")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) \(n).md")
            n += 1
        }
        do {
            try Data().write(to: url, options: .withoutOverwriting)
            expanded.insert(folder)
            reload()
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in }
        } catch {
            NSApp.presentError(error)
        }
    }

    func newFolder(in folder: URL) {
        let base = String(localized: "untitled folder")
        var url = folder.appendingPathComponent(base)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) \(n)")
            n += 1
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            expanded.insert(folder)
            reload()
        } catch {
            NSApp.presentError(error)
        }
    }

    /// Rename: an open document goes through NSDocument (tab and recents update together); one that is not open has its file renamed directly.
    func rename(_ entry: Entry, in window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Rename “\(entry.name)”")
        alert.addButton(withTitle: String(localized: "Rename"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let field = NSTextField(string: entry.name)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 22)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.applyRename(entry, to: field.stringValue)
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
        // Like Finder, first select the part without the extension.
        DispatchQueue.main.async {
            let base = entry.isFolder ? entry.name : (entry.name as NSString).deletingPathExtension
            field.currentEditor()?.selectedRange = NSRange(location: 0, length: (base as NSString).length)
        }
    }

    private func applyRename(_ entry: Entry, to input: String) {
        if let document = NSDocumentController.shared.document(for: entry.url) {
            DocumentRename.rename(document, to: input, window: NSApp.keyWindow)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.reload() }
            return
        }
        var name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/") else { return }
        if !entry.isFolder, (name as NSString).pathExtension.isEmpty, !entry.url.pathExtension.isEmpty { name += "." + entry.url.pathExtension }
        let target = entry.url.deletingLastPathComponent().appendingPathComponent(name)
        do {
            try FileManager.default.moveItem(at: entry.url, to: target)
            if expanded.remove(entry.url) != nil { expanded.insert(target) }
            reload()
        } catch {
            NSApp.presentError(error)
        }
    }

    /// Move to Trash (can be put back in Finder, so no confirmation). Open documents with unsaved changes are left alone, so the user can deal with them first.
    func trash(_ entry: Entry) {
        if let document = NSDocumentController.shared.document(for: entry.url) {
            if document.isDocumentEdited {
                let alert = NSAlert()
                alert.messageText = String(localized: "“\(entry.name)” has unsaved changes.")
                alert.informativeText = String(localized: "Save or close it before moving it to the Trash.")
                alert.runModal()
                return
            }
            document.close()
        }
        NSWorkspace.shared.recycle([entry.url]) { _, error in
            DispatchQueue.main.async {
                if let error { NSApp.presentError(error) }
                self.reload()
            }
        }
    }
}

/// The sidebar itself. Like VS Code multi-root workspaces: once folders are added to the workspace it lists them as sections by folder (each collapsible);
/// when the workspace is empty it shows an empty state with an add button (it no longer follows the current document). To add a folder: the button, the menu at the top,
/// File > Add Folder to Workspace…, or drag a folder from Finder into the sidebar.
struct FileSidebar: View {
    let documentURL: URL?
    let tree: FileTree
    /// Whether this sidebar is the tile beside the document (true) or the one sliding out over it for a look (false), and
    /// what its button does: hide the tile, or keep the one sliding out.
    /// The setting alone is not enough: a window too narrow for the sidebar folds it away while the setting stays on.
    var docked = false
    var toggle: () -> Void = {}
    @ObservedObject private var settings = AppSettings.shared
    @State private var window: NSWindow?
    @State private var dropTargeted = false
    @State private var menuHover = false
    @State private var commitsShown = false
    @State private var filesShown = false
    @State private var toggleHover = false
    @Environment(\.underLights) private var underLights

    private var workspace: [URL] { settings.workspaceFolders.map { URL(fileURLWithPath: $0, isDirectory: true) } }
    private var documentFolder: URL? { documentURL?.deletingLastPathComponent() }

    /// Files or Commits, shared by all windows (Finder-style segmented switch under the header).
    @AppStorage("sidebarMode") private var mode = "files"

    var body: some View {
        VStack(spacing: 0) {
            viewBar
            // Both views stay mounted once shown and cross-fade (12-10): switching rebuilt the commits view each time,
            // which showed empty while it looked for the repository, and the change of view was a hard cut.
            ZStack {
                // Not before it is first asked for: the list of a large workspace takes a while to build (12-22).
                if filesShown || mode == "files" {
                    filesView
                        .opacity(mode == "files" ? 1 : 0)
                        .allowsHitTesting(mode == "files")
                        .onAppear { filesShown = true }
                }
                if commitsShown || mode == "commits" {
                    GitHistoryView(documentURL: documentURL)
                        .opacity(mode == "commits" ? 1 : 0)
                        .allowsHitTesting(mode == "commits")
                        .onAppear { commitsShown = true }
                }
            }
            .animation(.easeOut(duration: 0.16), value: mode)
        }
        .background(WindowReader(window: $window))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 2).opacity(dropTargeted ? 1 : 0).padding(4))
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted, perform: dropFolders)
        .onAppear(perform: revealCurrent)
        .onChange(of: documentURL) { revealCurrent() }
    }

    @ViewBuilder private var filesView: some View {
            if !workspace.isEmpty {
                FileList(workspace: workspace, tree: tree, window: window).equatable()
            } else {
                VStack(spacing: 10) {
                    Text("No folder").foregroundStyle(.secondary)
                    Button("Add Folder to Workspace…", action: addFolder)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
    }

    /// The workspace menu, as a "…" button in the view bar while Files is shown. It was a "Workspace" row of its own
    /// under the bar, which read as a second title for the same list (12-10).
    private var workspaceMenu: some View {
        Menu {
            Button("Add Folder to Workspace…", action: addFolder)
            if !workspace.isEmpty {
                Menu("Remove Folder from Workspace") {
                    ForEach(workspace, id: \.self) { root in
                        Button(root.lastPathComponent) { remove(root) }
                    }
                }
                Button("Close Workspace") { settings.workspaceFolders = [] }
            }
            Divider()
            Picker("Sidebar Position", selection: $settings.sidebarSide) {
                ForEach(SidebarSide.allCases) { Text($0.label).tag($0) }
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 12, weight: .medium))
        }
        .menuStyle(.button)
        .buttonStyle(HoverFillStyle(hovering: menuHover))
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { menuHover = $0 }
        .help("Workspace")
        .accessibilityLabel(Text("Workspace"))
    }

    /// The sidebar's views as equal icons, as Xcode's navigator bar has them (12-21): the selected one in the accent colour,
    /// the others grey, names in the tooltips, nothing moving when the view changes. Before, the selected one grew a named
    /// capsule and the row shifted. ⌃⌘1 and ⌃⌘2 (View menu) switch too. The show and hide button sits at the end.
    private var viewBar: some View {
        HStack(spacing: 2) {
            ViewTab(icon: { Image(systemName: "folder").font(.system(size: 13, weight: $0 ? .semibold : .regular)) }, title: "Files", selected: mode == "files") { select("files") }
            ViewTab(icon: { BranchIcon.image(weight: $0 ? 1.4 : 1.15) }, title: "Commits", selected: mode == "commits") { select("commits") }
            Spacer(minLength: 4)
            // Keeps its place in Commits, hidden: the button at the end no longer jumps sideways when the view changes.
            workspaceMenu
                .opacity(mode == "files" ? 1 : 0)
                .allowsHitTesting(mode == "files")
            toggleButton
        }
        .padding(.leading, underLights ? TrafficLights.inset : 0)
        .padding(.horizontal, TileHeader.inset)
        .frame(height: TileHeader.height)
        .background(WindowHandle(window: window))
    }

    /// The two views cross-fade (the ZStack's animation); the bar itself does not move.
    private func select(_ next: String) {
        guard next != mode else { return }
        mode = next
    }

    /// The same switch as Show Sidebar (⌃⌘S): hides the sidebar, or keeps the one that slid out from the window's edge.
    /// It was a pin until 12-24, a second word for what the shortcut called showing.
    private var toggleButton: some View {
        Button(action: toggle) {
            Image(systemName: "sidebar.left").font(.system(size: 13))
        }
        .buttonStyle(HoverFillStyle(hovering: toggleHover))
        .onHover { toggleHover = $0 }
        .help(docked ? "Hide Sidebar" : "Keep Sidebar Open")
        .accessibilityLabel(Text(docked ? "Hide Sidebar" : "Keep Sidebar Open"))
    }

    private func add(_ urls: [URL]) { Workspace.add(urls) }

    private func remove(_ root: URL) {
        settings.workspaceFolders.removeAll { $0 == root.path }
    }

    private func addFolder() { Workspace.chooseFolders(window: window, startingAt: documentFolder) }

    /// A folder dragged in from Finder is added to the workspace; if a file is dragged in, open it.
    private func dropFolders(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                DispatchQueue.main.async {
                    var isFolder: ObjCBool = false
                    FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
                    // A folder dragged within the sidebar is already in the workspace: dropping it back adds nothing.
                    let inside = workspace.contains { url.standardizedFileURL.path.hasPrefix($0.standardizedFileURL.path + "/") || url.standardizedFileURL == $0.standardizedFileURL }
                    if isFolder.boolValue { if !inside { add([url]) } }
                    else { NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in } }
                }
            }
        }
        return true
    }

    /// Whichever root the current document is under, expand the folders between it and the root so the current document is visible.
    private func revealCurrent() {
        if tree.current.url != documentURL { tree.current.url = documentURL }
        guard let documentURL else { return }
        let folders = workspace.flatMap { Self.ancestors(of: documentURL, below: $0) }
        // Only a real change: assigning redraws the whole list.
        if !tree.expanded.isSuperset(of: folders) { tree.expanded.formUnion(folders) }
    }

    /// The folders at each level between the current document and the root.
    static func ancestors(of url: URL, below root: URL?) -> [URL] {
        guard let root else { return [] }
        var out: [URL] = []
        var folder = url.deletingLastPathComponent().standardizedFileURL
        let top = root.standardizedFileURL.path
        while folder.path.hasPrefix(top + "/") {
            out.append(folder)
            folder = folder.deletingLastPathComponent()
        }
        return out
    }
}

/// The document shown, for the rows alone. Passed down through the list, every switch of tabs compared the whole list
/// again, every open folder of it: about 100 ms with a few hundred files (12-22).
@MainActor
final class CurrentFile: ObservableObject {
    @Published var url: URL?
}

/// The workspace's folders and files. Equatable, so that it is left alone unless the folders themselves change.
private struct FileList: View, @MainActor Equatable {
    let workspace: [URL]
    @ObservedObject var tree: FileTree
    let window: NSWindow?
    /// Deleted files are listed from git's status: redraw the top level when it changes.
    @ObservedObject private var git = GitStatus.shared
    /// The row just clicked. The list's own selection opens it (then clears): a tap gesture on the rows competed with
    /// dragging them, so drags into the terminal often did not start and a click opened the file instead (12-09).
    @State private var picked: FileTree.Entry?

    init(workspace: [URL], tree: FileTree, window: NSWindow?) {
        self.workspace = workspace
        self.tree = tree
        self.window = window
    }

    static func == (a: Self, b: Self) -> Bool { a.workspace == b.workspace && a.tree === b.tree && a.window === b.window }

    var body: some View {
        List(selection: $picked) {
            ForEach(workspace, id: \.self) { root in
                Section(isExpanded: tree.isRootExpanded(root)) {
                    ForEach(tree.entries(of: root)) { entry in
                        FileRow(entry: entry, tree: tree, window: window)
                    }
                } header: {
                    Text(root.lastPathComponent)
                        .help(root.path)
                        .contextMenu { rootMenu(root) }
                }
            }
        }
        .listStyle(.sidebar)
        .onChange(of: picked) {
            guard let entry = picked else { return }
            tree.open(entry)
            DispatchQueue.main.async { picked = nil }
        }
        .scrollContentBackground(.hidden)
        // A thin glass scrollbar that shows while scrolling, as the document has (FloatingScrollbar); the system's
        // own drew a thick bar with a grey track on the card outline whenever a mouse is attached (12-09).
        .floatingScrollbar()
    }

    @ViewBuilder
    private func rootMenu(_ root: URL) -> some View {
        Button("New File") { tree.newFile(in: root) }
        Button("New Folder") { tree.newFolder(in: root) }
        Divider()
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([root]) }
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(root.path, forType: .string)
        }
        Divider()
        Button("Remove Folder from Workspace") { AppSettings.shared.workspaceFolders.removeAll { $0 == root.path } }
    }
}

/// What marks the current document's row: a semibold name on a fill.
private struct CurrentMark: ViewModifier {
    let url: URL
    let hovering: Bool
    @ObservedObject var current: CurrentFile

    func body(content: Content) -> some View {
        let on = current.url?.standardizedFileURL == url.standardizedFileURL
        content
            .fontWeight(on ? .semibold : .regular)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(on ? Color.primary.opacity(0.11) : Color.primary.opacity(hovering ? 0.07 : 0)))
    }
}

private struct FileRow: View {
    let entry: FileTree.Entry
    @ObservedObject var tree: FileTree
    let window: NSWindow?

    var body: some View {
        if entry.isDeleted {
            label
        } else if entry.isFolder {
            DisclosureGroup(isExpanded: tree.isExpanded(entry.url)) {
                if tree.loaded.contains(entry.url) {
                    ForEach(tree.entries(of: entry.url)) { child in
                        FileRow(entry: child, tree: tree, window: window)
                    }
                }
            } label: {
                label
            }
            .tag(entry)
        } else {
            label.tag(entry)
        }
    }

    @State private var hovering = false
    @ObservedObject private var git = GitStatus.shared

    /// The file's git change (deleted rows carry their own).
    private var change: GitStatus.Change? {
        entry.isDeleted ? .deleted : (entry.isFolder ? nil : git.change(of: entry.url))
    }

    private static func color(_ change: GitStatus.Change) -> Color {
        switch change {
        case .modified: Color.orange
        case .added: Color.green
        case .deleted: Color.red
        }
    }

    /// As in VS Code: M, U or D for a file; for a folder a dot in the colour of its most important change, the counts in its tooltip.
    @ViewBuilder private var changeMark: some View {
        if entry.isFolder && !entry.isDeleted {
            if let summary = git.summary(of: entry.url) {
                Circle().fill(Self.color(summary.top).opacity(0.8)).frame(width: 6, height: 6).padding(.trailing, 5)
                    .help(Self.describe(summary))
            }
        } else if let change {
            Text(verbatim: change == .modified ? "M" : change == .added ? "U" : "D")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(Self.color(change))
                .frame(width: 14)
                .help(change == .modified ? "Modified" : change == .added ? "New file" : "Deleted")
        }
    }

    private static func describe(_ summary: GitStatus.Summary) -> String {
        var parts: [String] = []
        if summary.modified > 0 { parts.append(String(format: String(localized: "%lld modified"), summary.modified)) }
        if summary.added > 0 { parts.append(String(format: String(localized: "%lld new"), summary.added)) }
        if summary.deleted > 0 { parts.append(String(format: String(localized: "%lld deleted"), summary.deleted)) }
        return parts.joined(separator: ", ")
    }

    /// Changed files take their change's colour, as in VS Code; other non-Markdown files stay grey.
    private var nameStyle: AnyShapeStyle {
        if let change { return AnyShapeStyle(Self.color(change).opacity(entry.isDeleted ? 0.7 : 0.9)) }
        return entry.isFolder || entry.isMarkdown ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary)
    }

    private var label: some View {
        HStack(spacing: 6) {
            Image(systemName: entry.isFolder ? "folder" : (entry.isMarkdown ? "doc.text" : "doc"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(entry.isMarkdown ? (entry.name as NSString).deletingPathExtension : entry.name)
                .font(.system(size: 13))
                .strikethrough(entry.isDeleted)
                .foregroundStyle(nameStyle)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            changeMark
        }
        // A 26 pt row with the fill reaching its edges: at 1 pt of padding the hover band was a thin strip (12-10).
        .padding(.horizontal, 6)
        .frame(minHeight: 26)
        .modifier(CurrentMark(url: entry.url, hovering: hovering, current: tree.current))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.1), value: hovering)
        // Drag a file or folder out: into the terminal it becomes its path, into Finder or another app the file itself.
        // Clicks open through the list's selection (FileSidebar.picked), so nothing here competes with the drag.
        .onDrag { NSItemProvider(object: entry.url as NSURL) }
        .help(entry.name)
        .contextMenu {
            let folder = entry.isFolder ? entry.url : entry.url.deletingLastPathComponent()
            Button("New File") { tree.newFile(in: folder) }
            Button("New Folder") { tree.newFolder(in: folder) }
            Divider()
            Button("Rename…") { tree.rename(entry, in: window) }.disabled(entry.isDeleted)
            Button("Move to Trash") { tree.trash(entry) }.disabled(entry.isDeleted)
            Divider()
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }.disabled(entry.isDeleted)
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.url.path, forType: .string)
            }
        }
    }
}

/// Get the containing window, to attach the presented panel as a sheet.
private struct WindowReader: NSViewRepresentable {
    @Binding var window: NSWindow?
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { window = view.window }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

/// Workspace actions shared by the sidebar and the File menu.
@MainActor
enum Workspace {
    static func add(_ urls: [URL]) {
        let settings = AppSettings.shared
        var list = settings.workspaceFolders
        for url in urls where !list.contains(url.path) { list.append(url.path) }
        settings.workspaceFolders = list
    }

    /// Pick folders and add them to the workspace; opens the sidebar so the result is visible.
    static func chooseFolders(window: NSWindow?, startingAt folder: URL?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Add")
        panel.directoryURL = folder
        let done: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK else { return }
            add(panel.urls)
            AppSettings.shared.showSidebar = true
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }
}


/// One icon of the sidebar's view bar.
private struct ViewTab<Icon: View>: View {
    /// The icon, heavier when selected.
    let icon: (_ selected: Bool) -> Icon
    let title: LocalizedStringKey
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            icon(selected)
                .foregroundStyle(selected ? Color.accentColor : (hovering ? Color.primary : Color.secondary))
                .frame(width: 28, height: TileHeader.itemHeight)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(hovering && !selected ? 0.06 : 0)))
                .contentShape(Rectangle())
                .animation(.easeOut(duration: 0.12), value: selected)
                .animation(.easeOut(duration: 0.1), value: hovering)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(title)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}
