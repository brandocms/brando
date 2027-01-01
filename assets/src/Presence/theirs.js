// What the server has in a text that its editor is in, where the page shows another.
//
// LiveView leaves the input with the focus as it is, and draws nothing when its editor
// leaves it. Without this it goes on showing what they typed, though a colleague's came
// after it and is what is stored. A block's inputs have the same in `pendingInputs.js`.
//
// Dependency free, so `test/javascript/theirs.test.mjs` runs it in Node.

const theirs = new Map()

const inUse = input => (input.closest('[phx-hook="Brando.TipTap"]') || input).contains(document.activeElement)

// LiveView draws `value` in `from`: the input, or its copy in one that waits for an answer,
// which the input gets all of but this.
export function drawing(from, value) {
  const input = from.isConnected ? from : document.getElementById(from.id)
  if (!input || input.value === value || !inUse(input) || input.closest('[data-block-uid]')) theirs.delete(input)
  else theirs.set(input, { value, over: input.value })
}

// Shows it where its editor has left the input and typed no more since. `settled` says
// whether the server has all they typed there: until then it can be an echo of that.
export function giveBack(settled, show) {
  for (const [input, { value, over }] of theirs) {
    if (input.isConnected && (inUse(input) || !settled(input))) continue
    theirs.delete(input)
    if (input.isConnected && input.value === over) show(input, value)
  }
}
