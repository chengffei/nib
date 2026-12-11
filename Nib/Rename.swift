import SwiftUI

/// Rename a file from its tab: click the selected tab's name and wait (as in Finder), or right-click "Rename…".
/// A saved document is renamed in place (via NSDocument.move, so file coordination, recents and the window title all update);
/// an unsaved "Untitled" has no file to rename, so a save panel is presented with the new name.
@MainActor
enum DocumentRename {
    static func rename(_ window: NSWindow, to input: String) {
        guard let document = NSDocumentController.shared.document(for: window) else { return }
        var name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix(".") else {
            if !name.isEmpty { NSSound.beep() }
            return
        }
        guard let url = document.fileURL else {
            // Untitled: the save panel uses the display name as the file name by default.
            if (name as NSString).pathExtension.isEmpty { name += ".md" }
            document.displayName = name
            document.save(nil)
            return
        }
        // If no extension is given, keep the original, so renaming does not turn the file into one opened by another program.
        if (name as NSString).pathExtension.isEmpty, !url.pathExtension.isEmpty { name += "." + url.pathExtension }
        guard name != url.lastPathComponent else { return }
        let target = url.deletingLastPathComponent().appendingPathComponent(name)
        // When only the case changes, the target "exists" on a case-insensitive disk but is the same file; allow it.
        let sameFile = target.path.lowercased() == url.path.lowercased()
        if FileManager.default.fileExists(atPath: target.path), !sameFile {
            let alert = NSAlert()
            alert.messageText = String(localized: "“\(name)” already exists.")
            alert.informativeText = String(localized: "Choose a different name.")
            alert.beginSheetModal(for: window)
            return
        }
        document.move(to: target) { error in
            if let error { NSApp.presentError(error) }
            NibApp.log("renamed \(error == nil ? "ok" : "failed")")
        }
    }
}

/// In-place rename, as in Finder (12-09): the name turns into an edit box at the same place and in the same font, a white
/// box with an accent outline hugging the text and growing as you type; the name is selected (a document's without its
/// extension). Return or clicking elsewhere keeps the new name; Esc puts the old one back.
struct RenameField: View {
    let initial: String
    var font: NSFont = .systemFont(ofSize: 12, weight: .medium)
    var alignment: Alignment = .center
    /// Select the name without its extension (files); otherwise all of it.
    var selectsBaseName = true
    let finish: (String?) -> Void
    @State private var text: String?

    /// Inner padding of the box: the text inside sits where the label was, the box reaches a little past it.
    static let padding: CGFloat = 4

    /// Take only the box's own width (up to this), instead of filling the space offered: for a title centred with its icon.
    var hugging: CGFloat? = nil

    var body: some View {
        let measured = max(40, ceil(((text ?? initial) as NSString).size(withAttributes: [.font: font]).width) + 6 + Self.padding * 2)
        if let hugging {
            box.frame(width: min(hugging, measured), height: font.pointSize + 8)
        } else {
            GeometryReader { geometry in
                box.frame(width: min(geometry.size.width, measured), height: font.pointSize + 8)
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: alignment)
            }
        }
    }

    private var box: some View {
        Editor(initial: initial, font: font, selectsBaseName: selectsBaseName, finish: finish) { text = $0 }
            .padding(.horizontal, Self.padding)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1.5))
    }

    private struct Editor: NSViewRepresentable {
        let initial: String
        let font: NSFont
        let selectsBaseName: Bool
        let finish: (String?) -> Void
        let changed: (String) -> Void

        func makeCoordinator() -> Coordinator { Coordinator(initial: initial, finish: finish, changed: changed) }

        func makeNSView(context: Context) -> NSTextField {
            let field = NSTextField(string: initial)
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.font = font
            field.lineBreakMode = .byClipping
            field.cell?.isScrollable = true
            field.delegate = context.coordinator
            // Rename starts a double-click interval after the click (or from a menu), so no click is still on its way: take the keyboard on the next turn of the run loop.
            DispatchQueue.main.async {
                // Every window in the same group has a tab strip; only the one on screen takes over the keyboard.
                guard let window = field.window, window.isVisible, window.makeFirstResponder(field) else { return }
                context.coordinator.focused = true
                context.coordinator.watchClicks(outside: field)
                let name = selectsBaseName ? (initial as NSString).deletingPathExtension : initial
                field.currentEditor()?.selectedRange = NSRange(location: 0, length: (name as NSString).length)
            }
            return field
        }

        func updateNSView(_ field: NSTextField, context: Context) {
            context.coordinator.finish = finish
        }

        @MainActor
        final class Coordinator: NSObject, NSTextFieldDelegate {
            let initial: String
            var finish: (String?) -> Void
            let changed: (String) -> Void
            var focused = false
            private var done = false
            nonisolated(unsafe) private var clickMonitor: Any?
            nonisolated(unsafe) private var resignObserver: NSObjectProtocol?

            /// A click anywhere but the box ends the rename and keeps the name, as in Finder (12-10). Ending editing was
            /// left to the field losing the keyboard, which a click on the title bar, the sidebar or a terminal never took.
            /// Nib going to the background ends it too.
            func watchClicks(outside field: NSTextField) {
                clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self, weak field] event in
                    MainActor.assumeIsolated {
                        guard let self, let field else { return }
                        let inside = event.window === field.window && field.bounds.contains(field.convert(event.locationInWindow, from: nil))
                        if !inside { self.end(field.stringValue) }
                    }
                    return event
                }
                resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self, weak field] _ in
                    MainActor.assumeIsolated { if let self, let field { self.end(field.stringValue) } }
                }
            }

            private func stopWatching() {
                if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
                if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
                clickMonitor = nil
                resignObserver = nil
            }

            deinit {
                if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
                if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
            }

            init(initial: String, finish: @escaping (String?) -> Void, changed: @escaping (String) -> Void) {
                self.initial = initial
                self.finish = finish
                self.changed = changed
            }

            func controlTextDidChange(_ obj: Notification) {
                if let field = obj.object as? NSTextField { changed(field.stringValue) }
            }

            func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
                if selector == #selector(NSResponder.insertNewline(_:)) {
                    end(control.stringValue)
                    return true
                }
                if selector == #selector(NSResponder.cancelOperation(_:)) {
                    end(nil)
                    return true
                }
                return false
            }

            /// Clicking elsewhere keeps the new name, as in Finder.
            func controlTextDidEndEditing(_ obj: Notification) {
                if focused, let field = obj.object as? NSTextField { end(field.stringValue) }
            }

            private func end(_ value: String?) {
                guard focused, !done else { return }
                // Unchanged is no rename (an untitled document would otherwise ask where to save).
                let value = value == initial ? nil : value
                done = true
                stopWatching()
                let finish = finish
                DispatchQueue.main.async { MainActor.assumeIsolated { finish(value) } }
            }
        }
    }
}

extension Optional where Wrapped == NSEvent {
    /// The click count of a mouse event, else 1 (clickCount raises on other events, e.g. when called from a menu or a script).
    var clickCountIfMouse: Int {
        guard let event = self, [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp].contains(event.type) else { return 1 }
        return event.clickCount
    }
}
