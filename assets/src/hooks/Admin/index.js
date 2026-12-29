import tippy from 'tippy.js'
import { Dom } from '@brandocms/jupiter'
import { alertError, alertWarning, alertInfo } from '../../alerts'
import { prefersReducedMotion } from '../../motion'
import visitBlock from '../Form/visitBlock'

// For an entry field, which is always there. `Form/visitBlock.js` goes to a
// block. Smoothly scrolls the window so `node` sits `offsetY` below where it would
// (a negative offset leaves room above it). The browser's own smooth scroll,
// not Jupiter's `app.scrollTo`: Jupiter animates with a requestAnimationFrame
// loop nothing can stop, so a scroll started just before a LiveView navigation
// went on dragging the next page down. On a new entry it pulled the status
// control out of view just after it was clicked, and its menu closed again.
// A native smooth scroll ends when the navigation scrolls to the top.
function scrollToNode(node, offsetY = 0) {
  const top = node.getBoundingClientRect().top + window.scrollY + offsetY
  window.scrollTo({ top: Math.max(top, 0), behavior: prefersReducedMotion() ? 'instant' : 'smooth' })
}

// The error of a field the form does not draw is rendered hidden: it has no
// place to scroll to and no control to focus.
const shownErrors = within => Array.from(within.querySelectorAll('.field-error')).filter(error => !error.closest('[hidden]'))

// The control an error is about. A radio group carries the error for its radios
// and takes no focus itself.
const controlOf = error => {
  const invalid = error.closest('.field-wrapper')?.querySelector('[aria-invalid="true"]')
  return (invalid?.matches('[role="radiogroup"]') && invalid.querySelector('input[type="radio"]:not(:disabled)')) || invalid
}

export default app => ({
  mounted() {
    console.log('==> Brando/Admin mounted.')

    // Shortcut labels read "Ctrl+S" instead of "⌘S" off a Mac.
    const mac = /mac|iphone|ipad/i.test(navigator.userAgentData?.platform || navigator.platform || navigator.userAgent)
    document.documentElement.classList.toggle('not-mac', !mac)

    setTimeout(() => {
      window.dispatchEvent(new CustomEvent('b:navigation:refresh_active'))
    }, 1)

    // `message` is text; `html` is markup the server built and escaped
    // (BrandoAdmin.Alert), for alerts that carry a link or a list.
    this.handleEvent('b:alert', ({ title, message, html, type }) => {
      const body = typeof html === 'string' ? { html } : message
      if (type === 'error') {
        alertError(title, body)
      } else if (type === 'warning') {
        alertWarning(title, body)
      } else {
        alertInfo(title, body)
      }
    })

    // A toast for this tab only; `userChannel`'s reach every tab of the user
    this.handleEvent('b:toast', ({ level, message }) => app.toast.notification(level, message))

    // The sticky sidebar outlives this page's Admin hook.
    this.navigation = Dom.find('#navigation')
    if (this.navigation) {
      this.saveScroll = () => localStorage.setItem('stickyNavScrollTop', this.navigation.scrollTop)
      this.navigation.addEventListener('scroll', this.saveScroll)
      const scrollTop = localStorage.getItem('stickyNavScrollTop')
      if (scrollTop) this.navigation.scrollTop = scrollTop
    }

    // A standalone preview has no reference back to this page
    this.handleEvent('b:open_window', ({ url }) => {
      window.open(url, '_blank', 'noopener')
    })

    this.handleEvent('b:scroll_to_first_error', ({ block: uid }) => {
      const [firstError] = shownErrors(document)
      // The entry's own fields come first. Then the first block the save
      // refused, which can be one that is not on the page yet.
      const inBlock = firstError?.closest('.base-block')
      const block = firstError && !inBlock ? null : uid || inBlock?.dataset.blockUid
      if (block) {
        visitBlock(block, at => {
          const error = at && shownErrors(at)[0]
          return error && { to: error, focus: controlOf(error) }
        }, { inside: true, focus: true })
        return
      }
      if (!firstError) return

      // Scrolling alone leaves a keyboard or screen-reader user wherever they
      // were — usually the submit button — with no indication of which field
      // is wrong. Put the caret in the offending control instead; its
      // `aria-describedby` points back at this message, so it is read out on
      // arrival.
      const control = controlOf(firstError)

      // A negative offset stops short of the field and leaves it clear of
      // the top edge.
      scrollToNode(firstError, -50)
      if (!control) return

      // The save error arrives as a modal alert (b:alert, pushed just before
      // this). While it is open the form is inert and focus() does nothing, and
      // closing it hands focus back to the submit button — so land in the field
      // when it closes instead. Otherwise the wait lets the scroll settle
      // first.
      const alert = document.querySelector('dialog.admin-dialog[open]')
      if (alert) {
        alert.addEventListener('close', () => control.focus({ preventScroll: true }), { once: true })
      } else {
        setTimeout(() => control.focus({ preventScroll: true }), 300)
      }
    })

    this.handleEvent('b:scroll_to', ({ selector, focus }) => {
      // Cleared in destroyed(): a scroll asked for on the page we just left
      // must not move the next one.
      clearTimeout(this.scrollTimer)
      this.scrollTimer = setTimeout(() => {
        const $node = Dom.find(selector)
        if ($node) {
          scrollToNode($node, -50)
          if (focus) $node.focus({ preventScroll: true })
        }
      }, 250)
    })

    this.tippys = []
    this.initializeTippy()
  },

  disconnected() {
    app.disconnected = true
    app.reconnected = false
    console.log('==> socket disconnected')
    app.toast.connection(false, 'Mainframe connection was dropped. Attempting automatic reconnect...')
  },

  reconnected() {
    app.reconnected = true
    app.disconnected = false
    console.log('==> socket reconnected')
    app.toast.connection(true, 'Reconnected to mainframe!')
  },

  initializeTippy() {
    // tippy
    const $tippyEls = Dom.all(this.el, '[data-popover]')
    $tippyEls.forEach(el => {
      // Text: tooltips carry names and values other admins control
      const content = el.dataset.popover
      this.tippys.push(tippy(el, { content }))
    })
  },

  destroyTippys() {
    this.tippys.forEach(t => t.destroy())
  },

  destroyed() {
    console.log('(!) Brando.Admin destroyed')
    this.navigation?.removeEventListener('scroll', this.saveScroll)
    clearTimeout(this.scrollTimer)
    this.destroyTippys()
  }
})
