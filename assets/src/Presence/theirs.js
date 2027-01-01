// What the server has in a text that its editor is in, where the page shows another.
//
// LiveView leaves the input with the focus as it is, and draws nothing when its editor
// leaves it. Without this it goes on showing what they typed, though a colleague's came
// after it and is what is stored. A block's inputs have the same in `pendingInputs.js`.
//
// Dependency free, so `test/javascript/theirs.test.mjs` runs it in Node.

const theirs = new Map()
// The inputs the server has drawn in the copy LiveView has of what waits for an answer
const drawnInCopy = new WeakSet()

const inUse = input => (input.closest('[phx-hook="Brando.TipTap"]') || input).contains(document.activeElement)

// LiveView draws `to` in `from`. What waits for an answer it draws in a copy, and with the
// answer the copy in the page: what the server didn't draw there has what was typed when the
// copy was made, so that the input keeps what it has.
export function drawing(from, to) {
  const drawn = to.getRootNode().nodeType !== 1 || drawnInCopy.has(to)
  if (!from.isConnected) return void (drawn && drawnInCopy.add(from))
  if (from.type === 'file' || from.closest('[data-block-uid]')) return
  if (!drawn) {
    to.defaultValue = from.defaultValue
    to.value = from.value
  } else if (from.value === to.value || !inUse(from)) forget(from)
  else theirs.set(from, { value: to.value, over: from.value })
}

export const forget = input => theirs.delete(input)

// Shows it where its editor has left the input and typed no more since. `settled` says
// whether the server has all they typed there: until then it can be an echo of that.
export function giveBack(settled, show) {
  for (const [input, { value, over }] of theirs) {
    if (input.isConnected && (inUse(input) || !settled(input))) continue
    theirs.delete(input)
    if (input.isConnected && input.value === over) show(input, value)
  }
}
