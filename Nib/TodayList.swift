import Foundation

/// Today's to-dos as they stand in today.md: the top-level task lines (`- [ ] …`, `- [x] …`) are the items, everything
/// else in the file is kept as it is. Foundation only; checked by scripts/unit/run.sh.
struct TodayList: Equatable {
    struct Item: Identifiable, Equatable {
        let id: UUID
        var text: String
        var done: Bool
    }

    /// A task line with the indented lines under it (notes, subtasks), which move and go with it; or any other line.
    private enum Block: Equatable {
        case line(String)
        case task(Item, bullet: String, ending: String, under: [String])

        var item: Item? { if case .task(let item, _, _, _) = self { item } else { nil } }
    }

    private var blocks: [Block] = []

    init(_ text: String = "") {
        var fenced = false
        for line in text.components(separatedBy: "\n") {
            let fence = line.trimmingCharacters(in: .whitespaces).hasPrefix("```")
            if fence { fenced.toggle() }
            if !fenced, !fence, let task = Self.task(line) {
                blocks.append(task)
            } else if case .task(let item, let bullet, let ending, let under)? = blocks.last, line.first == " " || line.first == "\t" {
                blocks[blocks.count - 1] = .task(item, bullet: bullet, ending: ending, under: under + [line])
            } else {
                blocks.append(.line(line))
            }
        }
    }

    /// The file again: identical to what was read when nothing changed.
    var text: String {
        blocks.flatMap { block -> [String] in
            switch block {
            case .line(let line): [line]
            case .task(let item, let bullet, let ending, let under): ["\(bullet) [\(item.done ? "x" : " ")] \(item.text)\(ending)"] + under
            }
        }.joined(separator: "\n")
    }

    var items: [Item] { blocks.compactMap(\.item) }
    var open: [Item] { items.filter { !$0.done } }
    var done: [Item] { items.filter(\.done) }

    private static func task(_ line: String) -> Block? {
        var body = line
        let ending = body.hasSuffix("\r") ? "\r" : ""
        if !ending.isEmpty { body.removeLast() }
        guard let bullet = body.first, "-*+".contains(bullet) else { return nil }
        let rest = body.dropFirst()
        for (mark, done) in [(" [ ] ", false), (" [x] ", true), (" [X] ", true)] where rest.hasPrefix(mark) {
            return .task(Item(id: UUID(), text: String(rest.dropFirst(mark.count)), done: done), bullet: String(bullet), ending: ending, under: [])
        }
        return nil
    }

    private func index(_ id: UUID) -> Int? { blocks.firstIndex { $0.item?.id == id } }

    private mutating func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = index(id), case .task(var item, let bullet, let ending, let under) = blocks[index] else { return }
        change(&item)
        blocks[index] = .task(item, bullet: bullet, ending: ending, under: under)
    }

    /// One line, without the spaces around it; nil when nothing is left.
    static func clean(_ text: String) -> String? {
        let line = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        return line.isEmpty ? nil : line
    }

    /// After the last open item; before the done ones when none is open; else at the end of the file.
    mutating func add(_ text: String) {
        guard let text = Self.clean(text) else { return }
        let crlf = blocks.contains { if case .line(let line) = $0 { line.hasSuffix("\r") } else if case .task(_, _, "\r", _) = $0 { true } else { false } }
        let ending = crlf ? "\r" : ""
        let new = Block.task(Item(id: UUID(), text: text, done: false), bullet: "-", ending: ending, under: [])
        if let last = blocks.lastIndex(where: { $0.item?.done == false }) {
            blocks.insert(new, at: last + 1)
        } else if let first = blocks.firstIndex(where: { $0.item != nil }) {
            blocks.insert(new, at: first)
        } else {
            // "a\n" splits into "a" and "": the empty piece is the final line break and stays last.
            if blocks.last == .line("") { blocks.removeLast() }
            if let last = blocks.last, last != .line(ending) { blocks.append(.line(ending)) }
            blocks += [new, .line("")]
        }
    }

    mutating func setDone(_ id: UUID, _ done: Bool) { update(id) { $0.done = done } }

    mutating func rename(_ id: UUID, _ text: String) {
        guard let text = Self.clean(text) else { return }
        update(id) { $0.text = text }
    }

    mutating func remove(_ id: UUID) {
        if let index = index(id) { blocks.remove(at: index) }
    }

    /// Puts an open item at a position among the open ones. They trade places in the file; every other line stays put.
    mutating func move(_ id: UUID, to position: Int) {
        let slots = blocks.indices.filter { blocks[$0].item?.done == false }
        var order = slots.map { blocks[$0] }
        guard let from = order.firstIndex(where: { $0.item?.id == id }) else { return }
        let block = order.remove(at: from)
        order.insert(block, at: min(max(position, 0), order.count))
        for (slot, block) in zip(slots, order) { blocks[slot] = block }
    }

    /// Takes the done items out, for the archive: their lines as they stood, with what was under them.
    mutating func takeDone() -> [String] {
        var taken = TodayList()
        taken.blocks = blocks.filter { $0.item?.done == true }
        blocks.removeAll { $0.item?.done == true }
        return taken.blocks.isEmpty ? [] : taken.text.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
    }

    /// Read again from disk: items with the same text keep their identity, so a row being edited or dragged stays the same row.
    mutating func adoptIdentities(from old: TodayList) {
        var known = old.items
        for index in blocks.indices {
            guard case .task(let item, let bullet, let ending, let under) = blocks[index],
                  let match = known.firstIndex(where: { $0.text == item.text }) else { continue }
            let id = known.remove(at: match).id
            blocks[index] = .task(Item(id: id, text: item.text, done: item.done), bullet: bullet, ending: ending, under: under)
        }
    }

    /// The archive with a day's done items added under that day's heading, the latest day last.
    static func archive(_ archive: String, adding lines: [String], day: String) -> String {
        guard !lines.isEmpty else { return archive }
        let heading = "## \(day)"
        var text = archive
        while text.last?.isNewline == true { text.removeLast() }
        let lastHeading = text.components(separatedBy: "\n").last { $0.hasPrefix("## ") }
        if lastHeading != heading { text += (text.isEmpty ? "" : "\n\n") + heading + "\n" }
        return text + "\n" + lines.joined(separator: "\n") + "\n"
    }
}
