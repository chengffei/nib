import SwiftUI

/// All preferences. Changing any one saves immediately and pushes to every open editor.
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    /// Light, dark or whichever macOS shows, for every part of the window: document, sidebar, terminal, title bar (12-10).
    /// Custom CSS themes and the warm paper theme were removed: they styled the document alone and the rest of the window
    /// could not follow, which read as two apps in one window. Following the system went with them, and is back (12-23)
    /// now that everything takes its colours from the app's appearance.
    enum Theme: String, CaseIterable, Identifiable {
        case system, light, dark
        var id: String { rawValue }
        var label: LocalizedStringKey {
            switch self {
            case .system: "Follow System"
            case .light: "Light"
            case .dark: "Dark"
            }
        }

        /// The saved value. Paper was a light theme of an earlier version; nothing saved follows the system.
        static func migrated(_ stored: String?) -> Theme {
            switch stored {
            case "dark": .dark
            case "light", "paper": .light
            default: .system
            }
        }
    }

    static let systemFont = "system"
    static let serifFont = "serif"
    static let fontSizeRange = 11.0...28.0

    @Published var theme: Theme { didSet { changed("theme", theme.rawValue) } }
    /// What the app shows now, whichever way it was chosen.
    var isDark: Bool { NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    private var appearanceWatch: NSKeyValueObservation?
    /// "system", "serif", or an installed font family name.
    @Published var bodyFont: String { didSet { changed("bodyFont", bodyFont) } }
    @Published var monoFont: String { didSet { changed("monoFont", monoFont) } }
    /// The terminal's font family and size (Settings › Terminal, 12-10). Defaults match Otty: Menlo at 14 pt.
    @Published var terminalFont: String { didSet { changed("terminalFont", terminalFont) } }
    @Published var terminalFontSize: Double { didSet { changed("terminalFontSize", terminalFontSize) } }
    /// The face of the family used for regular text, by its style name ("Light", "SemiBold"); empty for the regular one (12-16).
    @Published var terminalFontWeight: String { didSet { changed("terminalFontWeight", terminalFontWeight) } }
    static let terminalFontSizeRange = 11.0...18.0
    /// Scrollback kept per terminal tab, in megabytes (12-14). Ghostty's default is 10; 2 holds hours of agent output
    /// and keeps a handful of tabs under 10 MB together. Applied to tabs opened from then on.
    @Published var terminalScrollback: Double { didSet { UserDefaults.standard.set(terminalScrollback, forKey: "terminalScrollbackMB") } }
    static let terminalScrollbackRange = 1.0...10.0
    @Published var fontSize: Double { didSet { changed("fontSize", fontSize) } }
    @Published var lineHeight: Double { didSet { changed("lineHeight", lineHeight) } }
    /// Text column width, as a multiple of the font size.
    @Published var contentWidth: Double { didSet { changed("contentWidth", contentWidth) } }
    /// Which mode to open a document in: "read", "edit", "source". An empty document always opens in edit.
    @Published var openMode: String { didSet { changed("openMode", openMode) } }
    /// Title bar and tile colour: same as the body background, not the default system grey. Dark is a step deeper than
    /// the system's #1e1e1e, over a canvas deeper still (CanvasView).
    var chromeColor: NSColor { Self.page }
    private static let page = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0x1a / 255.0, green: 0x1a / 255.0, blue: 0x1c / 255.0, alpha: 1) : .textBackgroundColor
    }

    /// The title bar draws nothing and the content runs up under it: the cards carry their own bars, and the traffic lights
    /// sit in the one in the corner (12-16: a bar across the window read as the whole app's, though its tabs switched only
    /// the document).
    static func applyChrome(_ window: NSWindow? = nil) {
        let color = shared.chromeColor
        let targets = window.map { [$0] } ?? (NSApp?.windows ?? []).filter { $0 is GroupWindow || $0 is TerminalWindow }
        for target in targets {
            target.backgroundColor = color
            target.titlebarAppearsTransparent = true
            target.titlebarSeparatorStyle = .none
            if !target.styleMask.contains(.fullSizeContentView) { target.styleMask.insert(.fullSizeContentView) }
        }
    }
    /// Whether to record Open Recent (also the recent documents in the Dock context menu). Turning it off also clears existing entries.
    @Published var rememberRecents: Bool {
        didSet {
            UserDefaults.standard.set(rememberRecents, forKey: "rememberRecents")
            Self.applyHistory()
        }
    }
    /// Which item the title-bar word-count button shows: "words", "chars", "lines".
    @Published var wordCountUnit: String { didSet { UserDefaults.standard.set(wordCountUnit, forKey: "wordCountUnit") } }
    /// Paragraph spacing: height of the blank space between blocks, as a multiple of line height (default 0.75, tighter like Bear).
    @Published var paragraphSpacing: Double { didSet { changed("paragraphSpacing", paragraphSpacing) } }
    /// Line numbers in the left margin, in source mode only (pushed to the web page).
    @Published var lineNumbers: Bool { didSet { changed("lineNumbers", lineNumbers) } }
    /// Terminal drawer: which side of the window it sits on, its height at the bottom and its width at the sides.
    @Published var terminalPosition: TerminalPosition { didSet { UserDefaults.standard.set(terminalPosition.rawValue, forKey: "terminalPosition") } }
    /// Where a new terminal tab starts (12-15): the document's workspace folder, its own folder, home, or one fixed folder.
    @Published var terminalStart: TerminalStart { didSet { UserDefaults.standard.set(terminalStart.rawValue, forKey: "terminalStart") } }
    /// The fixed folder for terminalStart == .folder.
    @Published var terminalStartFolder: String { didSet { UserDefaults.standard.set(terminalStartFolder, forKey: "terminalStartFolder") } }
    @Published var terminalHeight: Double { didSet { UserDefaults.standard.set(terminalHeight, forKey: "terminalHeight") } }
    @Published var terminalWidth: Double { didSet { UserDefaults.standard.set(terminalWidth, forKey: "terminalWidth") } }
    /// File tree sidebar: whether it is open, and its width.
    @Published var showSidebar: Bool { didSet { UserDefaults.standard.set(showSidebar, forKey: "showSidebar") } }
    @Published var sidebarWidth: Double { didSet { UserDefaults.standard.set(sidebarWidth, forKey: "sidebarWidth") } }
    /// Which side the sidebar sits on, shown or sliding out.
    @Published var sidebarSide: SidebarSide { didSet { UserDefaults.standard.set(sidebarSide.rawValue, forKey: "sidebarSide") } }
    /// Workspace: folders pinned in the sidebar (like VS Code multi-root workspaces), shared by all windows. Empty shows an empty state in the sidebar.
    @Published var workspaceFolders: [String] {
        didSet {
            UserDefaults.standard.set(workspaceFolders, forKey: "workspaceFolders")
            IDEServer.shared.writeLock()
        }
    }
    /// Reading speed in words per minute (one Chinese character counts as one word), used to compute reading time.
    /// Keep running (out of the Dock) after the last window closes, so the next document opens in about 0.15 s instead of 0.8 s.
    @Published var keepRunning: Bool { didSet { UserDefaults.standard.set(keepRunning, forKey: "keepRunning") } }
    /// Bring back last time's terminal tabs at launch, resuming the Claude Code sessions that ran in them (12-11: can be turned off).
    @Published var restoreTerminals: Bool { didSet { UserDefaults.standard.set(restoreTerminals, forKey: "restoreTerminals") } }
    /// Where pasted and dropped images go (12-15): a folder named after the document, ./assets, or one fixed folder.
    @Published var imageFolder: ImageFolder { didSet { UserDefaults.standard.set(imageFolder.rawValue, forKey: "imageFolder") } }
    @Published var imageFolderPath: String { didSet { UserDefaults.standard.set(imageFolderPath, forKey: "imageFolderPath") } }
    /// The folder template ImagePaste uses when the front matter names none.
    var imageFolderTemplate: String {
        switch imageFolder {
        case .documentAssets: "./${filename}.assets"
        case .assets: "./assets"
        case .folder: imageFolderPath.isEmpty ? "./${filename}.assets" : imageFolderPath
        }
    }
    /// Today's to-dos (TodayStore): off until turned on, and the folder that holds today.md and its archive.
    @Published var todayList: Bool { didSet { UserDefaults.standard.set(todayList, forKey: "todayList"); TodayStore.shared.apply() } }
    @Published var todayFolder: String { didSet { UserDefaults.standard.set(todayFolder, forKey: "todayFolder"); TodayStore.shared.apply() } }
    /// Keep the sessions list (SessionList): agent sessions that ran in Nib's terminals, for resuming later (12-14).
    @Published var sessionList: Bool { didSet { UserDefaults.standard.set(sessionList, forKey: "sessionList") } }
    /// Whether to restore the windows of the last session (including unsaved "Untitled") when Nib reopens.
    @Published var restoreWindows: Bool {
        didSet {
            UserDefaults.standard.set(restoreWindows, forKey: "restoreWindows")
            Self.applyHistory()
        }
    }
    /// "system" or a language code from languages. Written to AppleLanguages (the same setting as "App Language" in System Settings); the system picks the UI language from it at the next launch.
    @Published var language: String {
        didSet {
            let store = UserDefaults.standard
            store.set(language, forKey: "language")
            if language == Self.systemLanguage { store.removeObject(forKey: "AppleLanguages") }
            else { store.set([language], forKey: "AppleLanguages") }
        }
    }
    static let systemLanguage = "system"
    /// UI languages supported, one-to-one with Nib/*.lproj.
    static let languages: [(code: String, name: String)] = [
        ("en", "English"), ("zh-Hans", "简体中文"), ("zh-Hant", "繁體中文"), ("ja", "日本語"),
        ("ko", "한국어"), ("de", "Deutsch"), ("fr", "Français"), ("es", "Español"),
    ]
    /// The language setting this launch started with: a different value is waiting for a restart.
    static let launchLanguage = UserDefaults.standard.string(forKey: "language") ?? systemLanguage

    /// Quit and open Nib again (for a new UI language). The usual quit questions (unsaved documents, running terminals)
    /// still come first; a helper waits up to 30 s for this process to end and then opens the app, so a cancelled quit
    /// does not bring a second Nib later.
    static func relaunch() {
        let script = "for i in $(seq 1 150); do kill -0 \(getpid()) 2>/dev/null || { /usr/bin/open \"$0\"; exit 0; }; sleep 0.2; done"
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", script, Bundle.main.bundlePath]
        try? helper.run()
        NSApp.terminate(nil)
    }

    /// The UI language actually used for this launch.
    static let currentLanguage = Bundle.main.preferredLocalizations.first ?? "en"

    private init() {
        let store = UserDefaults.standard
        theme = Theme.migrated(store.string(forKey: "theme"))
        bodyFont = store.string(forKey: "bodyFont") ?? Self.systemFont
        monoFont = store.string(forKey: "monoFont") ?? Self.systemFont
        // The terminal used to take the code font when one was picked; that choice carries over once.
        let code = store.string(forKey: "monoFont")
        terminalFont = store.string(forKey: "terminalFont")
            ?? (code.flatMap { $0 != Self.systemFont && $0 != Self.serifFont ? $0 : nil } ?? "Menlo")
        terminalFontSize = store.object(forKey: "terminalFontSize") as? Double ?? 14
        terminalFontWeight = store.string(forKey: "terminalFontWeight") ?? ""
        terminalScrollback = store.object(forKey: "terminalScrollbackMB") as? Double ?? 2
        fontSize = store.object(forKey: "fontSize") as? Double ?? 16
        lineHeight = store.object(forKey: "lineHeight") as? Double ?? 1.75
        contentWidth = store.object(forKey: "contentWidth") as? Double ?? 44
        // Older versions stored only "whether to enter edit"; with no new value, derive it from that.
        openMode = store.string(forKey: "openMode") ?? (store.bool(forKey: "openInEdit") ? "edit" : "read")
        rememberRecents = store.object(forKey: "rememberRecents") as? Bool ?? true
        restoreWindows = store.bool(forKey: "restoreWindows")
        language = store.string(forKey: "language") ?? Self.systemLanguage
        paragraphSpacing = store.object(forKey: "paragraphSpacing") as? Double ?? 0.75
        lineNumbers = store.bool(forKey: "lineNumbers")
        // Pinned unless turned off: the workspace is where documents and terminals start from.
        showSidebar = store.object(forKey: "showSidebar") as? Bool ?? true
        terminalPosition = store.string(forKey: "terminalPosition").flatMap(TerminalPosition.init) ?? .bottom
        terminalStart = store.string(forKey: "terminalStart").flatMap(TerminalStart.init) ?? .workspace
        terminalStartFolder = store.string(forKey: "terminalStartFolder") ?? NSHomeDirectory()
        terminalHeight = store.object(forKey: "terminalHeight") as? Double ?? 280
        terminalWidth = store.object(forKey: "terminalWidth") as? Double ?? 520
        sidebarWidth = store.object(forKey: "sidebarWidth") as? Double ?? 240
        sidebarSide = store.string(forKey: "sidebarSide").flatMap(SidebarSide.init) ?? .left
        // Previously only a single root folder (sidebarRoot) was possible; if present, merge it into the workspace.
        let legacyRoot = store.string(forKey: "sidebarRoot") ?? ""
        workspaceFolders = store.stringArray(forKey: "workspaceFolders") ?? (legacyRoot.isEmpty ? [] : [legacyRoot])
        wordCountUnit = store.string(forKey: "wordCountUnit") ?? "words"
        keepRunning = store.object(forKey: "keepRunning") == nil ? true : store.bool(forKey: "keepRunning")
        restoreTerminals = store.object(forKey: "restoreTerminals") == nil ? true : store.bool(forKey: "restoreTerminals")
        todayList = store.bool(forKey: "todayList")
        todayFolder = store.string(forKey: "todayFolder") ?? Agents.supportFolder.path
        sessionList = store.object(forKey: "sessionList") == nil ? true : store.bool(forKey: "sessionList")
        imageFolder = store.string(forKey: "imageFolder").flatMap(ImageFolder.init) ?? .documentAssets
        imageFolderPath = store.string(forKey: "imageFolderPath") ?? ""
        store.removeObject(forKey: "typoraTheme")
    }

    /// Apply the two history settings at the system level. Called at launch, when settings change, and each time a document window opens.
    static func applyHistory(window: NSWindow? = nil, touchRecents: Bool = true) {
        let store = UserDefaults.standard
        let remember = store.object(forKey: "rememberRecents") as? Bool ?? true
        let restore = store.bool(forKey: "restoreWindows")
        // Window restoration: whether window state is kept at quit and whether it is read at launch. Both must be set; turning off only the former still lets the system restore after a force quit.
        store.set(restore, forKey: "NSQuitAlwaysKeepsWindows")
        if restore { store.removeObject(forKey: "ApplePersistenceIgnoreState") }
        else { store.set(true, forKey: "ApplePersistenceIgnoreState") }
        for window in NSApp?.windows ?? [] where window is GroupWindow { window.isRestorable = restore }
        window?.isRestorable = restore
        // Recent documents: the document controller records an entry for every document opened, with no switch, so it can only be cleared afterwards.
        // The system records it only after the window is shown, so clear once more one tick later.
        if !remember && touchRecents {
            NSDocumentController.shared.clearRecentDocuments(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if !(UserDefaults.standard.object(forKey: "rememberRecents") as? Bool ?? true) {
                    NSDocumentController.shared.clearRecentDocuments(nil)
                }
            }
        }
    }

    func zoom(_ delta: Double) {
        let next = delta == 0 ? 16 : fontSize + delta
        fontSize = min(max(next, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
    }

    private func changed(_ key: String, _ value: Any) {
        UserDefaults.standard.set(value, forKey: key)
        apply()
    }

    /// The window appearance follows the theme, and so does light/dark in the web page; then push the style parameters to every engine (including the pre-warmed spare).
    func apply() {
        applyAppearance()
        Self.applyChrome()
        TerminalStore.shared.refreshTheme()
        let payload = javascriptPayload
        for webView in EditorWebView.all.allObjects { webView.send("nib.applySettings(s)", ["s": payload]) }
    }

    /// The whole app takes the theme's appearance, so every window, panel and the terminal follow it.
    private func applyAppearance() {
        guard let app = NSApp else { return }
        app.appearance = switch theme {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
        // macOS switched while following it. Views and pages change by themselves; the terminals' colours and what is
        // drawn from isDark have to be told.
        if appearanceWatch == nil {
            appearanceWatch = app.observe(\.effectiveAppearance) { _, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard AppSettings.shared.theme == .system else { return }
                        AppSettings.shared.objectWillChange.send()
                        TerminalStore.shared.refreshTheme()
                    }
                }
            }
        }
    }

    /// Background colour behind the editing area.
    var backgroundColor: Color { Color(nsColor: chromeColor) }

    var javascriptPayload: [String: Any] {
        [
            "theme": theme.rawValue,
            "bodyFont": Self.cssFamily(bodyFont, fallback: "-apple-system, BlinkMacSystemFont, \"PingFang SC\", sans-serif",
                                       serif: "ui-serif, \"New York\", \"Songti SC\", serif") ?? NSNull(),
            "monoFont": Self.cssFamily(monoFont, fallback: "ui-monospace, \"SF Mono\", Menlo, monospace", serif: nil) ?? NSNull(),
            "fontSize": fontSize,
            "lineHeight": lineHeight,
            "width": contentWidth,
            "defaultMode": openMode,
            "lang": Self.currentLanguage,
            "paragraphSpacing": paragraphSpacing,
            "lineNumbers": lineNumbers,
        ]
    }

    /// Append the default font stack after a custom font: if the chosen Latin font has no Chinese glyphs, Chinese characters still have a fallback.
    private static func cssFamily(_ choice: String, fallback: String, serif: String?) -> String? {
        if choice == systemFont { return nil }
        if choice == serifFont, let serif { return serif }
        let name = choice.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "\"", with: "")
        return "\"\(name)\", \(fallback)"
    }
}

/// The theme as three small Nib windows to pick from, as System Settings › Appearance shows its own (12-23).
private struct ThemePicker: View {
    @Binding var theme: AppSettings.Theme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Theme")
            HStack(alignment: .top, spacing: 14) {
                ForEach(AppSettings.Theme.allCases) { choice in
                    let selected = theme == choice
                    Button { theme = choice } label: {
                        VStack(spacing: 7) {
                            thumbnail(choice)
                                .aspectRatio(1.6, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.15)))
                                .padding(3)
                                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2.5))
                            Text(choice.label)
                                .font(.system(size: 12, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? .primary : .secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(choice.label))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private func thumbnail(_ choice: AppSettings.Theme) -> some View {
        switch choice {
        case .light: MiniWindow(dark: false)
        case .dark: MiniWindow(dark: true)
        case .system:
            MiniWindow(dark: false).overlay {
                GeometryReader { area in
                    MiniWindow(dark: true)
                        .mask(alignment: .trailing) { Rectangle().frame(width: area.size.width / 2) }
                }
            }
        }
    }

    /// The sidebar, a document and the terminal under it, in fixed colours: a thumbnail does not change with the app.
    private struct MiniWindow: View {
        let dark: Bool

        var body: some View {
            let canvas = dark ? Color(white: 0.04) : Color(white: 0.86)
            let card = dark ? Color(white: 0.16) : .white
            HStack(spacing: 4) {
                lines([0.7, 0.5, 0.6], in: card).frame(width: 32)
                VStack(spacing: 4) {
                    lines([0.45, 0.9, 0.75], heading: true, in: card)
                    lines([0.35], in: card).frame(height: 20)
                }
            }
            .padding(5)
            .background(canvas)
        }

        private func lines(_ widths: [CGFloat], heading: Bool = false, in card: Color) -> some View {
            let ink = dark ? Color.white : Color.black
            return GeometryReader { area in
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(widths.indices, id: \.self) { index in
                        Capsule().fill(ink.opacity(heading && index == 0 ? 0.6 : 0.22))
                            .frame(width: (area.size.width - 12) * widths[index], height: heading && index == 0 ? 4 : 3)
                    }
                }
                .padding(6)
            }
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(card))
        }
    }
}

struct SettingsView: View {
    @ObservedObject private var settings = AppSettings.shared

    private static let families = NSFontManager.shared.availableFontFamilies.filter { !$0.hasPrefix(".") }
    /// Monospaced families for the terminal, Menlo first; a family picked earlier that is no longer installed stays listed.
    private static var terminalFamilies: [String] {
        var list = ["Menlo"] + monoFamilies.filter { $0 != "Menlo" }
        let current = AppSettings.shared.terminalFont
        if !list.contains(current) { list.insert(current, at: 1) }
        return list
    }

    private static let monoFamilies = families.filter { family in
        guard let member = NSFontManager.shared.availableMembers(ofFontFamily: family)?.first,
              let name = member.first as? String, let font = NSFont(name: name, size: 12) else { return false }
        return font.isFixedPitch
    }

    // Keep only the items that get changed (the full page was too busy): line height, text width and code font are fine at defaults;
    // UI language is left to "App Language" in System Settings; with so few items there is no need for "Restore Defaults".
    /// Four tabs, as Mac apps group their settings (HIG): what Nib does, how it looks, the terminal, the keys.
    var body: some View {
        TabView {
            general.tabItem { Label("General", systemImage: "gearshape") }
            appearance.tabItem { Label("Appearance", systemImage: "paintpalette") }
            terminal.tabItem { Label("Terminal", systemImage: "apple.terminal") }
            ShortcutsSettingsView().tabItem { Label("Shortcuts", systemImage: "keyboard") }
        }
    }

    /// A page takes the height of its content; one that would run past the screen (Terminal, 12-15) is given a height
    /// and scrolls instead.
    private func page(height: CGFloat? = nil, @ViewBuilder _ content: () -> some View) -> some View {
        Form { content() }
            .formStyle(.grouped)
            .frame(width: 480, height: height)
            .fixedSize(horizontal: false, vertical: height == nil)
    }

    private var general: some View {
        page {
            Section {
                Picker("Open documents in", selection: $settings.openMode) {
                    Text("Reading mode").tag("read")
                    Text("Editing mode").tag("edit")
                    Text("Source mode").tag("source")
                }
                Toggle("Remember recent documents", isOn: $settings.rememberRecents)
                Toggle("Reopen windows when Nib starts", isOn: $settings.restoreWindows)
            }
            Section {
                Picker("Store images in", selection: $settings.imageFolder) {
                    ForEach(ImageFolder.allCases) { Text($0.label).tag($0) }
                }
                if settings.imageFolder == .folder {
                    LabeledContent("Folder") {
                        HStack(spacing: 8) {
                            Text(verbatim: settings.imageFolderPath.isEmpty ? "—" : (settings.imageFolderPath as NSString).abbreviatingWithTildeInPath)
                                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            Button("Choose…") { chooseImageFolder() }
                        }
                    }
                }
            } footer: {
                Text("Images pasted or dropped into a document are copied there and linked. A typora-copy-images-to line in the front matter overrides this.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Show today’s to-dos beside the inbox bell", isOn: $settings.todayList)
                if settings.todayList {
                    LabeledContent("Folder") {
                        HStack(spacing: 8) {
                            Text(verbatim: (settings.todayFolder as NSString).abbreviatingWithTildeInPath)
                                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            Button("Choose…") { chooseTodayFolder() }
                        }
                    }
                }
            } footer: {
                Text("A short list for the day, kept in today.md so agents can read and change it too. Open items stay until done; done ones move to today-archive.md the next day.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Keep running after all windows close", isOn: $settings.keepRunning)
            } footer: {
                Text("Documents then open in about 0.15 seconds instead of 0.8. Nib stays out of the Dock while no window is open; the editor engine it keeps ready is let go after ten minutes without a new document.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Picker("Language", selection: $settings.language) {
                    Text("Follow System").tag(AppSettings.systemLanguage)
                    Divider()
                    // Each language uses its own name, so it can still be recognised if switched by mistake
                    ForEach(AppSettings.languages, id: \.code) { Text(verbatim: $0.name).tag($0.code) }
                }
            } footer: {
                // The UI language is chosen by the system at launch: say so right where it was changed, and offer the restart.
                if settings.language != AppSettings.launchLanguage {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Label("The new language is used after Nib restarts.", systemImage: "arrow.clockwise.circle")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Restart Now") { AppSettings.relaunch() }
                            .controlSize(.small)
                    }
                    .font(.footnote)
                } else {
                    Text("Takes effect after you reopen Nib.").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var appearance: some View {
        page {
            Section {
                ThemePicker(theme: $settings.theme)
            }
            Section {
                Picker("Text font", selection: $settings.bodyFont) {
                    Text("System Font").tag(AppSettings.systemFont)
                    Text("Serif").tag(AppSettings.serifFont)
                    Divider()
                    ForEach(Self.families, id: \.self) { Text($0).tag($0) }
                }
                slider("Text size", $settings.fontSize, AppSettings.fontSizeRange, 1) { "\(Int($0)) pt" }
                slider("Paragraph spacing", $settings.paragraphSpacing, 0.25...1.5, 0.25) { String(format: "%.2g×", $0) }
            } footer: {
                Text("Applies to documents only. Set the terminal font under Terminal.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Show line numbers in source mode", isOn: $settings.lineNumbers)
            }
        }
    }

    private var terminal: some View {
        page(height: 640) {
            Section {
                Picker("Terminal position", selection: $settings.terminalPosition) {
                    ForEach(TerminalPosition.allCases) { Text($0.label).tag($0) }
                }
                Picker("New terminals start in", selection: $settings.terminalStart) {
                    ForEach(TerminalStart.allCases) { Text($0.label).tag($0) }
                }
                if settings.terminalStart == .folder {
                    LabeledContent("Folder") {
                        HStack(spacing: 8) {
                            Text(verbatim: (settings.terminalStartFolder as NSString).abbreviatingWithTildeInPath)
                                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            Button("Choose…") { chooseStartFolder() }
                        }
                    }
                }
            }
            Section {
                Toggle("Reopen terminal tabs when Nib starts", isOn: $settings.restoreTerminals)
                Toggle("Keep a list of agent sessions to resume", isOn: $settings.sessionList)
            } footer: {
                Text("Reopened tabs resume the agent sessions that ran in them. The list, under the inbox bell, resumes any past session with a click; pin or rename the ones to come back to.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Picker("Font", selection: $settings.terminalFont) {
                    ForEach(Self.terminalFamilies, id: \.self) { Text(verbatim: $0).font(.custom($0, size: 13)).tag($0) }
                }
                let weights = AppSettings.terminalWeights(of: settings.terminalFont)
                if weights.count > 1 {
                    // A face the new family lacks goes back to regular.
                    let _ = weights.contains { $0.style == settings.terminalFontWeight } || settings.terminalFontWeight.isEmpty
                        ? () : DispatchQueue.main.async { settings.terminalFontWeight = "" }
                    Picker("Weight", selection: $settings.terminalFontWeight) {
                        ForEach(weights, id: \.style) { face in
                            Text(verbatim: face.style).tag(face.style == "Regular" ? "" : face.style)
                        }
                    }
                }
                slider("Size", $settings.terminalFontSize, AppSettings.terminalFontSizeRange, 1) { "\(Int($0)) pt" }
                // What the choice looks like, as it is made (12-16): the same face and size, drawn by the system rather than Ghostty.
                Text(verbatim: "$ claude --resume 858cb761 · 0123456789 · 中文示例 · {} [] <> |")
                    .font(Font(AppSettings.terminalPreviewFont(settings)))
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .accessibilityLabel(Text("Preview"))
                slider("Scrollback", $settings.terminalScrollback, AppSettings.terminalScrollbackRange, 1) { "\(Int($0)) MB" }
            } footer: {
                Text("Output kept above the screen, per tab. Each tab can use this much memory; 2 MB holds hours of agent output. Applies to tabs opened from now on.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            AgentsSection()
        }
    }

    private func chooseImageFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if !settings.imageFolderPath.isEmpty { panel.directoryURL = URL(fileURLWithPath: settings.imageFolderPath, isDirectory: true) }
        panel.prompt = String(localized: "Choose")
        if panel.runModal() == .OK, let url = panel.url { settings.imageFolderPath = url.path }
    }

    private func chooseTodayFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: settings.todayFolder, isDirectory: true)
        panel.prompt = String(localized: "Choose")
        if panel.runModal() == .OK, let url = panel.url { settings.todayFolder = url.path }
    }

    private func chooseStartFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: settings.terminalStartFolder, isDirectory: true)
        panel.prompt = String(localized: "Choose")
        if panel.runModal() == .OK, let url = panel.url { settings.terminalStartFolder = url.path }
    }

    private func slider(_ title: LocalizedStringKey, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ step: Double,
                        _ format: @escaping (Double) -> String) -> some View {
        LabeledContent(title) {
            HStack(spacing: 10) {
                Slider(value: value, in: range, step: step).frame(width: 190)
                Text(format(value.wrappedValue)).monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
            }
        }
    }
}

/// Settings › Terminal › agents: connect the terminal tabs to each command-line agent's hooks (AgentStatus), one row per
/// agent found on this Mac (12-11: Codex beside Claude Code). Changing a file of another app, so it is a button the
/// user presses, says which file, and can be undone.
private struct AgentsSection: View {
    @State private var connected: [AgentKind: Bool] = [:]
    @State private var usageInstalled = ClaudeCode.statusLineInstalled
    @State private var failure: String?
    private let agents = Agents.all.filter(\.isAvailable)

    var body: some View {
        if !agents.isEmpty {
            Section {
                ForEach(agents, id: \.kind) { agent in
                    row(agent.name, connected: connected[agent.kind] ?? agent.hooksConnected) {
                        if connected[agent.kind] ?? agent.hooksConnected { try agent.disconnectHooks() } else { try agent.connectHooks() }
                        connected[agent.kind] = agent.hooksConnected
                    }
                    if agent.kind == .claude {
                        row(String(localized: "Usage"), connected: usageInstalled) {
                            if usageInstalled { try ClaudeCode.uninstallStatusLine() } else { try ClaudeCode.installStatusLine() }
                            usageInstalled = ClaudeCode.statusLineInstalled
                        }
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(agents, id: \.kind) { agent in
                        switch agent.kind {
                        case .claude:
                            Text("Connected, the inbox and tabs follow Claude Code and its sessions resume after a restart. Adds hooks to ~/.claude/settings.json (a backup is kept); they do nothing outside Nib.")
                            Text("Usage shows limits and context beside the inbox bell. Sets Nib as Claude Code’s status line, using no tokens; an existing status line is never replaced.")
                        case .codex:
                            Text("Connected, the same for Codex. Adds hooks to ~/.codex/hooks.json and turns them on in ~/.codex/config.toml (backups are kept); Codex asks you to trust them at its next start.")
                        }
                    }
                    if let failure { Text(verbatim: failure).foregroundStyle(.red) }
                }
                .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ title: String, connected: Bool, toggle: @escaping () throws -> Void) -> some View {
        LabeledContent {
            Button(connected ? "Disconnect" : "Connect") {
                do { try toggle(); failure = nil } catch { failure = error.localizedDescription }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                Text(connected ? "Connected" : "Not connected").font(.footnote).foregroundStyle(connected ? .green : .secondary)
            }
        }
    }
}

extension AppSettings {
    /// The upright faces of a family, as (style name, PostScript name), lightest first; "Regular" is the empty setting.
    static func terminalWeights(of family: String) -> [(style: String, name: String)] {
        let members = NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []
        return members.compactMap { member -> (String, String, Int)? in
            guard member.count >= 4, let name = member[0] as? String, let style = member[1] as? String,
                  let weight = member[2] as? Int, let traits = member[3] as? UInt else { return nil }
            if traits & NSFontTraitMask.italicFontMask.rawValue != 0 { return nil }
            return (style, name, weight)
        }
        .sorted { $0.2 < $1.2 }
        .map { (style: $0.0, name: $0.1) }
    }

    /// The font the settings preview draws with: the chosen family, face and size.
    static func terminalPreviewFont(_ settings: AppSettings) -> NSFont {
        let faces = terminalWeights(of: settings.terminalFont)
        let face = faces.first { $0.style == settings.terminalFontWeight } ?? faces.first { $0.style == "Regular" } ?? faces.first
        return face.flatMap { NSFont(name: $0.name, size: settings.terminalFontSize) } ?? NSFont.monospacedSystemFont(ofSize: settings.terminalFontSize, weight: .regular)
    }
}
