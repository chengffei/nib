import Foundation

/// The latest GitHub release, and whether it is newer than this copy. Foundation only: checked by scripts/unit/run.sh.
struct Release: Equatable {
    static let latestURL = URL(string: "https://api.github.com/repos/chengffei/nib/releases/latest")!
    static let downloadsURL = URL(string: "https://github.com/chengffei/nib/releases/latest")!

    let version: String
    let page: URL
    let download: URL

    /// GitHub's release JSON. nil when it is something else, such as a rate limit message.
    /// Without a Nib.dmg among the files, the download is the release's page.
    init?(json: Data) {
        struct Payload: Decodable {
            struct Asset: Decodable { let name: String; let browser_download_url: URL }
            let tag_name: String
            let html_url: URL
            let assets: [Asset]
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: json) else { return nil }
        version = payload.tag_name.hasPrefix("v") ? String(payload.tag_name.dropFirst()) : payload.tag_name
        page = payload.html_url
        download = payload.assets.first { $0.name == "Nib.dmg" }?.browser_download_url ?? payload.html_url
    }

    /// Compared number by number: 0.18.0 is newer than 0.9.0.
    func isNewer(than current: String) -> Bool {
        version.compare(current, options: .numeric) == .orderedDescending
    }
}
