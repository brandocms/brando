// The caption / alt text popover under a gallery square. Its inputs are not
// part of the entry form around it (their `form` attribute names no form), so
// Save reads the value here and pushes it to the gallery component.
const OUTSIDE_IGNORED = '#tiptap-link-dialog, .modal, [role="dialog"]:not(.gallery-text-editor)'

export default () => ({
  mounted() {
    this.place()
    this.focus()
    this._drawn = this.value()
    // The blocks around it clip what goes past their edges (Block.css)
    for (let el = this.el.parentElement; el; el = el.parentElement) {
      if (el.matches('.ref_block, [data-block-type="container"]')) this.js().addClass(el, 'has-popover')
    }
    this._clips = Array.from(document.querySelectorAll('.has-popover'))

    this._onClick = event => {
      if (event.target.closest('[data-gallery-text-save]')) this.save()
      else if (event.target.closest('[data-gallery-text-cancel]')) this.close()
    }
    this._onKeydown = event => {
      if (event.key === 'Escape') {
        event.preventDefault()
        event.stopPropagation()
        this.leave()
      } else if (event.key === 'Enter' && !event.shiftKey && event.target.matches('textarea.gallery-text-editor-input')) {
        // Alt text is one line; Enter saves it.
        event.preventDefault()
        this.save()
      } else if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) {
        event.preventDefault()
        this.save()
      }
    }
    // A click elsewhere leaves the popover — but not one in the link dialog
    // its caption editor opens, or in another dialog above it.
    this._onPointerDown = event => {
      if (this.el.contains(event.target)) return
      if (event.target.closest(OUTSIDE_IGNORED)) return
      if (event.target.closest('.gallery-tile-icon')) return
      this.leave()
    }
    this._onResize = () => this.place()

    this.el.addEventListener('click', this._onClick)
    this.el.addEventListener('keydown', this._onKeydown)
    document.addEventListener('pointerdown', this._onPointerDown, true)
    window.addEventListener('resize', this._onResize)
  },

  updated() {
    this.place()
  },

  destroyed() {
    document.removeEventListener('pointerdown', this._onPointerDown, true)
    window.removeEventListener('resize', this._onResize)
    this._clips.forEach(el => el.isConnected && this.js().removeClass(el, 'has-popover'))
  },

  // Opens under the square, aligned to its left edge, unless that would run
  // past the gallery or the viewport — then it aligns to the square's right.
  place() {
    const anchor = this.el.parentElement
    if (!anchor) return
    const bounds = (this.el.closest('.gallery-sheet') || document.body).getBoundingClientRect()
    const right = Math.min(bounds.right, document.documentElement.clientWidth - 8)
    const start = anchor.getBoundingClientRect().left
    const flip = start + this.el.offsetWidth > right
    this.js().setAttribute(this.el, 'data-align', flip ? 'end' : 'start')
  },

  focus() {
    const textarea = this.el.querySelector('textarea.gallery-text-editor-input')
    if (textarea) {
      textarea.focus()
      textarea.setSelectionRange(textarea.value.length, textarea.value.length)
      return
    }
    // In the block editor rich text starts as a preview until activated.
    const tiptap = this.el.querySelector('[data-name="TipTap"]')
    if (tiptap) {
      const into = () => tiptap.querySelector('[contenteditable="true"]')?.focus()
      tiptap.addEventListener('brando:tiptap:activated', into, { once: true })
      // Its own hook mounts after this one
      queueMicrotask(() => tiptap.dispatchEvent(new Event('brando:tiptap:activate')))
    }
  },

  value() {
    const textarea = this.el.querySelector('textarea.gallery-text-editor-input')
    if (textarea) return textarea.value
    return this.el.querySelector('.tiptap-text')?.value || ''
  },

  // With what an input says of what is typed in it (`says` in Presence/unstored.js), for the
  // server to see whether a colleague has another text there
  save() {
    let params = {}
    try { params = JSON.parse(this.el.dataset.params || '{}') } catch { params = {} }
    const typed = { value: this.value(), was: this._drawn, stamp: `${crypto.randomUUID?.()}:1` }
    this.pushEventTo(this.el, this.el.dataset.saveEvent, { ...params, ...typed })
  },

  // Only Cancel drops what is typed
  leave() {
    if (this.value() === this._drawn) this.close()
    else this.save()
  },

  close() {
    this.pushEventTo(this.el, this.el.dataset.closeEvent, {})
  },
})
