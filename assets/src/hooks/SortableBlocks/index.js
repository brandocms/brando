import Sortable from 'sortablejs'
import { destroySortable } from '../shared/destroySortable'
import { putInOrder } from '../../keepPlaces'
import { drawnAs } from '../shared/heldRow'
import { inInnerList } from '../shared/innerList'
import { renumberFootnotes } from '../../components/TipTap/extensions/Footnote'
import { beside } from '../PushSource'

// The order the editor dropped a block in, by its list, until the server has
// answered the last such drop: what it sends before then can have the order from
// before. LiveView's callback asks, as it puts the list in the order of what is sent
// (`keepPlaces`) before the list's own hook hears of it.
const drops = new WeakMap()

export function keepDropped(list, to) {
  const dropped = drops.get(list)
  if (!dropped) return
  dropped.sent = [...to.children].map(el => el.id)
  putInOrder(to, byId(to, dropped.order))
}

export default app => ({
  mounted() {
    let group = this.el.dataset.blocksWrapperType
    let handle = this.el.dataset.sortableHandle || '.sort-handle'
    let isDragging = false
    let atRelease = null
    this.onFocusOut = e => isDragging && e.stopImmediatePropagation()
    this.el.addEventListener('focusout', this.onFocusOut)
    this.sortable = new Sortable(this.el, {
      group: group ? { name: group, pull: true, put: [group] } : undefined,
      animation: 150,
      handle: handle,
      filter: e => inInnerList(this.el, e.target),
      preventOnFilter: false,
      dragClass: 'drag-item',
      ghostClass: 'is-sorting',
      // Fallback (synthetic mouse) dragging like the other sortable hooks —
      // native HTML5 DnD can't be driven by Playwright in the e2e suite.
      forceFallback: true,
      // The clone that follows the cursor is positioned absolutely against its
      // container, and Sortable measures that container once, at drag start.
      // Left inside the list, the container is whichever ancestor happens to be
      // positioned or transformed, so any scroll or LiveView re-render beneath
      // the drag drifts the clone away from the pointer — the drop indicator
      // stays right, the thing under your hand does not, and the gap reads as
      // the drag skipping several blocks. Anchoring the clone to <body> puts it
      // in page coordinates, where nothing in the editor can shift it.
      fallbackOnBody: true,
      // A few pixels of travel during an ordinary click is not a drag.
      fallbackTolerance: 4,

      onStart: e => {
        isDragging = true // prevent phx-blur from firing while dragging
        this.dropTargets(group).forEach(list => list.classList.add('is-drop-target'))
      },
      // Before anything moves the rows under a pointer that holds still
      onUnchoose: e => { atRelease = elementAtRelease(e.originalEvent) },
      onEnd: e => {
        // Sortable leaves the block in the last list that took it, though
        // the pointer went on to one that does not: the row under the
        // pointer at release decides. The row is the list's block, as the
        // pointer can rest on its edge, outside the list.
        let releasedInTarget = e.to.parentElement.contains(atRelease)
        isDragging = false
        this.dropTargets(group).forEach(list => list.classList.remove('is-drop-target'))
        // A drop into another list is the server's to show: the block goes
        // back, and the render moves it, or leaves it there when the server
        // refuses the move.
        const after = e.item.previousElementSibling?.dataset.uid
        if (e.from !== e.to) {
          e.from.insertBefore(e.item, e.from.children[e.oldIndex] || null)
          if (!releasedInTarget) return
        }
        let params = { old: e.oldIndex, new: e.newIndex, to: {...e.to.dataset}, from: {...e.from.dataset}, ...e.item.dataset }
        const answer = this.drop(params, e.to, after)
        if (e.from === e.to && e.oldIndex !== e.newIndex) this.hold(answer)
        renumberFootnotes(this.el)
      }
    })
  },

  // The form does it again when a lost connection is back, unless the server had it
  drop(params, to, after) {
    // Not pushed from the list, which would lock the blocks in it (`PushSource`), so a drop
    // in it is held here
    const push = params => beside(this).pushEventTo(this.el, this.el.dataset['drop'] || 'reposition', params)
    const deed = again => {
      const at = again ? this.placeFor(params, to, after) : params
      return at ? push(at) : Promise.resolve([{ status: 'fulfilled' }])
    }
    const form = this.el.closest('[phx-hook="Brando.Form"]')
    return form?.brandoDoes ? form.brandoDoes(`drop ${params.uid}`, deed) : push(params)
  },

  // The lists are as the server has them: it goes after the block it was put after. Null when
  // it is there, or it or a list is gone.
  placeFor(params, to, after) {
    if (!this.el.isConnected || !to.isConnected) return null
    const uids = list => [...list.children].map(el => el.dataset.uid)
    const old = uids(this.el).indexOf(params.uid)
    const others = uids(to).filter(uid => uid !== params.uid)
    const at = after && !others.includes(after) ? Math.min(params.new, others.length) : others.indexOf(after) + 1
    return old < 0 || (to === this.el && at === old) ? null : { ...params, old, new: at }
  },

  hold(answer) {
    const dropped = { order: [...this.el.children].map(el => el.id) }
    drops.set(this.el, dropped)
    const letGo = () => {
      if (drops.get(this.el) !== dropped) return
      drops.delete(this.el)
      if (dropped.sent) drawnAs(this.el, dropped.sent)
    }
    answer.then(letGo, letGo)
  },

  // Back with a new process, which draws the list as the server has it
  disconnected() {
    drops.delete(this.el)
  },

  destroyed() {
    this.el.removeEventListener('focusout', this.onFocusOut)
    destroySortable(this.sortable)
  },

  // The other lists of this list's group, which take what is dragged from it.
  dropTargets(group) {
    if (!group) return []
    return [...document.querySelectorAll(`[data-blocks-wrapper-type="${group}"]`)].filter(list => list !== this.el)
  }
})

const byId = (list, ids) => ids.map(id => [...list.children].find(el => el.id === id)).filter(Boolean)

// The element under the pointer where a drag ended. Sortable's clone that
// follows the pointer takes no pointer events, so it is not this.
function elementAtRelease(event) {
  let point = event?.changedTouches?.[0] || event
  if (point?.clientX === undefined) return null
  return document.elementFromPoint(point.clientX, point.clientY)
}
