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
// What opens a drawer that is drawn with the form, and is only shown and hidden in the page
const DRAWERS = '.form-tool-meta, .form-tool-schedule'
// Its tabs and drawers, and the way out
const GOES = `[data-form-tab], ${DRAWERS}, .drawer-close-button, .media-drawer-backdrop, a[data-phx-link]`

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

// The form has no process any more. What lies over the text goes, as nothing can close it, but
// for the drawers that go without one. And LiveView doesn't take the page away by itself: what
// came in its place would be "Access denied".
export function closedForGood(form, liveSocket) {
  document.body.click()
  document.querySelectorAll(':popover-open').forEach(menu => menu.hidePopover())
  const kept = [...form.querySelectorAll(DRAWERS)].map(button => button.getAttribute('aria-controls'))
  document.querySelectorAll('.modal, .drawer').forEach(el => {
    if (kept.includes(el.id)) return
    const detail = { kind: el.matches('.modal') ? 'modal' : 'drawer', action: 'hide' }
    el.dispatchEvent(new CustomEvent('b:ui-surface', { bubbles: true, detail }))
  })
  // When the connection is lost it doesn't join again, and can't go back in the history then
  liveSocket.getSocket().onClose(() => { if (form.isConnected) liveSocket.disconnect() })
  window.addEventListener('popstate', () => {
    if (form.isConnected && !liveSocket.isConnected()) window.location.reload()
  })
  // A push that came as the process ended has no answer, and LiveView loads the page anew for it
  const reload = liveSocket.reloadWithJitter
  liveSocket.reloadWithJitter = (view, log) => {
    if (!view.el.contains(form)) reload.call(liveSocket, view, log)
  }
}
