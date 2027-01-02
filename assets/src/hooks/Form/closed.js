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

const goesOn = ({ type, key, target, ctrlKey, metaKey }) => {
  if (type !== 'keydown') return false
  if (ctrlKey || metaKey || key === 'Tab' || key === 'Escape') return true
  return (key.length > 1 || key === ' ') && key !== 'Enter' && !target.matches(CONTROL)
}

export default function keepClosed(root) {
  const hold = event => {
    // What the page does itself goes on, and the server tells what it takes
    if (!event.isTrusted) return
    if (!event.target.closest?.('[data-closed]') || goesOn(event)) return
    event.stopPropagation()
    if (!ITS_OWN.includes(event.type) || event.target.closest('select')) event.preventDefault()
  }
  HELD.forEach(type => root.addEventListener(type, hold, true))
  return () => HELD.forEach(type => root.removeEventListener(type, hold, true))
}
