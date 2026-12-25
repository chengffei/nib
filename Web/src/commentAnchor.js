// Finds a commented passage again after the text around it changed. No DOM or CodeMirror here: checked by npm test.

/** Where `passage` stands in `text`, the occurrence nearest to `near`; -1 when it is gone. */
export function anchorOf(text, passage, near) {
  if (!passage) return -1
  if (text.startsWith(passage, near)) return near
  const after = text.indexOf(passage, near)
  const before = near > 0 ? text.lastIndexOf(passage, near - 1) : -1
  if (after < 0) return before
  if (before < 0) return after
  return after - near <= near - before ? after : before
}
