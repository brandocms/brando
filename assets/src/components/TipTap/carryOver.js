// What is changed from one document to the other, as one replacement
function change(before, after) {
  const from = before.content.findDiffStart(after.content)
  if (from === null) return null
  const { a, b } = before.content.findDiffEnd(after.content)
  const overlap = Math.max(0, from - Math.min(a, b))
  return { from, to: a + overlap, end: b + overlap }
}

// Puts what was typed in one document, from `before`, in the one `tr` is of. That has
// `before` too, and what a colleague has changed in it since: theirs stays, as in
// `Presence/plainText.js`. Gives where a place in `typed` is in it then.
export function carryOver(before, typed, tr) {
  const own = change(before, typed)
  const theirs = change(before, tr.doc)
  if (own) {
    const slice = typed.slice(own.from, own.end)
    const moved = theirs ? theirs.end - theirs.to : 0
    if (!theirs || own.to <= theirs.from) tr.replace(own.from, own.to, slice)
    else if (own.from >= theirs.to) tr.replace(own.from + moved, own.to + moved, slice)
    else {
      // Of what both had changed, only the rest of it is taken out
      if (own.to > theirs.to) tr.delete(theirs.end, own.to + moved)
      const at = own.from < theirs.from ? own.from : theirs.end
      if (own.from < theirs.from) tr.delete(own.from, theirs.from)
      tr.replaceRange(at, at, slice)
    }
  }
  const moves = change(typed, tr.doc)
  return pos => !moves || pos <= moves.from ? pos : pos >= moves.to ? pos + moves.end - moves.to : moves.end
}
