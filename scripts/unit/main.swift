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

print(failures == 0 ? "unit checks passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
