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
// * `brando:save` is dispatched on the form, for the recovery copy's save
//   generation (`draftRecovery.js`).
//
// The push goes from an empty element beside the form (`data-save-source`),
// not from the element of the hook that calls it: a hook push locks its
// element until the reply, and a lock on the element around the block
// fields nests their own locks and drops blocks (see `draftRecovery.js`).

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

const flushChanges = root => {
  document.dispatchEvent(new CustomEvent('brando:flush', { detail: { root } }))
  flushFocused(root)
}

// The form hook and the submit button share a text session. Ask it about
// edits in the whole entry, including blocks and inputs a click just left.
// Recheck on release: the editor can type in another field while waiting.
// A stable key coalesces repeated requests for the same action.
export function flushPendingEdits(form, collect, key = collect) {
  const root = formRoot(form)
  const session = root?.brandoSession
  const epoch = root?.dataset?.textSession
  // Disconnect clears the session even if the rendered epoch stays put.
  if (session === null || (epoch && !session)) return
  const flush = () => {
    if (session && (root.brandoSession !== session || root.dataset.textSession !== epoch || !root.contains(form))) return
    if (form.isConnected === false || session?.defer(key, flush)) return
    flushChanges(root)
    if (!session?.defer(key, flush)) collect()
  }
  flush()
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

  const push = () => {
    markSubmitted(form)
    Array.from(form.elements).forEach(markSubmitted)
    form.dispatchEvent(new CustomEvent('brando:save', { bubbles: true }))

    const value = { form: formPayload(form) }
    if (form.brandoInputRevision !== undefined) value.input_revision = form.brandoInputRevision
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
