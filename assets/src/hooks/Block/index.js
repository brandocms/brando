import autosize from 'autosize'
import { fieldOf } from '../../Presence/fieldPresence'
import pending from '../../Presence/pending'
import { beside } from '../PushSource'

const PRESENCE_THROTTLE_MS = 500
// Focus-settle delay before telling the server focus left the block — long
// enough for the debounced change and its validation to land first.
const SETTLE_MS = 400

export default () => ({
  mounted() {
    // A block mounted again (moved to another row) takes what was being
    // typed into the element it replaces.
    this._uid = this.el.getAttribute('data-block-uid')
    pending.came(this.el, this._uid)
    this.autosizeElements()
    // Blocks are drawn long after the page is: later than the entry, on an
    // insert or an undo, again when moved. What marks a block (presence, notes,
    // translation work) or waits for one (a visit, a dropped file) hears of it
    // here.
    this.el.dispatchEvent(new CustomEvent('brando:block-mounted', { bubbles: true, detail: { uid: this._uid } }))

    // Block-level presence: any interaction inside the block signals focus.
    // Push to the root LiveView (not this.el) because the hook element may be
    // rendered by a child LiveComponent (e.g. VideoBlock) that doesn't handle
    // this event — the form-level hook handles it instead.
    // Listen for both focusin (inputs) and pointerdown (toggles, drag handles).
    //
    // Only fire from root blocks — ref/child blocks (.ref_block) skip since
    // focusin/pointerdown bubble up to the parent block's hook naturally.
    this._isRefBlock = this.el.classList.contains('ref_block')

    if (!this._isRefBlock) {
      this._lastPresencePush = 0
      this._lastPresenceField = null
      this._lastPointerInside = 0
      // Field presence: the field (a form field's wrapper or a ref) goes with
      // the block, so others see which field this editor is in. Moving to
      // another field is pushed at once; repeats inside one are throttled.
      this._handleBlockPresence = (event) => {
        this._lastPointerInside = Date.now()

        const { field, label } = fieldOf(this.el, event.target)
        const now = Date.now()
        if (field === this._lastPresenceField && now - this._lastPresencePush < PRESENCE_THROTTLE_MS) return
        this._lastPresencePush = now
        this._lastPresenceField = field

        const uid = this.el.getAttribute('data-block-uid')
        if (uid) {
          this.pushPresence('block_focused', { uid, field, label })
        }
      }
      this.el.addEventListener('focusin', this._handleBlockPresence)
      this.el.addEventListener('pointerdown', this._handleBlockPresence)

      // Tell the server when focus settles after a focusout: presence clears,
      // and the block takes the other editors' changes it held back while it
      // was in use (their edits reach the edit session as they type).
      // `still_inside` tells the server whether focus only moved inside the
      // block.
      // Clicking non-focusable UI inside the block (toggles, drag handles,
      // dropdowns) parks focus on <body> — the recent pointer-inside check
      // keeps presence from flapping while the editor is clearly still here.
      this._handleBlockSettle = () => {
        clearTimeout(this._settleTimer)
        const uid = this.el.getAttribute('data-block-uid')
        if (!uid) return

        this._settleTimer = setTimeout(() => {
          const active = document.activeElement
          const focusInside = !!(active && active !== document.body && this.el.contains(active))
          const pointerInside = Date.now() - this._lastPointerInside < SETTLE_MS * 2
          if (!(focusInside || pointerInside)) this._lastPresenceField = null
          this.pushPresence('block_blurred', { uid, still_inside: focusInside || pointerInside })
        }, SETTLE_MS)
      }
      this.el.addEventListener('focusout', this._handleBlockSettle)
    }
  },

  // With no connection there is nobody to tell: the server let go of this
  // editor's place when it lost it. Not pushed from the block, which would lock
  // the blocks in it (`PushSource`).
  pushPresence(event, payload) {
    beside(this).pushEvent(event, payload).catch(() => {})
  },

  autosizeElements() {
    // Each nested block owns its own textareas. Autosize keeps a map and a
    // window resize listener even when a patch removes just the textarea.
    const elements = Array.from(this.el.querySelectorAll('[data-autosize]')).filter(
      el => el.closest('[phx-hook="Brando.Block"]') === this.el
    )
    this.autosized?.forEach(el => {
      if (!elements.includes(el)) autosize.destroy(el)
    })
    this.autosized = autosize(elements)
  },

  updated() {
    this.autosizeElements()
  },

  // The server's side of this editor is new (a deploy, say) and knows of no
  // block they are in. They need not touch it again to be seen there.
  reconnected() {
    const target = document.activeElement
    if (!this._handleBlockPresence || !this.el.contains(target)) return
    this._lastPresencePush = 0
    this._handleBlockPresence({ target })
  },

  destroyed() {
    autosize.destroy(this.autosized)
    pending.went(this.el, this._uid)

    if (this._handleBlockPresence) {
      this.el.removeEventListener('focusin', this._handleBlockPresence)
      this.el.removeEventListener('pointerdown', this._handleBlockPresence)
    }

    if (this._handleBlockSettle) {
      clearTimeout(this._settleTimer)
      this.el.removeEventListener('focusout', this._handleBlockSettle)
    }
  }
})
