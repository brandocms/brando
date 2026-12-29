import Sortable from 'sortablejs'
import { renumberFootnotes } from '../../components/TipTap/extensions/Footnote'
import { isMacPlatform } from '../../shortcuts/registry'
import { BLOCK, expect, expected } from './place'

// Brings the blocks of a long entry to the page as the editor gets near them.
//
// The server draws the first blocks of a block field, and a placeholder for each
// of the others (`BlockField.Placeholder`), which says so when it is drawn
// (`brando:block-placeholder`, the BlockPlaceholder hook). This hook watches
// them, with a screen to spare above and below, and asks for those that are
// near ("show_blocks"). One set is asked for at a time, and the next is picked
// from where the page is then, so a scrollbar pulled to the end brings what is
// there, not all it passed. A block that has come stays. One the server turns out
// not to have is left alone.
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
    this.asked = new Set()
    // The placeholders asked for last, and those whose block does not come
    this.wanted = []
    this.missing = new WeakSet()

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
      if (this.missing.delete(target) || this.all) this.askSoon()
    }
    this.onShow = ({ detail }) => this.push([detail.uid])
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
    // Sortable's own, when a drag is over: one in any field holds this one back
    document.addEventListener('end', this.askSoon)
    window.addEventListener('keydown', this.onFind, true)

    this.handleEvent('b:blocks_shown', ({ request }) => {
      this.answered(request)
      if (request !== this.request) return
      this.request = null
      // The nearest one is always drawn, however many are in it.
      const [nearest] = this.wanted
      if (nearest.isConnected) this.missing.add(nearest)
      this.askSoon()
    })
    this.field.querySelectorAll(PLACEHOLDER).forEach(el => this.observer.observe(el))
  },

  // The answer to what was asked for never comes. When the page is back it has
  // the blocks in use (`inUse.js`), and the others are placeholders: each takes
  // the room its block had, for the page to keep its place.
  disconnected() {
    this.request = null
    this.asked.forEach(request => this.answered(request))
    expect(this)
    const rooms = Array.from(this.field.querySelectorAll(BLOCK), ({ dataset, offsetHeight }) =>
      offsetHeight ? `#${CSS.escape(`placeholder-${dataset.uid}`)} { height: ${offsetHeight}px }` : '')
    this.rooms ??= document.head.appendChild(document.createElement('style'))
    this.rooms.textContent = rooms.join('\n')
  },

  reconnected() {
    expected(this)
    this.missing = new WeakSet()
    this.askSoon()
  },

  destroyed() {
    cancelAnimationFrame(this.frame)
    this.rooms?.remove()
    this.asked.forEach(request => this.answered(request))
    expected(this)
    this.observer.disconnect()
    this.field.removeEventListener('brando:block-placeholder', this.onPlaceholder)
    this.field.removeEventListener('brando:show-block', this.onShow)
    document.removeEventListener('end', this.askSoon)
    window.removeEventListener('keydown', this.onFind, true)
  },

  // Not while a block is dragged: the list under it would be drawn anew.
  ask() {
    if (this.request || Sortable.dragged) return
    const waiting = this.all ? [...this.field.querySelectorAll(PLACEHOLDER)] : [...this.near].filter(el => el.isConnected)
    this.wanted = waiting
      .filter(el => !this.missing.has(el))
      .map(el => ({ el, away: distance(el) }))
      .filter(({ away }) => away !== null)
      .sort((a, b) => a.away - b.away)
      .slice(0, MOST)
      .map(({ el }) => el)
    if (this.wanted.length) this.request = this.push(this.wanted.map(el => el.dataset.blockPlaceholder))
    else this.all = false
  },

  push(uids) {
    if (!this.liveSocket.isConnected()) return null
    const request = ++requests
    this.asked.add(request)
    expect(request)
    this.pushEventTo(this.el, 'show_blocks', { uids, request })
    return request
  },

  answered(request) {
    this.asked.delete(request)
    expected(request)
  },

  renumber() {
    this.renumbering ??= Promise.resolve().then(() => {
      this.renumbering = null
      renumberFootnotes(this.field)
    })
  },
})
