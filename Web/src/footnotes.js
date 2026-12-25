// Footnotes, [^1] in the text and "[^1]: note" where the note is, and alerts, "> [!NOTE]": both as on GitHub.
// Parser extension and lookups for the live preview; Print and Export render them with markdown-it (readView.js).
import { StateField } from '@codemirror/state'
import { tags as t } from '@lezer/highlight'

const DEFINITION = /^\[\^([^\s\]]+)\]:/

/** Lezer nodes: FootnoteReference, and FootnoteDefinition, a block holding a FootnoteMark and the note's own blocks
 *  (lines indented by 4 belong to it). Without this, "[^1]: https://…" would be a link reference and vanish. */
export const footnotes = {
  defineNodes: [
    { name: 'FootnoteReference', style: t.link },
    {
      name: 'FootnoteDefinition',
      block: true,
      composite(_cx, line, value) {
        if (line.next > -1 && line.indent < line.baseIndent + value) return false
        line.moveBaseColumn(line.baseIndent + value)
        return true
      },
    },
    { name: 'FootnoteMark', style: t.labelName },
  ],
  parseBlock: [
    {
      name: 'FootnoteDefinition',
      before: 'LinkReference',
      parse(cx, line) {
        const match = DEFINITION.exec(line.text.slice(line.pos))
        if (!match || line.indent >= line.baseIndent + 4) return false
        const from = cx.lineStart + line.pos
        cx.startComposite('FootnoteDefinition', line.pos, 4)
        cx.addElement(cx.elt('FootnoteMark', from, from + match[0].length))
        line.moveBase(line.pos + match[0].length)
        return null
      },
      // One note may follow another with no blank line between.
      endLeaf: (_cx, line) => line.indent < line.baseIndent + 4 && DEFINITION.test(line.text.slice(line.pos)),
    },
  ],
  parseInline: [
    {
      name: 'FootnoteReference',
      before: 'Link',
      parse(cx, next, pos) {
        if (next !== 91 /* [ */ || cx.char(pos + 1) !== 94 /* ^ */) return -1
        const match = /^\[\^([^\s\]]+)\](?!\()/.exec(cx.slice(pos, cx.end))
        return match ? cx.addElement(cx.elt('FootnoteReference', pos, pos + match[0].length)) : -1
      },
    },
  ],
}

/** The notes of a text: Map of label to { from, note }, `note` being its first line. */
export function findNotes(text) {
  const notes = new Map()
  for (const match of text.matchAll(/^[ >]*(\[\^([^\s\]]+)\]:)[ \t]*(.*)$/gm)) {
    if (!notes.has(match[2])) notes.set(match[2], { from: match.index + match[0].indexOf('['), note: match[3] })
  }
  return notes
}

/** Where a note is first referred to, or -1. */
export function findReference(text, label) {
  const mark = `[^${label}]`
  for (let at = text.indexOf(mark); at >= 0; at = text.indexOf(mark, at + 1)) if (text[at + mark.length] !== ':') return at
  return -1
}

const NOTE = /\[\^[^\s\]]+\]:/
/** Whether the lines a change touches, before or after it, hold a note. */
function touchesNote(tr) {
  let found = false
  const lines = (doc, from, to) => doc.sliceString(doc.lineAt(from).from, doc.lineAt(to).to)
  tr.changes.iterChangedRanges((fromA, toA, fromB, toB) => {
    found ||= NOTE.test(lines(tr.startState.doc, fromA, toA)) || NOTE.test(lines(tr.newDoc, fromB, toB))
  })
  return found
}

/** The document's notes (findNotes). Searched again only when a note was touched, so `from` is out of date after other
 *  edits: scrolling to a note looks it up afresh. A reference without a note stays as typed. */
export const notesField = StateField.define({
  create: (state) => findNotes(state.doc.toString()),
  update: (notes, tr) => (tr.docChanged && touchesNote(tr) ? findNotes(tr.newDoc.toString()) : notes),
})
export const notesOf = (state) => state.field(notesField, false) ?? new Map()

/** Alert kinds by their marker, and their titles (keys of i18n.js). */
export const ALERTS = { note: 'Note', tip: 'Tip', important: 'Important', warning: 'Warning', caution: 'Caution' }

/** The kind when `line` (without its quote marker) is an alert's first line, else null. */
export const alertKind = (line) => /^\[!(note|tip|important|warning|caution)\][ \t]*$/i.exec(line)?.[1].toLowerCase() ?? null
