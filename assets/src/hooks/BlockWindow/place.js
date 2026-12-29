// Blocks that are drawn above the screen push down what is on it. A browser that
// keeps its place through that picks what to hold on to by itself, which in the
// admin can be the sidebar, and Safari has nothing of the kind. So while blocks
// are on their way, the page is scrolled by what a patch has moved the block in
// the middle of the screen, before it is painted.
const waiting = new Set()
let place = null

// The block at the middle of the screen, or the nearest to it. The element
// around a block stays when its placeholder goes.
function inView() {
  for (const at of [0.5, 0.7, 0.3, 0.9, 0.15]) {
    const el = document.elementFromPoint(window.innerWidth / 2, window.innerHeight * at)?.closest('.blocks-wrapper [data-uid]')
    if (el) return { el, top: el.getBoundingClientRect().top }
  }
  return null
}

// `what` can draw blocks until it is taken away again
export const expect = what => waiting.add(what)
export const expected = what => waiting.delete(what)

// LiveView calls these around each patch (`initializeLiveSocket.js`).
export const patchStarts = () => {
  place = waiting.size ? inView() : null
}

export const patchEnds = () => {
  const moved = place?.el.isConnected ? place.el.getBoundingClientRect().top - place.top : 0
  place = null
  if (moved) window.scrollBy({ top: moved, behavior: 'instant' })
}
