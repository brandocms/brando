export default app => ({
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
      this.el.dispatchEvent(new Event('input', { bubbles: true }))
    })
  }
})
