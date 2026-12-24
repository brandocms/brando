export default app => ({
  // A select can set and publish its input locally before the reply arrives.
  // Only publish a value the patch itself changed. An input event here sends
  // the whole form, which can still hold an earlier edit during a patch.
  beforeUpdate() {
    this.previousValue = this.el.value
  },

  updated() {
    if (this.el.value === this.previousValue) return
    this.el.dispatchEvent(new Event('input', { bubbles: true }))
  }
})
