import { Dom, Events } from '@brandocms/jupiter'
import { prefersReducedMotion } from '../../motion'

const DEVICES = { desktop: { width: 1440 }, tablet: { width: 768, height: 1024 }, mobile: { width: 375, height: 812 } }
// Refs have their own controls and uid in the editor, but render as part of
// their module. A child module, on the other hand, has its own preview marker.
const BLOCK = '[phx-hook="Brando.Block"]:not(.ref_block)'
const SLOT = '[data-slot-kind="region"], [data-slot-kind="footnote"]'
const FIELDS = [
  'input:not([type="hidden"], [type="file"])', 'textarea', 'select', '[contenteditable="true"]',
  '.tiptap-activate', '.multiselect .button-edit', '.media-button.upload-trigger',
  '.media-action-menu > .media-button', '.media-field-secondary-actions > .media-button',
  '.media-field-replace > .media-button', 'button.link-preview',
].join(', ')

// Focus the requested field as soon as the patch reveals it, before the
// dialog's default focus on the next frames.
function openSlot({ owner, drawer, button, name }, signal, js) {
  if (drawer.classList.contains('visible')) return
  const target = `#${CSS.escape(owner.id)}`
  return new Promise(resolve => {
    const finish = () => {
      observer.disconnect()
      signal.removeEventListener('abort', finish)
      // Cancel in request order, before a later click can open this or
      // another slot. Pushing from the drawer locks it against the late
      // open patch until the owner has answered the cancellation.
      if (signal.aborted && drawer.isConnected && owner.isConnected) {
        js.push(drawer, 'close_block_slot', { target, value: { slot_uid: drawer.parentElement.dataset.blockSlot } })
      }
      resolve()
    }
    const observer = new MutationObserver(() => {
      if (drawer.classList.contains('visible')) finish()
    })
    signal.addEventListener('abort', finish)
    observer.observe(drawer, { attributes: true, attributeFilter: ['class'] })
    // LiveView ignores clicks on a button awaiting a reply. Leave the
    // region button free for another selection. TipTap pushes its own event.
    if (button.matches('.tiptap-footnote')) button.click()
    else js.push(drawer, 'open_block_slot', { target, value: { ref_name: name } })
  })
}

export default app => ({
  mounted() {
    this.active = false
    // Kept from mount: when the preview closes from the server, the hook's
    // element is already detached in destroyed().
    this.$form = this.el.closest('.brando-form')
    this.$livePreview = this.el.querySelector('.live-preview')
    this.$livePreview.inert = true
    this.$iframeWrapper = this.el.querySelector('.live-preview-iframe-wrapper')
    this.$iframe = this.el.querySelector('iframe')
    this.$link = this.el.querySelector('.live-preview-link')
    this.linked = !!this.$link
    this.focusedUid = null
    this.syncLink = event => {
      if (!this.$link) return
      // Only the uid and toggle go to the opaque sandbox. It verifies the
      // sending window and the admin origin (livepreview_highlight.js).
      this.$iframe.contentWindow?.postMessage({
        source: 'brando-admin', type: 'link-blocks', enabled: this.active && this.linked,
        uid: this.focusedUid, scroll: event?.type !== 'pointerleave',
      }, '*')
    }
    this.blockFocus = event => {
      if (!this.active || !this.linked) return
      // Even another field of the same block, or the entry title, wins over
      // a pending selection. Our own click() calls dispatch no pointerdown.
      this.selection?.abort()
      const block = event.target.closest(BLOCK)
      if (!block) return
      this.focusedUid = block.dataset.blockUid
      this.syncLink()
    }
    this.$divider = this.el.querySelector('.live-preview-divider')
    this.$notice = this.el.querySelector('.live-preview-notice')
    this.$notice.textContent = ''
    this.handleEvent('b:live_preview', () => { if (!this.active) this.toggle() })
    this.handleEvent('b:live_preview_notice', () => this.showNotice())
    this.windowResizeListener = () => this.windowResize()
    this.pointerDown = event => this.startResize(event)
    this.pointerMove = event => {
      if (!this.drag || event.pointerId !== this.drag.id) return
      this.setPreviewTarget(this.livePreviewTarget, this.drag.width + this.drag.x - event.clientX)
    }
    this.pointerEnd = () => this.stopResize()
    this.keyResize = event => {
      if (!this.active) return
      const widths = { ArrowLeft: this.livePreviewWidth + 24, ArrowRight: this.livePreviewWidth - 24, Home: 320, End: this.lpMaxWidth }
      if (!(event.key in widths)) return
      event.preventDefault()
      this.setPreviewTarget(this.livePreviewTarget, widths[event.key])
    }
    this.click = event => {
      if (event.target.closest('.live-preview-link')) {
        this.selection?.abort()
        this.linked = !this.linked
        this.$link.setAttribute('aria-pressed', String(this.linked))
        this.focusedUid = null
        this.syncLink()
      }
      const target = event.target.closest('[data-live-preview-target]')
      if (target) {
        const device = target.dataset.livePreviewTarget
        this.setPreviewTarget(device, device === 'mobile' ? 375 : this.livePreviewWidth, 0.35)
      }
      if (event.target.closest('.live-preview-blank') && this.active) this.toggle()
    }
    // Every sandboxed page has the same opaque origin. Only accept messages
    // from this preview's window, including when another preview is open.
    // - reload: it is sandboxed, and loaded from here the request carries the
    //   viewer's cookies, which a reload from inside would not.
    // - unavailable / connected: its socket has not connected yet, or now has.
    // - select-block: the editor clicked a marked block in this preview.
    this.message = event => {
      if (event.origin !== 'null' || !event.source || event.source !== this.$iframe.contentWindow) return
      if (event.data?.source !== 'brando-live-preview') return
      if (event.data.type === 'reload') this.$iframe.src = this.$iframe.getAttribute('src')
      else if (event.data.type === 'unavailable') this.showUnavailable()
      else if (event.data.type === 'connected') {
        if (this.unavailable) this.hideNotice()
        this.syncLink()
      } else if (event.data.type === 'select-block' && this.active && this.linked) {
        this.openBlock(event.data.uid)
      }
    }
    window.addEventListener('message', this.message)
    this.$iframe.addEventListener('load', this.syncLink)
    // The sandbox doesn't always get pointerout when the pointer leaves it.
    this.$iframe.addEventListener('pointerleave', this.syncLink)
    this.$form?.addEventListener('focusin', this.blockFocus)
    this.$form?.addEventListener('pointerdown', this.blockFocus)
    this.el.addEventListener('click', this.click)
    this.$divider.addEventListener('pointerdown', this.pointerDown)
    this.$divider.addEventListener('pointermove', this.pointerMove)
    this.$divider.addEventListener('pointerup', this.pointerEnd)
    this.$divider.addEventListener('pointercancel', this.pointerEnd)
    this.$divider.addEventListener('lostpointercapture', this.pointerEnd)
    this.$divider.addEventListener('keydown', this.keyResize)
    window.addEventListener('blur', this.pointerEnd)
  },

  editorBlock(uid) {
    if (typeof uid !== 'string' || !uid) return
    const block = document.getElementById(`block-${uid}`)
    if (!block?.matches(BLOCK) || block.dataset.blockUid !== uid || !this.$form?.contains(block)) return
    if (block.closest('[inert], .base-block.deleted, .base-block.disabled')) return
    return block
  },

  // Slots stay mounted beside the owner. A pasted marker can share the
  // footnote uid, but only the original text ref can open its drawer.
  slotControls(slot) {
    const owner = this.editorBlock(slot.parentElement.dataset.parent_uid)
    if (!owner) return
    const drawer = slot.querySelector(':scope > .block-slot-drawer')
    const name = slot.querySelector(':scope > form input[name$="[slot_name]"]')?.value
    if (!name) return
    const button = slot.dataset.slotKind === 'footnote'
      ? owner.querySelector(`[data-footnote-ref="${CSS.escape(name)}"] .tiptap-footnote[data-footnote-uid="${CSS.escape(slot.dataset.blockSlot)}"]`)
      : owner.querySelector(`.block-region-entry[phx-value-ref_name="${CSS.escape(name)}"]`)
    if (drawer && button && !button.matches(':disabled')) return { owner, drawer, button, name }
  },

  async openBlock(uid) {
    const block = this.editorBlock(uid)
    if (!block) return
    this.selection?.abort()
    this.selection = new AbortController()
    const { signal } = this.selection

    // Open just this path, from the inside out. The normal checkbox change
    // reveals the contents immediately and keeps the next validation in sync.
    this.focusedUid = uid
    const opening = []
    const slots = []
    for (let current = block; current; current = current.parentElement.closest(`${BLOCK}, ${SLOT}`)) {
      if (current.matches(SLOT)) {
        const slot = this.slotControls(current)
        if (!slot) return
        slots.unshift(slot)
        current = slot.owner
      }
      if (current.parentElement.classList.contains('collapsed')) {
        current.querySelector(':scope > form > .block-toolbar .toggler input[type="checkbox"]:checked')?.click()
      }
      if (current.parentElement.hasAttribute('data-block-motion')) {
        opening.push(...current.getAnimations().map(animation => animation.finished))
      }
    }
    // Until the outermost frame finishes growing, the document can be too
    // short to scroll to the field. A second click may supersede this one.
    if (opening.length) await Promise.allSettled(opening)
    for (const slot of slots) {
      if (signal.aborted || !block.isConnected) return
      await openSlot(slot, signal, this.js())
    }
    if (signal.aborted || this.editorBlock(uid) !== block) return
    this.selection = null
    this.focusBlock(block)
  },

  focusBlock(block) {
    const content = block.querySelector(':scope > form > .block-content')
    const field = content && Array.from(content.querySelectorAll(FIELDS)).find(el =>
      !el.matches(':disabled, [readonly], [aria-disabled="true"], .destructive') &&
      !el.closest('.block-toolbar, [inert], [data-presence-locked="true"], .field-locked') &&
      el.getClientRects().length > 0 && getComputedStyle(el).visibility === 'visible'
    )
    // A container may have no field of its own. Keep focus on its toolbar
    // instead of jumping to the first child.
    const target = field || block.querySelector(':scope > form > .block-toolbar .block-action-dropdown button')
    if (!target) return
    target.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' })
    if (target.matches('.tiptap-activate')) {
      target.closest('[data-name="TipTap"]').dispatchEvent(new Event('brando:tiptap:activate'))
    } else {
      target.focus({ preventScroll: true })
    }
  },

  // Lifts the form's max width while the preview takes the right side
  // (Form.css). Sticky, as the form element is patched by LiveView.
  markPreviewing(previewing) {
    if (this.$form) this.js()[previewing ? 'addClass' : 'removeClass'](this.$form, 'is-previewing')
  },

  toggle() {
    this.selection?.abort()
    this.active = !this.active
    this.$livePreview.inert = !this.active
    this.syncLink()
    this.pushEventTo(Dom.find('#brando-nav'), 'toggle_nav', { minimized: this.active })
    this.markPreviewing(this.active)
    if (this.active) {
      this.lpSetMaxWidth()
      window.addEventListener(Events.APPLICATION_RESIZE, this.windowResizeListener)
      this.setPreviewTarget('desktop', Math.min(600, this.lpMaxWidth), 0.35)
      this.entrance = this.$livePreview.animate([{ opacity: 0 }, { opacity: 1 }], {
        duration: prefersReducedMotion() ? 1 : 350,
      })
    } else {
      this.stopResize()
      window.removeEventListener(Events.APPLICATION_RESIZE, this.windowResizeListener)
      this.setPreviewWidth(0, 0.3)
    }
  },

  // A status line over the top of the preview (`.live-preview-notice`), with
  // its text from the server-rendered `data-message`.
  showNotice() {
    clearTimeout(this.noticeTimer)
    this.unavailable = false
    this.$notice.textContent = this.$notice.dataset.message
    this.$notice.classList.add('is-visible')
    this.noticeTimer = setTimeout(() => this.hideNotice(), 6000)
  },

  // Stays until the preview's socket connects
  showUnavailable() {
    if (this.unavailable) return
    clearTimeout(this.noticeTimer)
    this.unavailable = true
    this.$notice.textContent = this.$notice.dataset.unavailableMessage
    this.$notice.classList.add('is-visible')
  },

  hideNotice() {
    clearTimeout(this.noticeTimer)
    this.unavailable = false
    this.$notice.classList.remove('is-visible')
    this.$notice.textContent = ''
  },

  lpSetMaxWidth() {
    this.stacked = getComputedStyle(this.$divider).display === 'none'
    this.lpMaxWidth = Math.max(320, window.innerWidth - 805)
    this.$divider.setAttribute('aria-valuemax', this.lpMaxWidth)
  },

  windowResize() {
    this.lpSetMaxWidth()
    this.setPreviewTarget(this.livePreviewTarget, this.livePreviewWidth)
  },

  startResize(event) {
    if (event.button !== 0 || !this.active) return
    event.preventDefault()
    this.stopResize()
    this.drag = { id: event.pointerId, x: event.clientX, width: this.$livePreview.getBoundingClientRect().width }
    this.$divider.setPointerCapture(event.pointerId)
    this.$livePreview.classList.add('is-resizing')
    this.$divider.focus({ preventScroll: true })
  },

  stopResize() {
    if (!this.drag) return
    const { id } = this.drag
    this.drag = null
    if (this.$divider.hasPointerCapture(id)) this.$divider.releasePointerCapture(id)
    this.$livePreview.classList.remove('is-resizing')
  },

  setPreviewWidth(width, duration = 0) {
    const from = this.$livePreview.getBoundingClientRect().width
    this.widthAnimation?.cancel()
    this.$livePreview.style.width = `${width}px`
    if (duration && !prefersReducedMotion()) {
      this.widthAnimation = this.$livePreview.animate([{ width: `${from}px` }, { width: `${width}px` }], {
        duration: duration * 1000, easing: 'cubic-bezier(0.22, 1, 0.36, 1)',
      })
    }
  },

  setPreviewTarget(target, width, duration = 0) {
    const device = DEVICES[target]
    if (!device) return
    width = this.stacked ? window.innerWidth : Math.max(320, Math.min(width, this.lpMaxWidth))
    this.livePreviewTarget = target
    this.livePreviewWidth = width
    this.setPreviewWidth(width, duration)
    this.$iframe.dataset.livePreviewDevice = target
    this.$divider.setAttribute('aria-valuenow', Math.round(width))
    this.el.querySelectorAll('[data-live-preview-target]').forEach(button => {
      button.setAttribute('aria-pressed', String(button.dataset.livePreviewTarget === target))
    })
    const availableHeight = this.$livePreview.clientHeight - this.el.querySelector('.live-preview-targets').getBoundingClientRect().height
    Object.assign(this.$iframe.style, {
      transform: `scale(${width / device.width})`,
      width: `${device.width}px`,
      height: `${Math.min(device.height || Infinity, availableHeight * device.width / width)}px`,
    })
    this.$iframeWrapper.style.height = `${availableHeight}px`
  },

  destroyed() {
    this.selection?.abort()
    this.active = false
    this.markPreviewing(false)
    clearTimeout(this.noticeTimer)
    this.stopResize()
    this.entrance?.cancel()
    this.widthAnimation?.cancel()
    window.removeEventListener('message', this.message)
    this.$iframe.removeEventListener('load', this.syncLink)
    this.$iframe.removeEventListener('pointerleave', this.syncLink)
    this.$form?.removeEventListener('focusin', this.blockFocus)
    this.$form?.removeEventListener('pointerdown', this.blockFocus)
    this.el.removeEventListener('click', this.click)
    this.$divider.removeEventListener('pointerdown', this.pointerDown)
    this.$divider.removeEventListener('pointermove', this.pointerMove)
    this.$divider.removeEventListener('pointerup', this.pointerEnd)
    this.$divider.removeEventListener('pointercancel', this.pointerEnd)
    this.$divider.removeEventListener('lostpointercapture', this.pointerEnd)
    this.$divider.removeEventListener('keydown', this.keyResize)
    window.removeEventListener('blur', this.pointerEnd)
    window.removeEventListener(Events.APPLICATION_RESIZE, this.windowResizeListener)
  },
})
