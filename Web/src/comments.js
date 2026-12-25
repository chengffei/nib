// Comments on a document, to be sent to the agent in the terminal together. They live beside the text, never in the
// file: select a passage, write what should change, and the bar above sends them all. Each follows its passage through
// edits, and is found again by its text when the file is rewritten. The shell keeps them on disk until they are sent.
import { Decoration, EditorView } from '@codemirror/view'
import { StateEffect, StateField } from '@codemirror/state'
import { anchorOf } from './commentAnchor.js'

const GAP = 6
const WIDTH = 320

/** external: the annotation on changes that come from outside Nib. enabled(): whether this page shows a document of the shell's. */
export function createComments({ post, phrase, getView, getMode, enabled, external }) {
  /** [{ id, from, to, passage, quote, text }]: `passage` is the source commented on, `quote` what was selected (in a
   *  table the passage is the row's line). No text yet: being written. */
  const setItems = StateEffect.define()

  const decorate = (items, doc) =>
    Decoration.set(
      items.map((item) =>
        item.to > item.from
          ? Decoration.mark({ class: 'nib-comment', attributes: { 'data-comment': String(item.id) } }).range(item.from, item.to)
          : Decoration.line({ class: 'nib-comment-line', attributes: { 'data-comment': String(item.id) } }).range(doc.lineAt(item.from).from),
      ),
      true,
    )

  const field = StateField.define({
    create: () => ({ items: [], decos: Decoration.none }),
    update(value, tr) {
      let { items } = value
      if (tr.docChanged && items.length) {
        const outside = tr.annotation(external)
        items = items.map((item) => {
          const from = tr.changes.mapPos(item.from, 1)
          const to = Math.max(from, tr.changes.mapPos(item.to, -1))
          return { ...item, from, to, passage: outside || to === from ? item.passage : tr.newDoc.sliceString(from, to) }
        })
      }
      for (const effect of tr.effects) if (effect.is(setItems)) items = effect.value
      if (items === value.items) return value
      return { items, decos: items.length ? decorate(items, tr.newDoc) : Decoration.none }
    },
    provide: (f) => EditorView.decorations.from(f, (value) => value.decos),
  })

  let nextID = 1
  const all = () => getView().state.field(field, false)?.items ?? []
  const written = () => all().filter((item) => item.text).sort((a, b) => a.from - b.from)
  const put = (items) => getView().dispatch({ effects: setItems.of(items) })
  /** Put, and have the shell keep them. */
  function save(items) {
    put(items)
    post({ type: 'comments', items: written().map(({ from, passage, quote, text }) => ({ from, passage, quote, text })) })
  }

  // ---- What is selected ----

  const tableOf = (node) => (node?.nodeType === Node.ELEMENT_NODE ? node : node?.parentElement)?.closest('.nib-table-wrap')
  const rowOf = (node) => (node?.nodeType === Node.ELEMENT_NODE ? node : node?.parentElement)?.closest('tr[data-line]')

  /** The passage selected and where it shows, or null. A table is drawn by a widget the editor cannot see into, so a
   *  selection in one is read from the page: the rows it touches. */
  function selected() {
    const view = getView()
    const { doc, selection } = view.state
    const native = window.getSelection()
    if (native.rangeCount && !native.isCollapsed) {
      const range = native.getRangeAt(0)
      const wrap = tableOf(range.startContainer)
      if (wrap && view.contentDOM.contains(wrap) && wrap === tableOf(range.endContainer)) {
        const first = rowOf(range.startContainer)
        const last = rowOf(range.endContainer) ?? first
        const quote = native.toString().replace(/\s+/g, ' ').trim()
        if (!first || !quote) return null
        const top = doc.lineAt(view.posAtDOM(wrap)).number
        const from = doc.line(Math.min(top + Number(first.dataset.line), doc.lines)).from
        const to = doc.line(Math.min(top + Number(last.dataset.line), doc.lines)).to
        return { from, to, quote, rect: range.getBoundingClientRect() }
      }
    }
    let { from, to } = selection.main
    while (from < to && /\s/.test(doc.sliceString(from, from + 1))) from++
    while (to > from && /\s/.test(doc.sliceString(to - 1, to))) to--
    if (from === to) return null
    return { from, to, quote: doc.sliceString(from, to), rect: rectOf(from, to) }
  }

  function rectOf(from, to) {
    const view = getView()
    const end = view.coordsAtPos(to, -1) ?? view.coordsAtPos(from)
    return end ?? view.scrollDOM.getBoundingClientRect()
  }

  /** Puts `el` under `rect`, in the scroller so that it moves with the text. */
  function place(el, rect, width) {
    const { scrollDOM } = getView()
    if (el.parentElement !== scrollDOM) scrollDOM.appendChild(el)
    const box = scrollDOM.getBoundingClientRect()
    const left = Math.max(12, Math.min(rect.left - box.left, scrollDOM.clientWidth - width - 12))
    el.style.left = `${left + scrollDOM.scrollLeft}px`
    el.style.top = `${rect.bottom - box.top + scrollDOM.scrollTop + GAP}px`
  }

  const make = (tag, className, text) => {
    const el = document.createElement(tag)
    el.className = className
    if (tag === 'button') el.type = 'button'
    if (text) el.textContent = phrase(text)
    return el
  }

  // ---- The button beside a selection (reading only: while editing, a selection is for typing over) ----

  const offer = make('button', 'nib-comment-offer', 'Comment')
  offer.addEventListener('mousedown', (event) => event.preventDefault())
  offer.addEventListener('click', () => start())
  const withdraw = () => offer.remove()

  document.addEventListener('mouseup', (event) => {
    if (event.button !== 0 || offer.contains(event.target) || panel.contains(event.target)) return
    // After the click has settled: a click inside a selection drops it only then.
    setTimeout(() => {
      const range = enabled() && getMode() === 'read' && !editing ? selected() : null
      if (range) place(offer, range.rect, 90)
      else withdraw()
    })
  })
  document.addEventListener('selectionchange', () => {
    if (offer.isConnected && window.getSelection().isCollapsed) withdraw()
  })

  // ---- Writing one ----

  let editing = null
  const panel = make('div', 'nib-comment-panel')
  const input = make('textarea', '')
  input.rows = 2
  input.placeholder = phrase('What should change here?')
  const remove = make('button', 'nib-find-button', 'Delete')
  const done = make('button', 'nib-find-button nib-comment-save', 'Save')
  const row = make('div', 'nib-comment-row')
  row.append(remove, make('span', ''), done)
  panel.append(input, row)

  const grow = () => {
    input.style.height = 'auto'
    input.style.height = `${Math.min(input.scrollHeight, 200)}px`
  }
  input.addEventListener('input', grow)
  input.addEventListener('keydown', (event) => {
    event.stopPropagation()
    // Return that confirms an input method's candidate is not the user's Return.
    if (event.isComposing || event.keyCode === 229) return
    if (event.key === 'Escape') {
      event.preventDefault()
      close(false)
    } else if (event.key === 'Enter' && !event.shiftKey) {
      event.preventDefault()
      close(true)
    }
  })
  done.addEventListener('click', () => close(true))
  remove.addEventListener('click', () => {
    input.value = ''
    close(true)
  })
  // A click elsewhere keeps what was written.
  document.addEventListener('mousedown', (event) => {
    if (editing && !panel.contains(event.target)) close(true)
  }, true)

  function start() {
    withdraw()
    if (!enabled()) return false
    const range = selected()
    if (!range) return false
    if (editing) close(true)
    const { from, to, quote } = range
    const item = { id: nextID++, from, to, passage: getView().state.sliceDoc(from, to), quote, text: '' }
    put([...all(), item])
    edit(item, range.rect)
    return true
  }

  function edit(item, rect) {
    editing = item.id
    input.value = item.text
    remove.hidden = !item.text
    place(panel, rect, WIDTH)
    grow()
    input.focus({ preventScroll: true })
    panel.scrollIntoView({ block: 'nearest' })
  }

  /** keep: take what was written (nothing written: the comment goes); otherwise leave it as it was before. */
  function close(keep) {
    if (editing == null) return
    const id = editing
    editing = null
    panel.remove()
    const text = input.value.trim()
    const items = all().map((item) => (item.id === id && keep ? { ...item, text } : item)).filter((item) => item.text)
    if (keep) save(items)
    else put(items)
    if (getMode() !== 'read') getView().focus()
  }

  // A click on a commented passage opens its comment.
  document.addEventListener('click', (event) => {
    const target = event.target.closest?.('[data-comment]')
    if (!target || !window.getSelection().isCollapsed) return
    const item = all().find((item) => item.id === Number(target.dataset.comment))
    if (item) edit(item, target.getBoundingClientRect())
  })

  // ---- The bar ----

  const bar = make('div', 'nib-bar')
  bar.id = 'nib-comments'
  bar.hidden = true
  const label = document.createElement('span')
  const next = make('button', '', 'Show')
  const send = make('button', 'nib-comment-send', 'Send to Claude')
  let shownID = null
  next.addEventListener('click', () => {
    const items = written()
    const item = items[(items.findIndex((item) => item.id === shownID) + 1) % items.length]
    if (!item) return
    shownID = item.id
    const view = getView()
    view.dispatch({ effects: EditorView.scrollIntoView(item.from, { y: 'center' }) })
    requestAnimationFrame(() => requestAnimationFrame(() => edit(item, rowsOf(item)[0]?.getBoundingClientRect() ?? rectOf(item.from, item.to))))
  })
  send.addEventListener('click', () => {
    const { doc } = getView().state
    post({
      type: 'commentsSend',
      items: written().map((item) => ({ startLine: doc.lineAt(item.from).number, endLine: doc.lineAt(item.to).number, quote: item.quote, text: item.text })),
    })
  })
  bar.append(label, next, send)
  document.body.prepend(bar)

  // ---- Tables ----

  /** The drawn rows of a comment on a table; none when its passage is not in a table on screen. */
  function rowsOf(item) {
    const view = getView()
    const { doc } = view.state
    for (const wrap of view.contentDOM.querySelectorAll('.nib-table-wrap')) {
      const from = view.posAtDOM(wrap)
      if (item.from < from || item.from > from + wrap.__source.length) continue
      const top = doc.lineAt(from).number
      const [first, last] = [doc.lineAt(item.from).number - top, doc.lineAt(item.to).number - top]
      return [...wrap.querySelectorAll('tr')].filter((tr) => tr.dataset.line >= first && tr.dataset.line <= last)
    }
    return []
  }

  /** After the view was drawn: tint the rows of tables, which decorations cannot reach, and count. */
  function update() {
    const count = written().length
    bar.hidden = count === 0
    if (count) label.textContent = phrase(count === 1 ? '1 comment' : '$ comments').replace('$', String(count))
    for (const tr of getView().contentDOM.querySelectorAll('tr[data-comment]')) delete tr.dataset.comment
    for (const item of all()) for (const tr of rowsOf(item)) tr.dataset.comment = String(item.id)
  }
  let frame = 0
  const schedule = () => {
    if (!frame) frame = requestAnimationFrame(() => ((frame = 0), update()))
  }

  return {
    field,
    start,
    /** From the editor's update listener. */
    updated(change) {
      const had = change.startState.field(field, false)?.items
      const has = change.state.field(field, false)?.items
      if (had !== has || (has?.length && (change.docChanged || change.viewportChanged || change.geometryChanged))) schedule()
    },
    /** Another document is about to be put in the view. */
    leave() {
      close(true)
      withdraw()
    },
    /** A document was put in the view. */
    shown() {
      shownID = null
      schedule()
    },
    /** The text was replaced from outside: each passage is looked for again; one that is gone keeps its comment on the line it was. */
    reanchor() {
      const items = all()
      if (!items.length) return
      const { state } = getView()
      const text = state.doc.toString()
      save(items.map((item) => {
        const from = anchorOf(text, item.passage, item.from)
        return from < 0 ? item : { ...item, from, to: from + item.passage.length }
      }))
      // The box being written in follows its passage; off screen it stays where it is.
      requestAnimationFrame(() => {
        const item = all().find((item) => item.id === editing)
        const rect = item && (rowsOf(item).at(-1)?.getBoundingClientRect() ?? getView().coordsAtPos(item.to, -1))
        if (rect) place(panel, rect, WIDTH)
      })
    },
    /** What the shell kept, unless this document already has its comments. */
    restore(items) {
      if (all().length || !items.length) return
      const text = getView().state.doc.toString()
      put(items.map(({ from, passage, quote, text: comment }) => {
        const near = Math.min(from, text.length)
        const at = anchorOf(text, passage, near)
        return { id: nextID++, from: at < 0 ? near : at, to: at < 0 ? near : at + passage.length, passage, quote, text: comment }
      }))
    },
    /** They have been sent. */
    clear() {
      save([])
    },
    /** Undo and redo while a comment is being written act on it, not on the document. */
    typing: () => document.activeElement === input,
  }
}
