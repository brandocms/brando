// What the server has in a text that its editor is in, where the page shows another.
//
// LiveView leaves the input with the focus as it is, and draws nothing when its editor
// leaves it. Without this it goes on showing what they typed, though a colleague's came
// after it and is what is stored. A block's inputs have the same in `pendingInputs.js`.
//
// Dependency free, so `test/javascript/theirs.test.mjs` runs it in Node.

const theirs = new Map()

const inUse = input => (input.closest('[phx-hook="Brando.TipTap"]') || input).contains(document.activeElement)

const inBlock = input => input.closest('[data-block-uid]')

// An input whose text is its editor's has a mark, `data-own-text`. The server never sends it,
// so the input loses it when it is drawn.
export const own = input => { input.dataset.ownText = '' }

// LiveView draws `to` in `from`. What waits for an answer it draws in a copy, and with the
// answer the page from that. What still has the mark there is as it was copied, with what had
// been typed by then, and the input keeps what it has. All else has what the server says.
export function drawing(from, to) {
  if (!from.isConnected || from.type === 'file' || inBlock(from)) return
  if ('ownText' in to.dataset) {
    to.defaultValue = from.defaultValue
    to.value = from.value
  } else if (from.value === to.value || !inUse(from)) forget(from)
  else {
    theirs.set(from, { value: to.value, over: from.value })
    own(to)
  }
}

export const forget = input => theirs.delete(input)

// The connection was lost, and LiveView draws all of it again
export const lost = () => theirs.clear()

// Shows it where its editor has left the input and typed no more since. `settled` says
// whether the server has all they typed there: until then it can be an echo of that.
export function giveBack(settled, show) {
  for (const [input, { value, over }] of theirs) {
    if (input.isConnected && (inUse(input) || !settled(input))) continue
    theirs.delete(input)
    if (input.isConnected && input.value === over) show(input, value)
  }
}
