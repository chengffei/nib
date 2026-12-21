import AppKit
import SwiftUI

/// Whether the one-time star line is up. Shared by every document window, so it follows the user from tab to tab
/// until a button is pressed or Nib quits. The counting is in StarPrompt.
@MainActor
final class StarPromptCenter: ObservableObject {
    static let shared = StarPromptCenter()

    @Published private(set) var visible = false
    /// Debug: NIB_STAR_PROMPT=1 shows the line without counting or storing anything.
    private let preview = ProcessInfo.processInfo.environment["NIB_STAR_PROMPT"] != nil
    /// Debug: NIB_STAR_SUITE=<name> counts in that defaults suite instead of Nib's own, to try the real path.
    private let prompt = StarPrompt(defaults: ProcessInfo.processInfo.environment["NIB_STAR_SUITE"]
        .flatMap { UserDefaults(suiteName: $0) } ?? .standard)

    private init() { visible = preview }

    func documentOpened() {
        guard !preview else { return }
        if prompt.noteDocumentOpened() { visible = true }
    }

    /// The button and the Help menu item. Starring from the menu early also means the line never shows.
    func star() {
        NSWorkspace.shared.open(StarPrompt.repoURL)
        if !preview { prompt.markShown() }
        visible = false
    }

    func dismiss() {
        visible = false
    }
}

/// One line and two small buttons in a glass capsule at the bottom left of the document's card, the mirror of the
/// status capsule. Only in reading mode: it never sits over text that is being edited.
struct StarPromptLayer: View {
    @ObservedObject var controller: EditorController
    @ObservedObject private var center = StarPromptCenter.shared

    var body: some View {
        if center.visible, controller.mode == .read {
            HStack(spacing: 4) {
                Text("Enjoying Nib?").padding(.horizontal, 8)
                Button("No Thanks") { center.dismiss() }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                Button("Star on GitHub") { center.star() }
                    .controlSize(.small)
            }
            .font(.system(size: 12))
            .lineLimit(1)
            .fixedSize()
            .frame(minHeight: TabMetrics.height)
            .padding(TabMetrics.inset)
            .padding(.trailing, 2)
            .modifier(GlassCapsule())
            .padding(.leading, 12)
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .transition(.opacity)
        }
    }
}
