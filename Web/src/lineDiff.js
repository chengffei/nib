// Line diff for the marks on a document changed outside Nib (changes.js). Pure; checked by npm test.
/** Hunks between two arrays of lines: [{ a0, a1, b0, b1 }], old lines a0..a1 replaced by new lines b0..b1. A
 *  common head and tail are peeled off first; the rest is diffed line by line when small enough, else taken whole. */
export function diffLines(a, b) {
  let head = 0
  const max = Math.min(a.length, b.length)
  while (head < max && a[head] === b[head]) head++
  let tail = 0
  while (tail < max - head && a[a.length - 1 - tail] === b[b.length - 1 - tail]) tail++
  const a1 = a.length - tail
  const b1 = b.length - tail
  const m = a1 - head
  const n = b1 - head
  if (m === 0 && n === 0) return []
  if (m === 0 || n === 0 || m * n > 4_000_000) return [{ a0: head, a1, b0: head, b1 }]
  // Longest common subsequence of the middle, then the stretches between common lines are the hunks.
  const width = n + 1
  const table = new Int32Array((m + 1) * width)
  for (let i = m - 1; i >= 0; i--) {
    for (let j = n - 1; j >= 0; j--) {
      table[i * width + j] =
        a[head + i] === b[head + j] ? table[(i + 1) * width + j + 1] + 1 : Math.max(table[(i + 1) * width + j], table[i * width + j + 1])
    }
  }
  const hunks = []
  let i = 0
  let j = 0
  let open = null
  const close = () => {
    if (open) hunks.push(open)
    open = null
  }
  while (i < m || j < n) {
    if (i < m && j < n && a[head + i] === b[head + j]) {
      close()
      i++
      j++
    } else {
      if (!open) open = { a0: head + i, a1: head + i, b0: head + j, b1: head + j }
      if (j < n && (i >= m || table[i * width + j + 1] >= table[(i + 1) * width + j])) {
        j++
        open.b1 = head + j
      } else {
        i++
        open.a1 = head + i
      }
    }
  }
  close()
  return hunks
}

