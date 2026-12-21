#!/usr/bin/env python3
"""从 index.template.html 生成介绍页，八种语言，与 app 一致。

模板里只写英文和简体中文（<span lang="en"> / <span lang="zh">）；其余六种语言在
scripts/site/i18n/<lang>.json 里按英文原文查译文，缺一条就报错，不会悄悄退回英文。
头部（标题、描述、OG、hreflang、JSON-LD）按语言生成；FAQ 结构化数据直接解析页面里的 FAQ；
sitemap 一并生成。改页面请改模板和译文表，然后运行：python3 scripts/site/build.py
"""
import datetime
import html
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).parent
TEMPLATE = HERE / "index.template.html"
SITE = "https://chengffei.github.io/nib/"
DOWNLOAD = "https://github.com/chengffei/nib/releases/latest/download/Nib.dmg"

VERSION = re.search(r'CFBundleShortVersionString: "([^"]+)"', (ROOT / "project.yml").read_text()).group(1)
TODAY = datetime.date.today()

MONTHS = {
    "fr": ["janvier", "février", "mars", "avril", "mai", "juin", "juillet", "août", "septembre", "octobre", "novembre", "décembre"],
    "de": ["Januar", "Februar", "März", "April", "Mai", "Juni", "Juli", "August", "September", "Oktober", "November", "Dezember"],
    "es": ["enero", "febrero", "marzo", "abril", "mayo", "junio", "julio", "agosto", "septiembre", "octubre", "noviembre", "diciembre"],
}
DATES = {
    "en": f"{TODAY:%-d %B %Y}",
    "zh": f"{TODAY.year} 年 {TODAY.month} 月 {TODAY.day} 日",
    "zh-Hant": f"{TODAY.year} 年 {TODAY.month} 月 {TODAY.day} 日",
    "ja": f"{TODAY.year}年{TODAY.month}月{TODAY.day}日",
    "ko": f"{TODAY.year}년 {TODAY.month}월 {TODAY.day}일",
    "fr": f"{TODAY.day} {MONTHS['fr'][TODAY.month - 1]} {TODAY.year}",
    "de": f"{TODAY.day}. {MONTHS['de'][TODAY.month - 1]} {TODAY.year}",
    "es": f"{TODAY.day} de {MONTHS['es'][TODAY.month - 1]} de {TODAY.year}",
}

# 顺序 = 语言菜单的顺序。dir 是 docs 下的目录（英文在根）。
# 英文与简中的标题、描述写在这里；其余六种在 i18n/<lang>.json 的 "__meta__" 里。
PAGES = {
    "en": dict(dir="", html_lang="en", og_locale="en_US", name="English",
        title="Nib — Markdown, a Terminal and Claude Code, Side by Side, for Mac",
        description="A free, open-source Mac app that opens .md files as a rendered page, edits them in place Typora-style, and keeps a Ghostty-based terminal beside the document. Works with Claude Code: tab inbox, editor protocol, send selection with ⌥⌘K. Git history in the sidebar. macOS 15+, Apple silicon.",
        og_description="AI writes the spec. You read it. Nib puts formatted Markdown and your AI tools in one window, whether it’s Claude Code or Codex. Designed for product managers.",
        app_description="A free, open-source Mac app that shows Markdown as a page you can edit in place, with a fast terminal beside it for Claude Code and other command-line agents.",
        tiled_alt="Nib with the workspace sidebar, a rendered document and a terminal tiled below it",
        commits_alt="The sidebar’s Commits view: the commit graph, an opened commit and its changed files",
        source_alt="Source mode: Markdown with syntax colours beside the commit list and the terminal"),
    "zh": dict(dir="zh/", html_lang="zh-Hans", og_locale="zh_CN", name="简体中文",
        title="Nib — Markdown、终端和 Claude Code 平铺在一个窗口的 Mac 应用",
        description="免费开源的 Mac 应用：打开 .md 就是排好版的一页，Typora 式就地编辑，文档旁边常驻基于 Ghostty 的终端。配合 Claude Code：标签收件箱、编辑器连接协议、⌥⌘K 发送选区。侧边栏看 git 提交历史。macOS 15+，Apple 芯片。",
        og_description="PRD 交给 AI 写。你只管看。Nib 把排好版的 Markdown 和你的 AI 工具放进同一个窗口，Claude Code、Codex 都行，专为产品经理设计。",
        app_description="免费开源的 Mac 应用：Markdown 打开就是可就地编辑的一页，旁边是流畅的终端，给 Claude Code 等命令行工具用。",
        tiled_alt="Nib：左侧工作区，中间是排好版的文档，下方平铺着终端",
        commits_alt="侧边栏的提交视图：提交图、展开的提交和它改动的文件",
        source_alt="源码模式：带语法着色的 Markdown，旁边是提交列表和终端"),
    "zh-Hant": dict(dir="zh-hant/", html_lang="zh-Hant", og_locale="zh_TW", name="繁體中文"),
    "ja": dict(dir="ja/", html_lang="ja", og_locale="ja_JP", name="日本語"),
    "ko": dict(dir="ko/", html_lang="ko", og_locale="ko_KR", name="한국어"),
    "fr": dict(dir="fr/", html_lang="fr", og_locale="fr_FR", name="Français"),
    "de": dict(dir="de/", html_lang="de", og_locale="de_DE", name="Deutsch"),
    "es": dict(dir="es/", html_lang="es", og_locale="es_ES", name="Español"),
}
# 调试：NIB_SITE_ONLY=en,zh 只生成这几种语言
import os
if os.environ.get("NIB_SITE_ONLY"):
    PAGES = {k: v for k, v in PAGES.items() if k in os.environ["NIB_SITE_ONLY"].split(",")}
# 截图：所有语言都用这三张英文界面截图（1600×1000）；说明文字（alt）英文、简中写在上面，其余六种在 __meta__ 里
SHOTS = dict(tiled="en-tiled.png", commits="en-commits.png", source="en-source.png")
for lang, page in PAGES.items():
    if "title" not in page:
        meta = json.loads((HERE / "i18n" / f"{lang}.json").read_text())["__meta__"]
        page.update(meta)
    page["shot"] = SHOTS["tiled"]
    page["url"] = SITE + page["dir"]
    page["out"] = ROOT / "docs" / page["dir"] / "index.html"
    page["base"] = "../" if page["dir"] else ""
    page["updated"] = DATES[lang]

LANG_SPAN = r'<span lang="{}">(.*?)</span>'


def localize(text, lang):
    """只留本语言的文案。英文、简中直接取模板；其他语言按英文原文查译文表。"""
    if lang == "en":
        text = re.sub(LANG_SPAN.format("zh"), "", text, flags=re.S)
        return re.sub(LANG_SPAN.format("en"), r"\1", text, flags=re.S)
    if lang == "zh":
        text = re.sub(LANG_SPAN.format("en"), "", text, flags=re.S)
        return re.sub(LANG_SPAN.format("zh"), r"\1", text, flags=re.S)
    table = json.loads((HERE / "i18n" / f"{lang}.json").read_text())
    missing = sorted({s for s in re.findall(LANG_SPAN.format("en"), text, re.S) if s not in table})
    assert not missing, f"{lang}: {len(missing)} untranslated, first: {missing[0][:60]!r}"
    text = re.sub(LANG_SPAN.format("zh"), "", text, flags=re.S)
    return re.sub(LANG_SPAN.format("en"), lambda m: table[m.group(1)], text, flags=re.S)


def language_menu(current):
    """导航里的语言菜单：地球图标加当前语言，展开列出全部八种，当前语言打勾；不依赖 JS"""
    check = ('<svg class="check" viewBox="0 0 16 16" aria-hidden="true">'
             '<path d="M3.5 8.5l3 3 6-7" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/></svg>')
    links = []
    for lang, page in PAGES.items():
        if lang == current:
            links.append(f'<a href="#" aria-current="true" lang="{page["html_lang"]}">{check}{page["name"]}</a>')
            continue
        # 从当前页到目标页的相对路径：根页直接写目录名，子目录页先回上一级
        href = ("../" if PAGES[current]["dir"] else "") + page["dir"]
        if not href:
            href = "./" if not PAGES[current]["dir"] else "../"
        links.append(f'<a href="{href}" hreflang="{page["html_lang"]}" lang="{page["html_lang"]}">{page["name"]}</a>')
    globe = ('<svg class="globe" viewBox="0 0 16 16" aria-hidden="true"><g fill="none" stroke="currentColor" stroke-width="1.2">'
             '<circle cx="8" cy="8" r="6.4"/><ellipse cx="8" cy="8" rx="2.8" ry="6.4"/><path d="M1.6 8h12.8M2.6 4.8h10.8M2.6 11.2h10.8"/></g></svg>')
    chevron = ('<svg class="chevron" viewBox="0 0 10 10" aria-hidden="true">'
               '<path d="M2 3.8l3 3 3-3" fill="none" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round"/></svg>')
    return ('<details class="langs"><summary class="lang-toggle" aria-label="Language">'
            f'{globe}<span class="lang-name">{PAGES[current]["name"]}</span>{chevron}</summary>'
            '<div class="langs-menu">' + "".join(links) + "</div></details>")


def plain(fragment):
    return html.unescape(re.sub(r"<[^>]+>", "", fragment)).strip()


def faq_items(page_html):
    pattern = r"<details><summary>(.*?)</summary><p>(.*?)</p></details>"
    return [(plain(q), plain(a)) for q, a in re.findall(pattern, page_html, re.S)]


def head(lang, page, faq):
    esc = lambda s: html.escape(s, quote=True)
    app = {
        "@context": "https://schema.org",
        "@type": "SoftwareApplication",
        "name": "Nib",
        "description": page["app_description"],
        "applicationCategory": "DeveloperApplication",
        "applicationSubCategory": "Markdown editor and terminal",
        "operatingSystem": "macOS 15 or later (Apple silicon)",
        "softwareVersion": VERSION,
        "dateModified": TODAY.isoformat(),
        "inLanguage": page["html_lang"],
        "url": page["url"],
        "downloadUrl": DOWNLOAD,
        "fileFormat": ["text/markdown"],
        "processorRequirements": "Apple silicon (arm64)",
        "screenshot": SITE + "images/" + page["shot"],
        "image": SITE + "images/icon.png",
        "license": "https://www.gnu.org/licenses/gpl-3.0.html",
        "isAccessibleForFree": True,
        "offers": {"@type": "Offer", "price": "0", "priceCurrency": "USD"},
        "author": {"@type": "Person", "name": "Felix", "url": "https://github.com/chengffei"},
        "codeRepository": "https://github.com/chengffei/nib",
    }
    faq_ld = {
        "@context": "https://schema.org",
        "@type": "FAQPage",
        "inLanguage": page["html_lang"],
        "mainEntity": [
            {"@type": "Question", "name": q, "acceptedAnswer": {"@type": "Answer", "text": a}}
            for q, a in faq
        ],
    }
    ld = lambda d: '<script type="application/ld+json">\n' + json.dumps(d, ensure_ascii=False, indent=2) + "\n</script>"
    alternates = [f'<link rel="alternate" hreflang="{p["html_lang"]}" href="{p["url"]}">' for p in PAGES.values()]
    alternates.append(f'<link rel="alternate" hreflang="x-default" href="{SITE}">')
    locales = [f'<meta property="og:locale:alternate" content="{p["og_locale"]}">' for l, p in PAGES.items() if l != lang]
    return "\n".join([
        f"<title>{esc(page['title'])}</title>",
        f'<meta name="description" content="{esc(page["description"])}">',
        f'<link rel="canonical" href="{page["url"]}">',
        *alternates,
        f'<link rel="alternate" type="text/plain" title="llms.txt" href="{SITE}llms.txt">',
        '<meta name="theme-color" content="#f4f6f8">',
        '<meta property="og:type" content="website">',
        '<meta property="og:site_name" content="Nib">',
        f'<meta property="og:url" content="{page["url"]}">',
        f'<meta property="og:title" content="{esc(page["title"])}">',
        f'<meta property="og:description" content="{esc(page["og_description"])}">',
        f'<meta property="og:image" content="{SITE}images/og.png">',
        '<meta property="og:image:width" content="1200">',
        '<meta property="og:image:height" content="630">',
        '<meta property="og:image:alt" content="Nib with a rendered Markdown document and a terminal side by side">',
        f'<meta property="og:locale" content="{page["og_locale"]}">',
        *locales,
        '<meta name="twitter:card" content="summary_large_image">',
        f'<meta name="twitter:title" content="{esc(page["title"])}">',
        f'<meta name="twitter:description" content="{esc(page["og_description"])}">',
        f'<meta name="twitter:image" content="{SITE}images/og.png">',
        f'<link rel="icon" type="image/png" sizes="64x64" href="{page["base"]}images/favicon.png">',
        f'<link rel="apple-touch-icon" href="{page["base"]}images/apple-touch-icon.png">',
        ld(app),
        ld(faq_ld),
    ])


def sitemap():
    links = "".join(f'\n    <xhtml:link rel="alternate" hreflang="{p["html_lang"]}" href="{p["url"]}"/>' for p in PAGES.values())
    links += f'\n    <xhtml:link rel="alternate" hreflang="x-default" href="{SITE}"/>'
    urls = "".join(f"\n  <url>\n    <loc>{p['url']}</loc>\n    <lastmod>{TODAY.isoformat()}</lastmod>{links}\n  </url>" for p in PAGES.values())
    return ('<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" '
            f'xmlns:xhtml="http://www.w3.org/1999/xhtml">{urls}\n</urlset>\n')


def main():
    template = TEMPLATE.read_text()
    for lang, page in PAGES.items():
        body = localize(template, lang)
        out = (body
               .replace("{{HTML_LANG}}", page["html_lang"])
               .replace("{{BASE}}", page["base"])
               .replace("{{LANG_TOGGLE}}", language_menu(lang))
               .replace("{{TILED_SHOT}}", SHOTS["tiled"])
               .replace("{{TILED_SHOT_ALT}}", html.escape(page["tiled_alt"], quote=True))
               .replace("{{COMMITS_SHOT}}", SHOTS["commits"])
               .replace("{{COMMITS_SHOT_ALT}}", html.escape(page["commits_alt"], quote=True))
               .replace("{{SOURCE_SHOT}}", SHOTS["source"])
               .replace("{{SOURCE_SHOT_ALT}}", html.escape(page["source_alt"], quote=True))
               .replace("{{VERSION}}", VERSION)
               .replace("{{UPDATED}}", TODAY.isoformat())
               .replace("{{UPDATED_L}}", page["updated"]))
        out = out.replace("{{HEAD}}", head(lang, page, faq_items(out)))
        assert "{{" not in out and "<span lang=" not in out, lang
        page["out"].parent.mkdir(parents=True, exist_ok=True)
        page["out"].write_text(out)
        print(f"{lang}: {page['out'].relative_to(ROOT)} ({len(out):,} bytes, {len(faq_items(out))} FAQ)")
    if not os.environ.get("NIB_SITE_ONLY"):
        (ROOT / "docs/sitemap.xml").write_text(sitemap())
    print("sitemap: docs/sitemap.xml")
    if not os.environ.get("NIB_SITE_ONLY"):
        sys.dont_write_bytecode = True
        import alternatives  # the unlinked “alternative to X” pages; see alternatives.py
        alternatives.build()


if __name__ == "__main__":
    main()
