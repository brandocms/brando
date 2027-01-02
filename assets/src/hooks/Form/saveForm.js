import { lineIsLost, pageIsOver } from '../../line.js'

// Saving pushes the main form's fields as an event rather than submitting
// the form.
//
// A form submit makes LiveView blur the focused input and turn every input
// read-only until the server answers (`submitForm` → `blurActiveElement`,
// `disableForm`). A save takes two round trips (the block fields are
// collected first, then `b:submit` asks for the write), and every key typed
// in that time went nowhere. The edit session already keeps what is typed
// while a save runs, so the inputs can stay as they are.
//
// What a submit did besides is done here, and one thing it did not:
// * widgets that hold a change back in their own JS (the colour picker, a
//   transformer's text fields) are asked for it (`brando:flush`);
// * the focused input's pending debounced change is flushed, so the
//   save includes the last keystrokes (`flushFocused`);
// * a shared field edited before it connected sends its update before
//   the server starts collecting blocks;
// * every input is marked submitted, so the form's errors show for fields
//   the editor never touched (LiveView's `used_input?`);
// * `brando:save` is dispatched on the form, for a widget that has to know of
//   a save (`StringList`).
//
// The push goes from an empty element beside the form (`data-save-source`),
// not from the element of the hook that calls it: a hook push locks its
// element until the reply, and a lock on the element around the block
// fields nests their own locks and drops blocks (see `draftRecovery.js`).

import ofForm from './ofForm.js'

// LiveView's private DOM keys (`DOM.putPrivate`), as its submit sets them.
// They are LiveView internals, not API: check them on every LiveView
// upgrade. `test/javascript/save_form.test.mjs` reads LiveView's own source
// and fails when they change.
export const PHX_PRIVATE = 'phxPrivate'
export const PHX_HAS_SUBMITTED = 'phx-has-submitted'

const markSubmitted = el => {
  el[PHX_PRIVATE] = { ...(el[PHX_PRIVATE] || {}), [PHX_HAS_SUBMITTED]: true }
}

// The input that holds what the focused element edits: the element itself,
// or the hidden input or textarea of the widget around it (a rich text
// editor, a code editor) that LiveView sends.
const focusedInput = () => {
  const active = document.activeElement
  if (!active || active === document.body) return null
  if (active.tagName === 'INPUT' || active.tagName === 'TEXTAREA') return active
  return active.closest?.('[phx-hook]')?.querySelector('input[phx-debounce], textarea[phx-debounce], .tiptap-text') || null
}

// LiveView sends a pending debounce on the input's blur event. It is
// dispatched without moving the focus, and marked, so the field presence
// handlers that also listen for blur (`FieldBase`) leave it alone.
export const flushInput = input => {
  if (!input) return
  const event = new Event('blur')
  event.brandoFlush = true
  input.dispatchEvent(event)
}

export const flushFocused = root => {
  const input = focusedInput()
  if (!root || root.contains(input)) flushInput(input)
}

// The form's fields as LiveView would send them, files left out (uploads
// go on their own, `auto_upload`).
export const formPayload = form =>
  new URLSearchParams(Array.from(new FormData(form)).filter(([, value]) => typeof value === 'string')).toString()

const formRoot = form => form.closest('[phx-hook="Brando.Form"], .brando-form')

export const flushChanges = root => {
  document.dispatchEvent(new CustomEvent('brando:flush', { detail: { root } }))
  flushFocused(root)
}

// Ask about edits in the whole entry, including blocks and inputs a click
// just left. A stable key coalesces repeated requests for the same action.
// Retry the whole action: the editor can type elsewhere while waiting.
function readyToCollect(form, key, retry) {
  const root = formRoot(form)
  const session = root?.brandoSession
  const epoch = root?.dataset?.textSession
  // Without a connection there is no save, and it is said that there is none
  if (lineIsLost() || pageIsOver()) {
    window.dispatchEvent(new CustomEvent('brando:line'))
    return false
  }
  // Disconnect clears the session even if the rendered epoch stays put.
  if (session === null || (epoch && !session) || form.isConnected === false) return false
  const current = () => !session ||
    (root.brandoSession === session && root.dataset.textSession === epoch && root.contains(form))
  const resume = () => { if (current()) retry() }
  if (session?.defer(key, resume)) return false
  flushChanges(root)
  return current() && !session?.defer(key, resume)
}

export function flushPendingEdits(form, collect, key = collect) {
  const attempt = () => {
    if (readyToCollect(form, key, attempt)) collect()
  }
  attempt()
}

// A save that closes the editor asks first when it would leave typing behind that
// the server could not keep (`draftRecovery.js`)
const mayClose = form => ofForm(form).mayClose?.() ?? true

// Leave LiveView's click commands, focus handling and native submit alone
// when ready. Otherwise stop the event before any of its handlers run and
// repeat it only if the original control still represents the same action.
export function guardCollection(form, event) {
  if (event.type === 'submit' && event.target !== form) return
  const button = event.type === 'click' && event.target.closest?.('[data-collect-entry]')
  if (event.type === 'click' && !button) return
  const key = button ? button.dataset.collectEntry : saveForm
  const submitter = event.submitter
  const retry = () => {
    if (button) {
      if (button.isConnected && button.dataset.collectEntry === key) button.click()
    } else if (!submitter || submitter.form === form) form.requestSubmit(submitter)
  }
  if (readyToCollect(form, key, retry) && (button || mayClose(form))) return
  event.preventDefault()
  event.stopImmediatePropagation()
}

// A form that takes its fields as an event names it (`data-save-event`,
// the entry form). Any other form the save button belongs to is submitted.
// `token`: the `b:submit` this save answers. `stay`: save and continue
// editing (⌘S), sent with the save rather than in a push of its own.
export default function saveForm(hook, form, { token, stay, mode, collect } = {}) {
  const event = form.dataset.saveEvent
  if (!event) {
    form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }))
    return
  }

  if (token === undefined && !stay && mode !== 'minor' && !mayClose(form)) return

  const push = () => {
    markSubmitted(form)
    Array.from(form.elements).forEach(markSubmitted)
    form.dispatchEvent(new CustomEvent('brando:save', { bubbles: true }))

    const value = { form: formPayload(form) }
    const { inputRevision } = ofForm(form)
    if (inputRevision !== undefined) value.input_revision = inputRevision
    if (token !== undefined) value.token = token
    if (stay) value.stay = true
    if (mode) value.mode = mode
    const source = formRoot(form)?.querySelector('[data-save-source]')
    if (source) hook.js().push(source, event, { value })
    else hook.pushEventTo(form, event, value)
  }

  // Impact review also gives the first request a token. Only a write
  // after collection must bypass typing that belongs to the next save.
  if (token === undefined || collect) return flushPendingEdits(form, push, saveForm)
  // A shortcut still waiting on this edit was pressed during collection.
  // Coalesce it now, before the write releases the server's save guard.
  const root = formRoot(form)
  root?.brandoSession?.cancelDeferred(saveForm)
  flushChanges(root)
  push()
}
