import Modal from '../Modal'
import { hasFocusToGive } from '../Form/visitBlock'
import { beside } from '../PushSource'

export default app => {
  const modal = Modal(app)
  return {
    ...modal,
    // None while a visit is on its way to a text in here: the drawer itself has
    // the focus then, where typing presses no button.
    focusable() {
      if (hasFocusToGive()) return []
      return Array.from(this.el.querySelectorAll(
        'button:not([disabled]):not([tabindex="-1"]), a[href], input:not([disabled]):not([type="hidden"]), textarea:not([disabled]), select:not([disabled]), [contenteditable="true"]'
      )).filter(el => el.getClientRects().length > 0)
    },
    onOpened() {
      modal.onOpened.call(this)
      clearTimeout(this.focusTimer)
      this.focusTimer = setTimeout(() => {
        if (!this.isOpen() || document.activeElement !== this.el || hasFocusToGive()) return
        const editor = this.el.querySelector('[contenteditable="true"]')
        const preview = this.el.querySelector('.tiptap-activate:not(:disabled)')
        if (editor) editor.focus()
        else if (preview) preview.closest('[data-name="TipTap"]').dispatchEvent(new Event('brando:tiptap:activate'))
        else this.el.querySelector('.block-slot-done')?.focus()
      }, 50)
    },
    mounted() {
      modal.mounted.call(this)
      this.slotKeydown = event => {
        // A media dialog can be opened above this drawer. Escape belongs to
        // that dialog until focus returns to the collection.
        if (event.key !== 'Escape' || !this.isOpen() || event.target.closest('[role="dialog"]') !== this.el) return
        event.preventDefault()
        event.stopPropagation()
        beside(this).pushEventTo(this.el, 'close_block_slot', {})
      }
      this.el.addEventListener('keydown', this.slotKeydown)
      // A visit to a block in here (`Form/visitBlock.js`) opens the drawer
      // through its owner, and closes it again when it is given up. Pushed
      // from the drawer, which keeps a late patch from opening it: the one push
      // that locks blocks on purpose (`PushSource`). The visit waits for the
      // answer (`answered`), which a lost connection or a drawer taken away
      // never brings.
      this.slotPush = ({ detail: { to, event, value, answered } }) => {
        this.slotAnswered = answered
        this.pushEventTo(to, event, value).then(answered)
      }
      this.el.addEventListener('brando:slot:push', this.slotPush)
      // A collection is gone to like a block, and so heard of when it is drawn.
      this.el.dispatchEvent(new CustomEvent('brando:block-mounted', {
        bubbles: true, detail: { uid: this.el.parentElement.dataset.blockSlot },
      }))
    },
    disconnected() {
      this.slotAnswered?.()
    },
    destroyed() {
      this.slotAnswered?.()
      this.el.removeEventListener('keydown', this.slotKeydown)
      this.el.removeEventListener('brando:slot:push', this.slotPush)
      modal.destroyed.call(this)
    },
  }
}
