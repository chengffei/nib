// Checks for the shell's Foundation-only logic, without building or launching the app.
// Run: sh scripts/unit/run.sh
import AppKit

var failures = 0
func check(_ ok: Bool, _ label: String, line: Int = #line) {
    if !ok { failures += 1; print("FAIL line \(line): \(label)") }
}

// Pinyin
check(Pinyin.syllable("中") == "zhong", "syllable of 中")
check(Pinyin.syllable("a") == nil, "ASCII has no syllable")
check(Pinyin.matches("zhongwen", in: "中文笔记.md"), "full syllables")
check(Pinyin.matches("zw", in: "中文笔记.md"), "initials")
check(Pinyin.matches("zhongw", in: "中文笔记.md"), "syllable then a prefix at the end")
check(Pinyin.matches("wenbj", in: "中文笔记.md"), "starts mid-name")
check(Pinyin.matches("bj", in: "PRD-笔记.md"), "mixed with ASCII")
check(Pinyin.matches("prdbj", in: "PRD笔记.md"), "ASCII then pinyin, contiguous")
check(!Pinyin.matches("zhwen", in: "中文笔记.md"), "no mid-syllable fragment before the end")
check(!Pinyin.matches("zj", in: "中文笔记.md"), "characters must be contiguous")
check(!Pinyin.matches("notes", in: "notes.md"), "ASCII-only names are left to literal matching")

// ImageSizes
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nib-unit-\(getpid())")
try? FileManager.default.createDirectory(at: tmp.appendingPathComponent("a b"), withIntermediateDirectories: true)
let png = tmp.appendingPathComponent("a b/shot.png")
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 30, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4,
                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
try! rep.representation(using: .png, properties: [:])!.write(to: png)
let doc = "x ![a](a%20b/shot.png) y ![b](<a b/shot.png>) ![c](https://e.com/x.png) ![d](missing.png)"
let sizes = ImageSizes.scan(doc, base: tmp.path)
check(sizes[png.standardizedFileURL.path] == [30, 20], "size read from header, percent-encoded and <> paths")
check(sizes.count == 1, "remote and missing images skipped")
check(ImageSizes.resolve("../x.png", base: "/a/b") == "/a/x.png", "relative paths normalised")
try? FileManager.default.removeItem(at: tmp)


// GitLog
let us = GitLog.unitSeparator, rs = GitLog.recordSeparator
let raw = ["c3\(us)c3s\(us)Ann\(us)1700000000\(us)HEAD -> main, origin/main, tag: v1\(us)c2 m1\(us)Merge\(us)line\nCo-Authored-By: X <x@y>\(rs)",
           "c2\(us)c2s\(us)Bo\(us)1600000000\(us)\(us)c1\(us)Two\(us)\(rs)",
           "m1\(us)m1s\(us)Cy\(us)1600000000\(us)origin/HEAD\(us)c1\(us)Side\(us)\(rs)",
           "c1\(us)c1s\(us)Di\(us)1500000000\(us)\(us)\(us)Root\(us)\(rs)"].joined(separator: "\n")
let commits = GitLog.parse(raw)
check(commits.count == 4 && commits[0].parents == ["c2", "m1"], "log parsed with parents")
check(commits[0].bodyWithoutTrailers == "line", "trailers left out of the summary")
check(GitLog.labels(commits[0].refs) == [GitLog.Ref(name: "main", kind: .local), GitLog.Ref(name: "origin/main", kind: .remote), GitLog.Ref(name: "v1", kind: .tag)], "labels")
check(GitLog.labels(commits[2].refs).isEmpty, "remote HEAD pointer hidden")
let lanes = GitLog.lanes(commits)
check(lanes[0].column == 0 && lanes[0].merges == [1], "merge opens a lane for its second parent")
check(lanes[1].column == 0 && lanes[2].column == 1 && lanes[3].column == 0, "first parent keeps the lane, side branch in its own")
check(GitLog.parseNameStatus("M\ta.md\nR100\told.md\tnew.md\n") == [GitLog.FileChange(status: "M", path: "a.md", from: nil), GitLog.FileChange(status: "R", path: "new.md", from: "old.md")], "name-status with renames")
check(GitLog.webURL(remote: "git@github-personal:chengffei/nib.git")?.absoluteString == "https://github.com/chengffei/nib", "ssh alias remote")
check(GitLog.webURL(remote: "https://github.com/a/b.git")?.absoluteString == "https://github.com/a/b", "https remote")

// ClaudeTranscript
let transcript = [
    #"{"type":"user","message":{"role":"user","content":"hi"}}"#,
    #"{"type":"assistant","message":{"id":"m1","content":[{"type":"text","text":"Old answer"}]}}"#,
    #"{"type":"user","message":{"role":"user","content":"again"}}"#,
    #"{"type":"assistant","message":{"id":"m2","content":[{"type":"thinking","thinking":"x"}]}}"#,
    #"{"type":"assistant","message":{"id":"m2","content":[{"type":"text","text":"Checking."}]}}"#,
    #"{"type":"assistant","message":{"id":"m2","content":[{"type":"tool_use","name":"Bash"}]}}"#,
    #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result"}]}}"#,
    #"{"type":"assistant","message":{"id":"m3","content":[{"type":"text","text":"Part one"}]}}"#,
    #"{"type":"assistant","message":{"id":"m3","content":[{"type":"text","text":"Part two"}]}}"#,
    #"{"type":"assistant","isSidechain":true,"message":{"id":"s1","content":[{"type":"text","text":"sub-agent"}]}}"#,
    #"{"type":"system","subtype":"x"}"#,
].joined(separator: "\n")
check(ClaudeTranscript.lastAnswer(Data(transcript.utf8)) == "Part one\n\nPart two", "last assistant message, all its text blocks, sub-agents skipped")
check(ClaudeTranscript.lastAnswer(Data(#"{"type":"assistant","message":{"id":"a","content":[{"type":"tool_use"}]}}"#.utf8)) == nil, "no text, no answer")
do {
    func sent(_ ids: String, _ images: [String]) -> String {
        #"{"type":"user","imagePasteIds":[\#(ids)],"message":{"content":[{"type":"text","text":"x"},"# + images.map {
            #"{"type":"image","source":{"type":"base64","media_type":"image/jpeg","data":"\#(Data($0.utf8).base64EncodedString())"}}"#
        }.joined(separator: ",") + "]}}\n"
    }
    let log = Data((sent("1,2", ["one", "two"]) + sent("1", ["again"]) + #"{"type":"user","message":{"content":"[Image #7]"}}"#).utf8)
    let image = { (n: Int) in ClaudeTranscript.image(n, in: log).map { String(decoding: $0.data, as: UTF8.self) + "." + $0.type } }
    check(image(2) == "two.jpeg" && image(1) == "again.jpeg" && image(7) == nil, "pasted images by number, the latest of each")
}
check(LinesFromEnd(Data("\na\n\nbc\n".utf8)).map { String(decoding: $0, as: UTF8.self) } == ["bc", "a"], "lines from the end, empty ones left out")
check(LinesFromEnd(Data("xa\nb".utf8).dropFirst()).map { String(decoding: $0, as: UTF8.self) } == ["b", "a"], "lines from the end of a slice, no newline at its end")
check(Array(LinesFromEnd(Data())).isEmpty && Array(LinesFromEnd(Data("\n".utf8))).isEmpty, "no lines")

// AnswerBlocks
let reply = """
Draft:

> @Ann ready?  
> second line
>
> last paragraph

Text between.
> another

1. Run
   ```sh
   # > not a quote
     indented
   ```
```inline``` stays text
>
"""
check(AnswerBlock.blocks(in: reply) == [
    AnswerBlock(kind: .quote, text: "@Ann ready?\nsecond line\n\nlast paragraph"),
    AnswerBlock(kind: .quote, text: "another"),
    AnswerBlock(kind: .code, text: "# > not a quote\n  indented"),
], "quotes and fences, marks and list indent left out, empty quote skipped")
check(AnswerBlock.blocks(in: "> a\n\n> b").count == 2, "a blank line parts two quotes")
check(AnswerBlock.blocks(in: "````\n```\nx\n```\n````").map(\.text) == ["```\nx\n```"], "a longer fence holds a shorter one")
check(AnswerBlock.blocks(in: "Plain\n\n- list").isEmpty, "no blocks in plain text")
check(AnswerBlock.blocks(in: "```\n\n  first\n```").first?.firstLine == "first", "first line with text")

let titled = #"{"type":"ai-title","aiTitle":"Old","sessionId":"s"}"# + "\n" + #"{"type":"user"}"# + "\n" + #"{"type":"ai-title","aiTitle":"C app 规划文档","sessionId":"s"}"# + "\n" + #"{"type":"assistant"}"#
check(ClaudeTranscript.lastTitle(Data(titled.utf8)) == "C app 规划文档", "latest ai-title")
check(ClaudeTranscript.lastTitle(Data(#"{"type":"user"}"#.utf8)) == nil, "no title")

// Commit row labels and stats
check(GitLog.rowLabels(["HEAD -> main", "origin/main", "tag: v1"]).map(\.name) == ["main ⇄ origin", "v1"], "local and remote branch merged")
check(GitLog.rowLabels(["main", "origin/dev"]).map(\.name) == ["main", "origin/dev"], "different branches kept")
check(GitLog.shortStat("1 file changed, 189 insertions(+)").map { [$0.files, $0.insertions, $0.deletions] } == [1, 189, 0], "short stat")
check(GitLog.shortStat("3 files changed, 2 insertions(+), 40 deletions(-)").map { [$0.files, $0.insertions, $0.deletions] } == [3, 2, 40], "short stat with deletions")
check(GitLog.shortStat("") == nil, "empty stat")

// Codex adapter (payloads as Codex 0.172 sends them)
do {
    let codex = Codex()
    func event(_ name: String, _ extra: [String: Any] = [:]) -> [String: Any] {
        ["session_id": "01a2639b-f023", "transcript_path": "/tmp/rollout.jsonl", "hook_event_name": name].merging(extra) { a, _ in a }
    }
    check(codex.state(from: event("UserPromptSubmit"))?.phase == .working, "codex prompt is working")
    check(codex.state(from: event("PreToolUse"))?.phase == .working, "codex tool is working")
    check(codex.state(from: event("Stop"))?.phase == .finished && codex.state(from: event("Stop"))?.kind == .codex, "codex stop finished")
    check(codex.state(from: event("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "rm -rf build"]]))?.approval == "Bash(rm -rf build)", "codex approval")
    check(codex.state(from: event("SessionEnd"))?.alive == false, "codex session end")
    check(codex.state(from: event("PreCompact")) == nil, "codex other events ignored")
    check(codex.state(from: event("Stop"))?.transcript == "/tmp/rollout.jsonl", "codex transcript")
    check(codex.resumeCommand(sessionID: "01a2639b-f023") == "codex resume 01a2639b-f023", "codex resume")
    check(!codex.isIdleTitle("⠋ scratchpad") && codex.isIdleTitle("Count to 300 slowly | scratchpad") && !codex.isIdleTitle(""), "codex idle title")
    check(codex.sessionTitle(fromTerminalTitle: "⠙ Count to 300 slowly | scratchpad") == "Count to 300 slowly", "codex session title")
    check(codex.sessionTitle(fromTerminalTitle: "Fix a | b parsing | nib") == "Fix a | b parsing", "codex title with a bar")
    check(codex.sessionTitle(fromTerminalTitle: "⠋ scratchpad") == nil && codex.sessionTitle(fromTerminalTitle: "scratchpad") == nil, "codex unnamed")
    check(codex.sessionTitle(fromTerminalTitle: "[ ! ] Action Required | Run touch a.txt | scratchpad") == nil, "codex approval title")
    let rollout = """
    {"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":1000},"model_context_window":100000},"rate_limits":{"primary":{"used_percent":10.0,"window_minutes":10080,"resets_at":1797082649},"secondary":null}}}
    {"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":20218},"model_context_window":475000},"rate_limits":{"primary":{"used_percent":73.0,"window_minutes":10080,"resets_at":1797082649},"secondary":{"used_percent":5.0,"window_minutes":300,"resets_at":1797000000}}}}
    {"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"done"}}
    """
    let usage = codex.usage(fromTranscript: Data(rollout.utf8))
    check(usage?.limits.map(\.usedPercent) == [5, 73] && usage?.limits.map(\.windowMinutes) == [300, 10080], "codex limits, shortest first")
    check(usage?.contextTokens == 20218 && usage?.contextSize == 475000, "codex context")
    check(codex.lastAnswer(Data(rollout.utf8)) == "done", "codex last answer")
    check(codex.usage(fromTranscript: Data("{}".utf8)) == nil, "codex no usage")
    check(Codex.enablingHooks(in: "") == "[features]\nhooks = true\n", "toml: new table")
    check(Codex.enablingHooks(in: "[tui]\nx = 1\n") == "[tui]\nx = 1\n\n[features]\nhooks = true\n", "toml: table appended")
    check(Codex.enablingHooks(in: "[features]\nfoo = true\n[tui]\n") == "[features]\nhooks = true\nfoo = true\n[tui]\n", "toml: line added")
    check(Codex.enablingHooks(in: "[features]\nhooks = false # off\n") == "[features]\nhooks = true\n", "toml: line set")
    let on = "[mcp]\nhooks = false\n[features]\nhooks = true\n"
    check(Codex.enablingHooks(in: on) == on && Codex.hooksEnabled(in: on), "toml: already on")
    check(!Codex.hooksEnabled(in: "[mcp]\nhooks = true\n"), "toml: hooks of another table")
}

// Agents and the Claude Code adapter
let claude = ClaudeCode()
check(claude.isIdleTitle("✳ Counting from 1 to 200"), "idle title")
do {
    let shanghai = TimeZone(identifier: "Asia/Shanghai")!
    var cal = Calendar(identifier: .gregorian); cal.timeZone = shanghai
    let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 11))!
    let output = """
    You are currently using your subscription to power your Claude Code usage

    Current session: 11% used · resets Dec 11 at 2pm (Asia/Shanghai)
    Current week (all models): 22% used · resets Dec 15 at 2:30pm (Asia/Shanghai)
    Current week (Fable): 0% used · resets Dec 15 at 2pm (Asia/Shanghai)
    """
    let limits = claude.limits(fromUsageOutput: output, now: now)
    check(limits.map(\.usedPercent) == [11, 22] && limits.map(\.windowMinutes) == [300, 10080], "usage command limits")
    check(limits.first?.resetsAt == cal.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 14)), "session reset")
    check(limits.last?.resetsAt == cal.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 14, minute: 30)), "weekly reset")
    let newYear = ClaudeCode.resetDate("Jan 2 at 9am (Asia/Shanghai)", now: now)
    check(newYear == cal.date(from: DateComponents(year: 2027, month: 1, day: 2, hour: 9)), "reset across the year")
    check(ClaudeCode.resetDate("1pm (Asia/Shanghai)", now: now) == cal.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 13)), "time-only reset")
    check(claude.limits(fromUsageOutput: "Not logged in", now: now).isEmpty, "no limits")
}
check(!claude.isIdleTitle("◐ Counting from 1 to 200") && !claude.isIdleTitle("⠂ Claude Code") && !claude.isIdleTitle("claude"), "working title")
let usage = claude.usage(from: [
    "rate_limits": ["five_hour": ["used_percentage": 23.5, "resets_at": 1738425600], "seven_day": ["used_percentage": 41.2]],
    "context_window": ["used_percentage": 12, "context_window_size": 200000,
                       "current_usage": ["input_tokens": 10, "cache_creation_input_tokens": 1000, "cache_read_input_tokens": 200000]],
    "cost": ["total_cost_usd": 1.5],
    "model": ["id": "claude-opus-5-6", "display_name": "Opus 5.6"],
])
check(usage.model == "Opus 5.6", "model name")
do {
    let now = Date(timeIntervalSince1970: 1_000_000)
    func elapsed(_ left: Double?, _ minutes: Int?) -> Double? {
        AgentUsage.elapsed(AgentUsage.Limit(usedPercent: 1, resetsAt: left.map { now.addingTimeInterval($0) }, windowMinutes: minutes), now: now)
    }
    check(abs((elapsed(12060, 300) ?? 0) - 0.33) < 1e-9 && elapsed(20000, 300) == 0, "share of the window passed")
    check(elapsed(nil, 300) == nil && elapsed(60, nil) == nil && elapsed(-1, 300) == nil, "no mark without a reset, a length, or once reset")
    check(AgentUsage(contextPercent: 10, contextTokens: 98043, contextSize: 1_000_000).shownContextSize == 1_000_000, "context size shown")
    check(AgentUsage(contextPercent: 33, contextTokens: 132_368, contextSize: 1_000_000).shownContextSize == nil, "context size left out when the percentage is of another size")
    check(AgentUsage.compact(1_000_000) == "1M", "whole millions")
}
check(claude.usage(from: ["model": ["id": "deepseek-chat"]]).model == "deepseek-chat" && claude.usage(from: [:]).model == nil, "model id without a name; no model")
check(usage.limits == [AgentUsage.Limit(usedPercent: 23.5, resetsAt: Date(timeIntervalSince1970: 1738425600), windowMinutes: 300),
                       AgentUsage.Limit(usedPercent: 41.2, resetsAt: nil, windowMinutes: 10080)], "limits, shortest window first")
check(usage.contextTokens == 201010 && usage.contextPercent == 12 && usage.costUSD == 1.5, "context and cost")
check(claude.usage(from: ["context_window": ["used_percentage": 30]]).limits.isEmpty, "no limits without a plan (other providers)")
check(AgentUsage.current([AgentUsage.Limit(usedPercent: 5, resetsAt: Date(timeIntervalSince1970: 0))]) == [AgentUsage.Limit(usedPercent: 0, resetsAt: nil)], "a reset window is back at 0% with no reset time")
check(AgentUsage.compact(201010) == "201k" && AgentUsage.compact(1_250_000) == "1.2M" && AgentUsage.compact(950) == "950", "compact counts")
let stop = claude.state(from: ["hook_event_name": "Stop", "session_id": "s1", "transcript_path": "/t.jsonl",
                               "background_tasks": [["type": "monitor", "status": "running"], ["type": "bash", "status": "running"]]])
check(stop?.phase == .finished && stop?.backgroundTasks == 1 && stop?.transcript == "/t.jsonl" && stop?.kind == .claude, "Stop: monitors left out")
check(claude.state(from: ["hook_event_name": "PermissionRequest", "session_id": "s", "tool_name": "Bash", "tool_input": ["command": "git push"]])?.approval == "Bash(git push)", "approval summary")
// AgentDetail: the inbox's line.
do {
    func detail(_ name: String, _ more: [String: Any]) -> String? {
        claude.state(from: ["hook_event_name": name, "session_id": "s"].merging(more) { $1 })?.detail
    }
    check(detail("Stop", ["last_assistant_message": "## Done\n\nThe **bar** is in `a.md`, see [docs](https://x.y).\n```\ncode\n```\n| a | b |\n1. next"]) == "Done The bar is in a.md, see docs. next", "detail: reply without markup")
    check(detail("Stop", [:]) == nil && detail("Stop", ["last_assistant_message": "```\ncode\n```"]) == nil, "detail: no reply, or only code")
    check(detail("Stop", ["last_assistant_message": String(repeating: "字", count: 900)])?.count == AgentDetail.limit, "detail: long reply cut")
    check(detail("PostToolUse", ["tool_name": "Bash", "tool_input": ["command": "swift test", "description": "Run the tests"]]) == "Bash: Run the tests", "detail: a command's purpose")
    check(detail("PostToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/a/b/notes.md"]]) == "Read: notes.md", "detail: file name")
    check(detail("PostToolUse", ["tool_name": "mcp__jira__jira_search", "tool_input": [String: Any]()]) == "jira_search", "detail: MCP tool")
    check(detail("StopFailure", ["error": "rate_limit"]) == "rate_limit" && detail("UserPromptSubmit", ["prompt": "fix it"]) == "fix it", "detail: error and prompt")
}
check(claude.state(from: ["hook_event_name": "Unknown", "session_id": "s"]) == nil, "unknown events change nothing")
check(claude.resumeCommand(sessionID: "abc-1") == "claude --resume abc-1" && claude.resumeCommand(sessionID: "a;rm") == nil, "resume command, safe ids only")
let tid = UUID()
check(Agents.parseReportName("\(tid.uuidString).json").map { $0.terminal == tid && $0.kind == .claude && !$0.usage } == true, "Claude event file")
check(Agents.parseReportName("\(tid.uuidString).usage.json").map { $0.usage && $0.kind == .claude } == true, "Claude usage file")
check(Agents.parseReportName("\(tid.uuidString).nope.json") == nil && Agents.parseReportName(".\(tid.uuidString).123") == nil, "unknown agents and temp files skipped")


// SessionRegistry
do {
    var registry = SessionRegistry()
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let day = 86_400.0
    registry.started("a", agent: .claude, directory: "/p/one", transcript: nil, now: t0)
    registry.started("a", agent: .claude, directory: "/p/one", transcript: "/t/a.jsonl", now: t0 + 10)
    check(registry.entries.count == 1 && registry.entries[0].transcript == "/t/a.jsonl", "a session started twice is one entry, transcript kept")
    for _ in 0..<5 { registry.seen("a", turn: true, transcript: nil, now: t0 + 20) }
    registry.started("b", agent: .claude, directory: "/p/two", transcript: nil, now: t0 + 30)
    registry.seen("b", turn: true, transcript: nil, now: t0 + 40)
    registry.started("c", agent: .codex, directory: "/p/one", transcript: nil, now: t0 + 50)
    registry.note("c", "  keep  ")
    registry.started("d", agent: .claude, directory: "/p/old", transcript: nil, now: t0 - 10 * day)
    for _ in 0..<9 { registry.seen("d", turn: true, transcript: nil, now: t0 - 10 * day) }
    registry.started("e", agent: .claude, directory: "/p/pin", transcript: nil, now: t0 - 20 * day)
    registry.pin("e", true)
    let now = t0 + 60
    let shown = registry.shown(live: ["b"], missing: [], now: now).map(\.id)
    check(shown == ["b", "c", "a"], "running, then noted or many-turn recent sessions, latest first; marked ones apart: \(shown)")
    check(registry.shown(live: [], missing: ["a"], now: now).map(\.id) == ["c"], "few-turn and gone sessions left out")
    check(registry.shown(live: [], missing: [], now: now, limit: 1).map(\.id) == ["c"], "limit")
    check(registry.shown(live: ["b"], listed: ["b"], now: now).map(\.id) == ["c", "a"], "a running session listed with the open tabs is not repeated")
    check(registry.shown(live: ["b"], now: now, limit: 1).map(\.id) == ["b", "c"], "running sessions listed nowhere else do not count in the limit")
    do {
        var marks = registry
        marks.pin("a", true, now: t0 + 100)
        marks.pin("c", true, now: t0 + 90)
        check(marks.followUps().map(\.id) == ["c", "a", "e"], "follow-ups oldest mark first: \(marks.followUps().map(\.id))")
        // Pinned before 12-21: no mark date, placed by when the session started.
        if let index = marks.entries.firstIndex(where: { $0.id == "e" }) { marks.entries[index].markedAt = nil }
        check(marks.followUps().map(\.id) == ["e", "c", "a"], "an old pin goes by its start")
        marks.setNext("a", "  reply to Li  ")
        check(marks.entry("a")?.next == "reply to Li", "next step trimmed")
        marks.pin("a", false)
        check(marks.entry("a")?.next == nil && marks.entry("a")?.markedAt == nil && !marks.followUps().contains { $0.id == "a" }, "unmarking drops the next step")
        check(marks.shown(live: [], missing: [], now: now, limit: 8).map(\.id) == ["a"], "unmarked comes back to the list")
    }
    check(registry.entry("c")?.note == "keep" && registry.entry("c")?.label == "keep", "note trimmed and shown as the label")
    registry.note("c", "  ")
    check(registry.entry("c")?.note == nil && registry.entry("c")?.label == "one", "empty note cleared, folder as the label")
    registry.title("c", "Named")
    check(registry.entry("c")?.label == "Named", "the agent's title as the label")
    registry.lastQuit = ["a", "b", "zz"]
    check(registry.pendingFromLastQuit(live: ["b"], missing: []).map(\.id) == ["a"], "last quit: unknown and running sessions left out")
    registry.replace("a", with: "a2", now: now)
    check(registry.entry("a") == nil && registry.entry("a2")?.turns == 5 && registry.lastQuit == ["b", "zz"], "resumed under a new id keeps the entry")
    let groups = registry.grouped(now: now)
    check(groups.first?.folder == "/p/one" && groups.first?.entries.map(\.id) == ["a2", "c"], "grouped by folder, latest group first: \(groups.map(\.folder))")
    check(registry.grouped(matching: "named").flatMap(\.entries).map(\.id) == ["c"], "search by title")
    do {
        var old = SessionRegistry()
        for (id, age) in [("new", 1.0), ("edge", 13.9), ("old", 15), ("pinned", 40), ("noted", 40), ("running", 40), ("gone", 1)] {
            old.started(id, agent: .claude, directory: "/p", transcript: nil, now: now - age * day)
            old.title(id, "task " + id)
        }
        old.pin("pinned", true); old.note("noted", "n")
        let ids = { (query: String) in Set(old.grouped(matching: query, live: ["running"], missing: ["gone", "running"], now: now).flatMap(\.entries).map(\.id)) }
        check(ids("") == ["new", "edge", "pinned", "noted", "running"], "show all: two weeks, and what is pinned, noted or running")
        check(ids("old") == ["old"] && ids("gone").isEmpty, "search reaches older sessions, not gone ones")
    }
    registry.remove("b")
    check(registry.entry("b") == nil && registry.lastQuit == ["zz"], "removed from the list and the last quit")
    registry.started("f", agent: .claude, directory: "/p/f", transcript: nil, now: t0 - 20 * day)
    registry.prune(keepDays: 30, now: t0 + 15 * day) { !["e", "f"].contains($0.id) }
    check(registry.entries.map(\.id).sorted() == ["a2", "c", "d", "e"], "pruned: gone transcript older than the period; recent and marked ones kept")
    check(SessionRegistry.daysLeft(registry.entry("d")!, keepDays: 30, now: t0 + 15 * day) == 5, "days left before the transcript goes")
    check(SessionRegistry.daysLeft(registry.entry("d")!, keepDays: nil) == nil, "agents that keep transcripts have no expiry")
    let encoded = try! JSONEncoder().encode(registry)
    check((try? JSONDecoder().decode(SessionRegistry.self, from: encoded)) == registry, "round-trips through JSON")
}

// One name for a session and its tab
do {
    func make(_ notes: [String: String?]) -> SessionRegistry {
        var r = SessionRegistry()
        for (id, note) in notes { r.started(id, agent: .claude, directory: "/p", transcript: nil); r.note(id, note) }
        return r
    }
    var r = make(["a": nil, "b": nil, "c": "C"]), tab = TabName()
    r.began("a", in: &tab, resuming: nil)
    check(tab == TabName() && r.entry("a")?.note == nil, "names: nothing named, automatic titles stay")
    r.renameTab(&tab, to: "  Work ", running: "a")
    check(tab == TabName(text: "Work", session: "a") && r.entry("a")?.note == "Work", "names: a tab's rename names its session")
    r.renameSession("a", to: "Later", tab: &tab)
    check(tab.text == "Later" && r.entry("a")?.note == "Later", "names: a rename in the list names the tab")
    r.began("b", in: &tab, resuming: nil)
    check(tab == TabName(text: "Later", session: "a") && r.entry("b")?.note == nil, "names: /clear keeps the tab's name, the new session does not take it")
    r.renameSession("b", to: " ", tab: &tab)
    check(tab.text == "Later", "names: clearing an unnamed session leaves another session's name on the tab")
    var again = tab
    r.restored("b", in: &again)
    check(again.text == "Later" && r.entry("b")?.note == nil, "names: still so after a relaunch")
    r.began("c", in: &tab, resuming: nil)
    check(tab == TabName(text: "C", session: "c") && r.entry("a")?.note == "Later", "names: a named session resumed in a tab shows its name")
    r.renameSession("c", to: "", tab: &tab)
    check(tab == TabName() && r.entry("c")?.note == nil, "names: an empty name goes back to the automatic one on both")
    r.renameTab(&tab, to: "Deploy", running: nil)
    r.began("b", in: &tab, resuming: nil)
    check(r.entry("b")?.note == "Deploy" && tab.session == "b", "names: named before the agent started, the first session takes it")
    r.started("b2", agent: .claude, directory: "/p", transcript: nil)
    r.began("b2", in: &tab, resuming: "b")
    check(r.entry("b2")?.note == "Deploy", "names: resumed under a new id")
    var old = make(["x": nil, "y": "Y", "z": "Z"])
    var x = TabName(text: "X"), y = TabName(), z = TabName(text: "Tab")
    old.restored("x", in: &x); old.restored("y", in: &y); old.restored("z", in: &z)
    check(old.entry("x")?.note == "X" && y.text == "Y" && old.entry("z")?.note == "Tab" && z.text == "Tab", "names: tabs saved before, either name used, the tab's over the list's")
}

// ClaudeTranscript.markdown
do {
    let jsonl = [
        #"{"type":"user","message":{"role":"user","content":"Fix the bug"}}"#,
        #"{"type":"assistant","message":{"id":"m1","role":"assistant","content":[{"type":"thinking","thinking":"hmm"},{"type":"text","text":"Looking."}]}}"#,
        #"{"type":"assistant","message":{"id":"m1","role":"assistant","content":[{"type":"tool_use","name":"Read"}]}}"#,
        #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"file"}]}}"#,
        #"{"type":"assistant","message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"Done."}]}}"#,
        #"{"type":"assistant","isSidechain":true,"message":{"id":"s1","role":"assistant","content":[{"type":"text","text":"sub-agent"}]}}"#,
        #"{"type":"user","message":{"role":"user","content":"<command-name>/clear</command-name>"}}"#,
        #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Thanks"}]}}"#,
    ].joined(separator: "\n")
    let md = ClaudeTranscript.markdown(jsonl, title: "T", header: ["Folder: ~/x"])
    check(md == "# T\n\n- Folder: ~/x\n\n## You\n\nFix the bug\n\n## Claude\n\nLooking.\nDone.\n\n## You\n\nThanks\n", "markdown export: prompts and answers only, one heading per answer: \(md.debugDescription)")
}

// TerminalPaths.match
do {
    let files: Set<String> = ["/r/docs/PRD-Whitelist-Phase1.md", "/r/todo.md", "/r/中文 笔记.md", "/r/需求说明.md"]
    let resolve = { (p: String) -> String? in
        let full = p.hasPrefix("/") ? p : "/r/" + p
        return files.contains(full) ? full : nil
    }
    func at(_ rows: [String], _ row: Int, _ needle: String) -> TerminalPaths.Match? {
        let line = rows[row]
        let offset = line.distance(from: line.startIndex, to: line.range(of: needle)!.lowerBound)
        return TerminalPaths.match(rows: rows, row: row, offset: offset, resolve: resolve)
    }
    let wrapped = ["  /r/docs/PRD-White", "  list-Phase1.md", "  /r/todo.md", "  next words"]
    let prd = TerminalPaths.Match(path: "/r/docs/PRD-Whitelist-Phase1.md", line: nil), todo = TerminalPaths.Match(path: "/r/todo.md", line: nil)
    check(at(wrapped, 0, "docs") == prd, "path wrapped onto the next row, clicked on its first row")
    check(at(wrapped, 1, "Phase") == prd, "path wrapped onto the next row, clicked on its second row")
    check(at(wrapped, 2, "todo") == todo, "a path on a row of its own")
    check(at(wrapped, 3, "next") == nil, "plain words are no path")
    check(at(["  /r/docs/PR", "  D-Whitelist-Ph", "  ase1.md"], 1, "White") == prd, "path over three rows, clicked in the middle")
    check(at(["⏺ Update(docs/PRD-Whitelist-Phase1.md)"], 0, "docs") == prd, "relative path in a tool row")
    check(at(["see todo.md:42, then"], 0, "todo") == .init(path: "/r/todo.md", line: 42), "line number")
    check(at(["改了「todo.md」和别的"], 0, "todo") == todo, "Chinese quotes end a path")
    check(at(["已记到todo.md里"], 0, "todo") == todo, "Chinese words right around a path")
    check(at(["见 需求说明.md。"], 0, "说") == .init(path: "/r/需求说明.md", line: nil), "Chinese file name")
    check(at(["@todo.md"], 0, "todo") == todo, "mention")
    check(at(["gone.md todo.mdx"], 0, "gone") == nil && at(["gone.md todo.mdx"], 0, "todo") == nil, "missing files and other extensions")
    let pictures = { (p: String) -> String? in ["/r/shots/a.png", "/r/图.JPG"].first { $0 == p || $0 == "/r/" + p } }
    func picture(_ row: String, _ offset: Int) -> String? { TerminalPaths.match(rows: [row], row: 0, offset: offset, resolve: pictures)?.path }
    check(picture("⏺ Read(shots/a.png)", 9) == "/r/shots/a.png" && picture("见 图.JPG。", 2) == "/r/图.JPG", "image paths")
    func number(_ rows: [String], _ row: Int, _ offset: Int) -> Int? { TerminalPaths.imageNumber(rows: rows, row: row, offset: offset) }
    let two = ["❯ 看[Image #1]和 [Image #12] 吗"]
    check(number(two, 0, 3) == 1 && number(two, 0, 12) == 1 && number(two, 0, 15) == 12, "image numbers, first and last character")
    check(number(two, 0, 2) == nil && number(two, 0, 13) == nil, "beside an image number")
    check(number(["❯ see [Image", "  #3] here"], 0, 8) == 3 && number(["❯ see [Image", "  #3] here"], 1, 2) == 3, "image number wrapped")
    check(number(["❯ see [Image", "  #3] here"], 1, 0) == nil, "the indent is no image")
    check(TerminalPaths.bases(from: "/a/b/c") { $0 == "/a/b" } == ["/a/b/c", "/a/b"], "folders up to the repository")
    check(TerminalPaths.bases(from: "/a/b") { _ in false } == ["/a/b"], "no repository: the folder alone")
}

// Today's to-dos
do {
    let file = "# Today\n\nnote\n- [ ] a\n  under a\n* [X] b\n- [ ] c\n\n```\n- [ ] code\n```\n- plain\n"
    var list = TodayList(file)
    check(list.text == file.replacingOccurrences(of: "[X]", with: "[x]"), "today: text kept")
    check(list.open.map(\.text) == ["a", "c"] && list.done.map(\.text) == ["b"], "today: items, not those in code")
    list.move(list.open[1].id, to: 0)
    check(list.text.contains("note\n- [ ] c\n* [x] b\n- [ ] a\n  under a\n\n```"), "today: reorder takes the lines under an item along")
    list.add("  d\n e ")
    check(list.open.map(\.text) == ["c", "a", "d e"], "today: added after the last open item, as one line")
    list.add("   ")
    check(list.open.count == 3, "today: blank text adds nothing")
    let c = list.open[0].id
    list.rename(c, " "); list.setDone(c, true)
    check(list.done.map(\.text) == ["c", "b"], "today: done; an empty name changes nothing")
    check(list.takeDone() == ["- [x] c", "* [x] b"] && list.done.isEmpty && list.text.hasPrefix("# Today\n\nnote\n- [ ] a\n  under a\n- [ ] d e\n"), "today: done items taken out")
    var fresh = TodayList("# Today\n")
    fresh.add("x"); fresh.add("y")
    check(fresh.text == "# Today\n\n- [ ] x\n- [ ] y\n", "today: first items in a new file")
    var empty = TodayList("")
    empty.add("x")
    check(empty.text == "- [ ] x\n", "today: empty file")
    var noBreak = TodayList("- [ ] x")
    noBreak.add("y")
    check(noBreak.text == "- [ ] x\n- [ ] y", "today: no final line break")
    var crlf = TodayList("# T\r\n\r\n- [ ] x\r\n")
    check(crlf.text == "# T\r\n\r\n- [ ] x\r\n" && crlf.open.first?.text == "x", "today: CRLF kept")
    crlf.add("y")
    check(crlf.text == "# T\r\n\r\n- [ ] x\r\n- [ ] y\r\n", "today: CRLF in a new item")
    var again = TodayList("- [x] y\n- [ ] x\n- [ ] x\n")
    again.adoptIdentities(from: fresh)
    check(again.items[0].id == fresh.items[1].id && again.items[1].id == fresh.items[0].id && again.items[2].id != fresh.items[0].id, "today: identities by text")
    let first = TodayList.archive("", adding: ["- [x] a"], day: "2026-12-16")
    check(first == "## 2026-12-16\n\n- [x] a\n", "today: new archive")
    check(TodayList.archive(first, adding: ["- [x] b"], day: "2026-12-16") == "## 2026-12-16\n\n- [x] a\n- [x] b\n", "today: same day again")
    check(TodayList.archive(first, adding: ["- [x] b"], day: "2026-12-17") == first + "\n## 2026-12-17\n\n- [x] b\n", "today: next day")
    check(TodayList.archive(first, adding: [], day: "2026-12-17") == first, "today: nothing to archive")
}

// StarPrompt: its own defaults suite, removed afterwards; never the app's.
do {
    let suite = "nib-unit-star-\(getpid())"
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    let calendar = Calendar(identifier: .gregorian)
    func day(_ n: Int) -> Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: n, hour: 9))! }
    let prompt = StarPrompt(defaults: store)
    var due = false
    for _ in 1...12 { due = prompt.noteDocumentOpened(on: day(1), calendar: calendar) || due }
    check(!due && prompt.documentCount == 12 && prompt.dayCount == 1, "star: twelve documents on one day are not enough")
    check(!prompt.noteDocumentOpened(on: day(2), calendar: calendar) && prompt.dayCount == 2, "star: second day")
    check(prompt.noteDocumentOpened(on: day(5), calendar: calendar), "star: due on the third distinct day")
    check(prompt.shown && !prompt.noteDocumentOpened(on: day(6), calendar: calendar), "star: once ever")
    check(prompt.documentCount == 14 && prompt.dayCount == 3, "star: no counting after it was shown")
    check(!StarPrompt(defaults: store).noteDocumentOpened(on: day(9), calendar: calendar), "star: survives a relaunch")
    check(Set(store.persistentDomain(forName: suite)!.keys) == ["openedDocumentCount", "openDayCount", "openDayLast", "starPromptShown"],
          "star: stores only the counters and the flag")

    store.removePersistentDomain(forName: suite)
    let slow = StarPrompt(defaults: store)
    due = false
    for n in 1...9 { due = slow.noteDocumentOpened(on: day(n), calendar: calendar) || due }
    check(!due, "star: nine documents over nine days are not enough")
    check(slow.noteDocumentOpened(on: day(9), calendar: calendar), "star: due at the tenth document")

    store.removePersistentDomain(forName: suite)
    let early = StarPrompt(defaults: store)
    early.markShown()
    due = false
    for n in 1...12 { due = early.noteDocumentOpened(on: day(n), calendar: calendar) || due }
    check(!due && early.documentCount == 0, "star: starring from the menu first prevents the prompt")
}

// UpdateCheck: GitHub's release JSON and version order.
do {
    func release(_ tag: String, asset: String = "Nib.dmg") -> Release? {
        Release(json: Data("""
        {"tag_name":"\(tag)","html_url":"https://example.com/page","assets":[
          {"name":"Nib-1.dmg","browser_download_url":"https://example.com/other"},
          {"name":"\(asset)","browser_download_url":"https://example.com/dmg"}]}
        """.utf8))
    }
    let latest = release("v0.18.0")
    check(latest?.version == "0.18.0" && latest?.download.path == "/dmg", "update: version and Nib.dmg from the release")
    check(release("v0.18.0", asset: "x.zip")?.download.path == "/page", "update: no Nib.dmg falls back to the page")
    check(latest?.isNewer(than: "0.9.0") == true && latest?.isNewer(than: "0.17.1") == true, "update: newer, compared by number")
    check(latest?.isNewer(than: "0.18.0") == false && latest?.isNewer(than: "0.18.1") == false, "update: same or older is not newer")
    check(Release(json: Data(#"{"message":"API rate limit exceeded"}"#.utf8)) == nil, "update: an error message is not a release")
}

// Comments: what the agent gets, and keeping unsent ones.
do {
    let text = CommentMessage.text(path: "docs/a.md", items: [
        .init(startLine: 1234, endLine: 1234, quote: "launch\n  date", text: "move to May\nor June"),
        .init(startLine: 3, endLine: 5, quote: "x", text: "cut"),
    ])
    check(text == "Please revise docs/a.md following these comments:\n\n1. Line 1234 “launch date”\n   move to May\n   or June\n\n2. Lines 3–5 “x”\n   cut\n", "comments: message")
    check(CommentMessage.shortened(String(repeating: "a", count: 500)).count == 121, "comments: a long passage is cut")
    check(CommentMessage.path("/p/docs/a.md", from: "/p") == "docs/a.md" && CommentMessage.path("/pq/a.md", from: "/p") == "/pq/a.md"
          && CommentMessage.path("/a.md", from: "/") == "/a.md", "comments: path relative to the agent's folder")

    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = CommentFile(url: folder.appendingPathComponent("comments.json"))
    let comment = DocumentComment(from: 3, passage: "**a**", quote: "a", text: "b")
    file.set([comment], for: "/a.md")
    file.set([comment], for: "/b.md")
    file.set([], for: "/a.md")
    check(file.all() == ["/b.md": [comment]], "comments: kept per document, removed when none are left")
    check(DocumentComment(comment.body) == comment, "comments: round trip with the page")
}

// Chat view: a transcript's lines as a conversation, and the input box on the terminal's screen.
do {
    func log(_ lines: [String]) -> ChatLog {
        var log = ChatLog()
        for line in lines { log.read(Data(line.utf8)) }
        log.settle()
        return log
    }
    func prompt(_ id: String, _ text: String, parent: String = "", more: String = "") -> String {
        #"{"type":"user","uuid":"\#(id)","parentUuid":"\#(parent)","message":{"content":"\#(text)"}\#(more)}"#
    }
    func answer(_ id: String, _ text: String) -> String {
        #"{"type":"assistant","uuid":"\#(id)","message":{"content":[{"type":"text","text":"\#(text)"}]}}"#
    }
    let step = #"{"type":"assistant","uuid":"s","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls","description":"List files"}}]}}"#
    let result = #"{"type":"user","uuid":"r","message":{"content":[{"type":"tool_result","tool_use_id":"t1","is_error":true}]}}"#
    let basic = log([prompt("a", "hi"), step, answer("b", "done")])
    check(basic.items.map(\.kind) == [.prompt, .step, .answer] && basic.items[1].text == "List files" && !basic.items[1].done, "chat: prompt, running step, answer")
    let ended = log([prompt("a", "hi"), step, result, answer("b", "done"), answer("b", "done")])
    check(ended.items.count == 3 && ended.items[1].done && ended.items[1].failed, "chat: a result ends its step; a line read twice counts once")
    let meta = #","isMeta":true"#, side = #","isSidechain":true"#, task = #","origin":{"kind":"task-notification"}"#
    check(log([prompt("a", "x", more: meta), prompt("b", "x", more: side), prompt("c", "x", more: task),
               prompt("d", "<system-reminder>x")]).items.isEmpty, "chat: only what the user wrote")
    let slash = #"<command-message>pa</command-message>\n<command-name>/pa</command-name>\n<command-args>plan</command-args>"#
    check(log([prompt("a", slash)]).items.first?.text == "/pa plan", "chat: slash command")
    let rewound = log([prompt("a", "one"), answer("b", "1"), prompt("c", "two", parent: "b"), answer("d", "2"), prompt("e", "three", parent: "b")])
    check(rewound.items.map(\.text) == ["one", "1", "three"], "chat: what was rewound is gone")
    let queue = #"{"type":"queue-operation","operation":"enqueue","content":"next"}"#
    check(log([prompt("a", "one"), queue]).queued == ["next"] && log([queue, prompt("a", "next")]).queued.isEmpty, "chat: queued until taken up")

    let rule = String(repeating: "─", count: 20)
    check(ChatInputBox.text("text\n\(rule)\n❯ hello\n  world\n\(rule)\n  auto mode") == "helloworld", "chat: input box")
    check(ChatInputBox.text("\(rule)\nTeach auto mode?\n❯ 1. Yes\n  2. Not now\nenter to confirm") == nil, "chat: a menu is not the input box")
    check(ChatInputBox.text("\(rule)\n❯ old\n\(rule)\nChoose\n❯ 1. Yes") == nil, "chat: a menu below the box has the keyboard")
    check(ChatInputBox.text("\(rule)\n❯ /model\n\(rule)\n  ❯ /model          Switch model\n    /effort         Set it") == "/model", "chat: commands offered below the box")
    check(ChatInputBox.holds("hello world and more", box: "helloworldandmore") && !ChatInputBox.holds("hello there you", box: "Try\"edit\""), "chat: the box shows what was typed")

    let permission = "text\n\(rule)\n Bash command\n\n   touch a.txt\n   Create a file\n\n Do you want to proceed?\n ❯ 1. Yes\n   2. Yes, and don’t ask again\n   3. No\n\n Esc to cancel · Tab to amend"
    let menu = ChatMenu.read(permission)
    check(menu?.question == "Do you want to proceed?" && menu?.options.map(\.label) == ["Yes", "Yes, and don’t ask again", "No"] && menu?.selected == 1, "chat: a permission's answers")
    check(menu?.body == "Bash command\n\n  touch a.txt\n  Create a file", "chat: what a permission is for")
    check(menu == ChatMenu.read(permission.replacingOccurrences(of: "❯ 1", with: "  1").replacingOccurrences(of: "  2.", with: "❯ 2.")), "chat: the same question with another answer marked")
    let choice = ChatMenu.read("\(rule)\n ☐ Colour\n\nWhich one?\n\n❯ 1. Red\n     Warm\n  2. Blue\n     Cold\n  3. Type something.\n\(rule)\n  4. Chat about this\n\nEnter to select · Esc to cancel")
    check(choice?.question == "Which one?" && choice?.options.map(\.detail) == ["Warm", "Cold", "", ""] && choice?.options[2].isWritten == true, "chat: a choice with explanations")
    check(ChatMenu.read("\(rule)\nWhich?\n❯ 1. [ ] Red\n  2. [✔] Blue\nEnter to select") == nil, "chat: boxes to tick stay in the terminal")
    check(ChatMenu.read("❯ 1. first\n  2. second\n\(rule)\n❯ \n\(rule)") == nil, "chat: a numbered prompt above the box is no question")
    check(ChatMenu.read("\(rule)\nWhich?\n❯ 1. Red\n  2. Blue\n↓ 3. Green\n") == nil && ChatMenu.read("\(rule)\nWhich?\n❯ 1. Red\n  2. Blue\n+2 more options") == nil, "chat: a question not all on screen")
    check(ChatMenu.read("\(rule)\nSelect model\n❯ 1. Opus 5.6 ✔     For complex work\n  2. Haiku 5.5      Fast\n  ▸ More models")?.options.map(\.detail) == ["For complex work", "Fast"], "chat: answers in columns")
    check(ChatMode.read("\(rule)\n❯\n\(rule)\n  ⏵⏵ auto mode on (shift+tab to cycle)") == "auto mode", "chat: permission mode")
    let edit = #"{"type":"assistant","uuid":"e","timestamp":"2026-12-26T01:02:03.500Z","message":{"content":[{"type":"tool_use","id":"t2","name":"Edit","input":{"file_path":"/a.md","old_string":"x","new_string":"y\nz"}}]}}"#
    let edited = log([edit, #"{"type":"user","uuid":"f","message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":"ok"}]}}"#]).items.first
    check(edited?.detail == "- x\n+ y\n+ z" && edited?.isDiff == true && edited?.tool == "edit" && edited?.printed == "ok" && edited?.at != nil, "chat: an edit's lines")
    check(SideQuestion.command(session: "a-1", model: "claude-opus-5-6[1m]", effort: "medium")?.hasSuffix("--model 'claude-opus-5-6[1m]' --effort medium") == true
          && SideQuestion.command(session: "a; rm", model: nil, effort: nil) == nil && SideQuestion.command(session: "a", model: "x'y", effort: nil)?.contains("--model") == false, "side chat: the command")
    check(!SideQuestion.onlyReading.contains("'") && !SideQuestion.onlyReading.contains("\\"), "side chat: the hook can be quoted in any shell")
    check(SideQuestion.event(Data(#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"hi"}}}"#.utf8)) == .text("hi")
          && SideQuestion.event(Data(#"{"type":"result","subtype":"success","is_error":false,"result":"hi"}"#.utf8)) == .ended(error: nil)
          && SideQuestion.event(Data(#"{"type":"result","subtype":"success","is_error":true,"result":"limit"}"#.utf8)) == .ended(error: "limit"), "side chat: the stream")
    let asked = SideQuestion.prompt("why", about: "It is so.", before: [ChatItem(id: "1", kind: .prompt, text: "one"), ChatItem(id: "2", kind: .answer, text: "two")])
    check(asked.contains("User: one\n\nYou: two") && asked.contains("It is so.") && asked.hasSuffix("Question: why"), "side chat: what is asked")
    func local(_ id: String, _ text: String) -> String { #"{"type":"system","subtype":"local_command","uuid":"\#(id)","content":"\#(text)"}"# }
    let set = log([prompt("a", "hi"), local("b", "<command-name>/model</command-name>"), local("c", "<local-command-stdout>Kept model as `Opus 5.6`</local-command-stdout>"),
                   local("d", "<local-command-stdout>Set model to `Haiku 5.5`</local-command-stdout>"), local("e", "<local-command-stdout>Set model to `Opus 5.6`</local-command-stdout>")])
    check(set.items.map(\.text) == ["hi", "Set model to Opus 5.6"] && set.items.last?.kind == .setting, "chat: a changed model is one note, an unchanged one none")
    let switching = ChatMenu.read("──────\n  Switch model?\n  Your next response will be slower\n  The full history gets re-read.\n\n  ❯ 1. Yes, switch to Opus 5.6\n    2. No, go back\n\n  enter to confirm · esc to cancel")
    check(switching?.question == "Switch model?" && switching?.body == "Your next response will be slower\nThe full history gets re-read." && switching?.options.count == 2, "chat menu: the question first, what it means under it")
    let trust = "──────\n Adding a new directory:\n\n /tmp/extra\n\n Is this a directory you trust?\n\n ❯ No, leave it out\n   Yes, add it\n\n enter to confirm · esc to cancel"
    let adding = ChatMenu.read(trust)
    check(adding?.question == "Adding a new directory:" && adding?.options.map(\.label) == ["No, leave it out", "Yes, add it"] && adding?.selected == 1 && adding?.isNumbered == false
          && adding?.body == "/tmp/extra\n\nIs this a directory you trust?" && ChatMenu.read(trust.replacingOccurrences(of: "enter to confirm", with: "more")) == nil, "chat menu: options without numbers")
    check(ChatInputBox.text("──────\n❯ /cd /tmp/play/sub\n──────\n  ❯ sub/   directory") == "/cd/tmp/play/sub", "chat box: folders offered under it")
    check(ChatFiles.message("look", files: ["/a b.mp4", "/c.txt"]) == "@\"/a b.mp4\" @\"/c.txt\" look" && ChatFiles.message("/review", files: ["/a"]) == "/review @\"/a\" "
          && ChatFiles.message("", files: ["/a"]) == "@\"/a\" " && ChatFiles.message("hi", files: []) == "hi", "chat: files sent with a message")
    let repository = FileManager.default.temporaryDirectory.appendingPathComponent("nib-origin-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: repository.appendingPathComponent(".git/worktrees/w"), withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: repository.appendingPathComponent("w/deep"), withIntermediateDirectories: true)
    try? "[core]\n\tbare = false\n[remote \"origin\"]\n\turl = git@github.com:a/b.git\n[branch \"main\"]\n".write(to: repository.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
    try? "ref: refs/heads/side\n".write(to: repository.appendingPathComponent(".git/worktrees/w/HEAD"), atomically: true, encoding: .utf8)
    try? "../..\n".write(to: repository.appendingPathComponent(".git/worktrees/w/commondir"), atomically: true, encoding: .utf8)
    try? "gitdir: \(repository.path)/.git/worktrees/w\n".write(to: repository.appendingPathComponent("w/.git"), atomically: true, encoding: .utf8)
    check(ChatFolder.origin(repository) == "git@github.com:a/b.git" && ChatFolder.origin(repository.appendingPathComponent("w/deep")) == "git@github.com:a/b.git"
          && ChatFolder.branch(repository.appendingPathComponent("w")) == "side", "chat: where a folder's repository comes from")
    try? FileManager.default.removeItem(at: repository)
    let commands = [ChatCommand(name: "model", detail: ""), ChatCommand(name: "add-mod", detail: "")]
    check(ChatCommand.matching("/mod", in: commands).map(\.name) == ["model", "add-mod"] && ChatCommand.matching("/model x", in: commands).isEmpty, "chat: commands offered")
    check(ChatCommand.description("---\nname: a\ndescription: |\n  One\n  two\n---\n") == "One two", "chat: a skill's description")
}

print(failures == 0 ? "unit checks passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
