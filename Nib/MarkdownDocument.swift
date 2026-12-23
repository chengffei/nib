import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let markdownDocument = UTType(importedAs: "net.daringfireball.markdown")
}

extension URL {
    /// Plain-text files open as source instead of rendered Markdown: rendering would swallow the `*`, `#` and indentation of logs and notes.
    var isPlainText: Bool { pathExtension.lowercased() == "txt" }
}

/// The source file is the single source of truth: the document model is just one string. Line endings (LF/CRLF) are kept
/// as in the original, with no normalisation.
/// An AppKit document (12-21, was a SwiftUI FileDocument in a DocumentGroup): a tab group is one window holding several
/// documents (WindowTabs), which DocumentGroup's one window per document could not do. The window's controller belongs
/// to the document shown; the others have none while in the background.
@objc(NibMarkdownDocument)
final class MarkdownDocument: NSDocument, ObservableObject {
    @Published var text = ""
    /// Per document, kept while it is in the background: the editor state the shell holds, the file's bytes.
    @MainActor lazy var controller = EditorController()
    @MainActor private lazy var disk = DiskSnapshot()
    /// Opened at launch as a pinned tab beside the one shown: showWindows must not bring it forward.
    @MainActor var openedInBackground = false
    /// Counted once toward the one-time star line (StarPromptCenter.documentOpened).
    @MainActor var countedOpen = false

    override init() {
        super.init()
        hasUndoManager = false
    }

    deinit { NibApp.log("document deinit") }

    /// Unsaved changes must be visible and closing must ask: no autosave in place. Changes are autosaved to the system's
    /// backup location (recoverable after a crash), and the file is written only on ⌘S or when choosing Save on closing.
    override class var autosavesInPlace: Bool { false }

    override func read(from data: Data, ofType typeName: String) throws {
        guard let string = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        MainActor.assumeIsolated { text = string }
    }

    override func data(ofType typeName: String) throws -> Data {
        MainActor.assumeIsolated { Data(text.utf8) }
    }

    override func makeWindowControllers() {
        MainActor.assumeIsolated { WindowTabs.shared.adopt(self) }
    }

    override func showWindows() {
        MainActor.assumeIsolated {
            if openedInBackground {
                openedInBackground = false
                return
            }
            WindowTabs.shared.select(self)
            // However it was opened (⌘O, Finder, a link in a terminal): not behind a maximized terminal (12-23).
            TerminalSize.makeRoomForDocument(in: windowControllers.first?.window)
        }
    }

    /// Asked before closing or quitting: its tab comes forward first, so the question is asked over the document it is about
    /// (a tab in the background has no window for the sheet).
    override func canClose(withDelegate delegate: Any, shouldClose shouldCloseSelector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        MainActor.assumeIsolated { if isDocumentEdited { WindowTabs.shared.select(self) } }
        super.canClose(withDelegate: delegate, shouldClose: shouldCloseSelector, contextInfo: contextInfo)
    }

    override func close() {
        MainActor.assumeIsolated { WindowTabs.shared.remove(self) }
        super.close()
    }

    /// Renamed, moved or saved for the first time: the tab's name and the saved pins follow at once (12-21: the tab kept
    /// the old name until the next event reached the window).
    override var fileURL: URL? {
        didSet {
            MainActor.assumeIsolated {
                objectWillChange.send()
                DispatchQueue.main.async { WindowTabs.shared.documentChanged() }
            }
        }
    }

    /// Typed in the editor. Edits that bring the text back to what is on disk (typed and then deleted again) count as no change,
    /// so the dot goes away and closing does not ask.
    @MainActor func userEdited(_ newText: String) {
        guard newText != text else { return }
        text = newText
        if disk.matches(newText, url: fileURL) {
            if isDocumentEdited { updateChangeCount(.changeCleared) }
        } else {
            updateChangeCount(.changeDone)
        }
    }
}

/// What the document's file holds on disk, to tell whether the text in the editor really differs from it.
/// The file is read again only when its size or modification date changes (after a save, Save As or an outside edit), so most checks cost one stat.
/// Bytes are compared rather than strings: Swift string equality treats composed and decomposed characters as equal, but the file would still change.
@MainActor
final class DiskSnapshot {
    private var url: URL?
    private var stamp: (Date, Int)?
    private var data = Data()

    /// A new document that was never saved matches when it is empty or only whitespace.
    func matches(_ text: String, url: URL?) -> Bool {
        guard let url else { return text.allSatisfy(\.isWhitespace) }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let date = attributes[.modificationDate] as? Date, let size = attributes[.size] as? Int else { return false }
        if url != self.url || stamp?.0 != date || stamp?.1 != size {
            guard let fresh = try? Data(contentsOf: url) else { return false }
            self.url = url
            stamp = (date, size)
            data = fresh
        }
        let bytes = text.utf8
        return bytes.count == data.count && bytes.elementsEqual(data)
    }
}
