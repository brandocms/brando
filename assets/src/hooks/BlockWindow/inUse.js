import { blocksTypedIn } from '../../Presence/unstored'
import { BLOCK } from './place'

// The blocks a page wants back at once when it joins again after a lost
// connection (`BlockField.Window.connect/1`): the one with the focus and those
// on the screen, for the page to stay as it is, and then those with typing that
// isn't stored, the latest first. Typing in more blocks than that is not lost:
// the server takes it for a block that isn't drawn too (`draftRecovery.js`).
// Nothing for a view that has shown no block field: it is just being opened, or
// has none. The socket itself asks too, with no view.
const MOST = 40

const onScreen = el => [...el.getClientRects()].some(({ top, bottom }) => bottom > 0 && top < window.innerHeight)

export default function blocksInUse(view) {
  if (!view?.querySelector('[phx-hook="Brando.BlockField"]')) return {}
  const focused = view.contains(document.activeElement) && document.activeElement.closest(BLOCK)
  const near = [focused, ...[...view.querySelectorAll(BLOCK)].filter(onScreen)].filter(Boolean)
  const uids = near.map(el => el.dataset.uid).concat(blocksTypedIn(view))
  return { brando_blocks: [...new Set(uids)].slice(0, MOST) }
}
