// Changes made outside Nib (12-15): when the file on disk is rewritten (an agent editing it, say) and reloaded, the
// lines that changed are tinted and each change gets a revert button; a bar above the editor counts them and offers
// to step through, revert all or dismiss. The marks follow later edits and go when dismissed or reverted.
import { Decoration, EditorView, WidgetType } from '@codemirror/view'
import { StateEffect, StateField } from '@codemirror/state'
import { diffLines } from './lineDiff.js'
import { t } from './i18n.js'

/** [{ id, from, to, old }] in the coordinates of the document after the reload; `old` is what revert puts back. */
export const setChanges = StateEffect.define()
export const dropChange = StateEffect.define()
export const clearChanges = StateEffect.define()

class RevertWidget extends WidgetType {
  constructor(id) {
    super()
    this.id = id
  }
  eq(other) {
    return other.id === this.id
  }
  toDOM(view) {
    const button = document.createElement('button')
    button.className = 'nib-revert'
    button.type = 'button'
    button.textContent = t('Revert')
    button.title = t('Put back what was here before the file was changed')
    button.addEventListener('mousedown', (event) => {
      event.preventDefault()
      revert(view, this.id)
    })
    return button
  }
  ignoreEvent() {
    return true
  }
}

function decorate(items, doc) {
  const decos = []
  for (const item of items) {
    const first = doc.lineAt(item.from)
    const last = doc.lineAt(item.to)
    if (item.to > item.from) {
      for (let n = first.number; n <= last.number; n++) {
        const line = doc.line(n)
        decos.push(Decoration.line({ class: 'nib-changed' }).range(line.from))
      }
    } else {
      decos.push(Decoration.line({ class: 'nib-deleted' }).range(first.from))
    }
    decos.push(Decoration.widget({ widget: new RevertWidget(item.id), side: 1 }).range(last.to))
  }
  return Decoration.set(decos, true)
}

export const changesField = StateField.define({
  create: () => ({ items: [], decos: Decoration.none }),
  update(value, tr) {
    let items = value.items
    let changed = false
    for (const effect of tr.effects) {
      if (effect.is(setChanges)) {
        items = effect.value
        changed = true
      } else if (effect.is(dropChange)) {
        items = items.filter((item) => item.id !== effect.value)
        changed = true
      } else if (effect.is(clearChanges)) {
        items = []
        changed = true
      }
    }
    if (tr.docChanged && items.length) {
      items = items.map((item) => ({ ...item, from: tr.changes.mapPos(item.from, -1), to: tr.changes.mapPos(item.to, 1) }))
      changed = true
    }
    if (!changed) return value
    return { items, decos: items.length ? decorate(items, tr.state.doc) : Decoration.none }
  },
  provide: (field) => EditorView.decorations.from(field, (value) => value.decos),
})

let nextID = 1

/** After the document was replaced from outside: mark what differs from `previous` (both texts with \n line breaks). */
export function markChanges(view, previous, current) {
  const a = previous.split('\n')
  const b = current.split('\n')
  const hunks = a.length + b.length > 60_000 ? [{ a0: 0, a1: a.length, b0: 0, b1: b.length }] : diffLines(a, b)
  const { doc } = view.state
  const items = hunks.map(({ a0, a1, b0, b1 }) => {
    const old = a.slice(a0, a1).join('\n')
    const id = nextID++
    if (b1 > b0) {
      const from = doc.line(b0 + 1).from
      const to = doc.line(b1).to
      if (a1 > a0) return { id, from, to, old }
      // Lines added: reverting removes them and one line break.
      if (b1 < b.length) return { id, from, to: to + 1, old: '' }
      return { id, from: Math.max(0, from - 1), to, old: '' }
    }
    // Lines removed: a mark on the line that follows (or the end), reverting puts them back.
    if (b0 < b.length) return { id, from: doc.line(b0 + 1).from, to: doc.line(b0 + 1).from, old: old + '\n' }
    return { id, from: doc.length, to: doc.length, old: '\n' + old }
  })
  view.dispatch({ effects: setChanges.of(items) })
  return items.length
}

export const changeCount = (state) => state.field(changesField, false)?.items.length ?? 0

export function revert(view, id) {
  const item = view.state.field(changesField).items.find((item) => item.id === id)
  if (!item) return false
  view.dispatch({
    changes: { from: item.from, to: item.to, insert: item.old },
    effects: dropChange.of(id),
    userEvent: 'input.revert',
    scrollIntoView: true,
  })
  return true
}

/** Every change put back at once, as one undoable step. */
export function revertAll(view) {
  const { items } = view.state.field(changesField)
  if (!items.length) return false
  view.dispatch({
    changes: items.map((item) => ({ from: item.from, to: item.to, insert: item.old })),
    effects: clearChanges.of(null),
    userEvent: 'input.revert',
  })
  return true
}

export function dismissChanges(view) {
  if (!changeCount(view.state)) return false
  view.dispatch({ effects: clearChanges.of(null) })
  return true
}

/** Scrolls to the first change after `after` (wrapping round), and puts the cursor there. Returns its position. */
export function showNextChange(view, after) {
  const items = [...view.state.field(changesField).items].sort((x, y) => x.from - y.from)
  if (!items.length) return null
  const next = items.find((item) => item.from > after) ?? items[0]
  view.dispatch({ selection: { anchor: next.from }, effects: EditorView.scrollIntoView(next.from, { y: 'center' }) })
  return next.from
}
