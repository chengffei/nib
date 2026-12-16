// Line diff behind the marks for changes from outside (changes.js), run with `npm test`.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { diffLines } from '../src/lineDiff.js'

test('no change', () => {
  assert.deepEqual(diffLines(['a', 'b'], ['a', 'b']), [])
})

test('one line replaced', () => {
  assert.deepEqual(diffLines(['a', 'b', 'c'], ['a', 'x', 'c']), [{ a0: 1, a1: 2, b0: 1, b1: 2 }])
})

test('lines added and removed in two places', () => {
  assert.deepEqual(diffLines(['a', 'b', 'c', 'd', 'e'], ['a', 'n', 'b', 'c', 'e']), [
    { a0: 1, a1: 1, b0: 1, b1: 2 },
    { a0: 3, a1: 4, b0: 4, b1: 4 },
  ])
})

test('everything new or gone', () => {
  assert.deepEqual(diffLines([], ['a']), [{ a0: 0, a1: 0, b0: 0, b1: 1 }])
  assert.deepEqual(diffLines(['a'], []), [{ a0: 0, a1: 1, b0: 0, b1: 0 }])
})
