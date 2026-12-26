import GhosttyTerminal
import SwiftUI
import WebKit

/// A glance at a Markdown file or an image named in an agent's output: click its path (or a pasted image's "[Image #1]")
/// in the terminal and it opens over the window; Esc, ⌘W or a click anywhere else puts it away. No tab, no document,
/// nothing to save. ⌘↩ opens a document in a tab, an image in its default app.
/// For a document it borrows the spare editor engine (EditorPool) and gives it back, so a look costs no web process of its own.
final class QuickView: NSPanel {
    private static var current: QuickView?
    private let file: URL
    private var webView: EditorWebView?
    private var closed = false
    private var isImage: Bool { webView == nil }

    /// For a plain click in an agent's terminal: what to do instead of passing the click on, nil when nothing to show is there.
    static func action(for click: GhosttyTerminalView.ClickedText, in session: TerminalSession) -> (() -> Void)? {
        guard session.runsClaude || session.agent?.alive == true else { return nil }
        if let agent = session.agent, agent.kind == .claude,
           let number = TerminalPaths.imageNumber(rows: click.rows, row: click.row, offset: click.offset) {
            return { [weak session] in showPasted(number, of: agent, in: session) }
        }
        let directory = TerminalStore.currentDirectory(of: session) ?? session.workingDirectory
        guard let match = TerminalPaths.match(rows: click.rows, row: click.row, offset: click.offset,
                                              resolve: { TerminalPaths.resolve($0, directory: directory) }) else { return nil }
        return { [weak session] in show(URL(fileURLWithPath: match.path), line: match.line, in: session) }
    }

    /// Found off the main thread: an image from long ago sits deep in a file of tens of megabytes.
    static func showPasted(_ number: Int, of agent: AgentState, in session: TerminalSession?) {
        pasted(number, of: agent) { file in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let file { show(file, line: nil, in: session) } else { NSSound.beep() }
                }
            }
        }
    }

    /// The file of an image sent to the agent; `done` is called on a background queue.
    static func pasted(_ number: Int, of agent: AgentState, done: @escaping @Sendable (URL?) -> Void) {
        let id = agent.sessionID, reported = agent.transcript
        DispatchQueue.global(qos: .userInitiated).async {
            var file: URL?
            if let transcript = ClaudeTranscript.file(sessionID: id, reported: reported) {
                file = ClaudeTranscript.pastedImage(number, transcript: transcript)
                if file == nil, let data = try? Data(contentsOf: transcript, options: .mappedIfSafe),
                   let image = ClaudeTranscript.image(number, in: data) {
                    let folder = TerminalSession.pastedImages
                    let copy = folder.appendingPathComponent("\(id)-\(number).\(image.type)")
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    if (try? image.data.write(to: copy)) != nil { file = copy }
                }
            }
            done(file)
        }
    }

    static func show(_ file: URL, line: Int?, in session: TerminalSession?) {
        guard let view = session?.shownView, let window = view.window else { return }
        show(file, line: line, over: window, near: window.convertToScreen(view.convert(view.bounds, to: nil)))
    }

    static func show(_ file: URL, line: Int?, over parent: NSWindow, near tile: NSRect) {
        current?.close()
        let panel: QuickView
        if TerminalPaths.imageExtensions.contains(file.pathExtension.lowercased()) {
            guard let image = NSImage(contentsOf: file), image.isValid else { NSSound.beep(); return }
            panel = QuickView(file: file, image: image, over: parent, near: tile)
        } else {
            guard let data = try? Data(contentsOf: file) else { NSSound.beep(); return }
            panel = QuickView(file: file, text: String(decoding: data, as: UTF8.self), line: line, over: parent, near: tile)
        }
        current = panel
        parent.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        NibApp.log("quick view \(file.path) line \(line ?? 0)")
    }

    private static let barHeight: CGFloat = 36

    /// The empty panel.
    private init(file: URL, size: NSSize, over parent: NSWindow, near tile: NSRect) {
        self.file = file
        let area = parent.frame
        // Centred on the terminal, where the click was, as far as the window allows.
        let margin: CGFloat = 16
        let x = max(area.minX + margin, min(tile.midX - size.width / 2, area.maxX - margin - size.width))
        super.init(contentRect: NSRect(x: x, y: area.midY - size.height / 2, width: size.width, height: size.height),
                   styleMask: [.borderless], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .utilityWindow
    }

    /// The whole image, at its own size where the window has room for it.
    private convenience init(file: URL, image: NSImage, over parent: NSWindow, near tile: NSRect) {
        let area = parent.frame, padding: CGFloat = 12
        let room = NSSize(width: max(420, area.width - 80) - padding * 2, height: max(320, area.height - 100) - Self.barHeight - padding)
        let scale = min(1, room.width / max(1, image.size.width), room.height / max(1, image.size.height))
        let shown = NSSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let size = NSSize(width: max(420, shown.width + padding * 2), height: max(160, shown.height + Self.barHeight + padding))
        self.init(file: file, size: size, over: parent, near: tile)
        let app = NSWorkspace.shared.urlForApplication(toOpen: file).map { FileManager.default.displayName(atPath: $0.path) }
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        let card = NSHostingView(rootView: QuickViewFrame(file: file, barHeight: Self.barHeight,
                                                          openTitle: app.map { String(localized: "Open in \($0)") }) { [weak self] in self?.openElsewhere() })
        card.frame = content.bounds
        content.addSubview(card)
        let view = NSImageView(image: image)
        view.imageScaling = .scaleProportionallyDown
        view.animates = true
        view.frame = NSRect(x: padding, y: padding, width: size.width - padding * 2, height: size.height - Self.barHeight - padding)
        content.addSubview(view)
        contentView = content
    }

    private convenience init(file: URL, text: String, line: Int?, over parent: NSWindow, near tile: NSRect) {
        let area = parent.frame
        let size = NSSize(width: min(780, max(420, area.width - 80)), height: min(900, max(320, area.height - 100)))
        self.init(file: file, size: size, over: parent, near: tile)
        let barHeight = Self.barHeight
        let webView = EditorPool.shared.take()
        self.webView = webView
        // Side by side in a plain view: a web view put inside the hosting view is drawn under the card's background.
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        let card = NSHostingView(rootView: QuickViewFrame(file: file, barHeight: barHeight, openTitle: String(localized: "Open in Tab")) { [weak self] in self?.openElsewhere() })
        card.frame = content.bounds
        content.addSubview(card)
        contentView = content
        webView.frame = NSRect(x: 1, y: 1, width: size.width - 2, height: size.height - barHeight - 1)
        webView.autoresizingMask = []
        webView.wantsLayer = true
        webView.layer?.cornerRadius = QuickViewFrame.radius - 1
        webView.layer?.maskedCorners = webView.isFlipped ? [.layerMinXMaxYCorner, .layerMaxXMaxYCorner] : [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        webView.layer?.masksToBounds = true
        content.addSubview(webView)

        let base = file.deletingLastPathComponent().path
        webView.onMessage = { [weak self] type, body in
            guard type == "open", let link = body["url"] as? String else { return }
            self?.close()
            EditorView.Coordinator.open(link, base: base)
        }
        webView.send("""
            nib.setImageSizes(sizes); nib.load(text, base, 0); nib.setMode('read');
            if (line > 1) nib.gotoLine(line);
            """, ["sizes": ImageSizes.scan(text, base: base), "text": text, "base": base, "line": line ?? 0])
        initialFirstResponder = webView
    }

    override var canBecomeKey: Bool { true }

    /// Any click outside, another window or another app: the look is over.
    override func resignKey() {
        super.resignKey()
        close()
    }

    override func cancelOperation(_ sender: Any?) { close() }

    override func close() {
        guard !closed else { return }
        closed = true
        if let webView {
            self.webView = nil
            webView.removeFromSuperview()
            webView.layer?.cornerRadius = 0
            webView.layer?.masksToBounds = false
            EditorPool.shared.recycle(webView)
        }
        if Self.current === self { Self.current = nil }
        let parent = parent
        let hadKeyboard = isKeyWindow
        parent?.removeChildWindow(self)
        super.close()
        if hadKeyboard { parent?.makeKey() }
    }

    /// A document in a tab, an image in its default app.
    private func openElsewhere() {
        let file = file, isImage = isImage
        close()
        if isImage { NSWorkspace.shared.open(file); return }
        TerminalSize.makeRoomForDocument()
        NSDocumentController.shared.openDocument(withContentsOf: file, display: true) { _, _, error in
            if let error { NSApp.presentError(error) }
        }
    }

    /// Asked by TerminalKeys before the web view and the menus see the key.
    func handle(_ pressed: Shortcut?, keyCode: UInt16) -> Bool {
        if keyCode == 53 || pressed == Shortcut("@w") { close(); return true }
        if keyCode == 36, pressed?.modifiers == .command { openElsewhere(); return true }
        return false
    }
}

/// The card: the file's name and folder, and the way into a tab. The page sits below the bar.
private struct QuickViewFrame: View {
    static let radius: CGFloat = 12
    let file: URL
    let barHeight: CGFloat
    /// nil: nothing opens this file.
    let openTitle: String?
    let open: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(file.lastPathComponent).fontWeight(.medium).layoutPriority(1)
                Text(NSString(string: file.deletingLastPathComponent().path).abbreviatingWithTildeInPath)
                    .foregroundStyle(.secondary).truncationMode(.head)
                Spacer(minLength: 12)
                if let openTitle {
                    Button(action: open) {
                        HStack(spacing: 5) {
                            Text(verbatim: openTitle)
                            Text(verbatim: "⌘↩").foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary).fixedSize()
                }
            }
            .font(.system(size: 12)).lineLimit(1)
            .padding(.horizontal, 16).frame(height: barHeight)
            Spacer(minLength: 0)
        }
        .background(AppSettings.shared.backgroundColor, in: shape)
        .overlay(shape.strokeBorder(Color(nsColor: .separatorColor)))
        .ignoresSafeArea()
    }
}
