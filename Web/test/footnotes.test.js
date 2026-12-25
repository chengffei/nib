import test from 'node:test'
import assert from 'node:assert/strict'
import { markdownLanguage } from '@codemirror/lang-markdown'
import { EditorState } from '@codemirror/state'
import { alertKind, findNotes, findReference, footnotes, notesField } from '../src/footnotes.js'

const parser = markdownLanguage.parser.configure([footnotes])
function nodes(text, ...names) {
  const found = []
  parser.parse(text).iterate({ enter: (n) => void (names.includes(n.name) && found.push(`${n.name}:${text.slice(n.from, n.to)}`)) })
  return found
}

test('references, not links or code', () => {
  assert.deepEqual(nodes('a[^1] `[^2]` [^3](url) [x](y)', 'FootnoteReference'), ['FootnoteReference:[^1]'])
})

test('definitions, one after another, a URL as the note, more paragraphs', () => {
  assert.deepEqual(nodes('para\n[^1]: one\n[^b]: https://x.y\n', 'FootnoteDefinition', 'LinkReference'), ['FootnoteDefinition:[^1]: one', 'FootnoteDefinition:[^b]: https://x.y'])
  assert.deepEqual(nodes('[^1]: one\n\n    two\n\nafter', 'Paragraph', 'CodeBlock'), ['Paragraph:one', 'Paragraph:two', 'Paragraph:after'])
  assert.deepEqual(nodes('[a]: https://x.y', 'LinkReference').length, 1)
})

test('looking up notes and references', () => {
  const text = 'a[^1] b\n\n[^1]: the note\n> [^q]: quoted\n'
  assert.deepEqual([...findNotes(text)], [['1', { from: 9, note: 'the note' }], ['q', { from: 26, note: 'quoted' }]])
  assert.equal(findReference(text, '1'), 1)
  assert.equal(findReference(text, 'q'), -1)
})

test('alert markers', () => {
  assert.equal(alertKind('[!NOTE]'), 'note')
  assert.equal(alertKind('[!tip]  '), 'tip')
  assert.equal(alertKind('[!NOTE] title'), null)
  assert.equal(alertKind('[!other]'), null)
})

test('notes are searched again when one is touched, and only then', () => {
  let state = EditorState.create({ doc: 'a[^1]\n\nb\n\n[^1]: x\n', extensions: [notesField] })
  const first = state.field(notesField)
  const edit = (from, to, insert) => (state = state.update({ changes: { from, to, insert } }).state)
  edit(7, 8, 'bbb')
  assert.equal(state.field(notesField), first)
  edit(state.doc.length, state.doc.length, '[^2]: y')
  assert.deepEqual([...state.field(notesField).keys()], ['1', '2'])
  edit(state.doc.length - 3, state.doc.length, '')
  assert.deepEqual([...state.field(notesField).keys()], ['1'])
  edit(5, 6, ' ')
  edit(0, state.doc.length, 'none')
  assert.equal(state.field(notesField).size, 0)
})
