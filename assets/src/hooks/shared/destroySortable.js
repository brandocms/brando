import Sortable from 'sortablejs'

// Sortable.destroy() resets drag state shared by every list. Another editor
// can remove an unrelated list between picking up a row and dropping it.
export function destroySortable(sortable) {
  const source = Sortable.active?.el || Sortable.dragged?.parentElement
  if (source && source !== sortable.el) {
    requestAnimationFrame(() => destroySortable(sortable))
    return
  }
  // The source itself went away. Its fallback copy can be on the body.
  if (source) Sortable.ghost?.remove()
  sortable.destroy()
}
