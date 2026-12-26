import GhosttyTerminal
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// The chat view of a terminal tab running Claude Code (12-26): the same session shown as a conversation, with an input box
/// of its own. Claude Code goes on running in the terminal underneath: what it writes to its transcript is shown here
/// (ChatTail), what is written here is typed into it (send). Its questions, menus and settings are answered in the terminal.
@MainActor
final class ChatModel: ObservableObject {
    private(set) weak var session: TerminalSession?
    let textView = ChatTextView(usingTextLayoutManager: false)
    let page = ChatPage.make()
    /// Files that go with the message: images as images, the others by name.
    @Published var files: [URL] = []
    /// Files are being dragged over the chat.
    @Published private(set) var isDropping = false
    private var drags = 0
    @Published private(set) var folder = URL(fileURLWithPath: NSHomeDirectory())
    /// The web page of the folder's repository.
    @Published private(set) var repository: URL?
    @Published var textHeight: CGFloat = 0
    @Published var isEmpty = true
    /// The text has the width of the box, and the buttons a row of their own under it: from the second line on, until the
    /// box is empty again.
    @Published var isTall = false
    let voice = VoiceInput()
    @Published private(set) var sending = false
    /// Claude Code's input box was not there to type into.
    @Published var notReady = false
    /// What Claude asks, to be answered here (ChatMenu).
    @Published private(set) var menu: ChatMenu?
    @Published private(set) var mode: String?
    /// The menu was opened by the user (/model): it can be put away without that being an answer.
    @Published private(set) var isOwnMenu = false
    /// Commands offered for the "/…" being typed, and the one Return takes.
    @Published private(set) var offers: [ChatCommand] = []
    @Published var offered = 0
    private var commands: [ChatCommand] = []
    private var watching: Timer?
    private var answering = false
    /// Chosen in the menu, until Claude Code reports it (or something else).
    @Published private(set) var chosenModel: String?
    @Published private(set) var chosenEffort: String?
    private var choices: [String] = []
    private(set) lazy var side = SideChat(chat: self)
    /// Back to the chat once the question that brought the terminal up is answered.
    private(set) var returnsAfterAnswer = false

    private lazy var tail = ChatTail { [weak self] update in
        DispatchQueue.main.async { MainActor.assumeIsolated { self?.show(update) } }
    }
    private var shown = false
    private var retry: DispatchWorkItem?
    private var wantsEarlier = false

    init(session: TerminalSession) {
        self.session = session
        page.onMessage = { [weak self] type, body in self?.receive(type, body) }
        page.onFocus = { [weak self] in self?.session?.view.onFocusChange?($0) }
        textView.model = self
        textView.setUp()
    }

    // MARK: Reading

    /// On screen or not: a chat not looked at reads nothing.
    func setShown(_ on: Bool) {
        shown = on
        watching?.invalidate()
        watching = nil
        guard on else { retry?.cancel(); tail.close(); return }
        refresh()
        look()
        // Not every question is reported by a hook, and none says when it is gone: the terminal's screen does.
        watching = .scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
    }

    /// Reads off the terminal's screen what is asked and which mode is on.
    private func look() {
        guard let session, !answering, !sending, let screen = session.view.readText(lastLines: 1000) else { return }
        let menu = ChatMenu.read(screen)
        if menu != self.menu { self.menu = menu; if menu != nil { notReady = false } else { isOwnMenu = false } }
        if ChatInputBox.text(screen) != nil {
            let mode = ChatMode.read(screen)
            if mode != self.mode { self.mode = mode }
        }
    }

    var directory: String { session.map { TerminalStore.currentDirectory(of: $0) ?? $0.workingDirectory } ?? NSHomeDirectory() }

    /// Presses the number of an answer, if the question is still the one on screen.
    func answer(_ option: ChatMenu.Option) {
        guard let session, let asked = menu, !answering else { return }
        guard !option.isWritten else { answerInTerminal(); return }
        func current() -> ChatMenu? { session.view.readText(lastLines: 1000).flatMap(ChatMenu.read) }
        guard current() == asked else { look(); return }
        answering = true
        if asked.isNumbered { session.view.write(Data("\(option.number)".utf8)) }
        Task { @MainActor in
            if !asked.isNumbered, let now = current() {
                for _ in 0..<abs(option.number - now.selected) {
                    session.view.write(Data([0x1B, 0x5B, option.number > now.selected ? 0x42 : 0x41]))
                    try? await Task.sleep(for: .milliseconds(60))
                }
            }
            try? await Task.sleep(for: .milliseconds(350))
            // Some menus only move to the number: Return takes it once it is marked.
            if let now = current(), now == asked, now.selected == option.number {
                session.view.pressReturn()
                try? await Task.sleep(for: .milliseconds(250))
            }
            answering = false
            look()
        }
    }

    /// Esc: turns the question down.
    func dismissMenu() {
        guard let session, let asked = menu, !answering else { return }
        guard session.view.readText(lastLines: 1000).flatMap(ChatMenu.read) == asked else { look(); return }
        session.view.write(Data([0x1B]))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.look() }
    }

    /// A click beside a menu the user opened puts it away. A question of Claude's stays: closing it would be a no.
    func clickedBeside() {
        if isOwnMenu { dismissMenu() }
        closeOffers()
    }

    /// Starts listening, or stops.
    func dictate(file: URL? = nil) {
        textView.focus()
        if VoiceInput.isAvailable {
            if voice.state == .off { textView.beginVoice(); voice.start(file: file) } else { endVoice() }
            return
        }
        NSApp.sendAction(Selector(("startDictation:")), to: NSApp, from: textView)
    }

    func endVoice() {
        Task { await voice.finish(); textView.endVoice() }
    }

    /// ⇧Tab, as in the terminal.
    func nextMode() {
        guard let session, Self.box(session) != nil else { return }
        session.view.write(Data([0x1B, 0x5B, 0x5A]))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.look() }
    }

    func choose(model family: String) { chosenModel = family; choose("/model " + family) }
    func choose(effort level: String) { chosenEffort = level; choose("/effort " + level) }

    /// One after another: a second choice made while the first is being typed waits for it.
    private func choose(_ command: String) {
        choices.append(command)
        guard choices.count == 1 else { return }
        Task { @MainActor in
            var sent = true
            while sent, let next = choices.first {
                for _ in 0..<50 where sending { try? await Task.sleep(for: .milliseconds(100)) }
                sending = true
                sent = menu == nil
                if sent { sent = await Self.type(next, images: [], into: session) }
                sending = false
                if sent { try? await Task.sleep(for: .milliseconds(400)) }
                choices.removeFirst()
                look()
                // It may ask whether to go on with the switch.
                if menu != nil { isOwnMenu = true; break }
            }
            choices = []
            guard sent else { notReady = true; chosenModel = nil; chosenEffort = nil; return }
            // The report comes with the status line, a moment later.
            try? await Task.sleep(for: .seconds(4))
            if choices.isEmpty { chosenModel = nil; chosenEffort = nil }
        }
    }

    /// A command from a button: what is being written stays. Once more puts its menu away.
    func run(_ command: String) {
        if isOwnMenu { dismissMenu(); return }
        guard let session, !sending, menu == nil else { return }
        sending = true
        Task { @MainActor in
            let sent = await Self.type(command, images: [], into: session)
            try? await Task.sleep(for: .milliseconds(500))
            sending = false
            notReady = !sent
            look()
            isOwnMenu = sent && menu != nil
        }
    }

    // MARK: Commands

    func offer() {
        let text = textView.string
        if text == "/" || (text.hasPrefix("/") && commands.isEmpty) { commands = ChatCommand.all(home: FileManager.default.homeDirectoryForCurrentUser, directory: URL(fileURLWithPath: directory)) }
        let offers = ChatCommand.matching(text, in: commands)
        if offers != self.offers { self.offers = offers; offered = 0 }
    }

    /// Puts an offered command in the box, with room for what follows it.
    func take(_ command: ChatCommand) {
        textView.string = "/\(command.name) "
        textView.setSelectedRange(NSRange(location: textView.string.utf16.count, length: 0))
        textView.didChangeText()
        textView.focus()
    }

    func closeOffers() { offers = [] }

    func attach() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.directoryURL = URL(fileURLWithPath: directory)
        guard let window = textView.window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            self?.add(panel.urls)
        }
    }

    func add(_ files: [URL]) {
        self.files += files.filter { !self.files.contains($0) }
        textView.focus()
    }

    nonisolated static func isImage(_ file: URL) -> Bool { UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true }

    /// Another folder for this session, or one more it may work in.
    func chooseFolder(adding: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = adding ? folder.deletingLastPathComponent() : folder
        guard let window = textView.window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.use(url, adding: adding)
        }
    }

    /// The space after the path ends it: Claude Code offers the folders inside for one that is still being typed, and
    /// Return would take the first of them.
    func use(_ folder: URL, adding: Bool) { run((adding ? "/add-dir " : "/cd ") + folder.path + " ") }

    /// Leaving one view of the chat for the next one does not count as leaving.
    func dragged(over: Bool) {
        drags += 1
        if over { isDropping = true; return }
        let drags = drags
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in if self?.drags == drags { self?.isDropping = false } }
    }

    static func hasFiles(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            || (pasteboard.string(forType: .string) == nil && pasteboard.availableType(from: [.png, .tiff]) != nil)
    }

    /// The tab's agent changed: another session (/clear, /resume), at work or done.
    func refresh() {
        guard shown, let session else { return }
        page.send("chat.status(busy)", ["busy": session.agent?.phase == .working])
        let folder = URL(fileURLWithPath: directory)
        if folder != self.folder || repository == nil {
            self.folder = folder
            repository = ChatFolder.origin(folder).flatMap(GitLog.webURL)
        }
        page.send("chat.place(folder, branch)", ["folder": folder.lastPathComponent, "branch": ChatFolder.branch(folder) ?? ""])
        guard let agent = session.agentSession else { return }
        retry?.cancel()
        if let file = ClaudeTranscript.file(sessionID: agent.id, reported: session.agent?.transcript) {
            tail.open(file)
        } else {
            // A new session has no transcript until its first prompt.
            tail.close()
            show(ChatTail.Update(from: 0, tail: [], queued: [], more: false, whole: true))
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
            retry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
        }
    }

    private func show(_ update: ChatTail.Update) {
        guard shown else { return }
        let arguments: [String: Any] = ["from": update.from, "tail": update.tail.map(\.json), "queued": update.queued, "more": update.more]
        if wantsEarlier, update.whole {
            wantsEarlier = false
            page.send("chat.prepend(tail, queued, more)", arguments)
        } else {
            page.send("chat.set(from, tail, queued, more)", arguments)
        }
    }

    func applySettings() {
        page.send("chat.settings(s)", ["s": AppSettings.shared.javascriptPayload])
        textView.applyFont()
    }

    func receive(_ type: String, _ body: [String: Any]) {
        guard let session else { return }
        let directory = directory
        switch type {
        case "beside": clickedBeside()
        case "thumb":
            let show: @Sendable (Any, String?) -> Void = { [weak self] key, picture in
                nonisolated(unsafe) let key = key
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.page.send("chat.thumb(key, picture)", ["key": key, "picture": picture ?? ""]) } }
            }
            if let number = body["key"] as? Int, let agent = session.agent {
                QuickView.pasted(number, of: agent) { file in
                    guard let file else { return show(number, nil) }
                    FilePicture.make(file, side: 240) { show(number, $0.flatMap(FilePicture.dataURL)) }
                }
            } else if let path = body["key"] as? String, path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) {
                FilePicture.make(URL(fileURLWithPath: path), side: 240) { picture in
                    // Finder's icon for what has no picture: a folder, an archive.
                    show(path, (picture ?? NSWorkspace.shared.icon(forFile: path).cgImage(forProposedRect: nil, context: nil, hints: nil)).flatMap(FilePicture.dataURL))
                }
            }
        case "ask": side.open(about: body["text"] as? String)
        case "earlier":
            wantsEarlier = true
            tail.earlier()
        case "copy":
            guard let text = body["text"] as? String else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        case "paths":
            let paths = (body["paths"] as? [String] ?? []).filter { Self.locate($0, directory) != nil }
            if !paths.isEmpty { page.send("chat.exist(paths)", ["paths": paths]) }
        case "path":
            guard let path = body["path"] as? String, let found = Self.locate(path, directory) else { NSSound.beep(); return }
            open(found.url, line: found.line)
        case "link":
            guard let link = body["url"] as? String else { return }
            if let found = Self.locate(link.removingPercentEncoding ?? link, directory) { open(found.url, line: found.line) }
            else { EditorView.Coordinator.open(link, base: directory) }
        case "image":
            if let number = body["number"] as? Int, let agent = session.agent { QuickView.showPasted(number, of: agent, in: session) }
        default: break
        }
    }

    /// The file or folder a path in an answer names, and its line ("notes.md:12").
    private static func locate(_ written: String, _ directory: String) -> (url: URL, line: Int?)? {
        var path = written, line: Int?
        if let found = written.firstMatch(of: #/^(.+?):(\d+)(?:[:\-]\d+)?$/#) { path = String(found.output.1); line = Int(found.output.2) }
        path = NSString(string: path).expandingTildeInPath
        if path.hasPrefix("/") { return FileManager.default.fileExists(atPath: path) ? (URL(fileURLWithPath: path), line) : nil }
        if let file = TerminalPaths.resolve(path, directory: directory) { return (URL(fileURLWithPath: file), line) }
        let folder = URL(fileURLWithPath: directory).appendingPathComponent(path).standardizedFileURL
        return path.contains("/") && FileManager.default.fileExists(atPath: folder.path) ? (folder, nil) : nil
    }

    func preview(_ file: URL) { open(file, line: nil) }

    /// Documents and images at a glance; anything else is shown in Finder, not run.
    private func open(_ url: URL, line: Int?) {
        let kind = url.pathExtension.lowercased()
        if ["md", "markdown", "mdown"].contains(kind) || TerminalPaths.imageExtensions.contains(kind) {
            QuickView.show(url, line: line, in: session)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    // MARK: Writing

    var canSend: Bool { !sending && (!isEmpty || !files.isEmpty) }

    func send() {
        // Sent while speaking: with the last words.
        if voice.state == .listening {
            Task { await voice.finish(); textView.endVoice(); send() }
            return
        }
        guard canSend, let session else { return }
        guard session.agent?.phase != .needsApproval, menu == nil else { NSSound.beep(); return }
        closeOffers()
        let images = files.filter(Self.isImage)
        let text = ChatFiles.message(textView.string.trimmingCharacters(in: .whitespacesAndNewlines), files: files.filter { !Self.isImage($0) }.map(\.path))
        sending = true
        notReady = false
        Task { @MainActor in
            let sent = await Self.type(text, images: images, into: session)
            sending = false
            guard sent else {
                NibApp.log("chat not sent, screen:\n\(session.view.readText(lastLines: 1000) ?? "none")")
                notReady = true
                return
            }
            textView.clear()
            files = []
            // A command that opened a menu (/model, /resume): it is chosen from in the terminal.
            guard text.hasPrefix("/") else { return }
            try? await Task.sleep(for: .milliseconds(700))
            look()
            isOwnMenu = menu != nil
            if session.showsChat, menu == nil, Self.box(session) == nil { TerminalStore.shared.showChat(false, in: session) }
        }
    }

    private static func box(_ session: TerminalSession) -> String? {
        session.view.readText(lastLines: 1000).flatMap(ChatInputBox.text)
    }

    /// Types into Claude Code's input box and presses Return, once the box is there and shows what was typed (ChatInputBox).
    private static func type(_ text: String, images: [URL], into session: TerminalSession?) async -> Bool {
        guard let session else { return false }
        func wait(_ done: (String) -> Bool) async -> Bool {
            for _ in 0..<60 {
                if let box = box(session), done(box) { return true }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return false
        }
        func count(_ box: String) -> Int { box.components(separatedBy: "[Image#").count - 1 }
        guard let before = box(session) else { return false }
        for (index, image) in images.enumerated() {
            // The path of an image, pasted on its own, is taken as the image.
            session.view.pasteText(GhosttyTerminalView.shellEscaped(image.path))
            guard await wait({ count($0) > count(before) + index }) else { return false }
        }
        if !text.isEmpty {
            // In small pieces with ⌃J between lines: a long paste reaches Claude marked as text from somewhere else, not
            // as the user's own words.
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if index > 0 { session.view.write(Data([0x0A])) }
                var rest = line
                while !rest.isEmpty {
                    session.view.pasteText(String(rest.prefix(200)))
                    rest = rest.dropFirst(200)
                    try? await Task.sleep(for: .milliseconds(8))
                }
            }
            guard await wait({ ChatInputBox.holds(text, box: $0) }) else { return false }
        }
        session.view.pressReturn()
        // Return may have taken a file name offered for an @ in the text: once more sends it.
        guard !text.isEmpty else { return true }
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(50))
            guard let box = box(session), ChatInputBox.holds(text, box: box) else { return true }
        }
        session.view.pressReturn()
        return true
    }

    /// Esc, as in the terminal.
    func stop() {
        if menu != nil { dismissMenu(); return }
        guard session?.agent?.phase == .working else { return }
        session?.view.write(Data([0x1B]))
    }

    func answerInTerminal() {
        guard let session else { return }
        returnsAfterAnswer = true
        TerminalStore.shared.showChat(false, in: session)
    }

    func answered() { returnsAfterAnswer = false }

    /// Text handed over from the document (a selection, comments): into the box, not sent.
    func insert(_ text: String) {
        textView.insertText(text, replacementRange: textView.selectedRange())
        textView.focus()
    }

    /// Debug (NIB_CHAT): what the view shows, as two pictures.
    func snapshot(to path: String) {
        page.takeSnapshot(with: nil) { image, _ in
            guard let tiff = image?.tiffRepresentation else { return }
            try? NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + ".png"))
        }
        guard let pane = session?.chat, let bitmap = pane.bitmapImageRepForCachingDisplay(in: pane.bounds) else { return }
        pane.cacheDisplay(in: pane.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + "-box.png"))
    }

    /// Images from the clipboard or a drop: files as they are, pixels as a PNG copy.
    func take(_ pasteboard: NSPasteboard) -> Bool {
        let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !files.isEmpty {
            add(files)
            return true
        }
        guard pasteboard.string(forType: .string) == nil, let file = TerminalSession.saveImage(from: pasteboard) else { return false }
        add([file])
        return true
    }
}

/// The chat in the terminal tile, in the place of the terminal's view.
final class ChatPane: NSView {
    /// In pixels: a view in no window has no screen scale, so half of this in points on a Retina display.
    static let terminalSize = NSSize(width: 2600, height: 2000)
    let model: ChatModel

    init(session: TerminalSession) {
        model = ChatModel(session: session)
        super.init(frame: .zero)
        let host = NSHostingView(rootView: ChatArea(model: model, side: model.side))
        host.autoresizingMask = [.width, .height]
        addSubview(host)
        registerForDraggedTypes([.fileURL, .png, .tiff])
    }

    // Files dropped anywhere on the chat go with the message.
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard ChatModel.hasFiles(sender.draggingPasteboard) else { return [] }
        model.dragged(over: true)
        return .copy
    }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { model.dragged(over: false) }
    override func draggingEnded(_ sender: any NSDraggingInfo) { model.dragged(over: false) }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { model.take(sender.draggingPasteboard) }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        model.setShown(window != nil)
        if window == nil { model.endVoice() }
    }
}

/// The conversation, with the side chat to its right; in a narrow tile the side chat takes its place.
private struct ChatArea: View {
    let model: ChatModel
    @ObservedObject var side: SideChat

    var body: some View {
        GeometryReader { area in
            let narrow = area.size.width < 760
            HStack(spacing: 0) {
                ChatContent(model: model).overlay { DropSign(model: model) }
                    .frame(width: side.isOpen ? (narrow ? 0 : area.size.width - min(420, area.size.width * 0.42) - 1) : area.size.width).clipped()
                if side.isOpen {
                    if !narrow { Rectangle().fill(Color.primary.opacity(0.1)).frame(width: 1) }
                    SideChatView(side: side)
                }
            }
        }
    }
}

private struct ChatContent: View {
    @ObservedObject var model: ChatModel
    @ObservedObject private var store = TerminalStore.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var usage = UsageStore.shared

    var body: some View {
        let phase = model.session?.agent?.phase
        VStack(spacing: 0) {
            Hosted(view: model.page)
            VStack(spacing: 8) {
                if let menu = model.menu {
                    ViewThatFits(in: .vertical) {
                        MenuCard(menu: menu, model: model)
                        ScrollView { MenuCard(menu: menu, model: model) }
                    }
                } else if phase == .needsApproval {
                    bar(icon: "hand.raised.fill", tint: .orange, title: Text("Claude is waiting for your answer"),
                        detail: model.session?.agent?.approval, button: "Answer in Terminal") { model.answerInTerminal() }
                } else if model.notReady {
                    bar(icon: "exclamationmark.triangle.fill", tint: .orange, title: Text("Not sent. Claude’s input box is not on screen."),
                        detail: nil, button: "Show in Terminal") {
                        model.notReady = false
                        if let session = model.session { store.showChat(false, in: session) }
                    }
                }
                VoiceProblem(voice: model.voice)
                if !model.offers.isEmpty { OfferList(model: model) }
                box(working: phase == .working, blocked: phase == .needsApproval || model.menu != nil)
                footer
            }
            .frame(maxWidth: 760)
            .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 10)
            .frame(maxWidth: .infinity)
            .background(Color.clear.contentShape(Rectangle()).onTapGesture { model.clickedBeside() })
            .layoutPriority(1)
        }
        .onChange(of: store.revision) { model.refresh() }
    }

    /// The mode and the model Claude works with, under the box as small print.
    private var footer: some View {
        let session = model.session.flatMap { usage.sessions[$0.id] }
        return HStack(spacing: 14) {
            FolderMenu(model: model)
            Spacer(minLength: 8)
            if let mode = model.mode {
                FootButton(help: "Change Permission Mode") { model.nextMode() } label: { Text(verbatim: mode.prefix(1).uppercased() + mode.dropFirst()) }
            }
            if let name = session?.model {
                ModelMenu(model: model, name: name, effort: session?.effort)
            }
        }
        .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
        .padding(.horizontal, 12)
    }

    private func bar(icon: String, tint: Color, title: Text, detail: String?, button: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint)
            title.layoutPriority(1)
            if let detail { Text(verbatim: detail).foregroundStyle(.secondary).truncationMode(.middle) }
            Spacer(minLength: 8)
            Button(button, action: action).controlSize(.small).fixedSize()
        }
        .font(.system(size: 12)).lineLimit(1)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.opacity(0.1)))
    }

    private func box(working: Bool, blocked: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            if !model.files.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.files, id: \.self) { file in
                            FileChip(file: file, open: { model.preview(file) }, remove: { model.files.removeAll { $0 == file } })
                        }
                    }
                }
                .frame(height: 56)
            }
            BoxLayout(isTall: model.isTall || !model.files.isEmpty) {
                Button { model.attach() } label: {
                    Image(systemName: "plus").font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Attach Files…").accessibilityLabel(Text("Attach Files…"))
                Hosted(view: model.textView.scroll)
                    .frame(height: min(max(model.textHeight, 20), 220))
                    .overlay(alignment: .topLeading) {
                        if model.isEmpty {
                            Text("Message Claude, / for commands").font(.system(size: model.textView.size)).foregroundStyle(.tertiary)
                                .allowsHitTesting(false)
                        }
                    }
                    .padding(.vertical, 3)
                BoxButtons(model: model, voice: model.voice, working: working, blocked: blocked)
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 9)
        .background(shape.fill(Color(nsColor: .textBackgroundColor)).overlay(shape.fill(Color.primary.opacity(0.07))))
        .overlay(shape.strokeBorder(Color.primary.opacity(0.13)))
    }
}

/// Attach, the text, and the other buttons: in one row, or the text above the buttons. A layout and not two stacks: the
/// text view stays the same one and keeps the keyboard.
private struct BoxLayout: Layout {
    let isTall: Bool
    private static let gap: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 400, sizes = sizes(width, subviews)
        return CGSize(width: width, height: isTall ? sizes[1].height + Self.gap + max(sizes[0].height, sizes[2].height) : sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = sizes(bounds.width, subviews)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.maxY), anchor: .bottomLeading, proposal: ProposedViewSize(sizes[0]))
        subviews[1].place(at: CGPoint(x: bounds.minX + (isTall ? 4 : sizes[0].width + Self.gap), y: isTall ? bounds.minY : bounds.maxY),
                          anchor: isTall ? .topLeading : .bottomLeading, proposal: ProposedViewSize(sizes[1]))
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.maxY), anchor: .bottomTrailing, proposal: ProposedViewSize(sizes[2]))
    }

    private func sizes(_ width: CGFloat, _ subviews: Subviews) -> [CGSize] {
        let attach = subviews[0].sizeThatFits(.unspecified)
        // The waveform takes what is there, in its own row or beside the text.
        let buttons = subviews[2].sizeThatFits(ProposedViewSize(width: isTall ? width - attach.width - Self.gap : width * 0.5, height: nil))
        let text = isTall ? width - 8 : max(0, width - attach.width - buttons.width - 2 * Self.gap)
        return [attach, subviews[1].sizeThatFits(ProposedViewSize(width: text, height: nil)), buttons]
    }
}

private struct BoxButtons: View {
    @ObservedObject var model: ChatModel
    @ObservedObject var voice: VoiceInput
    let working: Bool
    let blocked: Bool

    var body: some View {
        let speaking = voice.state == .listening || voice.state == .ending
        HStack(spacing: 8) {
            if speaking {
                Waveform(levels: voice.levels).frame(maxWidth: .infinity).frame(height: 22).accessibilityHidden(true)
                RoundButton(symbol: "stop.fill", help: "Stop Dictation", filled: false) { model.dictate() }.disabled(voice.state == .ending)
            } else {
                Button { model.dictate() } label: {
                    Image(systemName: voice.state == .starting ? "mic.fill" : "mic").font(.system(size: 14))
                        .foregroundStyle(voice.state == .starting ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                        .frame(width: 26, height: 26)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.accentColor.opacity(voice.state == .starting ? 0.18 : 0)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Dictate").accessibilityLabel(Text("Dictate"))
                .contextMenu {
                    if VoiceInput.isAvailable {
                        Section("Spoken Language") {
                            ForEach(Self.languages, id: \.self) { language in
                                Toggle(isOn: Binding(get: { VoiceInput.language == language }, set: { _ in VoiceInput.language = language })) {
                                    Text(verbatim: Locale.current.localizedString(forIdentifier: language) ?? language)
                                }
                            }
                        }
                    }
                }
                if working { RoundButton(symbol: "stop.fill", help: "Stop", filled: false) { model.stop() } }
            }
            if speaking || !working || model.canSend {
                RoundButton(symbol: "arrow.up", help: "Send", filled: true) { model.send() }
                    .disabled(!model.canSend || blocked || voice.state == .ending)
            }
        }
    }

    /// The user's languages, English, which most write code in, and the one chosen.
    private static var languages: [String] {
        var all = VoiceInput.languages
        if !all.contains(where: { $0.hasPrefix("en") }) { all.append("en_US") }
        if !all.contains(VoiceInput.language) { all.append(VoiceInput.language) }
        return all
    }
}

/// How loud it was, running from right to left: a dot for silence, a bar for a voice.
private struct Waveform: View {
    let levels: [Float]

    var body: some View {
        Canvas { context, size in
            for (index, level) in levels.reversed().enumerated() {
                let x = size.width - CGFloat(index) * 5 - 2
                guard x >= 0 else { break }
                let height = max(2, CGFloat(level) * size.height)
                context.fill(Path(roundedRect: CGRect(x: x, y: (size.height - height) / 2, width: 2, height: height), cornerRadius: 1), with: .color(.secondary))
            }
        }
    }
}

/// Why nothing is heard, over the box until it is closed or tried again.
private struct VoiceProblem: View {
    @ObservedObject var voice: VoiceInput

    var body: some View {
        if let problem = voice.problem {
            HStack(spacing: 8) {
                Image(systemName: "mic.slash.fill").foregroundStyle(.orange)
                switch problem {
                case .noMicrophone: Text("Nib may not use the microphone.")
                case .noLanguage: Text("This language cannot be dictated on this Mac.")
                case .failed: Text("Dictation did not start.")
                }
                Spacer(minLength: 8)
                if problem == .noMicrophone, let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    Button("Open System Settings") { NSWorkspace.shared.open(settings) }.controlSize(.small).fixedSize()
                }
                Button { voice.problem = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("Close").accessibilityLabel(Text("Close"))
            }
            .font(.system(size: 12)).lineLimit(1)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.1)))
        }
    }
}

/// The model and how hard it thinks, chosen from a menu right where they are shown. What is chosen stands at once; the
/// command is typed behind it.
private struct ModelMenu: View {
    @ObservedObject var model: ChatModel
    let name: String
    let effort: String?
    @State private var hovering = false

    var body: some View {
        let name = model.chosenModel?.capitalized ?? name, effort = model.chosenEffort ?? effort
        Menu {
            Section("Model") {
                // By family: Claude Code takes these names for the latest of each.
                ForEach(["fable", "opus", "sonnet", "haiku"], id: \.self) { family in
                    let isOn = name.lowercased().hasPrefix(family)
                    Toggle(isOn: Binding(get: { isOn }, set: { _ in if !isOn { model.choose(model: family) } })) {
                        Text(verbatim: isOn ? name : family.capitalized)
                    }
                }
            }
            Section("Effort") {
                ForEach(["low", "medium", "high", "xhigh", "max"], id: \.self) { level in
                    Toggle(isOn: Binding(get: { effort == level }, set: { _ in if effort != level { model.choose(effort: level) } })) {
                        Text(verbatim: Self.title(level))
                    }
                }
            }
            Divider()
            Button("More Models…") { model.run("/model") }
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: name).foregroundStyle(.primary)
                if let effort { Text(verbatim: Self.title(effort)) }
            }
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(hovering ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .padding(.horizontal, -6).onHover { hovering = $0 }
        .disabled(model.menu != nil && !model.isOwnMenu)
        .help("Change Model")
    }

    private static func title(_ level: String) -> String { level == "xhigh" ? "Extra high" : level.capitalized }
}

/// The folder Claude works in, and what can be done with it.
private struct FolderMenu: View {
    @ObservedObject var model: ChatModel
    @State private var hovering = false

    var body: some View {
        Menu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.folder]) }
            if let page = model.repository {
                Button(page.host() == "github.com" ? "Open Repository on GitHub" : "Open Repository in Browser") { NSWorkspace.shared.open(page) }
            }
            Divider()
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(model.folder.path, forType: .string)
            }
            Button("Change Folder…") { model.chooseFolder(adding: false) }.disabled(model.menu != nil)
            Button("Add Folder…") { model.chooseFolder(adding: true) }.disabled(model.menu != nil)
            Divider()
            Button("Open in New Terminal Tab") { TerminalStore.shared.newTab(in: model.textView.window) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "folder")
                Text(verbatim: model.folder.lastPathComponent).truncationMode(.middle)
            }
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(hovering ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .padding(.horizontal, -6).onHover { hovering = $0 }
        .help(model.folder.path)
    }
}

private struct FootButton<Content: View>: View {
    let help: LocalizedStringKey
    let action: () -> Void
    @ViewBuilder let label: Content
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            label.padding(.horizontal, 6).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(hovering ? 0.08 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).padding(.horizontal, -6).onHover { hovering = $0 }.help(help)
    }
}

/// A row that lights up under the pointer.
private struct RowButton<Content: View>: View {
    var marked = false
    let action: () -> Void
    @ViewBuilder let label: Content
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            label.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(hovering || marked ? 0.09 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
    }
}

private struct Card: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content
            .background(shape.fill(Color(nsColor: .textBackgroundColor)).overlay(shape.fill(Color.primary.opacity(0.05))))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.13)))
    }
}

/// Claude's question with its answers as buttons; their numbers work as keys while nothing is being written.
private struct MenuCard: View {
    let menu: ChatMenu
    @ObservedObject var model: ChatModel

    var body: some View {
        let own = model.isOwnMenu && !menu.body.isEmpty && !menu.body.contains("\n")
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                // Of a menu the user opened, the first line is its name; what stands right above the answers is a remark.
                Text(verbatim: own ? menu.body : menu.question).font(.system(size: 14, weight: .semibold)).textSelection(.enabled)
                Spacer(minLength: 8)
                FootButton(help: "Answer in Terminal") { model.answerInTerminal() } label: { Image(systemName: "apple.terminal").foregroundStyle(.secondary) }
                    .accessibilityLabel(Text("Answer in Terminal"))
                if model.isOwnMenu {
                    FootButton(help: "Close") { model.dismissMenu() } label: { Image(systemName: "xmark").foregroundStyle(.secondary) }
                        .padding(.leading, 12).accessibilityLabel(Text("Close"))
                }
            }
            .padding(.horizontal, 10)
            if own {
                Text(verbatim: menu.question).font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 10)
            } else if !menu.body.isEmpty {
                ScrollView {
                    Text(verbatim: menu.body).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                .frame(maxHeight: 180).fixedSize(horizontal: false, vertical: true)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
                .padding(.horizontal, 10)
            }
            VStack(spacing: 1) {
                ForEach(menu.options, id: \.number) { option in
                    RowButton(action: { model.answer(option) }) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(verbatim: "\(option.number)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                                .frame(width: 18, height: 18).background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: option.label)
                                if !option.detail.isEmpty { Text(verbatim: option.detail).font(.system(size: 12)).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
            }
        }
        .font(.system(size: 13)).padding(.horizontal, 6).padding(.top, 12).padding(.bottom, 6)
        .modifier(Card())
    }
}

/// The commands a "/" stands for: arrows and Return, or a click.
private struct OfferList: View {
    @ObservedObject var model: ChatModel

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(Array(model.offers.enumerated()), id: \.element.name) { index, command in
                        RowButton(marked: index == model.offered, action: { model.take(command) }) {
                            HStack(spacing: 12) {
                                Text(verbatim: "/" + command.name).fixedSize()
                                Text(verbatim: command.detail).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .id(index)
                    }
                }
                .padding(6)
            }
            .frame(height: min(CGFloat(model.offers.count) * 31 + 12, 260))
            .onChange(of: model.offered) { _, index in reader.scrollTo(index) }
        }
        .font(.system(size: 13))
        .modifier(Card())
    }
}

struct RoundButton: View {
    let symbol: String
    let help: LocalizedStringKey
    let filled: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(filled && enabled ? Color.white : enabled ? Color.primary : Color.secondary)
                .frame(width: 26, height: 26)
                .background(shape.fill(filled && enabled ? Color(red: 0.78, green: 0.36, blue: 0.22) : Color.primary.opacity(0.1)))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(Text(help))
    }
}

/// A file that goes with the message: a picture of it, and its name unless it is an image.
private struct FileChip: View {
    let file: URL
    let open: () -> Void
    let remove: () -> Void
    @State private var picture: NSImage?
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous), isImage = ChatModel.isImage(file)
        HStack(spacing: 8) {
            Group {
                if let picture { Image(nsImage: picture).resizable().aspectRatio(contentMode: isImage ? .fill : .fit) }
                else { Image(nsImage: NSWorkspace.shared.icon(forFile: file.path)).resizable().aspectRatio(contentMode: .fit) }
            }
            .frame(width: isImage ? 56 : 40, height: isImage ? 56 : 40)
            .clipShape(RoundedRectangle(cornerRadius: isImage ? 9 : 4, style: .continuous))
            .overlay {
                if FilePicture.isMovie(file) {
                    Image(systemName: "play.circle.fill").font(.system(size: 18)).symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.55))
                }
            }
            if !isImage {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: file.lastPathComponent).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: FilePicture.kind(file)).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: 150, alignment: .leading).fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.leading, isImage ? 0 : 8).padding(.trailing, isImage ? 0 : 22)
        .frame(height: 56)
        .background(shape.fill(Color.primary.opacity(0.05)))
        .overlay(shape.strokeBorder(Color.primary.opacity(0.12)))
        .contentShape(shape)
        .onTapGesture(perform: open)
        .overlay(alignment: .topTrailing) {
            Button(action: remove) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 14)).symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6))
            }
            .buttonStyle(.plain).padding(3).opacity(hovering ? 1 : 0)
            .accessibilityLabel(Text("Remove"))
        }
        .onHover { hovering = $0 }
        .help(file.path)
        .task(id: file) {
            picture = await withCheckedContinuation { done in FilePicture.make(file, side: 56) { done.resume(returning: $0.map { NSImage(cgImage: $0, size: .zero) }) } }
        }
    }
}

/// Small pictures of files, as Finder shows them: an image, a frame of a video, the first page of a document.
enum FilePicture {
    static func make(_ file: URL, side: CGFloat, done: @escaping @Sendable (CGImage?) -> Void) {
        let request = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: side, height: side), scale: 2, representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { picture, _ in done(picture?.cgImage) }
    }

    static func dataURL(_ image: CGImage) -> String? {
        NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]).map { "data:image/png;base64," + $0.base64EncodedString() }
    }

    static func isMovie(_ file: URL) -> Bool { UTType(filenameExtension: file.pathExtension)?.conforms(to: .audiovisualContent) == true }

    static func kind(_ file: URL) -> String {
        var isFolder: ObjCBool = false
        FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder)
        return isFolder.boolValue || file.pathExtension.isEmpty ? (isFolder.boolValue ? String(localized: "Folder") : String(localized: "File")) : file.pathExtension.uppercased()
    }
}

/// Over the chat while files are dragged onto it.
private struct DropSign: View {
    @ObservedObject var model: ChatModel

    var body: some View {
        ZStack {
            if model.isDropping {
                let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                Color(nsColor: .windowBackgroundColor).opacity(0.75)
                VStack(spacing: 10) {
                    Image(systemName: "arrow.down.doc").font(.system(size: 28, weight: .light))
                    Text("Drop to add to your message").font(.system(size: 14, weight: .medium))
                }
                .foregroundStyle(Color.accentColor)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(shape.fill(Color.accentColor.opacity(0.08)))
                .overlay(shape.strokeBorder(Color.accentColor.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [7, 5])))
                .padding(12)
            }
        }
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.12), value: model.isDropping)
    }
}

/// A view made and kept outside SwiftUI.
struct Hosted: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ view: NSView, context: Context) {}
}

/// Where a message is written: Return sends, ⇧Return or ⌥Return starts a line, Esc stops Claude.
final class ChatTextView: NSTextView {
    weak var model: ChatModel?
    let scroll = NSScrollView()
    private var wantsFocus = false
    private(set) var size: CGFloat = 14

    func setUp() {
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        drawsBackground = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = true
        isVerticallyResizable = true
        isHorizontallyResizable = false
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        autoresizingMask = [.width]
        scroll.documentView = self
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        setAccessibilityLabel(String(localized: "Message Claude, / for commands"))
        applyFont()
    }

    func applyFont() {
        size = max(11, AppSettings.shared.fontSize - 2)
        font = .systemFont(ofSize: size)
        textColor = .labelColor
        measure()
    }

    /// What is being heard: where it stands in the text. Its last part, still a guess, is grey.
    private var heard: NSRange?

    func beginVoice() {
        unmarkText()
        heard = selectedRange()
        model?.voice.onText = { [weak self] in self?.hear($0, isFinal: $1) }
        measure()
    }

    private func hear(_ text: String, isFinal: Bool) {
        guard let range = heard, let storage = textStorage, range.upperBound <= storage.length else { return }
        // Guesses go past undo; what stays is typed in, to be undone as one.
        storage.replaceCharacters(in: range, with: "")
        let place = NSRange(location: range.location, length: 0)
        if isFinal {
            hearing = true
            insertText(text, replacementRange: place)
            hearing = false
            storage.setAttributes(plain, range: NSRange(location: place.location, length: text.utf16.count))
            heard = NSRange(location: place.location + text.utf16.count, length: 0)
        } else {
            let slanted = NSFontManager.shared.convert(.systemFont(ofSize: size), toHaveTrait: .italicFontMask)
            storage.insert(NSAttributedString(string: text, attributes: [.font: slanted, .obliqueness: 0.15, .foregroundColor: NSColor.secondaryLabelColor]), at: place.location)
            heard = NSRange(location: place.location, length: text.utf16.count)
        }
        setSelectedRange(NSRange(location: heard?.upperBound ?? 0, length: 0))
        typingAttributes = plain
        didChangeText()
        scrollRangeToVisible(selectedRange())
    }
    private var hearing = false
    private var plain: [NSAttributedString.Key: Any] { [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.labelColor] }

    /// A guess still there stays as it is.
    func endVoice() {
        guard let range = heard else { return }
        if range.length > 0, let storage = textStorage, range.upperBound <= storage.length { hear((storage.string as NSString).substring(with: range), isFinal: true) }
        heard = nil
        measure()
    }

    /// The same for what is not typed (cut, a drop): done again once listening has ended.
    override func shouldChangeText(in range: NSRange, replacementString: String?) -> Bool {
        if heard != nil, !hearing {
            endVoice()
            model?.endVoice()
            return false
        }
        return super.shouldChangeText(in: range, replacementString: replacementString)
    }

    func clear() {
        heard = nil
        string = ""
        didChangeText()
    }

    override func didChangeText() {
        super.didChangeText()
        measure()
        model?.offer()
    }

    /// A digit answers Claude's question while nothing is being written.
    override func keyDown(with event: NSEvent) {
        if string.isEmpty, !hasMarkedText(), let model, let menu = model.menu, event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
           let number = Int(event.characters ?? ""), let option = menu.options.first(where: { $0.number == number }) {
            model.answer(option)
            return
        }
        // Typing while speaking: what was heard so far stays, and listening ends. Return and Esc have their own say in it.
        if heard != nil, event.modifierFlags.isDisjoint(with: [.command, .control]), ![36, 53, 76].contains(event.keyCode) { endVoice(); model?.endVoice() }
        super.keyDown(with: event)
    }

    /// Text being composed by an input method counts: the placeholder makes way for it.
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        measure()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let width = frame.width
        super.setFrameSize(newSize)
        if width != newSize.width { DispatchQueue.main.async { self.measure() } }
    }

    private func measure() {
        guard let layoutManager, let textContainer, let model else { return }
        layoutManager.ensureLayout(for: textContainer)
        let height = ceil(max(layoutManager.usedRect(for: textContainer).height, layoutManager.defaultLineHeight(for: font ?? .systemFont(ofSize: size))))
        if model.textHeight != height { model.textHeight = height }
        if model.isEmpty != string.isEmpty { model.isEmpty = string.isEmpty }
        let isTall = model.isTall ? !string.isEmpty || heard != nil : heard != nil || height > size * 2
        if model.isTall != isTall { model.isTall = isTall }
    }

    override func doCommand(by selector: Selector) {
        if let model, model.offers.indices.contains(model.offered) {
            let command = model.offers[model.offered]
            switch selector {
            case #selector(moveUp(_:)): model.offered = max(0, model.offered - 1); return
            case #selector(moveDown(_:)): model.offered = min(model.offers.count - 1, model.offered + 1); return
            case #selector(insertTab(_:)): model.take(command); return
            case #selector(insertNewline(_:)) where string != "/" + command.name: model.take(command); return
            case #selector(cancelOperation(_:)): model.closeOffers(); return
            default: break
            }
        }
        if selector == #selector(insertBacktab(_:)) { model?.nextMode(); return }
        switch selector {
        case #selector(insertNewline(_:)):
            let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
            if shift { insertNewlineIgnoringFieldEditor(nil) } else { model?.send() }
        case #selector(cancelOperation(_:)): if heard != nil { model?.endVoice() } else { model?.stop() }
        default: super.doCommand(by: selector)
        }
    }

    override func paste(_ sender: Any?) {
        if heard != nil { endVoice(); model?.endVoice() }
        if model?.take(.general) != true { pasteAsPlainText(sender) }
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string, .fileURL, .png, .tiff] }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard ChatModel.hasFiles(sender.draggingPasteboard) else { return super.draggingEntered(sender) }
        model?.dragged(over: true)
        return .copy
    }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        ChatModel.hasFiles(sender.draggingPasteboard) ? .copy : super.draggingUpdated(sender)
    }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        super.draggingExited(sender)
        model?.dragged(over: false)
    }
    override func draggingEnded(_ sender: any NSDraggingInfo) {
        super.draggingEnded(sender)
        model?.dragged(over: false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if model?.take(sender.draggingPasteboard) == true { focus(); return true }
        return super.performDragOperation(sender)
    }

    /// The keyboard comes here, at once or when the view is on screen.
    func focus() {
        if let window { window.makeFirstResponder(self) } else { wantsFocus = true }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, wantsFocus else { return }
        wantsFocus = false
        DispatchQueue.main.async { self.window?.makeFirstResponder(self) }
    }

    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took { model?.session?.view.onFocusChange?(true) }
        return took
    }

    override func resignFirstResponder() -> Bool {
        let left = super.resignFirstResponder()
        if left { model?.session?.view.onFocusChange?(false) }
        return left
    }
}

/// The page the conversation is drawn in (Web/src/chat.js).
final class ChatPage: WKWebView {
    var onMessage: ((String, [String: Any]) -> Void)?
    var onFocus: ((Bool) -> Void)?
    private var booted = false
    private var waiting: [(String, [String: Any])] = []

    static func make() -> ChatPage {
        let config = WKWebViewConfiguration()
        let router = Router()
        config.userContentController.add(router, name: "chat")
        let words: [String: String] = [
            "ask": String(localized: "Ask in Side Chat"), "locale": Bundle.main.preferredLocalizations.first ?? "en",
            "earlier": String(localized: "Show Earlier Messages"), "copy": String(localized: "Copy"), "copied": String(localized: "Copied"),
            "working": String(localized: "Working"), "join": String(localized: ", ", comment: "between the parts of: Ran 2 commands, read a file"),
            "command": String(localized: "Ran %d commands"), "command1": String(localized: "Ran a command"),
            "read": String(localized: "Read %d files"), "read1": String(localized: "Read a file"),
            "edit": String(localized: "Edited %d files"), "edit1": String(localized: "Edited a file"),
            "search": String(localized: "Searched %d times"), "search1": String(localized: "Searched once"),
            "agent": String(localized: "Ran %d agents"), "agent1": String(localized: "Ran an agent"),
            "tool": String(localized: "Used %d tools"), "tool1": String(localized: "Used a tool"), "queued": String(localized: "Queued"),
            "interrupted": String(localized: "Interrupted"), "compacted": String(localized: "Earlier conversation summarized"),
        ]
        let start: [String: Any] = ["words": words, "settings": AppSettings.shared.javascriptPayload]
        if let data = try? JSONSerialization.data(withJSONObject: start) {
            config.userContentController.addUserScript(WKUserScript(source: "window.__chat = \(String(decoding: data, as: UTF8.self));",
                                                                    injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let page = ChatPage(frame: .zero, configuration: config)
        router.page = page
        page.unregisterDraggedTypes()
        page.navigationDelegate = router
        page.setValue(false, forKey: "drawsBackground")
        page.load()
        return page
    }

    /// What is dragged over the page is for the pane around it (ChatPane).
    override func registerForDraggedTypes(_ newTypes: [NSPasteboard.PasteboardType]) {}

    private func load() {
        booted = false
        guard let folder = Bundle.main.resourceURL?.appendingPathComponent("Editor") else { return }
        loadFileURL(folder.appendingPathComponent("chat.html"), allowingReadAccessTo: folder)
    }

    func send(_ script: String, _ arguments: [String: Any]) {
        guard booted else { waiting.append((script, arguments)); return }
        callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page)
    }

    fileprivate func receive(_ type: String, _ body: [String: Any]) {
        guard type == "boot" else { onMessage?(type, body); return }
        booted = true
        let calls = waiting
        waiting = []
        for (script, arguments) in calls { send(script, arguments) }
    }

    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took { onFocus?(true) }
        return took
    }

    override func resignFirstResponder() -> Bool {
        let left = super.resignFirstResponder()
        if left { onFocus?(false) }
        return left
    }

    private final class Router: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        weak var page: ChatPage?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            page?.receive(type, body)
        }

        /// Only the page itself is loaded here; links go through its messages.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            action.request.url?.isFileURL == true && action.request.url?.lastPathComponent == "chat.html" ? .allow : .cancel
        }
    }
}
