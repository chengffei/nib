import Foundation

/// What the chat's input box offers and shows around it, read from files: slash commands and the folder's branch.
/// Foundation only; checked by scripts/unit/run.sh.
struct ChatCommand: Equatable {
    var name: String
    var detail: String

    /// The commands of Claude Code most used from its box. Any other one can still be typed.
    static let builtIn = [
        ChatCommand(name: "clear", detail: "Start a new conversation"),
        ChatCommand(name: "compact", detail: "Summarize the conversation to free up context"),
        ChatCommand(name: "context", detail: "Show what fills the context"),
        ChatCommand(name: "effort", detail: "Set how hard the model thinks"),
        ChatCommand(name: "model", detail: "Switch model"),
        ChatCommand(name: "resume", detail: "Go back to an earlier conversation"),
        ChatCommand(name: "rewind", detail: "Go back to an earlier point of this conversation"),
        ChatCommand(name: "usage", detail: "Show the plan's limits"),
    ]

    /// Built in, then the user's and the project's own: commands/*.md and skills/*/SKILL.md, from the folder up.
    static func all(home: URL, directory: URL) -> [ChatCommand] {
        var folders = [home.appendingPathComponent(".claude")]
        var folder = directory.standardizedFileURL
        while folder.path != "/", folder.path != home.path {
            folders.append(folder.appendingPathComponent(".claude"))
            folder.deleteLastPathComponent()
        }
        var found: [String: ChatCommand] = [:]
        let files = FileManager.default
        for folder in folders {
            let commands = folder.appendingPathComponent("commands"), skills = folder.appendingPathComponent("skills")
            for name in (try? files.contentsOfDirectory(atPath: commands.path)) ?? [] where name.hasSuffix(".md") {
                let command = String(name.dropLast(3))
                found[command] = ChatCommand(name: command, detail: detail(commands.appendingPathComponent(name)))
            }
            for name in (try? files.contentsOfDirectory(atPath: skills.path)) ?? [] {
                let file = skills.appendingPathComponent(name).appendingPathComponent("SKILL.md")
                if files.fileExists(atPath: file.path) { found[name] = ChatCommand(name: name, detail: detail(file)) }
            }
        }
        for command in builtIn { found[command.name] = nil }
        return builtIn + found.values.sorted { $0.name < $1.name }
    }

    /// Those a typed "/mo" stands for: by the start of the name, then anywhere in it.
    static func matching(_ text: String, in all: [ChatCommand]) -> [ChatCommand] {
        guard text.hasPrefix("/"), !text.contains(where: \.isWhitespace) else { return [] }
        let typed = text.dropFirst().lowercased()
        guard !typed.isEmpty else { return all }
        let starts = all.filter { $0.name.lowercased().hasPrefix(typed) }
        return starts + all.filter { !starts.contains($0) && $0.name.lowercased().contains(typed) }
    }

    /// The description in a file's front matter, on one line.
    private static func detail(_ file: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: file), let data = try? handle.read(upToCount: 4000) else { return "" }
        try? handle.close()
        return description(String(decoding: data, as: UTF8.self))
    }

    static func description(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---", let at = lines.firstIndex(where: { $0.hasPrefix("description:") }) else { return "" }
        var words = String(lines[at].dropFirst("description:".count)).trimmingCharacters(in: .whitespaces)
        if ["", "|", ">", "|-", ">-"].contains(words) {
            words = lines[(at + 1)...].prefix { $0.hasPrefix(" ") }.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        }
        words = words.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        return words.count > 160 ? words.prefix(159) + "…" : words
    }
}

enum ChatFolder {
    /// The branch checked out in a folder, read from .git/HEAD: nil outside a repository or on a bare commit.
    static func branch(_ directory: URL) -> String? {
        guard let git = git(directory), let head = try? String(contentsOf: git.appendingPathComponent("HEAD"), encoding: .utf8), head.hasPrefix("ref: refs/heads/") else { return nil }
        return head.dropFirst("ref: refs/heads/".count).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Where the repository of a folder comes from: the URL of `origin` in .git/config.
    static func origin(_ directory: URL) -> String? {
        guard var git = git(directory) else { return nil }
        // A worktree shares the configuration of the repository it belongs to.
        if let common = try? String(contentsOf: git.appendingPathComponent("commondir"), encoding: .utf8) {
            git = URL(fileURLWithPath: common.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: git)
        }
        guard let config = try? String(contentsOf: git.appendingPathComponent("config"), encoding: .utf8) else { return nil }
        var isOrigin = false
        for line in config.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("[") { isOrigin = line == "[remote \"origin\"]" }
            else if isOrigin, line.hasPrefix("url"), let equals = line.firstIndex(of: "=") { return line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces) }
        }
        return nil
    }

    private static func git(_ directory: URL) -> URL? {
        var folder = directory.standardizedFileURL
        while true {
            let git = folder.appendingPathComponent(".git", isDirectory: true)
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: folder.path + "/.git", isDirectory: &isFolder) {
                if isFolder.boolValue { return git }
                // A worktree's .git is a file that names the folder.
                guard let text = try? String(contentsOfFile: folder.path + "/.git", encoding: .utf8), text.hasPrefix("gitdir: ") else { return nil }
                return URL(fileURLWithPath: text.dropFirst(8).trimmingCharacters(in: .whitespacesAndNewlines), isDirectory: true, relativeTo: folder)
            }
            if folder.path == "/" { return nil }
            folder.deleteLastPathComponent()
        }
    }
}

/// Files sent with a message, as Claude Code takes them: @"/path/to it.mp4".
enum ChatFiles {
    static func message(_ text: String, files: [String]) -> String {
        // A quote in a name would end it early: such a path goes as it is, for Claude to read.
        let names = files.map { $0.contains("\"") ? $0 : "@\"\($0)\"" }.joined(separator: " ")
        guard !names.isEmpty else { return text }
        // The space ends the name, or Claude Code goes on offering files for it.
        return text.hasPrefix("/") ? text + " " + names + " " : names + " " + text
    }
}
