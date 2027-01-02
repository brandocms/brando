import { flushFocused } from '../Form/saveForm.js'

export default app => ({
  // On a page without `Brando.Form` (Globals) nobody else puts what was picked in its
  // input. The patch that has it can wait for the form, which a change meanwhile locks.
  mounted() {
    if (this.el.closest('[phx-hook="Brando.Form"]')) return
    this.handleEvent('b:validate', ({ target, value }) => {
      if (target !== this.el.name || value === undefined || this.el.value === String(value)) return
      this.el.value = value
      this.el.dispatchEvent(new Event('input', { bubbles: true }))
    })
  },

  // A select can set and publish its input locally before the reply arrives.
  // Only publish a value the patch itself changed.
  beforeUpdate() {
    this.previousValue = this.el.value
  },

  updated() {
    if (this.pending || this.el.value === this.previousValue) return

    // LiveView unlocks a held form (undoRefs) and then patches it with the
    // reply. Publishing between those patches sends the whole older form
    // back and can keep the two values alternating with every reply.
    const before = this.previousValue
    this.pending = true
    queueMicrotask(() => {
      this.pending = false
      if (!this.el.isConnected || this.el.value === before) return
      // A block must distinguish this echo of its own patch from a direct
      // change at the same _target. LiveView reads phx-value-* from the
      // form during dispatch of the hidden input's change.
      const form = this.el.form
      const block = form?.getAttribute('phx-change') === 'validate_block'
      // An entry's form is told of what was picked in the component, and never
      // of what it has itself: a colleague's page would send their pick back as
      // its own editor's, and two pages could keep answering each other. A block
      // is told that it is nobody's.
      const picked = this.el.dataset.published === undefined
      if (!block && !picked) return
      // The form goes whole. What is typed beside it goes first, by itself: in here it
      // would say nothing of what a colleague has there.
      if (picked) flushFocused(form)
      if (block) form.setAttribute('phx-value-_publish_input', picked ? 'true' : 'nobody')
      try {
        this.el.dispatchEvent(new Event('input', { bubbles: true }))
      } finally {
        if (block) form.removeAttribute('phx-value-_publish_input')
      }
    })
  }
})
