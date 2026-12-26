import Foundation

/// Reads a session's transcript as it grows and hands over the conversation. Starts near the end: a long session's file
/// runs to 100 MB, and most of it is tool output. All work on its own queue.
final class ChatTail: @unchecked Sendable {
    struct Update: Sendable {
        /// Items before this index are as they were.
        var from: Int
        var tail: [ChatItem]
        var queued: [String]
        /// The file has older lines than those read.
        var more: Bool
        /// The file was read again from further back, or another file was opened.
        var whole: Bool
    }

    private let queue = DispatchQueue(label: "nib.chat", qos: .userInitiated)
    private let deliver: @Sendable (Update) -> Void
    private var url: URL?
    private var log = ChatLog()
    private var sent: [ChatItem] = []
    private var sentQueue: [String] = []
    private var start: UInt64 = 0
    private var offset: UInt64 = 0
    private var rest = Data()
    private var source: DispatchSourceFileSystemObject?
    static let firstRead: UInt64 = 8_000_000

    init(deliver: @escaping @Sendable (Update) -> Void) { self.deliver = deliver }

    deinit { source?.cancel() }

    func open(_ url: URL) {
        queue.async { [self] in
            guard url != self.url || source == nil else { read(); return }
            self.url = url
            load(last: Self.firstRead)
            watch()
        }
    }

    func close() {
        queue.async { [self] in
            source?.cancel()
            source = nil
            url = nil
        }
    }

    func earlier() {
        queue.async { [self] in if start > 0 { load(last: (offset - start) * 4) } }
    }

    private func watch() {
        source?.cancel()
        source = nil
        guard let url else { return }
        let fd = Darwin.open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename], queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            // Written anew under the same name: the old file is watched no longer.
            if !source.data.isDisjoint(with: [.delete, .rename]) { self.load(last: Self.firstRead); self.watch() } else { self.read() }
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        self.source = source
    }

    /// Reads from the last `last` bytes on, and further back while that holds too little to show.
    private func load(last: UInt64) {
        guard let url, let handle = try? FileHandle(forReadingFrom: url), let size = try? handle.seekToEnd() else { return }
        defer { try? handle.close() }
        var last = last
        while true {
            log = ChatLog()
            rest = Data()
            start = size > last ? size - last : 0
            offset = start
            readOn(handle, skipFirst: start > 0)
            if start == 0 || (log.prompts >= 3 && log.items.count >= 20) { break }
            last *= 4
        }
        send(whole: true)
    }

    private func read() {
        guard let url, let handle = try? FileHandle(forReadingFrom: url), let size = try? handle.seekToEnd() else { return }
        defer { try? handle.close() }
        if size < offset { load(last: Self.firstRead); return }
        guard size > offset else { return }
        readOn(handle, skipFirst: false)
        send(whole: false)
    }

    private func readOn(_ handle: FileHandle, skipFirst: Bool) {
        var skip = skipFirst
        try? handle.seek(toOffset: offset)
        while let chunk = try? handle.read(upToCount: 4_000_000), !chunk.isEmpty {
            offset += UInt64(chunk.count)
            rest.append(chunk)
            var from = rest.startIndex
            while let end = rest[from...].firstIndex(of: 0x0A) {
                if skip { skip = false } else if end > from { autoreleasepool { log.read(rest[from..<end]) } }
                from = end + 1
            }
            rest = Data(rest[from...])
        }
        log.settle()
    }

    private func send(whole: Bool) {
        let items = log.items
        let from = whole ? 0 : zip(sent, items).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(sent.count, items.count)
        guard whole || from < max(items.count, sent.count) || sentQueue != log.queued else { return }
        sent = items
        sentQueue = log.queued
        deliver(Update(from: from, tail: Array(items[from...]), queued: log.queued, more: start > 0, whole: whole))
    }
}
