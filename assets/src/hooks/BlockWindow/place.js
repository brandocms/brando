// Blocks that are drawn above the screen push down what is on it. A browser that
// keeps its place through that picks what to hold on to by itself, which in the
// admin can be the sidebar, and Safari has nothing of the kind. So while blocks
// are on their way, the page is scrolled by what a patch has moved the block in
// the middle of the screen, before it is painted. An open drawer scrolls on its
// own, over the page, and is held the same way.
const DRAWER = '.block-slot-drawer'

// The element around a block or its placeholder. The outline names blocks too.
export const BLOCK = '.blocks-content [data-uid]'

const waiting = new Set()
let places = []

// The block to hold on the page and in each open drawer: the innermost one across
// the middle of the screen, or the first below it, since one above can grow. The
// element around a block stays when its placeholder goes. They are found by where
// they are, not by what is at a point: an alert, a wide live preview and a form
// that takes no input hide them from that.
function inView() {
  const middle = window.innerHeight / 2
  const held = new Map()
  for (const el of document.querySelectorAll(BLOCK)) {
    const { top, bottom } = el.getBoundingClientRect()
    if (top === bottom) continue
    const layer = el.closest(DRAWER)
    const last = held.get(layer)
    const next = !last || (last.top <= middle && (top <= middle || last.bottom <= middle))
    if (next) held.set(layer, { el, top, bottom })
  }
  return [...held.values()]
}

function scrollerOf(el) {
  for (let at = el.parentElement; at && at !== document.body; at = at.parentElement) {
    if (at.scrollHeight > at.clientHeight && /auto|scroll/.test(getComputedStyle(at).overflowY)) return at
  }
  return window
}

// `what` can draw blocks until it is taken away again
export const expect = what => waiting.add(what)
export const expected = what => waiting.delete(what)

// LiveView calls these around each patch (`initializeLiveSocket.js`).
export const patchStarts = () => {
  places = waiting.size ? inView() : []
}

export const patchEnds = () => {
  places.splice(0).forEach(({ el, top }) => {
    if (!el.getClientRects().length) return
    const moved = el.getBoundingClientRect().top - top
    if (moved) scrollerOf(el).scrollBy({ top: moved, behavior: 'instant' })
  })
}
