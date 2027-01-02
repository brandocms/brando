// Block inputs while another editor's changes arrive (field presence, #2992),
// and an entry form's rich text field while its typing is on its way.
//
// LiveView leaves the focused input's value alone when it patches; a rich
// text editor's hidden input is not focused (its editor is), so it is kept
// here while the editor is in use and the server hasn't answered what was typed:
// a patch must not put back what it rendered before the keystroke. Nor does what a
// colleague has written go in the place of it while its editor is there (`theirs.js`).
//
// A value the server sends that this editor never typed is another
// editor's: it is noted, and when this editor leaves the field without
// typing again, the input takes it (last arrival wins). The server's answer
// to one of this editor's own earlier keystrokes is not noted, nor is what the
// server had there before, drawn again by an answer to something typed
// elsewhere in the block. A value equal to the input's clears the note: the
// server holds what is shown.
//
// A page that is back from a lost connection is drawn with what was saved, whatever
// is in it. What was typed stays until the server has answered about it
// (`unstored.js`), in every control.
//
// A block that mounts again (moved to another row, by this editor or
// another) is a new element: what was typed into the old one may still be
// waiting on the input's debounce, which LiveView drops with the element.
// While the page holds it, it is carried to the same input in the block that
// takes its place, by the row it is in (never one of the blocks inside it, whose
// inputs have the same names), and sent from there; the focus goes with it. It is not
// put back over a value the server took from elsewhere since: one noted
// while this editor was in the field (the move leaves the field, which
// takes it), or one the new block renders that is neither what the server
// last had nor one this editor typed.
//
// It runs in Node too (`test/javascript/pending_inputs.test.mjs`).

import { draw, drawnIn, write } from './drawn.js'
import { drawing, lost as lostTheirs, mark, noted, typedSince } from './theirs.js'

// An element taken out of the page lost the focus in the same patch
const REMOVAL_BLUR_MS = 100
// A block that is moved is drawn anew at once. One that comes back later, by Undo or a
// colleague, doesn't take the focus from where its editor is by then
const MOVE_MS = 500
const TYPED_VALUES = 50

export const blockInput = el =>
  (el?.tagName === 'INPUT' || el?.tagName === 'TEXTAREA') && !!el.closest('[data-block-uid]')

// An input the editor types into, which a carried value can be put back in:
// a rich text field's hidden input too, whose editor shows what it holds.
const textInput = el =>
  !!el.name && (el.type === 'hidden' ? !!el.classList?.contains('tiptap-text') : !['checkbox', 'radio', 'file'].includes(el.type))

// The input types a caret can be set in (others throw)
const SELECTABLE = ['text', 'textarea', 'search', 'url', 'tel', 'password']

const ownInputs = blockEl =>
  Array.from(blockEl.querySelectorAll?.('input, textarea') || []).filter(input => input.closest('[phx-hook="Brando.Block"]') === blockEl)

// The rich text editor this hidden input belongs to has the focus.
const editorInUse = (input, active) =>
  input.classList.contains('tiptap-text') && !!input.closest('[phx-hook="Brando.TipTap"]')?.contains(active)

// A rich text field of an entry form (not a block's): an entry field, a
// subform row, a var, a caption.
const entryRichText = el =>
  el?.tagName === 'INPUT' &&
  !!el.classList?.contains('tiptap-text') &&
  el.closest('[phx-hook="Brando.TipTap"]')?.dataset?.tiptapType === 'rich_text' &&
  !el.closest('[data-block-uid]')

// The patch goes on, but with what the control has. What the server has stays the default
// of a text. Of one with the focus, LiveView takes the attributes and no more.
const keep = (from, to) => {
  if (from.options) {
    const chosen = Array.from(from.selectedOptions, option => option.value)
    // A choice that isn't there any more can't be shown
    if (chosen.length && !Array.from(to.options).some(({ value }) => chosen.includes(value))) return
    for (const option of to.options) option.toggleAttribute('selected', chosen.includes(option.value))
  } else if (from.type === 'checkbox' || from.type === 'radio') {
    to.checked = from.checked
    to.toggleAttribute('checked', from.checked)
  } else {
    to.value = from.value
    if (from.type === 'hidden') to.setAttribute('value', from.value)
  }
}

export default function pendingInputs({
  now = () => Date.now(), activeElement = () => document.activeElement, onPage = id => document.getElementById(id),
  unheard = () => false, holds = () => true, where = () => null, samePlace = () => false,
} = {}) {
  const lastInput = new WeakMap()
  const typedValues = new WeakMap()
  // What was typed in and the server hasn't answered, with the push that it waits for
  const unanswered = new WeakMap()
  let serverValue = new WeakMap()
  // What the server last rendered into a block's input, and what the page noted it to have
  // there by then (`drawn.js`)
  const rendered = new WeakMap()
  // What the server had in `input` last. It says of what was typed that it has it, and
  // doesn't render that: the page's note is the later one when it is another by now.
  const had = input => {
    const { value, noted } = rendered.get(input) ?? {}
    const note = drawnIn(input)
    return rendered.has(input) && (note === undefined || note === noted) ? value : note
  }
  const renders = (input, value) => rendered.set(input, { value, noted: drawnIn(input) })
  // block uid → { at, inputs: [{ name, place, held, value, server, typed, focus }] }, from a block
  // that went
  const carried = new Map()
  // When the connection was last lost
  let lostAt = -Infinity
  const clear = () => {
    carried.clear()
    focusedEl = null
    blurred = null
  }
  // The page is left for another in the same window. A working copy has the blocks of its
  // entry, and nothing that was typed in those is for it, whenever their hooks are
  // destroyed.
  const mountedIn = new WeakMap()
  let page = {}
  const turned = () => {
    clear()
    page = {}
  }
  // The element with the focus, as focus events last said, and the one
  // that last lost it: a browser takes the focus from an element as it
  // takes the element out of the page, or does not, and sends no focusout.
  // Remember their identity during a move without keeping a departed page alive.
  let focusedEl = null
  let blurred = null

  // This editor typed into `input`.
  const typed = input => {
    if (!blockInput(input) && !entryRichText(input)) return
    const values = (lastInput.get(input) > lostAt && typedValues.get(input)) || []
    unanswered.set(input, null)
    lastInput.set(input, now())
    serverValue.delete(input)
    values.push(input.value)
    if (values.length > TYPED_VALUES) values.shift()
    typedValues.set(input, values)
  }

  // The server has answered what was typed in `input`, or never will
  const answered = input => {
    if (!unanswered.delete(input) || !entryRichText(input)) return
    lastInput.delete(input)
    typedValues.delete(input)
  }

  // Nothing typed before this is on its way, so no echo of it will come. What was noted of
  // the server is drawn again.
  const lost = () => {
    lostAt = now()
    serverValue = new WeakMap()
    lostTheirs()
  }

  // `reply` resolves when the server has answered a push that carries `input`. Only that
  // of the latest one does: a patch can show identical HTML before we send it, and typing
  // again invalidates even an identical push.
  const sent = (input, reply) => {
    if (!unanswered.has(input)) return
    unanswered.set(input, reply)
    reply.then(() => unanswered.get(input) === reply && answered(input))
  }

  // LiveView pushes an input's change after its debounce
  const pushed = ({ target, detail: { eventType, loadingComplete } }) => {
    if (eventType === 'change') sent(target, loadingComplete)
  }

  // Its editor has typed in it and hasn't had the answer, or the server has another text
  const writes = input => unanswered.has(input) || typedSince(input) && noted(input)

  // A Globals form needs to keep the starting value with the typing
  // this check protects, before LiveView patches any of its inputs.
  const keepsRichText = (from, to, active = activeElement()) => {
    if (from.value === to.value || !editorInUse(from, active)) return false
    return writes(from) || !!typedValues.get(from)?.includes(to.value)
  }

  // A patch can update the form's hidden fingerprint while the control
  // keeps its old value. Carry just the public fingerprint of that value
  // with the control until a patch replaces it or the editor types.
  const retain = (from, to) => {
    const digest = from.dataset?.entryRetained || from.dataset?.entryObserved
    if (!digest || !from.form || from.name !== to.name) return
    to.dataset.entryRetained = digest
    if (!from.form.brandoRetained) {
      from.form.brandoRetained = new Set()
      from.form.addEventListener('formdata', serialize)
    }
    from.form.brandoRetained.add(from.name)
  }

  // FormData is shared by LiveView validations and both save requests.
  const serialize = ({ target, formData }) => {
    for (const name of target.brandoRetained) {
      const digest = target.elements.namedItem(name)?.dataset?.entryRetained
      if (!digest) target.brandoRetained.delete(name)
      else if (formData.has(name)) formData.set(name.replace(/^[^[]+/, '__entry_observed'), digest)
    }
  }

  // LiveView is about to patch `from` with `to` (morphdom's onBeforeElUpdated).
  const patching = (from, to) => {
    const active = activeElement()

    // A page that is back is drawn with what was saved, before the server has heard
    // what was typed here. Its answer says what the input has then. While a form or an
    // input waits for an answer, `from` is a copy that LiveView keeps what it draws in.
    const shown = from.isConnected === false ? onPage(from.id) ?? from : from
    if (unheard(shown, to)) {
      if (!('ownText' in to.dataset)) renders(shown, to.value)
      retain(shown, to)
      keep(shown, to)
      // It is its editor's (`theirs.js`), also what they type before the page has the copy
      mark(to)
      return
    }
    if (from.tagName !== 'SELECT') drawing(from, to)

    // While its editor is in use, a value the server rendered before the
    // last keystrokes (one this editor typed since the server last agreed,
    // or any before it has answered them) would replace text still waiting
    // on the input's debounce, which would then send the older value. Other
    // values are the server's (a handed-over edit), and are taken.
    if (entryRichText(from)) {
      if (keepsRichText(from, to, active)) {
        retain(from, to)
        keep(from, to)
      }
      return
    }

    if (from === active && from.value !== to.value) retain(from, to)
    if (!blockInput(from)) return
    const before = had(from)
    renders(from, to.value)
    const focused = from === active
    const richText = !focused && editorInUse(from, active)
    // Out of use it shows what is drawn, also before `left` has had its turn
    if ((!focused && !richText) || from.value === to.value) {
      serverValue.delete(from)
      return
    }

    const own = lastInput.get(from) > lostAt && !!typedValues.get(from)?.includes(to.value)
    if (!own && to.value !== before) serverValue.set(from, { value: to.value, at: now() })

    if (richText && (own || writes(from))) keep(from, to)
  }

  // The editor left `widget` (an input, or the hook element around one):
  // its inputs take another editor's value noted while it was there.
  const left = widget => {
    const inputs = blockInput(widget) ? [widget] : Array.from(widget.querySelectorAll?.('input, textarea') || [])
    inputs.forEach(input => {
      if (input === activeElement()) return
      typedValues.delete(input)
      const noted = serverValue.get(input)
      if (!noted) return
      serverValue.delete(input)
      if ((lastInput.get(input) || 0) > noted.at || input.value === noted.value) return
      draw(input, noted.value)
      input.closest('[phx-hook="Brando.TipTap"]')?.dispatchEvent(new CustomEvent('brando:tiptap:sync'))
    })
  }

  const hadFocus = input => input === focusedEl?.deref() || (input === blurred?.el.deref() && now() - blurred.at < REMOVAL_BLUR_MS)

  // The element of block `uid` went (its hook was destroyed): what the page
  // holds of its inputs is kept for the block that takes its place, with what
  // the server had in them and what this editor typed. So is which one had the focus.
  const went = (blockEl, uid) => {
    if (!uid || (mountedIn.get(blockEl) ?? page) !== page) return
    const inputs = ownInputs(blockEl)
      .map(input => ({ input, held: lastInput.has(input) && holds(input), focus: hadFocus(input) }))
      .filter(({ input, held, focus }) => textInput(input) && (held || focus))
      .map(({ input, held, focus }) => ({
        name: input.name,
        place: where(input),
        held,
        value: serverValue.get(input)?.value ?? input.value,
        server: had(input),
        typed: typedValues.get(input) || [],
        focus,
      }))
    if (inputs.length) carried.set(uid, { at: now(), inputs })
  }

  // Block `uid` mounted: what its last element held is put back where the
  // render shows what the server had before it, and sent (an `input` event,
  // as typing sends it), unless the server has it by now. An input is the one in
  // the same row: the rows can have changed places.
  const came = (blockEl, uid) => {
    mountedIn.set(blockEl, page)
    const carry = uid && carried.get(uid)
    if (!carry) return
    carried.delete(uid)

    const inputs = ownInputs(blockEl)
    carry.inputs.forEach(({ name, place, held, value, server, typed, focus }) => {
      const [input, another] = inputs.filter(el => place ? samePlace(place, where(el)) : el.name === name)
      // Of two nobody knows which it was: the page sends it by itself (`unstored.js`)
      if (!input || another) return
      const older = unheard(input) || server === undefined || input.value === server || typed.includes(input.value)
      if (held && input.value !== value && older && holds(input)) {
        write(input, value)
        input.dispatchEvent(new Event('input', { bubbles: true }))
        input.closest('[phx-hook="Brando.TipTap"]')?.dispatchEvent(new CustomEvent('brando:tiptap:sync'))
      }
      if (focus && now() - carry.at < MOVE_MS && !activeInDocument()) {
        input.focus()
        if (SELECTABLE.includes(input.type)) input.setSelectionRange(input.value.length, input.value.length)
      }
    })
  }

  // Something on the page has the focus
  const activeInDocument = () => {
    const active = activeElement()
    return !!active && active.tagName !== 'BODY'
  }

  const focused = el => {
    focusedEl = new WeakRef(el)
  }

  const unfocused = el => {
    focusedEl = null
    blurred = { el: new WeakRef(el), at: now() }
  }

  return { typed, pushed, sent, answered, lost, patching, keepsRichText, left, went, came, turned, focused, unfocused, clear }
}
