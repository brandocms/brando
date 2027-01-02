// What the server has in a text that its editor is in, where the page shows another.
//
// LiveView leaves the input with the focus as it is, and draws nothing when its editor
// leaves it. One they haven't typed in since they came to it shows what the server has all
// the same: there is nothing to protect in it but the cursor. Any other goes on showing what
// they typed until they leave it, and then what is stored, which can be a colleague's that
// came after it. So does a rich text of the entry's from when the server has another than
// what its editor has sent. Before that it follows the server.
//
// Dependency free, so `test/javascript/theirs.test.mjs` runs it in Node.

const theirs = new Map()

// Whether `el` is where one writes in `input`: of a rich text its toolbar too, and the dialog
// for its links
const writesIn = (input, el) => {
  const editor = input.closest('[phx-hook="Brando.TipTap"]')
  return editor ? editor.contains(el) || !!el?.closest?.('#tiptap-link-dialog') : input.contains(el)
}

export const inUse = input => writesIn(input, document.activeElement)

// The input its editor is in, once they have typed in it, until the focus goes elsewhere (`to`).
// They have left it with the window too, and when the connection is lost: it has the focus
// still when they are back.
let typedIn = null
export const leave = to => { if (!typedIn || !to || !writesIn(typedIn, to)) typedIn = null }

// An input whose text is its editor's has a mark, `data-own-text`. The server never sends it,
// so the input loses it when it is drawn.
export const mark = input => { input.dataset.ownText = '' }

export function own(input) {
  if (!input.name) return
  if (inUse(input)) typedIn = input
  mark(input)
  if (theirs.get(input)?.apart) seldom(input)
}

export const typedSince = input => typedIn === input

// LiveView draws `to` in `from`. What waits for an answer it draws in a copy, and with the
// answer the page from that. What still has the mark there is as it was copied, with what had
// been typed by then, and the input keeps what it has. All else has what the server says.
// `show`, of an entry's form, puts that in the input its editor is in, unless there is something
// of theirs in it, and says no where it is to be noted. Any other input is left to LiveView.
export function drawing(from, to, show = from.closest('[phx-hook="Brando.Form"]')?.brandoShow) {
  if (!from.isConnected || from.type === 'file') return
  if ('ownText' in to.dataset) {
    to.defaultValue = from.defaultValue
    to.value = from.value
    return
  }
  const had = theirs.get(from)
  forget(from)
  if (from.value === to.value || !inUse(from)) return
  mark(to)
  if (show?.(from, to.value, !!had) === false) note(from, to.value, had?.apart)
}

// The server makes a draft of each push of a text that is kept apart. One goes out when its
// editor has typed nothing for a second, or leaves the input. LiveView and a card look how long
// to wait as they hear of each letter.
const PAUSE = 1000
const seldom = input => {
  const wait = input.getAttribute('phx-debounce')
  if (!(wait < PAUSE)) return
  input.setAttribute('phx-debounce', PAUSE)
  setTimeout(() => wait === null ? input.removeAttribute('phx-debounce') : input.setAttribute('phx-debounce', wait))
}

// `apart`: the server has kept what its editor typed there apart
export const note = (input, value, apart) => theirs.set(input, { value, over: input.value, apart })
export const noted = input => theirs.has(input)
export const forget = input => theirs.delete(input)

// The connection was lost, and LiveView draws all of it again
export const lost = () => {
  leave()
  theirs.clear()
}

// Shows it where its editor has left the input and typed no more since. `settled` says
// whether the server has all they typed there: until then it can be an echo of that.
export function giveBack(settled, show) {
  for (const [input, { value, over }] of theirs) {
    if (input.isConnected && (typedSince(input) || !settled(input))) continue
    theirs.delete(input)
    if (input.isConnected && input.value === over) show(input, value)
  }
}
