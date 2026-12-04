import SwiftUI

struct Caret: Equatable {
    var line: Int
    var column: Int
}

/// Details that the title bar does not show, in a glass capsule at the bottom right, the mirror of the title-bar tools at the top right:
/// folder, save state, git, caret, format. Same interaction as the title bar: shown at once when the pointer enters the bottom band
/// of the document, faded out when it leaves. The band only senses the pointer (see TitlebarTracker), so clicks pass through to the text.
struct StatusBarLayer: View {
    @ObservedObject var controller: EditorController
    let fileURL: URL?
    @StateObject private var hover = TitlebarHover()
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            BottomTracker(hover: hover).frame(height: 40).frame(maxWidth: .infinity)
            if hover.inside {
                // Scroll edge effect, as under the title bar: the text fades into the page colour behind the floating glass,
                // so the glass stays clear instead of showing lines of text through it. Never takes clicks.
                LinearGradient(stops: [.init(color: settings.backgroundColor.opacity(0), location: 0),
                                       .init(color: settings.backgroundColor.opacity(0.85), location: 0.6),
                                       .init(color: settings.backgroundColor, location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 52)
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                StatusCapsule(controller: controller, fileURL: fileURL)
                    .padding(.trailing, 12)
                    .padding(.bottom, 10)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: hover.inside ? 0.12 : 0.25), value: hover.inside)
    }
}

private struct BottomTracker: NSViewRepresentable {
    let hover: TitlebarHover
    func makeNSView(context: Context) -> TitlebarTracker { TitlebarTracker(hover: hover) }
    func updateNSView(_ view: TitlebarTracker, context: Context) {}
}

private struct StatusCapsule: View {
    @ObservedObject var controller: EditorController
    let fileURL: URL?

    /// Branch and the file's state in it; looked up each time the capsule appears (nil: not in a repository).
    @State private var git: (branch: String, state: LocalizedStringKey?)?

    var body: some View {
        HStack(spacing: 2) {
            if let fileURL {
                TitlebarItem(help: LocalizedStringKey(Self.folder(of: fileURL)), action: {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                }) {
                    Image(systemName: "folder").font(.system(size: 12))
                }
                .accessibilityLabel(Text("Reveal in Finder"))
            }
            // Refreshed every second while visible: saving does not otherwise redraw the capsule.
            TimelineView(.periodic(from: .now, by: 1)) { _ in segment { saveState } }
            if let git {
                segment {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch").font(.system(size: 10))
                        Text(verbatim: git.branch)
                        if let state = git.state { Text(verbatim: "·"); Text(state) }
                    }
                }
            }
            if let selection = controller.selectionStats {
                segment { WordCountUnit.words.label(selection.words) }.foregroundStyle(Color.accentColor)
            } else if let caret = controller.caret {
                segment { Text(verbatim: "\(caret.line):\(caret.column)") }.help("Line \(caret.line), Column \(caret.column)")
            }
            segment {
                Text(fileURL?.isPlainText == true ? "Plain Text" : "Markdown") + Text(verbatim: " · \(controller.crlf ? "CRLF" : "LF")")
            }
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .fixedSize()
        .padding(TabMetrics.inset)
        .modifier(GlassCapsule())
        .task(id: fileURL) { await lookUpGit() }
    }

    private func segment<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content().frame(minHeight: TabMetrics.height).padding(.horizontal, 8)
    }

    @ViewBuilder private var saveState: some View {
        let document = controller.webView?.window.flatMap { NSDocumentController.shared.document(for: $0) }
        if fileURL == nil {
            Text("Never Saved")
        } else if document?.isDocumentEdited == true {
            HStack(spacing: 5) {
                Circle().fill(.orange).frame(width: 6, height: 6)
                Text("Unsaved Changes")
            }
        } else if let date = document?.fileModificationDate {
            Text("Saved \(Self.time(date))")
        }
    }

    private static func folder(of url: URL) -> String {
        (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
    }

    private static func time(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .shortened)
    }

    private func lookUpGit() async {
        guard let fileURL, let tool = Git.executable else { git = nil; return }
        let folder = fileURL.deletingLastPathComponent().path
        let file = fileURL.path
        let result = await Task.detached { () -> (String, String)? in
            guard var branch = Git.run(tool, ["-C", folder, "branch", "--show-current"])?
                .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            if branch.isEmpty {
                branch = Git.run(tool, ["-C", folder, "rev-parse", "--short", "HEAD"])?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "HEAD"
            }
            let status = Git.run(tool, ["--no-optional-locks", "-C", folder, "status", "--porcelain=v1", "--", file]) ?? ""
            return (branch, String(status.prefix(2)))
        }.value
        guard let (branch, code) = result else { git = nil; return }
        let state: LocalizedStringKey? = code.isEmpty ? nil : code == "??" ? "New" : "Modified"
        git = (branch, state)
    }
}
