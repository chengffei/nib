import test from 'node:test'
import assert from 'node:assert/strict'
import { anchorOf } from '../src/commentAnchor.js'

test('a passage that has not moved, or moved with the text before it', () => {
  assert.equal(anchorOf('one two three', 'two', 4), 4)
  assert.equal(anchorOf('zero one two three', 'two', 4), 9)
  assert.equal(anchorOf('two three', 'two', 4), 0)
})

test('the nearest of several', () => {
  assert.equal(anchorOf('ab ab ab', 'ab', 4), 3)
  assert.equal(anchorOf('ab .... ab', 'ab', 7), 8)
})

test('gone, or nothing to look for', () => {
  assert.equal(anchorOf('one three', 'two', 4), -1)
  assert.equal(anchorOf('one', '', 0), -1)
  assert.equal(anchorOf('', 'two', 0), -1)
})
