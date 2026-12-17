import GhosttyTerminal
import SwiftUI
import WebKit

/// A glance at a Markdown file named in an agent's output: click its path in the terminal and it opens rendered, over
/// the window; Esc, ⌘W or a click anywhere else puts it away. No tab, no document, nothing to save. ⌘↩ opens it in a tab.
/// It borrows the spare editor engine (EditorPool) and gives it back, so a look costs no web process of its own.
final class QuickView: NSPanel {
    private static var current: QuickView?
    private let file: URL
    private var webView: EditorWebView?

    /// For a plain click in an agent's terminal: what to do instead of passing the click on, nil when no Markdown file is there.
    static func action(for click: GhosttyTerminalView.ClickedText, in session: TerminalSession) -> (() -> Void)? {
        guard session.runsClaude || session.agent?.alive == true else { return nil }
        let directory = TerminalStore.currentDirectory(of: session) ?? session.workingDirectory
        guard let match = TerminalPaths.match(rows: click.rows, row: click.row, offset: click.offset,
                                              resolve: { TerminalPaths.resolve($0, directory: directory) }) else { return nil }
        return { [weak session] in
            guard let view = session?.view, let window = view.window else { return }
            show(URL(fileURLWithPath: match.path), line: match.line, over: window, near: window.convertToScreen(view.convert(view.bounds, to: nil)))
        }
    }

    static func show(_ file: URL, line: Int?, over parent: NSWindow, near tile: NSRect) {
        current?.close()
        guard let data = try? Data(contentsOf: file) else { NSSound.beep(); return }
        let panel = QuickView(file: file, text: String(decoding: data, as: UTF8.self), line: line, over: parent, near: tile)
        current = panel
        parent.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        NibApp.log("quick view \(file.path) line \(line ?? 0)")
    }

    private init(file: URL, text: String, line: Int?, over parent: NSWindow, near tile: NSRect) {
        self.file = file
        let area = parent.frame
        let size = NSSize(width: min(780, max(420, area.width - 80)), height: min(900, max(320, area.height - 100)))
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

        let barHeight: CGFloat = 36
        let webView = EditorPool.shared.take()
        self.webView = webView
        // Side by side in a plain view: a web view put inside the hosting view is drawn under the card's background.
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        let card = NSHostingView(rootView: QuickViewFrame(file: file, barHeight: barHeight) { [weak self] in self?.openInTab() })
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
        guard let webView else { return }
        self.webView = nil
        webView.removeFromSuperview()
        webView.layer?.cornerRadius = 0
        webView.layer?.masksToBounds = false
        EditorPool.shared.recycle(webView)
        if Self.current === self { Self.current = nil }
        let parent = parent
        let hadKeyboard = isKeyWindow
        parent?.removeChildWindow(self)
        super.close()
        if hadKeyboard { parent?.makeKey() }
    }

    private func openInTab() {
        let file = file
        close()
        TerminalSize.makeRoomForDocument()
        NSDocumentController.shared.openDocument(withContentsOf: file, display: true) { _, _, error in
            if let error { NSApp.presentError(error) }
        }
    }

    /// Asked by TerminalKeys before the web view and the menus see the key.
    func handle(_ pressed: Shortcut?, keyCode: UInt16) -> Bool {
        if keyCode == 53 || pressed == Shortcut("@w") { close(); return true }
        if keyCode == 36, pressed?.modifiers == .command { openInTab(); return true }
        return false
    }
}

/// The card: the file's name and folder, and the way into a tab. The page sits below the bar.
private struct QuickViewFrame: View {
    static let radius: CGFloat = 12
    let file: URL
    let barHeight: CGFloat
    let open: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(file.lastPathComponent).fontWeight(.medium).layoutPriority(1)
                Text(NSString(string: file.deletingLastPathComponent().path).abbreviatingWithTildeInPath)
                    .foregroundStyle(.secondary).truncationMode(.head)
                Spacer(minLength: 12)
                Button(action: open) {
                    HStack(spacing: 5) {
                        Text("Open in Tab")
                        Text(verbatim: "⌘↩").foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).fixedSize()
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
