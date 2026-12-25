// Tables: the whole block renders as an HTML table, and in edit mode its cells are edited in place (12-15). The cell
// with the focus shows its source (markup included), every other cell its rendering; what is typed goes straight into
// the row's line. Tab, Enter and the arrow keys move between cells and in and out of the table; Tab or Enter past the
// last row adds one. ⌘/ shows the source of the whole document. In read mode the table is only drawn.
import { Decoration, EditorView, WidgetType, keymap } from '@codemirror/view'
import { Prec, StateField } from '@codemirror/state'
import { syntaxTree } from '@codemirror/language'
import { redo, undo } from '@codemirror/commands'
import { imageSize, links, reading, resolveImage } from './livePreview.js'
import { notesOf } from './footnotes.js'
import { autoFit, keepShortColumns } from './tableColumns.js'

export function splitRow(line) {
  let s = line.trim()
  if (s.startsWith('|')) s = s.slice(1)
  if (s.endsWith('|') && !s.endsWith('\\|')) s = s.slice(0, -1)
  const cells = []
  let cur = ''
  for (let i = 0; i < s.length; i++) {
    if (s[i] === '\\' && s[i + 1] === '|') {
      cur += '|'
      i++
    } else if (s[i] === '|') {
      cells.push(cur.trim())
      cur = ''
    } else {
      cur += s[i]
    }
  }
  cells.push(cur.trim())
  return cells
}

/** The source line for these cells; a `|` inside a cell is escaped. */
export const joinRow = (cells) => '| ' + cells.map((cell) => cell.replace(/\|/g, '\\|')).join(' | ') + ' |'

const escapeHTML = (s) =>
  s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;')

/** notes: the document's footnotes (footnotes.js). Code is set aside first: nothing inside it is markup. */
function inline(source, notes) {
  const code = []
  return escapeHTML(source)
    .replace(/`([^`]+)`/g, (_, text) => `\u0000${code.push(text) - 1}\u0000`)
    .replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>')
    .replace(/(^|[^*])\*([^*\s][^*]*)\*/g, '$1<em>$2</em>')
    .replace(/~~([^~]+)~~/g, '<del>$1</del>')
    .replace(/!\[([^\]]*)\]\(([^)\s]+)\)/g, (source, alt, src) => {
      const url = resolveImage(src.replace(/&amp;/g, '&'))
      const size = url && imageSize(url)
      const dims = size ? ` width="${size[0]}" height="${size[1]}"` : ''
      return url ? `<img class="nib-img" alt="${alt}"${dims} src="${escapeHTML(url)}">` : source
    })
    .replace(/(^|[^!])\[([^\]]+)\]\(([^)\s]+)\)/g, '$1<span class="nib-link" data-href="$3">$2</span>')
    .replace(/\[\^([^\s\]]+)\]/g, (source, label) => (notes.has(label) ? `<span class="nib-fnref" data-href="${source}">${label}</span>` : source))
    .replace(/&lt;br\s*\/?&gt;/g, '<br>')
    .replace(/\u0000(\d+)\u0000/g, (_, i) => `<code>${code[i]}</code>`)
}

/** The source's lines, the column alignments, and the cells of each row (the delimiter row left out, line index kept). */
function parse(source) {
  const lines = source.split('\n')
  const aligns = splitRow(lines[1] || '').map((cell) => (/^:-+:$/.test(cell) ? 'center' : /-+:$/.test(cell) ? 'right' : ''))
  const rows = lines.map((line, index) => ({ index, cells: splitRow(line) })).filter((row) => row.index !== 1)
  return { lines, aligns, rows }
}

/** What a cell shows: its rendering, or while it is being edited (or has nothing to render) its source. */
function fill(cell, raw, editing, view) {
  cell.dataset.raw = raw
  if (editing) cell.textContent = raw
  else cell.innerHTML = inline(raw, notesOf(view.state))
}

const cellOf = (node) => node?.closest?.('td, th') ?? null

function caretToEnd(cell) {
  const range = document.createRange()
  range.selectNodeContents(cell)
  range.collapse(false)
  const selection = window.getSelection()
  selection.removeAllRanges()
  selection.addRange(range)
}

/** Whether the caret sits at the start (or end) of the cell's text. */
function caretAt(cell, end) {
  const selection = window.getSelection()
  if (!selection.rangeCount || !selection.isCollapsed) return false
  const range = selection.getRangeAt(0)
  const probe = range.cloneRange()
  probe.selectNodeContents(cell)
  if (end) probe.setStart(range.endContainer, range.endOffset)
  else probe.setEnd(range.startContainer, range.startOffset)
  return probe.toString().length === 0
}

class TableWidget extends WidgetType {
  /** `editing`: edit mode. Part of the identity: switching modes must redraw, or read mode's cells would stay inert.
   *  (Not named `editable`: that is a read-only property of WidgetType.) */
  constructor(source, editing) {
    super()
    this.source = source
    this.editing = editing
  }
  eq(other) {
    return other.source === this.source && other.editing === this.editing
  }
  get estimatedHeight() {
    return this.source.split('\n').length * 34
  }
  toDOM(view) {
    const { aligns, rows } = parse(this.source)
    const wrap = document.createElement('div')
    wrap.className = 'nib-table-wrap'
    wrap.__source = this.source
    // Structure follows Typora (thead / tbody, md-table) so theme header and zebra styles match.
    const table = document.createElement('table')
    table.className = 'md-table'
    const thead = document.createElement('thead')
    const tbody = document.createElement('tbody')
    table.append(thead, tbody)
    const editable = this.editing
    rows.forEach((row) => {
      const tr = document.createElement('tr')
      tr.dataset.line = String(row.index)
      row.cells.forEach((raw, column) => {
        const el = document.createElement(row.index === 0 ? 'th' : 'td')
        if (aligns[column]) el.style.textAlign = aligns[column]
        el.dataset.row = String(row.index)
        el.dataset.col = String(column)
        if (editable) el.contentEditable = 'true'
        fill(el, raw, false, view)
        tr.appendChild(el)
      })
      ;(row.index === 0 ? thead : tbody).appendChild(tr)
    })
    keepShortColumns(table)
    wrap.appendChild(table)
    autoFit(table, wrap, () => view.requestMeasure())
    wrap.addEventListener('mousedown', (event) => {
      const link = event.target.closest?.('[data-href]')
      if (link && (event.metaKey || !editable)) {
        event.preventDefault()
        links.open(link.dataset.href)
      }
      // Otherwise the browser puts the caret in the cell clicked; in read mode it selects text.
    })
    if (editable) attachEditing(view, wrap)
    return wrap
  }
  /** The same table with other cell text (a cell was typed in, or undo): the DOM, and the focus in it, are kept and the
   *  cells not being typed in refreshed. A different shape (a row added, columns changed) is drawn afresh. */
  updateDOM(wrap, view) {
    const table = wrap.querySelector('table')
    if (!table || this.editing !== !!wrap.__editing) return false
    const { rows } = parse(this.source)
    const trs = [...table.querySelectorAll('tr')]
    if (trs.length !== rows.length || rows.some((row, i) => trs[i].children.length !== row.cells.length)) return false
    wrap.__source = this.source
    const active = document.activeElement
    rows.forEach((row, i) => {
      row.cells.forEach((raw, column) => {
        const cell = trs[i].children[column]
        if (cell === active && !wrap.__refreshActive) return
        if (cell.dataset.raw === raw) return
        fill(cell, raw, cell === active, view)
        if (cell === active) caretToEnd(cell)
      })
    })
    wrap.__refreshActive = false
    return true
  }
  ignoreEvent() {
    return true
  }
}

/** Typing in cells: each change goes into the table's source as the user types, through the editor's history. */
function attachEditing(view, wrap) {
  wrap.__editing = true
  let composing = false

  const tableFrom = () => view.posAtDOM(wrap)

  /** The source line of a cell replaced by the row rebuilt from the cells' current text. */
  const commit = (cell) => {
    if (!cell || composing) return
    const lines = wrap.__source.split('\n')
    const r = Number(cell.dataset.row)
    const c = Number(cell.dataset.col)
    const cells = splitRow(lines[r] ?? '')
    while (cells.length <= c) cells.push('')
    const text = cell.textContent.replace(/\s*\n\s*/g, ' ').trim()
    if (cells[c] === text) return
    cells[c] = text
    cell.dataset.raw = text
    const line = joinRow(cells)
    const from = tableFrom() + lines.slice(0, r).reduce((n, l) => n + l.length + 1, 0)
    view.dispatch({ changes: { from, to: from + lines[r].length, insert: line }, userEvent: 'input.type' })
    view.requestMeasure()
  }

  const cells = () => [...wrap.querySelectorAll('td, th')]

  const focusCell = (cell) => {
    if (!cell) return
    cell.focus()
    caretToEnd(cell)
  }

  /** The cell `dRow` rows down and `dCol` cells along; null past the edges. */
  const neighbour = (cell, dRow, dCol) => {
    const all = cells()
    const rows = [...wrap.querySelectorAll('tr')]
    if (dCol) {
      const i = all.indexOf(cell) + dCol
      return i >= 0 && i < all.length ? all[i] : null
    }
    const row = rows.findIndex((tr) => tr.contains(cell))
    const target = rows[row + dRow]
    return target ? target.children[Math.min(Number(cell.dataset.col), target.children.length - 1)] : null
  }

  /** The editor's cursor on the line before (or after) the table, out of the cell. */
  const leave = (below) => {
    const from = tableFrom()
    const to = from + wrap.__source.length
    const { doc } = view.state
    let pos
    if (below) pos = to < doc.length ? to + 1 : to
    else pos = from > 0 ? from - 1 : from
    if (below && to >= doc.length) view.dispatch({ changes: { from: to, insert: '\n' }, selection: { anchor: to + 1 } })
    else view.dispatch({ selection: { anchor: pos } })
    view.focus()
  }

  /** A row of empty cells after the last, then its first cell focused once the table is redrawn. */
  const addRow = () => {
    const lines = wrap.__source.split('\n')
    const count = splitRow(lines[0]).length
    const from = tableFrom()
    const to = from + wrap.__source.length
    view.dispatch({ changes: { from: to, insert: '\n' + joinRow(new Array(count).fill('')) }, userEvent: 'input.type' })
    const redrawn = [...view.contentDOM.querySelectorAll('.nib-table-wrap')].find((w) => view.posAtDOM(w) === from)
    const rows = redrawn?.querySelectorAll('tr')
    const last = rows?.[rows.length - 1]
    focusCell(last?.children[0])
  }

  wrap.addEventListener('focusin', (event) => {
    const cell = cellOf(event.target)
    if (!cell) return
    // The source shows while the cell is edited, so markup can be changed; plain text stays put and keeps the caret.
    const raw = cell.dataset.raw ?? ''
    if (inline(raw, notesOf(view.state)) !== escapeHTML(raw)) {
      fill(cell, raw, true, view)
      caretToEnd(cell)
    }
  })
  wrap.addEventListener('focusout', (event) => {
    const cell = cellOf(event.target)
    if (!cell) return
    commit(cell)
    fill(cell, cell.dataset.raw ?? '', false, view)
  })
  wrap.addEventListener('compositionstart', () => (composing = true))
  wrap.addEventListener('compositionend', (event) => {
    composing = false
    commit(cellOf(event.target))
  })
  wrap.addEventListener('input', (event) => commit(cellOf(event.target)))
  wrap.addEventListener('paste', (event) => {
    const cell = cellOf(event.target)
    if (!cell) return
    event.preventDefault()
    const text = (event.clipboardData.getData('text/plain') || '').replace(/\s*\n\s*/g, ' ')
    document.execCommand('insertText', false, text)
  })
  wrap.addEventListener('keydown', (event) => {
    const cell = cellOf(event.target)
    if (!cell || composing) return
    const mod = event.metaKey || event.ctrlKey
    const handled = () => event.preventDefault()
    if (mod && !event.altKey && event.key.toLowerCase() === 'z') {
      handled()
      wrap.__refreshActive = true
      ;(event.shiftKey ? redo : undo)(view)
      return
    }
    if (mod && !event.shiftKey && !event.altKey && (event.key === 'b' || event.key === 'i')) {
      handled()
      const marker = event.key === 'b' ? '**' : '*'
      const selected = window.getSelection().toString()
      document.execCommand('insertText', false, marker + selected + marker)
      return
    }
    if (mod) return
    switch (event.key) {
      case 'Tab': {
        handled()
        const next = neighbour(cell, 0, event.shiftKey ? -1 : 1)
        if (next) focusCell(next)
        else if (!event.shiftKey) addRow()
        return
      }
      case 'Enter': {
        handled()
        if (event.shiftKey) return
        const next = neighbour(cell, 1, 0)
        if (next) focusCell(next)
        else addRow()
        return
      }
      case 'Escape':
        handled()
        leave(true)
        return
      case 'ArrowUp': {
        const next = neighbour(cell, -1, 0)
        handled()
        if (next) focusCell(next)
        else leave(false)
        return
      }
      case 'ArrowDown': {
        const next = neighbour(cell, 1, 0)
        handled()
        if (next) focusCell(next)
        else leave(true)
        return
      }
      case 'ArrowLeft':
        if (caretAt(cell, false)) {
          const prev = neighbour(cell, 0, -1)
          if (prev) {
            handled()
            focusCell(prev)
          }
        }
        return
      case 'ArrowRight':
        if (caretAt(cell, true)) {
          const next = neighbour(cell, 0, 1)
          if (next) {
            handled()
            next.focus()
            const range = document.createRange()
            range.selectNodeContents(next)
            range.collapse(true)
            const selection = window.getSelection()
            selection.removeAllRanges()
            selection.addRange(range)
          }
        }
        return
      default:
    }
  })
}

/** Where the tables are: a walk over the document's top-level blocks, so only when the text or its parse changed. */
function findTables(state) {
  const { doc } = state
  const found = []
  syntaxTree(state).iterate({
    enter(n) {
      if (n.name === 'Document') return true
      if (n.name === 'Table') {
        const from = n.from
        let to = n.to
        if (to > from && doc.lineAt(to).from === to) to--
        if (doc.lineAt(from).from === from && doc.lineAt(to).to === to) found.push({ from, to })
      }
      return false
    },
  })
  return found
}

function drawTables(state, found) {
  return Decoration.set(
    found.map(({ from, to }) =>
      Decoration.replace({ widget: new TableWidget(state.doc.sliceString(from, to), !state.facet(reading)), block: true }).range(from, to),
    ),
  )
}

function buildTables(state) {
  const found = findTables(state)
  return { found, decos: drawTables(state, found) }
}

const tableField = StateField.define({
  create: buildTables,
  update(value, tr) {
    if (tr.docChanged || tr.reconfigured || syntaxTree(tr.state) !== syntaxTree(tr.startState)) return buildTables(tr.state)
    return value
  },
  provide: (field) => EditorView.decorations.from(field, (value) => value.decos),
})

/** The drawn table at this position, for putting the focus in one of its cells. */
function wrapAt(view, from) {
  return [...view.contentDOM.querySelectorAll('.nib-table-wrap')].find((wrap) => view.posAtDOM(wrap) === from) ?? null
}

/** Up/down arrows would normally skip the whole table; changed to land in the table's first or last row. */
function enterTable(forward) {
  return (view) => {
    const { state } = view
    const sel = state.selection.main
    if (!sel.empty || !state.field(tableField, false)) return false
    const next = view.moveVertically(sel, forward)
    let found = null
    state
      .field(tableField)
      .decos.between(Math.min(sel.head, next.head), Math.max(sel.head, next.head), (from, to) => {
        found = { from, to }
        return false
      })
    if (!found) return false
    if (!state.facet(reading)) {
      const wrap = wrapAt(view, found.from)
      const rows = wrap?.querySelectorAll('tr')
      const cell = rows?.[forward ? 0 : rows.length - 1]?.children[0]
      if (cell) {
        cell.focus()
        const range = document.createRange()
        range.selectNodeContents(cell)
        range.collapse(!forward)
        const selection = window.getSelection()
        selection.removeAllRanges()
        selection.addRange(range)
        return true
      }
    }
    const anchor = forward ? found.from : state.doc.lineAt(found.to).from
    view.dispatch({ selection: { anchor }, scrollIntoView: true })
    return true
  }
}

export const tables = [
  tableField,
  Prec.high(
    keymap.of([
      { key: 'ArrowDown', run: enterTable(true) },
      { key: 'ArrowUp', run: enterTable(false) },
    ]),
  ),
]
