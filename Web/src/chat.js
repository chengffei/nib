// The chat view's page: a Claude Code session as a conversation. The shell (Nib/ChatView.swift) reads the transcript and
// sends items; this only draws them and reports clicks. A bundle of its own: it needs none of the editor.

import MarkdownIt from 'markdown-it'

const post = (type, body = {}) => window.webkit?.messageHandlers.chat.postMessage({ type, ...body })
const words = window.__chat?.words ?? {}
const log = document.getElementById('log')
const place = document.getElementById('place')
const earlier = document.getElementById('earlier')
const working = document.getElementById('working')
const doing = working.querySelector('.doing'), clock = working.querySelector('.clock')
earlier.textContent = words.earlier ?? 'Show earlier'
earlier.onclick = () => post('earlier')

// Raw HTML is shown as text, and images as links: nothing in an answer can run or load anything.
const md = new MarkdownIt({ html: false, linkify: true })
md.linkify.set({ fuzzyLink: false, fuzzyEmail: false })
md.renderer.rules.image = (tokens, i) => {
  const src = tokens[i].attrGet('src') ?? ''
  return `<a href="${md.utils.escapeHtml(src)}">${md.utils.escapeHtml(tokens[i].content || src)}</a>`
}
md.renderer.rules.table_open = () => '<div class="table"><table>'
md.renderer.rules.table_close = () => '</table></div>'

let items = []
let nodes = [] // { from, to, el }: the items each element shows
const paths = new Map() // as written → whether a file is there

const element = (tag, className, text) => {
  const el = document.createElement(tag)
  if (className) el.className = className
  if (text !== undefined) el.textContent = text
  return el
}

const ICONS = {
  copy: '<rect x="5.5" y="5.5" width="8" height="8" rx="1.8"/><path d="M10.5 5.5V4.3a1.8 1.8 0 0 0-1.8-1.8H4.3a1.8 1.8 0 0 0-1.8 1.8v4.4a1.8 1.8 0 0 0 1.8 1.8h1.2"/>',
  ask: '<path d="M6.2 11.2H3.6L2 12.6V4.3a1.5 1.5 0 0 1 1.5-1.5h6.4a1.5 1.5 0 0 1 1.5 1.5v.9"/><circle cx="10.8" cy="10" r="2.7"/><path d="M12.8 12l1.4 1.4"/>',
  done: '<path d="M3.5 8.5l3 3 6-7"/>',
}
const icon = (name) => `<svg viewBox="0 0 16 16" width="16" height="16" fill="none" stroke="currentColor" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${ICONS[name]}</svg>`

function copyButton(text) {
  const button = element('button', 'copy')
  const show = (name, label) => { button.innerHTML = icon(name); button.title = label; button.setAttribute('aria-label', label) }
  show('copy', words.copy ?? 'Copy')
  button.onclick = () => {
    post('copy', { text: text() })
    show('done', words.copied ?? 'Copied')
    setTimeout(() => show('copy', words.copy ?? 'Copy'), 1200)
  }
  return button
}

/** A quote's text as it would be sent: its paragraphs without the marker. */
const quoteText = (quote) => {
  const copy = quote.cloneNode(true)
  for (const b of copy.querySelectorAll('.copy')) b.remove()
  const holder = element('div')
  holder.style.cssText = 'position:absolute;left:-9999px;width:2000px'
  holder.append(copy)
  document.body.append(holder)
  const text = copy.innerText.trim()
  holder.remove()
  return text
}

function answer(item) {
  const el = element('div', 'answer')
  const body = element('div', 'md')
  body.innerHTML = md.render(item.text)
  for (const li of body.querySelectorAll('li')) {
    const text = (li.firstElementChild?.tagName === 'P' ? li.firstElementChild : li).firstChild
    const box = text?.nodeType === Node.TEXT_NODE && /^\[([ xX])\]\s+/.exec(text.data)
    if (!box) continue
    li.classList.add('task')
    text.data = (box[1] === ' ' ? '☐ ' : '☑ ') + text.data.slice(box[0].length)
  }
  for (const pre of body.querySelectorAll('pre')) pre.append(copyButton(() => pre.querySelector('code').textContent.replace(/\n$/, '')))
  for (const quote of body.querySelectorAll('blockquote')) if (!quote.parentElement.closest('blockquote')) quote.append(copyButton(() => quoteText(quote)))
  linkPaths(body)
  el.append(body, bar(item))
  return el
}

/** Under a message: copy, ask beside, and when it was written. */
function bar(item) {
  const el = element('div', 'bar')
  el.append(copyButton(() => item.text))
  if (item.kind === 'answer') {
    const ask = element('button', 'ask'), label = words.ask ?? 'Ask in side chat'
    ask.innerHTML = icon('ask')
    ask.title = label
    ask.setAttribute('aria-label', label)
    ask.onclick = () => post('ask', { text: item.text })
    el.append(ask)
  }
  if (item.at) {
    const time = element('time', '', ago(item.at))
    time.dataset.at = item.at
    time.title = new Date(item.at * 1000).toLocaleString(words.locale)
    el.append(time)
  }
  return el
}
const relative = new Intl.RelativeTimeFormat(words.locale, { numeric: 'auto' })
function ago(at) {
  const minutes = Math.max(0, Math.floor((Date.now() / 1000 - at) / 60))
  if (minutes < 1) return relative.format(0, 'second')
  if (minutes < 60) return relative.format(-minutes, 'minute')
  if (minutes < 60 * 24) return relative.format(-Math.floor(minutes / 60), 'hour')
  return new Date(at * 1000).toLocaleString(words.locale, { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' })
}
setInterval(() => { for (const time of log.querySelectorAll('time')) time.textContent = ago(time.dataset.at) }, 30000)

const opened = new Set() // folds the user opened: a group by "g" and its first step, a step by its id

/** A fold whose content is made when it is first opened. */
function fold(key, className, title, fill) {
  const el = element('details', className)
  el.append(element('summary', '', title))
  const open = () => { if (el.children.length < 2) el.append(fill()) }
  el.open = opened.has(key)
  if (el.open) open()
  el.ontoggle = () => { if (el.open) { opened.add(key); open() } else opened.delete(key) }
  return el
}

const KINDS = ['command', 'read', 'edit', 'search', 'agent', 'tool']
/** "Ran 2 commands, read a file": what finished steps did, in the order they began. */
function summary(all) {
  // One still running, or waiting to be allowed, has not been done.
  const group = all.filter((step) => step.done)
  if (!group.length) return all[all.length - 1].text
  if (group.length === 1 && !KINDS.slice(0, -1).includes(group[0].tool)) return group[0].text
  const counts = new Map()
  for (const step of group) { const kind = KINDS.includes(step.tool) ? step.tool : 'tool'; counts.set(kind, (counts.get(kind) ?? 0) + 1) }
  return [...counts].map(([kind, n], i) => {
    const text = (words[n === 1 ? kind + '1' : kind] ?? `${kind} × %d`).replace('%d', n)
    return i ? text[0].toLowerCase() + text.slice(1) : text
  }).join(words.join ?? ', ')
}

function stepBody(step) {
  const box = element('div', 'io')
  if (step.detail && step.detail !== step.text) {
    const code = element('code', step.diff ? 'diff' : '')
    if (step.diff) for (const line of step.detail.split('\n')) code.append(element('span', line[0] === '+' ? 'in' : line[0] === '-' ? 'out' : '', line || ' '))
    else code.textContent = step.detail
    box.append(code)
  }
  if (step.printed && !(step.diff && !step.failed)) box.append(element('code', step.failed ? 'printed failed' : 'printed', step.printed))
  return box
}

function steps(group) {
  const one = (step) => {
    const has = (step.detail && step.detail !== step.text) || step.printed
    return has ? fold(step.id, step.failed ? 'step failed' : 'step', step.text, () => stepBody(step)) : element('div', step.failed ? 'step failed' : 'step', step.text)
  }
  return fold('g' + group[0].id, group.some((step) => step.done) ? 'steps' : 'steps running', summary(group), () => {
    const list = element('div', 'list')
    for (const step of group) list.append(one(step))
    return list
  })
}

// What was sent with a message, over it: images as they are, other files as a card with their name. A click opens them.
const thumbs = {}
function shelf(row) {
  let el = row.querySelector('.pictures')
  if (!el) row.prepend(el = element('div', 'pictures'))
  return el
}
function ask(key) {
  if (key in thumbs) return
  thumbs[key] = ''
  post('thumb', { key })
}
const MOVIE = /\.(mp4|mov|m4v|avi|mkv|webm)$/i
function card(path) {
  const name = path.replace(/\/$/, '').split('/').pop(), type = /\.([^.]+)$/.exec(name)
  const el = element('a', 'file' + (MOVIE.test(name) ? ' movie' : ''))
  el.href = '#'
  el.dataset.file = path
  el.title = path
  el.append(element('span', 'picture'), element('span', 'name', name))
  if (type) el.append(element('span', 'kind', type[1].toUpperCase()))
  el.onclick = (event) => { event.preventDefault(); event.stopPropagation(); post('path', { path }) }
  ask(path)
  return el
}
function pictures(row) {
  const el = row.querySelector('.prompt')
  for (const link of [...el.querySelectorAll('a[data-image]')]) {
    const picture = thumbs[link.dataset.image]
    if (!picture) continue
    const image = element('img')
    image.src = picture
    image.alt = link.textContent
    link.textContent = ''
    link.append(image)
    shelf(row).append(link)
  }
  for (const file of row.querySelectorAll('a[data-file]')) {
    const picture = thumbs[file.dataset.file], place = file.querySelector('.picture')
    if (picture && !place.firstChild) { const image = element('img'); image.src = picture; image.alt = ''; place.append(image) }
  }
  // Nothing was written with them.
  el.hidden = !el.textContent.trim()
  el.normalize()
  if (el.firstChild?.nodeType === Node.TEXT_NODE && row.querySelector('.pictures')) el.firstChild.data = el.firstChild.data.trimStart()
}

function draw(item) {
  switch (item.kind) {
    case 'prompt': {
      const el = element('div', 'prompt'), row = element('div', 'sent')
      // "[Image #1]": the image that was sent, over the message; a click opens it. In the text until there is a picture of it.
      // @"/path": a file sent along.
      const text = item.text.replace(/@"(\/[^"\n]+)"[ ]?/g, (_, path) => { shelf(row).append(card(path)); return '' })
      for (const part of text.split(/(\[Image #\d+\])/)) {
        const image = /^\[Image #(\d+)\]$/.exec(part)
        if (!image) { el.append(part); continue }
        const link = element('a', '', part)
        link.href = '#'
        link.dataset.image = image[1]
        el.append(link)
        if (!(image[1] in thumbs)) { thumbs[image[1]] = ''; post('thumb', { key: Number(image[1]) }) }
      }
      row.append(el, bar(item))
      pictures(row)
      return row
    }
    case 'answer': return answer(item)
    case 'output': {
      const el = element('div', 'answer'), body = element('div', 'md'), pre = element('pre')
      pre.append(element('code', '', item.text))
      body.append(pre)
      el.append(body)
      return el
    }
    case 'setting': return element('div', 'note', item.text)
    default: return element('div', 'note', words[item.kind] ?? item.kind)
  }
}

// Paths in answers: those with a file behind them become links. Asked of the shell once each.
const PATH = /(?:~|\.{1,2})?\/?(?:[^\s/`'"“”‘’「」（）()<>:,，。；;|*]+\/)+[^\s/`'"“”‘’「」（）()<>:,，。；;|*]*(?::\d+)?/g
function linkPaths(root) {
  const asked = []
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT)
  const found = []
  while (walker.nextNode()) {
    const node = walker.currentNode
    if (node.parentElement.closest('a, .copy')) continue
    const code = node.parentElement.tagName === 'CODE' && !node.parentElement.closest('pre')
    const whole = node.data.trim()
    // A code span or a line of its own may be a path with spaces, or a bare file name.
    if ((code && /^[^\n]{2,300}$/.test(whole) && /[./]/.test(whole)) || (/^[~/][^\n]{2,300}$/.test(whole) && whole === node.parentElement.textContent.trim())) {
      found.push([node, node.data.indexOf(whole), whole])
      continue
    }
    for (const match of [...node.data.matchAll(PATH)].reverse()) if (match[0].length > 3) found.push([node, match.index, match[0]])
  }
  for (const [node, index, text] of found) {
    const span = document.createElement('span')
    span.dataset.path = text
    const rest = node.splitText(index)
    rest.splitText(text.length)
    rest.replaceWith(span)
    span.append(text)
    if (paths.get(text)) link(span)
    else if (!paths.has(text)) { paths.set(text, false); asked.push(text) }
  }
  if (asked.length) post('paths', { paths: asked })
}
function link(span) {
  const a = element('a', 'path', span.textContent)
  a.href = '#'
  a.dataset.path = span.dataset.path
  span.replaceWith(a)
}

document.addEventListener('click', (event) => {
  const a = event.target.closest?.('a')
  if (!a && !event.target.closest?.('button, summary') && getSelection().isCollapsed) post('beside')
  if (!a) return
  event.preventDefault()
  if (a.dataset.image) post('image', { number: Number(a.dataset.image) })
  else if (a.dataset.path) post('path', { path: a.dataset.path })
  else post('link', { url: a.getAttribute('href') })
})

const atEnd = () => innerHeight + scrollY >= document.documentElement.scrollHeight - 60
const toEnd = () => scrollTo(0, document.documentElement.scrollHeight)
// Kept at the end while things grow (fonts, a wider window), unless the user scrolled up.
let following = true
addEventListener('scroll', () => (following = atEnd()), { passive: true })
new ResizeObserver(() => following && toEnd()).observe(document.body)
addEventListener('resize', () => following && toEnd())

// The line under the conversation while Claude works: the step it is on, and for how long.
let since = Date.now(), ticking
function tick() {
  if (working.hidden) return
  const last = items[items.length - 1]
  const step = last?.kind === 'step' && !last.done ? last : null
  doing.textContent = step ? step.text : words.working ?? 'Working'
  const seconds = Math.max(0, Math.round((Date.now() - (step?.at ? step.at * 1000 : since)) / 1000))
  clock.textContent = seconds < 2 ? '' : seconds < 60 ? `${seconds}s` : `${Math.floor(seconds / 60)}m ${seconds % 60}s`
}

window.chat = {
  thumb(key, picture) {
    thumbs[key] = picture
    if (!picture) return
    for (const row of log.querySelectorAll('.sent')) pictures(row)
    if (following) toEnd()
  },
  /** Items from index `from` on are now `tail`; what is drawn before stays as it is. */
  set(from, tail, queued, more) {
    const stick = following || (tail.some((i) => i.kind === 'prompt') && from > 0)
    items = items.slice(0, from).concat(tail)
    // Steps that go on from those already shown belong to the same line.
    const joins = () => items[from]?.kind === 'step' && items[from - 1]?.kind === 'step'
    while (nodes.length && (nodes[nodes.length - 1].to >= from || joins())) {
      const gone = nodes.pop()
      gone.el.remove()
      from = Math.min(from, gone.from)
    }
    for (const el of log.querySelectorAll('.queued')) el.remove()
    const added = document.createDocumentFragment()
    for (let i = from; i < items.length; ) {
      let to = i
      if (items[i].kind === 'step') while (items[to + 1]?.kind === 'step') to++
      const el = items[i].kind === 'step' ? steps(items.slice(i, to + 1)) : draw(items[i])
      nodes.push({ from: i, to, el })
      added.append(el)
      i = to + 1
    }
    for (const text of queued) {
      const el = element('div', 'prompt queued', text)
      el.dataset.label = words.queued ?? 'Queued'
      added.append(el)
    }
    log.append(added)
    // The last answer before the next message, and the last of all: the ones with a bar of their own.
    for (let i = nodes.length - 1; i >= 0; i--) {
      const node = nodes[i], next = nodes[i + 1]
      node.el.classList.toggle('end', items[node.from].kind === 'answer' && !(next && ['answer', 'step'].includes(items[next.from].kind)))
      node.el.classList.toggle('last', !next && items[node.from].kind === 'answer')
      if (next && items[node.from].kind === 'prompt' && node.from < from) break
    }
    earlier.hidden = !more
    place.hidden = items.length > 0 || queued.length > 0
    tick()
    if (stick) { following = true; toEnd() }
  },
  /** Earlier items were put before the ones shown: the place on screen stays. */
  prepend(all, queued, more) {
    const below = document.documentElement.scrollHeight - scrollY
    following = false
    this.set(0, all, queued, more)
    scrollTo(0, document.documentElement.scrollHeight - below)
  },
  status(busy) {
    if (busy && working.hidden) since = Date.now()
    working.hidden = !busy
    log.classList.toggle('busy', busy)
    tick()
    clearInterval(ticking)
    if (busy) ticking = setInterval(tick, 1000)
    if (following) toEnd()
  },
  /** Where a new conversation will work: shown until it begins. */
  place(folder, branch) {
    place.querySelector('b').textContent = folder
    place.querySelector('span').textContent = branch
  },
  exist(list) {
    for (const path of list) paths.set(path, true)
    for (const span of log.querySelectorAll('span[data-path]')) if (paths.get(span.dataset.path)) link(span)
  },
  settings({ fontSize, bodyFont, monoFont }) {
    const style = document.documentElement.style
    style.setProperty('--fs', `${Math.max(11, fontSize - 1)}px`)
    if (bodyFont) style.setProperty('--sans', bodyFont); else style.removeProperty('--sans')
    if (monoFont) style.setProperty('--mono', monoFont); else style.removeProperty('--mono')
  },
}
if (window.__chat?.settings) window.chat.settings(window.__chat.settings)
post('boot')
