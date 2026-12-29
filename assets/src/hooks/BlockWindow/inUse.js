// The blocks a page wants back at once when it joins again after a lost
// connection: those with input the server has not had, the one with the focus,
// and those on the screen (`BlockField.Window.connect/1`). Nothing for a view that
// has shown no block field: it is just being opened, or has none. The socket
// itself asks too, with no view.
const MOST = 40
const WRAPPER = '.blocks-wrapper [data-uid]'

const onScreen = el => [...el.getClientRects()].some(({ top, bottom }) => bottom > 0 && top < window.innerHeight)

export default function blocksInUse(view) {
  if (!view?.querySelector('[phx-hook="Brando.BlockField"]')) return {}
  const typedIn = [...view.querySelectorAll('.blocks-wrapper form.phx-change-loading, .blocks-wrapper form > [name="__offline_edits"]')]
  const wrappers = [...typedIn, document.activeElement]
    .map(el => view.contains(el) && el.closest(WRAPPER))
    .concat([...view.querySelectorAll(WRAPPER)].filter(onScreen))
    .filter(Boolean)
  return { brando_blocks: [...new Set(wrappers.map(el => el.dataset.uid))].slice(0, MOST) }
}
