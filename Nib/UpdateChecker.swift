import AppKit

/// Nib › Check for Updates…: asks GitHub for the latest release and says what it found. Only when chosen, never in the
/// background. Installing stays with the user: Download opens the DMG in the browser.
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    @Published private(set) var checking = false
    /// Debug: NIB_UPDATE_VERSION=<version> checks as if this copy were that version.
    private let current = ProcessInfo.processInfo.environment["NIB_UPDATE_VERSION"]
        ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

    func check() {
        guard !checking else { return }
        checking = true
        Task {
            let result = await Self.fetch()
            checking = false
            // From the run loop, not from this task: a modal alert started on the main queue would hold up everything
            // else queued there, terminals included, until it is closed.
            RunLoop.main.perform { MainActor.assumeIsolated { self.show(result) } }
        }
    }

    private static func fetch() async -> Result<Release, Error> {
        let request = URLRequest(url: Release.latestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            guard let release = Release(json: data) else { throw URLError(.badServerResponse) }
            return .success(release)
        } catch {
            return .failure(error)
        }
    }

    private func show(_ result: Result<Release, Error>) {
        let alert = NSAlert()
        switch result {
        case .success(let release) where release.isNewer(than: current):
            alert.messageText = String(localized: "Nib \(release.version) is available")
            alert.informativeText = String(localized: "You have \(current). After downloading, quit Nib and drag the new version to Applications.")
            alert.addButton(withTitle: String(localized: "Download"))
            alert.addButton(withTitle: String(localized: "Release Notes"))
            alert.addButton(withTitle: String(localized: "Later")).keyEquivalent = "\u{1b}"
            switch alert.runModal() {
            case .alertFirstButtonReturn: NSWorkspace.shared.open(release.download)
            case .alertSecondButtonReturn: NSWorkspace.shared.open(release.page)
            default: break
            }
        case .success:
            alert.messageText = String(localized: "Nib is up to date")
            alert.informativeText = String(localized: "Version \(current) is the latest.")
            alert.runModal()
        case .failure(let error):
            alert.messageText = String(localized: "Could not check for updates")
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: String(localized: "Open Downloads Page"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(Release.downloadsURL) }
        }
    }
}
