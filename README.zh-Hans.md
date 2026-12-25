<p align="center">
  <img src="docs/images/icon-256.png" width="128" alt="Nib">
</p>

<h1 align="center">Nib</h1>

<p align="center">
  <b>PRD 交给 AI 写。你只管看。</b><br>
  Nib 把排好版的 Markdown 和你的 AI 工具放进同一个窗口，Claude Code、Codex 都行。<br>
  专为产品经理设计。免费开源。
</p>

<p align="center">
  <a href="https://github.com/chengffei/nib/releases/latest/download/Nib.dmg"><b>下载</b></a> ·
  <a href="https://chengffei.github.io/nib/zh/">官网</a>
</p>

<p align="center">
  <a href="README.md">English</a> ·
  <b>简体中文</b>
</p>

<p align="center">
  <img src="docs/images/en-tiled.png" width="800" alt="Nib：左侧工作区，中间是排好版的文档，下方平铺着终端">
</p>

## 不用再切来切去

以前要在编辑器、终端和 Finder 之间来回切。现在一个窗口就够了：读 AI 写的文档，顺手改一行，再让它接着写。

- **打开就是一页。** 标题、表格、待办、代码、脚注、GitHub 提示块（`> [!NOTE]`）和 Mermaid 图，文件一打开就已排好版。
- **按 `⌘E` 就地编辑。** 只有光标所在的那一行显示 Markdown 标记，其余保持排版，和 Typora 一样。`⌘/` 显示全文源码，带语法着色。
- **不乱动你的文件。** 保存时只写回你改的地方，其余逐字节不变，`git diff` 里只有你的改动。
- **跟得上。** Claude Code、脚本或别的程序改了文件，页面约 0.1 秒内刷新。

## 文档和终端平铺

- **文档旁边就有终端。** ``⌃` `` 在左侧、右侧或底部打开终端。内核是 [Ghostty](https://ghostty.org)，用 Metal 原生渲染，长时间跑 AI 也流畅。
- **多个终端标签。** 在终端里按 `⌘T` 再开一个标签，像在访达里一样点选中标签的名字改名。拖动卡片间的空隙调大小，或把终端最大化到顶部。
- **终端不随文档关闭。** 关掉最后一个文档，终端还在，变成一个独立的终端窗口；在里面打开文档，终端又回到文档旁边。
- **今日待办。** 收件箱铃铛旁的当天短清单，存成普通的 `today.md`，Agent 也能读写。默认关闭，在设置里打开。
- **重开接着干。** 退出再打开 Nib，终端标签的名字和目录都会恢复，Claude Code 会话自动接上。
- **平铺卡片，不是面板。** 文档、终端、侧边栏各是一张卡片，之间留出间隙；正在输入的那张有强调色描边。

## 和 Claude Code 一起工作

- **每个标签都进收件箱。** 终端标签条上的铃铛列出所有窗口里的终端标签：哪个在等你批准、哪个已完成、哪个还在工作。点一条直接跳过去。
- **看得见它在忙。** 正在跑 Claude Code 的标签上有一个转动的圆弧。
- **Claude 看得见你在看什么。** Nib 实现了 Claude Code 的编辑器连接协议：在 Nib 终端里启动的 `claude`，知道你正在看哪个文档、选中了哪几行。
- **把选区发给它。** 选中几行按 `⌥⌘K`，Claude 的输入框里会出现 `@文件#L12-20`。
- **边读边批注，一次发出去。** 阅读时选中一段，写下要怎么改；读完点一个按钮，所有批注带着行号进到 Claude 的输入框。原文件里不会写入任何东西。
- **点一下就能看。** 点 Claude 输出里的 Markdown 或图片路径，或者贴进去的 `[Image #1]`，内容就浮在窗口上；按 Esc 或点别处就收起，`⌘↩` 在标签页中打开文档，图片用默认 App 打开。
- **路径就是链接。** 按住 `⌘` 点 Claude 输出的路径，文档在 Nib 里打开。把侧边栏或访达里的文件拖进终端，会粘贴成路径。

状态提醒和会话恢复依靠 Claude Code 的 hooks：在「设置 › 终端」里点「连接」，Nib 会把它们加进 `~/.claude/settings.json`。它们在 Nib 以外的终端里不起作用。

## 工作区与 git

<p align="center">
  <img src="docs/images/en-commits.png" width="800" alt="侧边栏的提交视图：提交图、展开的提交和它改动的文件">
</p>

- **随用随显的侧边栏。** 显示时是左侧或右侧的一张卡片，隐藏后需要时从窗口边缘滑出。
- **文件与提交。** 「文件」视图列出工作区，标记照 VS Code：M 修改、U 新增、D 删除（在原处划线显示）。「提交」视图把历史画成分支图；展开一个提交可以看改动的文件、打开文件、查看差异。
- **什么都找得到。** `⇧⌘O` 按名字打开文件，支持拼音。`⇧⌘F` 搜索工作区里所有 Markdown，直接跳到那一行。

## 写作

- **粘贴截图。** 存到文档旁的 `文档名.assets/`，以相对路径插入。
- **粘贴网页。** 浏览器、Google 文档、飞书里的富文本会转成干净的 Markdown。
- **表格、待办、大纲。** 支持 GitHub Flavored Markdown。`⇧⌘L` 显示大纲。
- **带颜色的源码模式。** 标题、引用、链接、强调、代码各有颜色，可以打开行号。
- **导出。** 打印，或导出 PDF、图片内嵌的单文件 HTML。

<p align="center">
  <img src="docs/images/en-source.png" width="800" alt="源码模式：带语法着色的 Markdown，旁边是提交列表和终端">
</p>

## 按你的习惯

- **浅色、深色或跟随系统。** 整个窗口用同一个选择：文档、侧栏和终端一起变。
- **字体。** 正文与代码字体、字号、段落间距。终端使用你的代码字体。
- **快捷键。** 在「设置 › 快捷键」里修改。
- **8 种语言。** 英文、简体中文、繁体中文、日文、韩文、法文、德文、西班牙文。

## 和别的工具比

- **Typora** 是就地编辑的榜样。它收费、基于 Electron，也没有终端。
- **VS Code** 有终端和 Claude Code 插件，但它是 IDE：Markdown 是源码，预览在旁边。
- **终端应用**（如 Ghostty、Otty）跑 Claude Code 很好，但它写出的文档要到别处打开。
- **Obsidian** 围绕笔记库和插件。Nib 直接打开任何位置的 `.md`。

## 不做什么

- 不内置 AI，不要账号和 API Key。Claude Code、Codex 等命令行工具在终端里用你自己的登录运行。
- 不编辑代码。想看代码，问 AI 就好。
- 不做 git 写操作：Nib 只看历史和差异，提交、推送仍在终端里完成。
- 不做插件和同步。
- 不渲染文件里的原始 HTML：下载来的文件不应该能执行脚本。

## 安装

1. 下载 [Nib.dmg](https://github.com/chengffei/nib/releases/latest/download/Nib.dmg)，把 Nib 拖进「应用程序」。
2. Nib 没有经过 Apple 公证，第一次打开会被拦下：点「完成」，再到「系统设置 › 隐私与安全性」，往下找到 Nib，点「仍要打开」。
3. 想让 Nib 成为 Markdown 的默认应用：在访达里选中任意 `.md` 文件，按 `⌘I`，在「打开方式」里选 Nib，点「全部更改」。

需要 macOS 15 或更高版本，Apple 芯片的 Mac。

## 快捷键

| 操作 | 按键 |
|---|---|
| 编辑 / 阅读 | `⌘E` |
| 源码 | `⌘/` |
| 显示、聚焦或收起终端 | ``⌃` `` |
| 新建终端标签 | ``⇧⌃` ``，或在终端里按 `⌘T` |
| 关闭终端标签 | 在终端里按 `⌘W` |
| 把选区发给 Claude | `⌥⌘K` |
| 批注选中内容 | `⇧⌘M` |
| 快速打开 | `⇧⌘O` |
| 搜索工作区 | `⇧⌘F` |
| 今日待办 | `⌃⌘T` |
| 文档内查找 | `⌘F` |
| 侧边栏 | `⌃⌘S` |
| 大纲 | `⇧⌘L` |
| 切换标签页 | `⌘1`–`⌘9`、`⇧⌘[` `⇧⌘]` |
| 重新打开关闭的标签页 | `⇧⌘T` |
| 字号 | `⌘=` `⌘-` `⌘0` |

## 从源码构建

需要 Xcode 26、Node.js 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。

```sh
cd Web && npm install && npm run build && cd ..   # 把编辑器内核打包进 Nib/Editor
xcodegen generate
xcodebuild -project Nib.xcodeproj -scheme Nib -configuration Release -derivedDataPath .build/DerivedData build
```

构建结果在 `.build/DerivedData/Build/Products/Release/Nib.app`。外壳是 `Nib/` 里的 SwiftUI 和 AppKit；编辑器内核是 `Web/src/` 里的 [CodeMirror 6](https://codemirror.net/)；终端视图是 `Packages/GhosttyTerminal`，首次构建时 SwiftPM 会下载预编译的 libghostty 内核。

## 致谢

终端基于 [Ghostty](https://ghostty.org) 的 libghostty，经由 [GhosttyTerminal](https://github.com/oesoll/GhosttyTerminal) 的分支接入。编辑基于 [CodeMirror 6](https://codemirror.net/)，阅读视图与导出基于 [markdown-it](https://github.com/markdown-it/markdown-it)，网页粘贴基于 [Turndown](https://github.com/mixmark-io/turndown)。打包的全部依赖及其许可证见 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)。Nib 与 Typora、Ghostty、Anthropic 均无关联。

## 参与贡献

欢迎提交 issue 和 pull request。贡献代码需要同意[贡献者许可协议](CLA.md)。

## 许可证

[GPL-3.0](LICENSE)。

---

<sub>Made by Felix Atelier</sub>
