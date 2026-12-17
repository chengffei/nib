import AppKit
import SwiftUI

/// Today's to-dos (12-16): a short list for the day behind a button beside the inbox bell, off until turned on in Settings.
/// It is a plain Markdown file, today.md, in a folder of the user's choice, so an agent in the terminal (or any editor) can
/// read and change it too; every change here reads the file first and writes back only what it changed. Open items stay
/// until done; done ones move to today-archive.md when the day changes.
@MainActor
final class TodayStore: ObservableObject {
    static let shared = TodayStore()

    @Published private(set) var list = TodayList()
    /// The window whose list is open. The popover hangs from the terminal's tab bar, or from the title bar while the terminal is hidden.
    @Published var openWindow: NSWindow?
    /// The file could not be read or written: said in the panel, and nothing is overwritten.
    @Published private(set) var failed = false

    private var watcher: FileWatcher?
    private var observers: [NSObjectProtocol] = []
    private static let dayKey = "todayListDay"

    /// Links are followed: an atomic write would put a file in the link's place.
    var fileURL: URL { folder.appendingPathComponent("today.md").resolvingSymlinksInPath() }
    private var archiveURL: URL { folder.appendingPathComponent("today-archive.md").resolvingSymlinksInPath() }
    private var folder: URL { URL(fileURLWithPath: AppSettings.shared.todayFolder, isDirectory: true) }

    private init() { apply() }

    /// Turned on or off, or the folder changed.
    func apply() {
        watcher = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        list = TodayList()
        failed = false
        guard AppSettings.shared.todayList else { openWindow = nil; return }
        for name in [Notification.Name.NSCalendarDayChanged, NSApplication.didBecomeActiveNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { TodayStore.shared.refresh() }
            })
        }
        refresh()
    }

    /// Reads the file, creating it when there is none, and archives what was done on an earlier day.
    func refresh() {
        guard AppSettings.shared.todayList else { return }
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            watcher = nil
            do {
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("# \(String(localized: "Today"))\n".utf8).write(to: fileURL, options: .withoutOverwriting)
            } catch { fail(error); return }
        }
        guard read() != nil else { return }
        if watcher == nil { watcher = FileWatcher(url: fileURL) { TodayStore.shared.refresh() } }
        rollOver()
    }

    /// The text on disk, with the list brought up to date; nil when it cannot be read.
    private func read() -> String? {
        do {
            let text = try String(contentsOf: fileURL, encoding: .utf8)
            var fresh = TodayList(text)
            fresh.adoptIdentities(from: list)
            if fresh != list { list = fresh }
            if failed { failed = false }
            return text
        } catch { fail(error); return nil }
    }

    /// One change: on the file as it is now, not as it was last shown.
    private func change(_ body: (inout TodayList) -> Void) {
        guard let before = read() else { NSSound.beep(); return }
        var changed = list
        body(&changed)
        guard changed.text != before else { return }
        do {
            try Data(changed.text.utf8).write(to: fileURL, options: .atomic)
            list = changed
        } catch { fail(error); NSSound.beep() }
    }

    private func fail(_ error: Error) {
        NibApp.log("today: \(error)")
        failed = true
    }

    private func rollOver() {
        let today = Self.day(Date())
        let last = UserDefaults.standard.string(forKey: Self.dayKey)
        guard last != today else { return }
        if let last, !list.done.isEmpty {
            var rest = list
            let lines = rest.takeDone()
            do {
                // The archive first: if the second write fails the items are in both files, never in neither.
                let exists = FileManager.default.fileExists(atPath: archiveURL.path)
                let archive = exists ? try String(contentsOf: archiveURL, encoding: .utf8) : ""
                try Data(TodayList.archive(archive, adding: lines, day: last).utf8).write(to: archiveURL, options: .atomic)
                try Data(rest.text.utf8).write(to: fileURL, options: .atomic)
                list = rest
            } catch { fail(error); return }
        }
        UserDefaults.standard.set(today, forKey: Self.dayKey)
    }

    private static func day(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    // MARK: Actions

    func add(_ text: String) { change { $0.add(text) } }
    func setDone(_ item: TodayList.Item, _ done: Bool) { change { $0.setDone(item.id, done) } }
    func rename(_ item: TodayList.Item, _ text: String) { change { $0.rename(item.id, text) } }
    func remove(_ item: TodayList.Item) { change { $0.remove(item.id) } }
    func move(_ item: TodayList.Item, to position: Int) { change { $0.move(item.id, to: position) } }

    func openInTab() {
        openWindow = nil
        TerminalSize.makeRoomForDocument()
        NSDocumentController.shared.openDocument(withContentsOf: fileURL, display: true) { _, _, error in
            if let error { NSApp.presentError(error) }
        }
    }

    /// View › Today's To-Dos. The popover is the key window while it is open, so the second press closes it wherever it is.
    func toggle() {
        if openWindow != nil { openWindow = nil; return }
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
              TerminalStore.shared.isOpen(window) || NSDocumentController.shared.document(for: window) != nil else { NSSound.beep(); return }
        openWindow = window
    }
}

/// The checklist button: in the terminal's tab bar, with the number of open items; in the title bar only while the list is
/// open there, the terminal being hidden.
struct TodayButton: View {
    var inTerminalBar = false
    let window: NSWindow?
    @ObservedObject private var store = TodayStore.shared
    @State private var open = false
    @State private var hovering = false

    private var wanted: Bool { window != nil && store.openWindow === window }

    var body: some View {
        let count = store.list.open.count
        Group {
            if inTerminalBar {
                Button(action: toggle) {
                    HStack(spacing: 3) {
                        Image(systemName: "checklist")
                        if count > 0 { Text(verbatim: "\(count)").font(.system(size: 11)).monospacedDigit() }
                    }
                }
                .buttonStyle(HoverFillStyle(hovering: hovering || open, width: count == 0 ? nil : count < 10 ? 38 : 45))
                .onHover { hovering = $0 }
                .help("Today’s To-Dos")
            } else {
                TitlebarItem(active: open, help: "Today’s To-Dos", action: toggle) {
                    Image(systemName: "checklist").font(.system(size: 13))
                }
            }
        }
        .accessibilityLabel(Text("Today’s To-Dos"))
        .accessibilityValue(Text(verbatim: "\(count)"))
        .contextMenu { Button("Open in Tab") { store.openInTab() } }
        .popover(isPresented: $open, arrowEdge: .bottom) { TodayPanel() }
        // The title bar's button appears because the list is wanted; a popover needs its anchor in the window first.
        .onAppear { if wanted { DispatchQueue.main.async { open = wanted } } }
        .onChange(of: wanted) { _, now in open = now }
        .onChange(of: open) { _, now in if !now, wanted { store.openWindow = nil } }
    }

    private func toggle() { store.openWindow = open ? nil : window }
}

private struct TodayPanel: View {
    @ObservedObject private var store = TodayStore.shared
    @State private var draft = ""
    @State private var editing: UUID?
    @State private var contentHeight: CGFloat = 0
    /// The item being dragged, the position it started from and how far it sits off its current slot.
    @State private var dragging: TodayList.Item?
    @State private var dragTarget = 0
    @State private var dragOffset: CGFloat = 0
    @FocusState private var adding: Bool
    private static let maxListHeight: CGFloat = 440

    var body: some View {
        let open = store.list.open, done = store.list.done
        VStack(alignment: .leading, spacing: 0) {
            Text("Today’s To-Dos").font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
            TextField("Add a to-do", text: $draft)
                .textFieldStyle(.plain).font(.system(size: 13))
                .focused($adding)
                .onSubmit {
                    store.add(draft)
                    if !store.failed { draft = "" }
                    adding = true
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
                .padding(.horizontal, 10).padding(.bottom, 8)
            if store.failed {
                Text("today.md can’t be read or written. Check its folder in Settings.")
                    .font(.system(size: 12)).foregroundStyle(.red)
                    .padding(.horizontal, 16).padding(.bottom, 12)
            } else if !open.isEmpty || !done.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(open) { item in
                            TodayRow(item: item, editing: $editing)
                                .offset(y: shift(item, in: open))
                                .zIndex(dragging?.id == item.id ? 1 : 0)
                                .gesture(reorder(item, in: open), including: editing == item.id ? .subviews : .all)
                        }
                        ForEach(done) { TodayRow(item: $0, editing: $editing) }
                    }
                    .padding(.bottom, 10)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
                }
                .frame(height: contentHeight > 0 ? min(contentHeight, Self.maxListHeight) : nil)
                .floatingScrollbar()
            }
        }
        .frame(width: 340)
        .onAppear {
            store.refresh()
            DispatchQueue.main.async { adding = true }
        }
    }

    /// The file is written once, at the drop; until then the rows only make room.
    private func reorder(_ item: TodayList.Item, in open: [TodayList.Item]) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { value in
                guard let from = open.firstIndex(where: { $0.id == item.id }) else { return }
                if dragging == nil { dragTarget = from }
                dragging = item
                dragOffset = value.translation.height
                let target = min(max(from + Int((dragOffset / TodayRow.height).rounded()), 0), open.count - 1)
                if target != dragTarget { withAnimation(.easeOut(duration: 0.15)) { dragTarget = target } }
            }
            .onEnded { _ in
                if dragging != nil { store.move(item, to: dragTarget) }
                dragging = nil
                dragOffset = 0
            }
    }

    private func shift(_ item: TodayList.Item, in open: [TodayList.Item]) -> CGFloat {
        guard let dragging, let from = open.firstIndex(where: { $0.id == dragging.id }),
              let index = open.firstIndex(where: { $0.id == item.id }) else { return 0 }
        if index == from { return dragOffset }
        if index > from, index <= dragTarget { return -TodayRow.height }
        if index < from, index >= dragTarget { return TodayRow.height }
        return 0
    }
}

/// One to-do: the circle checks it off, a click on the words edits them, the cross on hover deletes it.
private struct TodayRow: View {
    /// Every row is one line high, so a drag can count rows; the whole text is in the tooltip.
    static let height: CGFloat = 30
    let item: TodayList.Item
    @Binding var editing: UUID?
    @State private var draft = ""
    @State private var hovering = false
    @FocusState private var focused: Bool
    private let store = TodayStore.shared

    init(item: TodayList.Item, editing: Binding<UUID?>) {
        self.item = item
        _editing = editing
    }

    var body: some View {
        HStack(spacing: 8) {
            Button { store.setDone(item, !item.done) } label: {
                Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(item.done ? Color.accentColor : Color.secondary)
                    .frame(width: 20, height: Self.height)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: item.text))
            .accessibilityAddTraits(item.done ? .isSelected : [])
            if editing == item.id {
                TextField("", text: $draft)
                    .textFieldStyle(.plain).font(.system(size: 13))
                    .focused($focused)
                    .onSubmit { commit() }
                    .onExitCommand { editing = nil }
                    .onChange(of: focused) { _, now in if !now { commit() } }
                    .onAppear { DispatchQueue.main.async { focused = true } }
            } else {
                Text(verbatim: item.text).font(.system(size: 13)).lineLimit(1)
                    .strikethrough(item.done).foregroundStyle(item.done ? .secondary : .primary)
                    .frame(maxWidth: .infinity, minHeight: Self.height, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { edit() }
                    .help(item.text)
                if hovering {
                    Button { store.remove(item) } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary).frame(width: 22, height: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help("Delete To-Do").accessibilityLabel(Text("Delete To-Do"))
                }
            }
        }
        .frame(height: Self.height)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(hovering ? 0.06 : 0)))
        .padding(.horizontal, 6)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Edit To-Do") { edit() }
            Button("Delete To-Do") { store.remove(item) }
            Divider()
            Button("Open in Tab") { store.openInTab() }
        }
    }

    private func edit() {
        draft = item.text
        editing = item.id
    }

    /// Return, or a click elsewhere. Emptied text changes nothing: deleting is the cross.
    private func commit() {
        guard editing == item.id else { return }
        editing = nil
        if draft != item.text { store.rename(item, draft) }
    }
}
