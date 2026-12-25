import SwiftUI

/// The inbox: what Claude Code is doing in every terminal tab, across windows, as Otty's inbox shows it. A bell in the
/// terminal's tab bar (it reports on terminals, not on the document; 12-09), and in the title bar only while this window's
/// terminal is hidden and a tab waits, with a red dot while a tab waits for you (approval asked, or an answer finished or failed that you have not
/// looked at); click a line to go to that tab. Fed by the Claude Code hooks (AgentStatus).
struct InboxButton: View {
    /// In the terminal's tab bar (small, borderless); otherwise a title-bar tool.
    var inTerminalBar = false
    /// The window the bar is in: rows of the sessions list open their tabs there (SessionList).
    var window: NSWindow? = nil
    @ObservedObject private var store = TerminalStore.shared
    @State private var open = false
    @State private var hovering = false

    var body: some View {
        let count = store.inboxCount
        Group {
            if inTerminalBar {
                Button { open.toggle() } label: { bell(count, size: 13) }
                    .buttonStyle(HoverFillStyle(hovering: hovering || open))
                    .onHover { hovering = $0 }
                    .help("Inbox — what each terminal tab is doing")
            } else {
                TitlebarItem(active: open, help: "Inbox — what each terminal tab is doing", action: { open.toggle() }) { bell(count, size: 13) }
            }
        }
        .accessibilityLabel(Text("Inbox"))
        .accessibilityValue(Text(verbatim: "\(count)"))
        .popover(isPresented: $open, arrowEdge: .bottom) {
            InboxPanel(window: window, close: { open = false }) { session in
                open = false
                store.reveal(session)
            }
        }
        // Terminal › Resume Session…: the bell in this window's terminal bar opens.
        .onReceive(NotificationCenter.default.publisher(for: SessionList.openRequested)) { note in
            guard inTerminalBar, let window, note.object as? NSWindow === window else { return }
            open = true
        }
    }

    /// A plain bell with a small red dot while something waits (12-10: a number read as too heavy for the bar).
    private func bell(_ count: Int, size: CGFloat) -> some View {
        Image(systemName: "bell")
            .font(.system(size: size))
            .overlay(alignment: .topTrailing) {
                if count > 0 {
                    Circle().fill(Color.red)
                        .frame(width: 6, height: 6)
                        .offset(x: 1.5, y: -0.5)
                }
            }
    }
}

private struct InboxPanel: View {
    @ObservedObject private var store = TerminalStore.shared
    @ObservedObject private var settings = AppSettings.shared
    let window: NSWindow?
    let close: () -> Void
    let go: (TerminalSession) -> Void
    /// The list's own height: the popover takes it, up to a limit, and grows and shrinks with it (12-15: a scroll view
    /// in a popover kept the height it opened with, so "Show all" scrolled in a short box).
    @State private var contentHeight: CGFloat = 0
    /// "tab:<session id>" here, "note:" or "next:" in the sessions below, while one is edited in place.
    @State private var editing: String?
    static let maxListHeight: CGFloat = 560

    var body: some View {
        let items = store.inbox
        VStack(alignment: .leading, spacing: 0) {
            Text("Inbox").font(.system(size: 13, weight: .semibold)).padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if items.isEmpty {
                        Text("Nothing needs you right now.")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                            .padding(.horizontal, 16).padding(.bottom, 8)
                    } else {
                        // One group (12-22): by day it read as a to-do list for today, though every row is an open tab.
                        Text("Open Tabs").font(.system(size: 11)).foregroundStyle(.tertiary)
                            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 2)
                        ForEach(items) { item in InboxRow(item: item, editing: $editing, window: window, close: close) { go(item.session) } }
                    }
                    // The sessions to come back to, under what runs now (12-14).
                    if settings.sessionList {
                        Divider().padding(.horizontal, 12).padding(.top, 8)
                        SessionsSection(window: window, close: close, editing: $editing)
                    }
                }
                .padding(.bottom, 10)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
            }
            .frame(height: contentHeight > 0 ? min(contentHeight, Self.maxListHeight) : nil)
            .floatingScrollbar()
        }
        // Its own height, no more: a maximum height here let the panel fill the popover at the size it had grown to, so
        // "Show fewer" left the list floating in the middle (12-16).
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// An open tab and what its agent is doing. Its session can be marked and renamed here: it is not listed again below.
private struct InboxRow: View {
    let item: TerminalStore.InboxItem
    @Binding var editing: String?
    let window: NSWindow?
    let close: () -> Void
    let go: () -> Void
    @ObservedObject private var list = SessionList.shared
    @ObservedObject private var details = AgentDetails.shared
    @State private var hovering = false
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    /// The session's entry in the list, while it runs.
    private var entry: SessionEntry? {
        list.enabled && item.state.alive ? list.registry.entry(item.state.sessionID) : nil
    }

    var body: some View {
        Group {
            if let entry, editing == "tab:" + entry.id { nameField(entry) } else { row }
        }
        .onHover { hovering = $0 }
    }

    private func nameField(_ entry: SessionEntry) -> some View {
        HStack(alignment: .top, spacing: 10) {
            icon.frame(width: 16, height: 16).padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                TextField("", text: $draft, prompt: Text(verbatim: entry.title ?? ""))
                    .textFieldStyle(.plain).font(.system(size: 13))
                    .onSubmit { list.setNote(entry, draft); editing = nil }
                    .onExitCommand { editing = nil }
                    .focused($fieldFocused)
                    .onAppear {
                        draft = entry.note ?? ""
                        // A beat later, as in SessionRow: set as the field appears, the focus does not take.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { fieldFocused = true }
                    }
                Text(verbatim: line).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var row: some View {
        Button(action: go) {
            HStack(alignment: .top, spacing: 10) {
                icon.frame(width: 16, height: 16).padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: item.session.displayName)
                            .font(.system(size: 13, weight: item.unread ? .semibold : .regular))
                            .lineLimit(1)
                        Text(verbatim: (item.session.workingDirectory as NSString).lastPathComponent)
                            .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Text(verbatim: line).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: entry == nil ? 0 : 20)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(hovering ? 0.06 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            if let entry, hovering || entry.pinned { SessionFlag(entry: entry, editing: $editing).padding(.trailing, 6) }
        }
        .padding(.horizontal, 6)
        .contextMenu {
            if let entry {
                SessionMenu(entry: entry, missing: list.missing.contains(entry.id), window: window, close: close, editing: $editing, renameKey: "tab:")
            }
        }
        .help(item.state.updated.formatted(date: .abbreviated, time: .shortened))
    }

    @ViewBuilder private var icon: some View {
        switch item.state.phase {
        case .working:
            ProgressView().controlSize(.small).scaleEffect(0.7)
        case .needsApproval:
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .finished where item.state.backgroundTasks > 0:
            ProgressView().controlSize(.small).scaleEffect(0.7)
        case .finished:
            Image(systemName: item.unread ? "circle.fill" : "checkmark.circle")
                .font(.system(size: item.unread ? 8 : 13))
                .foregroundStyle(item.unread ? Color.accentColor : Color.secondary)
        case .waiting:
            Image(systemName: "circle").font(.system(size: 11)).foregroundStyle(.tertiary)
        }
    }

    /// What it is doing or last said, else what happened last, in a few words; the icon says which.
    private var line: String {
        let state = item.state
        if !state.alive { return String(localized: "Session ended") }
        let detail = details.lines[item.session.id]
        switch state.phase {
        case .needsApproval:
            return state.approval.map { String(format: String(localized: "Waiting for your approval: %@"), $0) } ?? String(localized: "Waiting for your approval")
        case .working: return detail.map { String(format: String(localized: "Working: %@"), $0) } ?? String(localized: "Working")
        case .failed: return detail.map { String(format: String(localized: "Finished with an error: %@"), $0) } ?? String(localized: "Finished with an error")
        case .finished where state.backgroundTasks > 0:
            return String(format: String(localized: "%lld background tasks running"), state.backgroundTasks)
        case .finished: return detail ?? (item.unread ? String(localized: "Finished — not read yet") : String(localized: "Finished"))
        case .waiting: return detail ?? String(localized: "Waiting for your input")
        }
    }
}
