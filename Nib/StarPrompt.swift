import Foundation

/// The one-time "star on GitHub" ask. Counts documents opened from a file and the distinct days on which
/// that happened; the prompt is due at the tenth document once it is at least the third day, once ever.
/// Stores three counters and the shown flag, nothing else. Foundation only: checked by scripts/unit/run.sh.
struct StarPrompt {
    static let documentThreshold = 10
    static let dayThreshold = 3
    static let repoURL = URL(string: "https://github.com/chengffei/nib")!
    static let documentKey = "openedDocumentCount"
    static let dayCountKey = "openDayCount"
    static let dayKey = "openDayLast"
    static let shownKey = "starPromptShown"

    let defaults: UserDefaults

    var documentCount: Int { defaults.integer(forKey: Self.documentKey) }
    var dayCount: Int { defaults.integer(forKey: Self.dayCountKey) }
    var shown: Bool { defaults.bool(forKey: Self.shownKey) }

    /// Call when a document is opened from a file. Returns true the one time the prompt should come up,
    /// and records that it did.
    func noteDocumentOpened(on date: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard !shown else { return false }
        defaults.set(documentCount + 1, forKey: Self.documentKey)
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        let day = (c.year ?? 0) * 10_000 + (c.month ?? 0) * 100 + (c.day ?? 0)
        if defaults.integer(forKey: Self.dayKey) != day {
            defaults.set(day, forKey: Self.dayKey)
            defaults.set(dayCount + 1, forKey: Self.dayCountKey)
        }
        guard documentCount >= Self.documentThreshold, dayCount >= Self.dayThreshold else { return false }
        markShown()
        return true
    }

    /// Either button or the menu item ends it for good.
    func markShown() {
        defaults.set(true, forKey: Self.shownKey)
    }
}
