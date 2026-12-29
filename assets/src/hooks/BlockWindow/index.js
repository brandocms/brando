import Sortable from 'sortablejs'
import { renumberFootnotes } from '../../components/TipTap/extensions/Footnote'
import { isMacPlatform } from '../../shortcuts/registry'

// Brings the blocks of a long entry to the page as the editor gets near them.
//
// The server draws the first blocks of a block field, and a placeholder for each
// of the others (`BlockField.Placeholder`), which says so when it is drawn
// (`brando:block-placeholder`, the BlockPlaceholder hook). This hook watches
// them, with a screen to spare above and below, and asks for those that are
// near ("show_blocks"). One set is asked for at a time, and the next is picked
// from where the page is then, so a scrollbar pulled to the end brings what is
// there, not all it passed. A block that has come stays.
//
// A visit to a block (`Form/visitBlock.js`) asks here too, at once. So does the
// browser's own find: ⌘F, or Ctrl+F, brings the rest, a set at a time, for it to
// search. (Opened from a menu, it finds what is on the page.)
//
// The hook sits on an empty element. LiveView locks the element a hook pushes
// from until the answer, and drops a block added inside two such locks.
const PLACEHOLDER = '[data-block-placeholder]'
// As many as the server draws for one request (`BlockField.Window`)
const MOST = 20

// A screen above and below. A drawer scrolls on its own, and `scrollMargin` is
// the same room in there; the two add up on the page itself.
const ROOM = '100% 0px'
const margin = () => 'scrollMargin' in IntersectionObserver.prototype ? { scrollMargin: ROOM } : { rootMargin: ROOM }

// Told apart across the page's block fields
let requests = 0

const isFind = ({ key, metaKey, ctrlKey, shiftKey, altKey }) => {
  const mac = isMacPlatform(navigator.userAgentData?.platform || navigator.platform || navigator.userAgent)
  return key?.toLowerCase() === 'f' && !shiftKey && !altKey && (mac ? metaKey && !ctrlKey : ctrlKey && !metaKey)
}

// How far `el` is from the screen, or null for one that is not shown: in a
// closed drawer, a collapsed block, a field the form hides
const distance = el => {
  const [box] = el.getClientRects()
  return box ? Math.max(box.top - window.innerHeight, -box.bottom, 0) : null
}

export default () => ({
  mounted() {
    this.field = this.el.parentElement
    this.near = new Set()
    this.request = null
    this.all = false
    this.keepsPlace = !CSS.supports('overflow-anchor', 'auto')

    this.observer = new IntersectionObserver(entries => {
      entries.forEach(({ target, isIntersecting }) => {
        this.near[isIntersecting ? 'add' : 'delete'](target)
        if (!target.isConnected) this.observer.unobserve(target)
      })
      this.ask()
    }, margin())

    this.onPlaceholder = ({ target, detail }) => {
      if (target.matches(PLACEHOLDER)) this.observer.observe(target)
      if (detail.notes) this.renumber()
      if (this.all) this.askSoon()
    }
    this.onShow = ({ detail }) => this.push([detail.uid])
    this.onDrawn = () => this.keepPlace()
    this.onFind = event => {
      if (!isFind(event)) return
      this.all = true
      this.ask()
    }
    // Once the observer has seen the page as it is now, at the end of a frame
    this.askSoon = () => {
      cancelAnimationFrame(this.frame)
      this.frame = requestAnimationFrame(() => {
        this.frame = requestAnimationFrame(() => this.ask())
      })
    }

    this.field.addEventListener('brando:block-placeholder', this.onPlaceholder)
    this.field.addEventListener('brando:show-block', this.onShow)
    this.field.addEventListener('brando:block-mounted', this.onDrawn)
    // Sortable's own, when a drag is over
    this.field.addEventListener('end', this.askSoon)
    window.addEventListener('keydown', this.onFind, true)

    this.handleEvent('b:blocks_shown', ({ request }) => {
      if (request !== this.request) return
      this.request = null
      this.askSoon()
    })
    this.field.querySelectorAll(PLACEHOLDER).forEach(el => this.observer.observe(el))
  },

  // The answer to what was asked for never comes. When the page is back it has
  // the blocks in use (`inUse.js`), and the others are placeholders: each takes
  // the room its block had, for the page to keep its place.
  disconnected() {
    this.request = null
    const rooms = Array.from(this.field.querySelectorAll('[data-uid]'), ({ dataset, offsetHeight }) =>
      offsetHeight ? `#${CSS.escape(`placeholder-${dataset.uid}`)} { height: ${offsetHeight}px }` : '')
    this.rooms ??= document.head.appendChild(document.createElement('style'))
    this.rooms.textContent = rooms.join('\n')
  },

  reconnected() {
    this.askSoon()
  },

  destroyed() {
    cancelAnimationFrame(this.frame)
    this.rooms?.remove()
    this.observer.disconnect()
    this.field.removeEventListener('brando:block-placeholder', this.onPlaceholder)
    this.field.removeEventListener('brando:show-block', this.onShow)
    this.field.removeEventListener('brando:block-mounted', this.onDrawn)
    this.field.removeEventListener('end', this.askSoon)
    window.removeEventListener('keydown', this.onFind, true)
  },

  // Not while a block is dragged: the list under it would be drawn anew.
  ask() {
    if (this.request || Sortable.dragged) return
    const waiting = this.all ? [...this.field.querySelectorAll(PLACEHOLDER)] : [...this.near].filter(el => el.isConnected)
    const uids = waiting
      .map(el => ({ uid: el.dataset.blockPlaceholder, away: distance(el) }))
      .filter(({ away }) => away !== null)
      .sort((a, b) => a.away - b.away)
      .slice(0, MOST)
      .map(({ uid }) => uid)
    if (uids.length) this.request = this.push(uids)
    else this.all = false
  },

  push(uids) {
    if (!this.liveSocket.isConnected()) return null
    if (this.keepsPlace) this.place = placeInView()
    const request = ++requests
    this.pushEventTo(this.el, 'show_blocks', { uids, request })
    return request
  },

  // Blocks drawn above the screen push down what is on it. Chrome and Firefox
  // keep it where it was, and Safari is scrolled by the difference, before it
  // paints: the hook is called in the middle of the patch.
  keepPlace() {
    if (!this.place || this.keeping) return
    this.keeping = Promise.resolve().then(() => {
      this.keeping = null
      const { el, top } = this.place
      const moved = el.isConnected ? el.getBoundingClientRect().top + window.scrollY - top : 0
      if (moved) window.scrollBy({ top: moved, behavior: 'instant' })
      this.place = placeInView()
    })
  },

  renumber() {
    this.renumbering ??= Promise.resolve().then(() => {
      this.renumbering = null
      renumberFootnotes(this.field)
    })
  },
})

// The block at the middle of the screen, or the nearest to it, and where it is
// on the page. The element around a block stays when its placeholder goes.
function placeInView() {
  for (const at of [0.5, 0.7, 0.3, 0.9, 0.15]) {
    const el = document.elementFromPoint(window.innerWidth / 2, window.innerHeight * at)?.closest('.blocks-wrapper [data-uid]')
    if (el) return { el, top: el.getBoundingClientRect().top + window.scrollY }
  }
  return null
}
