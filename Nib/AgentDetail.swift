import Foundation

/// What an agent is doing or last said, in one line for the inbox: the step it just took, its reply, its error.
/// Foundation only; checked by scripts/unit/run.sh.
enum AgentDetail {
    static let limit = 160

    /// The detail a hook event carries: the prompt sent, the tool that ran, the reply, or the error. Claude Code and
    /// Codex use the same names.
    static func of(_ event: [String: Any]) -> String? {
        switch event["hook_event_name"] as? String {
        case "UserPromptSubmit": return (event["prompt"] as? String).flatMap(plain)
        case "PreToolUse", "PostToolUse": return step(event)
        case "Stop": return (event["last_assistant_message"] as? String).flatMap(plain)
        case "StopFailure":
            return ["error_details", "last_assistant_message", "error"].lazy.compactMap { event[$0] as? String }.compactMap(plain).first
        default: return nil
        }
    }

    /// "Bash: Run the tests", "Read: notes.md": the tool, and what it was for or on.
    static func step(_ event: [String: Any]) -> String? {
        guard var tool = event["tool_name"] as? String, !tool.isEmpty else { return nil }
        // "mcp__jira__jira_search": the tool's own name.
        if tool.hasPrefix("mcp__"), let last = tool.components(separatedBy: "__").last, !last.isEmpty { tool = last }
        let input = event["tool_input"] as? [String: Any] ?? [:]
        var target = ["file_path", "path", "notebook_path"].lazy.compactMap { input[$0] as? String }.first.map { ($0 as NSString).lastPathComponent }
        target = ["description", "command", "pattern", "query", "url"].lazy.compactMap { input[$0] as? String }.first { !$0.isEmpty } ?? target
        guard let target else { return tool }
        return shortened("\(tool): \(target)")
    }

    /// The start of a Markdown text as one line without its markup; code blocks and tables left out.
    static func plain(_ markdown: String) -> String? {
        var words: [String] = []
        var fenced = false
        var count = 0
        for line in markdown.split(whereSeparator: \.isNewline) {
            var text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("```") || text.hasPrefix("~~~") { fenced.toggle(); continue }
            if fenced || text.hasPrefix("|") || text.range(of: #"^[-*_]{3,}$"#, options: .regularExpression) != nil { continue }
            for (pattern, with) in [(#"^(#{1,6}|>+|[-*+]|\d+[.)])\s+"#, ""), (#"!?\[([^\]]*)\]\([^)]*\)"#, "$1"), (#"\*\*|__|`"#, "")] {
                text = text.replacingOccurrences(of: pattern, with: with, options: .regularExpression)
            }
            if text.isEmpty { continue }
            words.append(text)
            count += text.count
            if count > limit { break }
        }
        return words.isEmpty ? nil : shortened(words.joined(separator: " "))
    }

    private static func shortened(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > limit ? line.prefix(limit - 1) + "…" : line
    }
}
