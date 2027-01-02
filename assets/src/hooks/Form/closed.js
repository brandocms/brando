import { TEXTS } from '../../Presence/plainText.js'

// A form that only shows the entry (`data-closed`): another of its editor's tabs edits it,
// or they may not change it any more. What is in it can be read, selected and copied, and
// nothing goes in. The server takes nothing from it either.
const HELD = [
  'pointerdown', 'mousedown', 'click', 'dblclick', 'focus', 'focusin', 'keydown',
  'beforeinput', 'input', 'change', 'paste', 'cut', 'drop', 'dragstart',
]
// The press that puts the cursor in a text, and the focus it gets, are the browser's own
const ITS_OWN = ['pointerdown', 'mousedown', 'focus', 'focusin']
// A key that does something there: elsewhere a letter is a shortcut, and an arrow moves the page
const CONTROL = 'button, select, input:not(.text), [role]'
// Its tabs, what closes a drawer, and the way out
const GOES = '[data-form-tab], .drawer-close-button, .media-drawer-backdrop, a[data-phx-link]'

const goesOn = ({ type, key, target, ctrlKey, metaKey }) => {
  if (target.closest(GOES)) return true
  if (type !== 'keydown') return false
  if (ctrlKey || metaKey || key === 'Tab' || key === 'Escape') return true
  return (key.length > 1 || key === ' ') && key !== 'Enter' && !target.matches(CONTROL)
}

export default function keepClosed(hook) {
  const hold = event => {
    // What the page does itself goes on, and the server tells what it takes
    if (!event.isTrusted) return
    if (!event.target.closest?.('[data-closed]') || goesOn(event)) return
    event.stopPropagation()
    if (!ITS_OWN.includes(event.type) || event.target.closest('select')) event.preventDefault()
  }
  // What is composed (an accent, Chinese) can't be held: it goes in unless the text is read-only
  let readOnly = null
  const keepText = ({ type, target }) => {
    if (type === 'focusout') {
      if (target === readOnly) hook.js().removeAttribute(target, 'readonly')
    } else if (!target.readOnly && target.matches(TEXTS) && target.closest('[data-closed]')) {
      readOnly = target
      hook.js().setAttribute(target, 'readonly', '')
    }
  }
  const TEXT = ['focusin', 'focusout']
  TEXT.forEach(type => hook.el.addEventListener(type, keepText, true))
  HELD.forEach(type => hook.el.addEventListener(type, hold, true))
  return () => {
    TEXT.forEach(type => hook.el.removeEventListener(type, keepText, true))
    HELD.forEach(type => hook.el.removeEventListener(type, hold, true))
  }
}

// What is written in, or is the first to be seen, stays where it is as the form is drawn the
// last time: lines come and go above it
function stayAt(form) {
  const top = el => el.getBoundingClientRect().top
  const written = form.querySelector(':is(.tiptap, input, textarea):focus')
  const seen = written || [...form.querySelectorAll('.entry-block, .field-wrapper')].find(el => top(el) > 0)
  if (!seen) return
  const before = top(seen)
  new MutationObserver((_changes, drawn) => {
    drawn.disconnect()
    window.scrollBy({ top: top(seen) - before, behavior: 'instant' })
  }).observe(form, { attributeFilter: ['data-closed'] })
}

// The form has no process any more. What lies over the text goes, as nothing can close it. And
// once the connection is lost the page doesn't come back: it would be another page then.
export function closedForGood(form, liveSocket) {
  stayAt(form)
  document.body.click()
  document.querySelectorAll(':popover-open').forEach(menu => menu.hidePopover())
  document.querySelectorAll('.modal, .drawer').forEach(el => {
    const detail = { kind: el.matches('.modal') ? 'modal' : 'drawer', action: 'hide' }
    el.dispatchEvent(new CustomEvent('b:ui-surface', { bubbles: true, detail }))
  })
  liveSocket.getSocket().onClose(() => { if (form.isConnected) liveSocket.disconnect() })
}
