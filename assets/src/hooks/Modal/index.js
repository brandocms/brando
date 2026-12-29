import { motionDuration } from '../../motion'
import { visits } from '../Form/visitBlock'

/**
 * Modal hook — keyboard and screen-reader behaviour for `Content.modal/1`.
 *
 * A modal in the admin is a pre-rendered element that is shown and hidden,
 * through shared motion commands, legacy `JS.show`/`JS.hide` (inline display),
 * or the server's `visible` class. These do not move keyboard focus, so a modal
 * opened with focus still sitting behind it: Tab walked the page underneath,
 * and a screen reader never announced that a dialog had opened.
 *
 * The hook watches for the open/closed transition rather than a LiveView event,
 * because there is no single event to watch — the same modal can be opened by a
 * `JS.show` command on the client or by an assign on the server.
 *
 * Escape runs only the active dialog's close command. Nested pickers must not
 * close their parent editor or lose the original focus return target.
 */

const FOCUSABLE = [
  'a[href]',
  'button:not([disabled])',
  'input:not([disabled]):not([type="hidden"])',
  'select:not([disabled])',
  'textarea:not([disabled])',
  'summary',
  '[tabindex]:not([tabindex="-1"])'
].join(',')

// The key whose keydown is being handled, until that task ends. A dialog that
// closes without motion closes inside it, and the keystroke's activation
// (Enter's keypress) goes wherever focus is when it arrives.
let keyInHand = null
document.addEventListener('keydown', e => {
  keyInHand = e.code || null
  setTimeout(() => { keyInHand = null })
}, true)
// Released before that task ended (a busy main thread runs input first)
document.addEventListener('keyup', e => { if (e.code === keyInHand) keyInHand = null }, true)

// Runs `fn` in the task after the release of a key whose keydown is closing
// the dialog (or in the next task otherwise), and returns a function that
// cancels it. macOS sends no keyup for a key held with ⌘, so the ⌘ keyup ends
// the wait too, and it never lasts more than a second.
function afterKeystroke(fn) {
  const key = keyInHand
  let timer
  const stop = () => {
    document.removeEventListener('keyup', released, true)
    clearTimeout(timer)
  }
  const released = e => {
    if (e && e.code !== key && e.key !== 'Meta') return
    stop()
    timer = setTimeout(fn)
  }
  if (key) {
    document.addEventListener('keyup', released, true)
    timer = setTimeout(released, 1000)
  } else {
    timer = setTimeout(fn)
  }
  return stop
}

export default app => ({
  mounted() {
    this.opener = null
    this.serverShow = this.el.dataset.modalShow
    this.wasOpen = this.isOpen()

    // Tab is handled on the modal itself: the wrap only applies while focus is
    // already inside, and letting it bubble to the document would fight with
    // other keydown handlers on the page.
    this.onKeydown = event => {
      if (!this.isOpen() || event.target.closest('.modal, .media-workspace-drawer') !== this.el) return
      if (event.key === 'Escape') {
        event.preventDefault()
        event.stopPropagation()
        app.liveSocket.execJS(this.el, this.el.dataset.modalClose)
      } else if (event.key === 'Tab') {
        this.wrapTab(event)
      } else if (event.target.matches('[data-modal-tab]') && ['ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight', 'Home', 'End'].includes(event.key)) {
        event.preventDefault()
        const tabs = [...event.target.parentElement.querySelectorAll('[data-modal-tab]')]
        const direction = ['ArrowUp', 'ArrowLeft'].includes(event.key) ? -1 : 1
        const index = event.key === 'Home' ? 0 : event.key === 'End' ? tabs.length - 1 : (tabs.indexOf(event.target) + direction + tabs.length) % tabs.length
        tabs[index].click()
        tabs[index].focus()
      }
    }
    this.el.addEventListener('keydown', this.onKeydown)

    // Shared motion owns data-ui-open; class covers server-gated dialogs,
    // and style covers legacy dialogs that use only JS.show/JS.hide.
    this.observer = new MutationObserver(() => this.syncOpenState())
    this.observer.observe(this.el, { attributes: true, attributeFilter: ['style', 'class', 'data-ui-open'] })

    if (this.wasOpen) this.onOpened()
  },

  updated() {
    // A server-opened dialog may stay mounted after closing (variable editors,
    // transfer user). A fresh server open must clear its previous local hide.
    const serverShow = this.el.dataset.modalShow
    if (serverShow === 'true' && this.serverShow !== 'true') {
      this.js().removeAttribute(this.el, 'data-ui-open')
    }
    this.serverShow = serverShow
    this.syncOpenState()
  },

  destroyed() {
    this.el.removeEventListener('keydown', this.onKeydown)
    this.observer?.disconnect()
    cancelAnimationFrame(this.openFrame)
    clearTimeout(this.focusTimer)
    // A modal removed from the DOM while open would otherwise strand focus on
    // nothing, dropping the caret back to <body>.
    if (this.wasOpen) this.restoreFocus()
  },

  isOpen() {
    if (this.el.hasAttribute('data-ui-open')) return this.el.dataset.uiOpen === 'true'
    if (this.el.style.display === 'none') return false
    if (this.el.classList.contains('visible')) return true
    // `JS.hide` leaves `display: none` inline; `JS.show` sets it to flex.
    return this.el.style.display !== '' && this.el.style.display !== 'none'
  },

  syncOpenState() {
    const open = this.isOpen()
    if (open === this.wasOpen) return
    this.wasOpen = open
    open ? this.onOpened() : this.restoreFocus()
  },

  onOpened() {
    // Remember who opened it *now*, before anything else can move focus, so
    // closing returns the user to the control they were on rather than to the
    // top of the page. During a server patch the previously focused control
    // may already be gone (focus sits on <body>); `focusOpened` fills that in
    // once LiveView has restored it.
    this.opener = this.openerCandidate() || this.opener
    this.visitsBefore = visits

    // LiveView restores focus after patches, and JS.focus repeats on its
    // second frame (e.g. closing an action menu). Follow that restoration so
    // it cannot move focus behind a newly opened dialog.
    cancelAnimationFrame(this.openFrame)
    this.openFrame = requestAnimationFrame(() => {
      this.openFrame = requestAnimationFrame(() => this.focusOpened())
    })
  },

  openerCandidate() {
    const active = document.activeElement
    return active && active !== document.body && !this.el.contains(active) ? active : null
  },

  focusOpened() {
    if (!this.el.isConnected || !this.isOpen()) return

    // A fast keyboard user (or a test) can reach a control inside the dialog
    // before this frame runs. Taking focus then would yank it off that control
    // and, because the opener was never recorded, strand the user on close.
    if (this.el.contains(document.activeElement)) return

    this.opener = this.opener || this.openerCandidate()

    const first = this.focusable()[0]
    if (first) {
      first.focus({ preventScroll: true })
      return
    }

    // An application can still reveal the dialog with JS.show, and this runs
    // the instant `display` changes — before its contents have a layout box, so
    // `focusable()` sees nothing. Land on the dialog immediately (which is what
    // names it to a screen reader), then move to the first control once the
    // transition has actually put one on screen.
    this.el.setAttribute('tabindex', '-1')
    this.el.focus()

    clearTimeout(this.focusTimer)
    this.focusTimer = setTimeout(() => {
      if (!this.isOpen()) return
      // Only take focus if it is still on the dialog itself — if the user has
      // already tabbed or clicked somewhere inside, leave them there.
      if (document.activeElement !== this.el) return
      this.focusable()[0]?.focus()
    }, motionDuration(this.el, '--motion-enter') + 50)
  },

  restoreFocus() {
    cancelAnimationFrame(this.openFrame)
    clearTimeout(this.focusTimer)
    this.cancelRestore?.()
    // A close that has not returned focus yet still owes it to its opener,
    // also when the dialog reopens and closes again meanwhile.
    const opener = this.opener || this.pendingOpener
    this.opener = null
    this.pendingOpener = opener
    // Without motion the dialog closes inside the keystroke that closed it
    // (Enter on a picker row). Focusing the opener there hands it that same
    // keystroke, and Enter on the opener opens the dialog again. Return focus
    // once the keystroke is over, as the closing animation otherwise ensures.
    this.cancelRestore = afterKeystroke(() => {
      this.pendingOpener = null
      // Opened again meanwhile: keep the opener for the next close. A dialog
      // removed while open (`destroyed/0`) still reads as open, and still
      // returns focus.
      if (this.el.isConnected && this.isOpen()) {
        this.opener = this.opener || opener
        return
      }
      // Only take focus back if it is still inside the modal; if something else
      // has deliberately moved it since, leave it alone.
      if (!this.el.contains(document.activeElement) && document.activeElement !== document.body) return
      if (opener && document.contains(opener)) {
        // A contextual menu closes as it opens a nested panel. Its action is now
        // hidden, so return to the disclosure that still exposes that action.
        const target = opener.getClientRects().length ? opener : opener.closest('details')?.querySelector('summary')
        // The page stays at a block it has gone to since (the one just added).
        target?.focus({ preventScroll: visits !== this.visitsBefore })
      }
    })
  },

  focusable() {
    return Array.from(this.el.querySelectorAll(FOCUSABLE)).filter(
      el => el.offsetParent !== null || el === document.activeElement
    )
  },

  wrapTab(event) {
    const items = this.focusable()
    if (items.length === 0) return

    const first = items[0]
    const last = items[items.length - 1]

    if (event.shiftKey && document.activeElement === first) {
      event.preventDefault()
      last.focus()
    } else if (!event.shiftKey && document.activeElement === last) {
      event.preventDefault()
      first.focus()
    }
  }
})
