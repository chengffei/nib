import Foundation

/// A question asked beside a conversation: Claude Code answers it from a fork of the session, so it knows what was said
/// and the session itself gets nothing of it. Foundation only; checked by scripts/unit/run.sh.
enum SideQuestion {
    /// Refuses every tool but the reading ones. A hook, not --disallowedTools or --permission-mode: those change what is
    /// sent before the conversation, and the whole of it would be billed anew instead of read from the cache (12-26:
    /// 63,000 tokens written instead of 3,000).
    static let onlyReading = #"{"hooks":{"PreToolUse":[{"matcher":"^(?!(Read|Grep|Glob)$)","hooks":[{"type":"command","command":"echo Only reading is allowed in a side chat >&2; exit 2"}]}]}}"#

    /// The command for the user's login shell; nil when a value is not what it should be. The model and the effort are the
    /// session's own, for the cache.
    static func command(session: String, model: String?, effort: String?) -> String? {
        func plain(_ text: String) -> Bool { text.range(of: #"^[A-Za-z0-9._:/@\[\]-]+$"#, options: .regularExpression) != nil }
        guard plain(session), !session.hasPrefix("-") else { return nil }
        var words = ["claude", "-p", "--resume", session, "--fork-session", "--no-session-persistence",
                     "--output-format", "stream-json", "--verbose", "--include-partial-messages", "--settings", "'\(onlyReading)'"]
        if let model, plain(model) { words += ["--model", "'\(model)'"] }
        if let effort, plain(effort) { words += ["--effort", effort] }
        return words.joined(separator: " ")
    }

    /// Each question goes to a new fork, with what was said here before it.
    static func prompt(_ question: String, about answer: String?, before: [ChatItem]) -> String {
        var parts = ["This is a side question about the conversation so far, asked in a panel beside it. Answer just this question, briefly. "
            + "Do not go on with the task of the conversation. You can read files, and nothing else."]
        let said = before.suffix(12).map { ($0.kind == .prompt ? "User: " : "You: ") + $0.text.prefix(4000) }
        if !said.isEmpty { parts.append("Said in this panel before:\n" + said.joined(separator: "\n\n")) }
        if let answer { parts.append("The question is about this answer of yours:\n" + answer.prefix(4000)) }
        parts.append("Question: " + question)
        return parts.joined(separator: "\n\n")
    }

    enum Event: Equatable { case begins, text(String), ended(error: String?) }

    /// A line of the stream: a piece of the answer, a new part of it (after reading a file), or the end.
    static func event(_ line: Data) -> Event? {
        guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        switch entry["type"] as? String {
        case "stream_event":
            guard let event = entry["event"] as? [String: Any] else { return nil }
            if event["type"] as? String == "message_start" { return .begins }
            return ((event["delta"] as? [String: Any])?["text"] as? String).map { .text($0) }
        case "result":
            let failed = entry["is_error"] as? Bool == true || entry["subtype"] as? String != "success"
            return .ended(error: failed ? entry["result"] as? String ?? entry["subtype"] as? String ?? "" : nil)
        default: return nil
        }
    }
}

/// Runs one side question.
final class SideRun: @unchecked Sendable {
    private let process = Process()

    /// Nil when it cannot start. `deliver` is called on a background queue, last with `.ended`.
    init?(command: String, prompt: String, directory: String, deliver: @escaping @Sendable (SideQuestion.Event) -> Void) {
        // The prompt as a file: writing into a pipe whose reader died would end Nib with SIGPIPE.
        let input = FileManager.default.temporaryDirectory.appendingPathComponent("nib-side-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: input.path, contents: Data(prompt.utf8), attributes: [.posixPermissions: 0o600]) else { return nil }
        defer { try? FileManager.default.removeItem(at: input) }
        guard let stdin = try? FileHandle(forReadingFrom: input) else { return nil }
        // `exec`: stopping the process then stops claude, not a shell around it.
        process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
        process.arguments = ["-l", "-c", "exec " + command]
        process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        var environment = ProcessInfo.processInfo.environment
        for key in ["NIB_TERMINAL_ID", "CLAUDE_CODE_SSE_PORT", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT"] { environment[key] = nil }
        process.environment = environment
        let pipe = Pipe()
        process.standardInput = stdin
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return nil }
        DispatchQueue.global(qos: .userInitiated).async { [process] in
            var rest = Data(), said = "", ended = false
            func take(_ line: Data) {
                guard !line.isEmpty, !ended else { return }
                if let event = SideQuestion.event(line) {
                    if case .ended = event { ended = true }
                    deliver(event)
                } else if line.first != UInt8(ascii: "{") { said = String(String(decoding: line, as: UTF8.self).prefix(300)) }
            }
            while case let chunk = pipe.fileHandleForReading.availableData, !chunk.isEmpty {
                rest.append(chunk)
                while let end = rest.firstIndex(of: 0x0A) {
                    take(Data(rest[rest.startIndex..<end]))
                    rest = Data(rest[(end + 1)...])
                }
            }
            take(rest)
            process.waitUntilExit()
            if !ended { deliver(.ended(error: said)) }
        }
    }

    func stop() { if process.isRunning { process.terminate() } }
}
