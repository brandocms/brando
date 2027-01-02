// What is changed from one document to the other, as one replacement
function change(before, after) {
  const from = before.content.findDiffStart(after.content)
  if (from === null) return null
  const { a, b } = before.content.findDiffEnd(after.content)
  const overlap = Math.max(0, from - Math.min(a, b))
  return { from, to: a + overlap, end: b + overlap }
}

// Puts what was typed in one document, from `before`, in the one `tr` is of. That has
// `before` too, and what a colleague has changed in it since. Where both have changed the
// same of it, theirs stays, and it isn't `carried`. `at` gives where a place in `typed` is
// in it then.
export function carryOver(before, typed, tr) {
  const own = change(before, typed)
  const theirs = change(before, tr.doc)
  const first = !own || !theirs || own.to <= theirs.from
  const carried = first || own.from >= theirs.to
  if (own && carried) {
    const moved = first ? 0 : theirs.end - theirs.to
    tr.replace(own.from + moved, own.to + moved, typed.slice(own.from, own.end))
  }
  const moves = change(typed, tr.doc)
  return { carried, at: pos => !moves || pos <= moves.from ? pos : pos >= moves.to ? pos + moves.end - moves.to : moves.end }
}
