<p align="center">
  <img src="docs/images/icon-256.png" width="128" alt="Nib">
</p>

<h1 align="center">Nib</h1>

<p align="center">
  <b>AI writes the spec. You read it.</b><br>
  Nib puts formatted Markdown and your AI tools in one window, whether it’s Claude Code or Codex.<br>
  Designed for product managers. Free and open source.
</p>

<p align="center">
  <a href="https://github.com/chengffei/nib/releases/latest/download/Nib.dmg"><b>Download</b></a> ·
  <a href="https://chengffei.github.io/nib/">Website</a>
</p>

<p align="center">
  <b>English</b> ·
  <a href="README.zh-Hans.md">简体中文</a>
</p>

<p align="center">
  <img src="docs/images/en-tiled.png" width="800" alt="Nib with the workspace sidebar, a rendered document and a terminal tiled below it">
</p>

## No more switching

Editor, terminal, Finder. Now it’s one window: read what AI wrote, fix a line, and tell it what’s next.

- **It opens as a page.** Headings, tables, checklists, code, footnotes, GitHub alerts (`> [!NOTE]`) and Mermaid diagrams are rendered the moment the file opens.
- **Press `⌘E` to edit, right there.** Only the line you're on shows its Markdown, the way Typora works. `⌘/` shows the whole source, with syntax colours.
- **It leaves your file alone.** Saving writes back your edits and nothing else, byte for byte, so `git diff` shows only what you changed.
- **It keeps up.** When Claude Code, a script or anything else rewrites a file, the page reloads in about a tenth of a second.

## Document and terminal, tiled

- **A terminal beside the document.** ``⌃` `` opens it on the left, right or bottom. It's [Ghostty](https://ghostty.org)'s engine drawing natively with Metal, so long agent sessions stay smooth.
- **Tabs, many of them.** `⌘T` opens another terminal tab while you're typing in one; click the selected tab’s name to rename it, as in Finder. Drag the gap to resize, or maximize the terminal to the top.
- **Quick view.** Click a Markdown or image path in Claude Code’s output, or a pasted `[Image #1]`, and it opens over the window. Esc or a click elsewhere puts it away; `⌘↩` opens a document in a tab, an image in its default app.
- **Today’s to-dos.** A short list for the day beside the inbox bell, kept in a plain `today.md` that agents can read and change too. Off until you turn it on in Settings.
- **Terminals outlive documents.** Close the last document and the terminal stays, in a window of its own. Open a document there and it moves back beside it.
- **Back where you left off.** Quit and reopen Nib: terminal tabs come back with their names and folders, and Claude Code sessions resume.
- **Tiles, not panels.** Document, terminal and sidebar sit as cards with a gap between them; the one you're typing in has an accent outline.

## Working with Claude Code

- **An inbox for every tab.** The bell in the terminal’s tab bar shows which tabs need your approval, which have finished and which are still working, across all windows. Click one to go there.
- **See it at work.** A tab running Claude Code shows a turning arc.
- **Claude sees what you see.** Nib speaks Claude Code's editor protocol: `claude` started in a Nib terminal knows the document you're on and what you've selected.
- **Send a selection.** Select lines and press `⌥⌘K`; they arrive in Claude's input as `@file#L12-20`.
- **Comment, then send it all.** Select a passage while reading and write what should change. When you're done, one button puts every comment in Claude's input with its line numbers. Nothing is written to the file.
- **Paths are links.** `⌘`-click a path Claude prints and the document opens in Nib. Drag files from the sidebar or Finder into the terminal to paste their paths.

Status and session restore use Claude Code hooks, which Nib adds to `~/.claude/settings.json` when you click **Connect** in Settings › Terminal. They do nothing outside Nib's terminals.

## Workspace and git

<p align="center">
  <img src="docs/images/en-commits.png" width="800" alt="The sidebar's Commits view: the commit graph, an opened commit and its changed files">
</p>

- **A sidebar when you want it.** Show it as a tile on the left or right, or hide it and let it slide out from the edge when you need it.
- **Files and commits.** The Files view shows your workspace folders marked as in VS Code: M modified, U new, D deleted (struck through where it was). The Commits view draws the history as a graph; open a commit to see its files, open a file, or look at its diff.
- **Find anything.** `⇧⌘O` opens files by name, pinyin included. `⇧⌘F` searches every Markdown file in the workspace and jumps to the line.

## Writing

- **Paste a screenshot.** It's saved next to the document in `name.assets/` and linked with a relative path.
- **Paste from the web.** Rich text from browsers, Google Docs and Feishu becomes clean Markdown.
- **Tables, task lists, outline.** GitHub Flavored Markdown. `⇧⌘L` shows the outline.
- **Source mode with colours.** Headings, quotes, links, emphasis and code each have their own colour; turn on line numbers if you like.
- **Export.** Print, or export a PDF or a single-file HTML with images embedded.

<p align="center">
  <img src="docs/images/en-source.png" width="800" alt="Source mode: Markdown with syntax colours beside the commit list and the terminal">
</p>

## Make it yours

- **Light, dark, or following macOS.** One choice for the whole window: document, sidebar and terminal alike.
- **Type.** Body and code fonts, size and paragraph spacing. The terminal uses your code font.
- **Shortcuts.** Change the keys for the commands in Settings › Shortcuts.
- **Eight languages.** English, Simplified Chinese, Traditional Chinese, Japanese, Korean, French, German and Spanish.

## How it compares

- **Typora** is the model for editing in place. It's paid, built on Electron, and has no terminal.
- **VS Code** has a terminal and Claude Code's extension, but it's an IDE: Markdown is source text with a preview beside it.
- **Terminal apps** such as Ghostty or Otty run Claude Code well, but the documents it writes open somewhere else.
- **Obsidian** is built around a vault and plugins. Nib opens any `.md` where it is.

## What it doesn't do

- No built-in AI, account or API key. Claude Code, Codex or any other command-line agent runs in the terminal with your own login.
- It doesn't edit code. For code, just ask AI.
- No git writing: Nib shows history and diffs; commits and pushes stay in the terminal.
- No plugins or sync.
- Raw HTML in a file isn't rendered. A file you downloaded shouldn't be able to run scripts.

## Install

1. Download [Nib.dmg](https://github.com/chengffei/nib/releases/latest/download/Nib.dmg) and drag Nib to Applications.
2. Nib isn't notarized by Apple, so macOS blocks it the first time. Open it and click **Done**. Then go to **System Settings › Privacy & Security**, scroll down and click **Open Anyway**.
3. To make Nib the default for Markdown, select any `.md` file in Finder, press `⌘I`, choose Nib under **Open with**, and click **Change All**.

Requires macOS 15 or later on Apple silicon.

## Shortcuts

| Action | Keys |
|---|---|
| Edit / read | `⌘E` |
| Source | `⌘/` |
| Show, focus or hide the terminal | ``⌃` `` |
| New terminal tab | ``⇧⌃` ``, or `⌘T` in the terminal |
| Close terminal tab | `⌘W` in the terminal |
| Send selection to Claude | `⌥⌘K` |
| Comment on selection | `⇧⌘M` |
| Quick open | `⇧⌘O` |
| Search the workspace | `⇧⌘F` |
| Today’s to-dos | `⌃⌘T` |
| Find in document | `⌘F` |
| Sidebar | `⌃⌘S` |
| Outline | `⇧⌘L` |
| Switch tabs | `⌘1`–`⌘9`, `⇧⌘[` `⇧⌘]` |
| Reopen closed tab | `⇧⌘T` |
| Text size | `⌘=` `⌘-` `⌘0` |

## Build from source

Requires Xcode 26, Node.js and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
cd Web && npm install && npm run build && cd ..   # bundle the editor core into Nib/Editor
xcodegen generate
xcodebuild -project Nib.xcodeproj -scheme Nib -configuration Release -derivedDataPath .build/DerivedData build
```

The app is in `.build/DerivedData/Build/Products/Release/Nib.app`. The shell is SwiftUI and AppKit in `Nib/`; the editor core is [CodeMirror 6](https://codemirror.net/) in `Web/src/`; the terminal view is `Packages/GhosttyTerminal`, whose prebuilt libghostty engine SwiftPM downloads on the first build.

## Credits

Terminal by [Ghostty](https://ghostty.org)'s libghostty, through a fork of [GhosttyTerminal](https://github.com/oesoll/GhosttyTerminal). Editing by [CodeMirror 6](https://codemirror.net/). Reading view and export by [markdown-it](https://github.com/markdown-it/markdown-it). Web paste by [Turndown](https://github.com/mixmark-io/turndown). All bundled packages and their licenses are listed in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md). Nib isn't affiliated with Typora, Ghostty or Anthropic.

## Contributing

Issues and pull requests are welcome. Code contributions require agreeing to the [Contributor License Agreement](CLA.md).

## License

[GPL-3.0](LICENSE).

---

<sub>Made by Felix Atelier</sub>
