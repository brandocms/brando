import visitBlock from '../Form/visitBlock'

// What stands in for a block that is not on the page yet (`BlockField.Placeholder`).
//
// It says when it is drawn and when it changes, with the uids of the blocks it
// stands for and whether it has a word in the footnotes' numbers
// (`brando:block-placeholder`): the BlockWindow hook watches it, and a visit to
// one of its blocks asks for it.
//
// Reached with the keyboard, or pressed, it brings its block and gives it the
// focus.
const CONTROL = 'button, a[href], input:not([type="hidden"]), select, textarea, [contenteditable="true"], [tabindex]:not([tabindex="-1"])'

// A block's controls start with the "+" above it, which is outside its frame.
const firstControl = block => Array.from(block.querySelectorAll(CONTROL)).find(el =>
  !el.matches(':disabled') && !el.closest('[inert]') && el.tabIndex >= 0 && el.getClientRects().length > 0)

export default () => ({
  mounted() {
    this.field = this.el.closest('.blocks-wrapper')
    this.onReach = () => {
      const uid = this.el.dataset.blockPlaceholder
      visitBlock(uid, block => {
        const control = block && firstControl(block)
        return control && { to: control, align: 'nearest', focus: control }
      }, { focus: true })
    }
    this.el.addEventListener('focus', this.onReach)
    // Safari gives a button no focus when it is pressed.
    this.el.addEventListener('click', this.onReach)
    this.tell()
  },

  updated() {
    this.tell()
  },

  destroyed() {
    if (this.notes) this.say(this.field, [], true)
  },

  tell() {
    const { blocks, notes } = this.el.dataset
    this.say(this.el, blocks.split(' '), !!(notes || this.notes))
    this.notes = notes
  },

  say(target, blocks, notes) {
    target.dispatchEvent(new CustomEvent('brando:block-placeholder', { bubbles: true, detail: { blocks, notes } }))
  },
})
