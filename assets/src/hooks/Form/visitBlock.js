// The one way to a place in the entry editor. The outline, the linked preview,
// a note, a followed colleague, a link from the website, an undo and a refused
// save all ask for a block by its uid. Nothing else scrolls to a block or
// waits for one to be drawn.
//
//   visitBlock(uid, then, options)
//
// opens what hides the block (its form tab, the collapsed blocks and closed
// drawers around it) for this editor alone, waits for the patches that takes,
// and calls `then(block)` with the block's `.base-block`, or with the nearest
// one around it when something it sits in cannot be opened. `then` marks what
// it wants marked, and returns where to go, or a promise of it when a reply has
// to come first:
//
//   to       what to bring into view: the block, unless given
//   align    'center', or the top of the view
//   instant  jump there
//   focus    the control that takes the focus, which otherwise stays put; a
//            rich text (`[data-name="TipTap"]`) is opened for editing
//
// `then(null)` says the page has nothing to show for the uid. For a block that
// is not there, the visit stands, and goes on once it is drawn
// (`brando:block-mounted`, which the Block and BlockSlot hooks send). One the
// page has a placeholder for, alone or with the block it is in, is asked for.
//
//   inside   open the block itself too, for something in it
//   ref      the uid of the ref in the block that holds it, to open as well
//   drawers  false leaves a closed drawer closed, and goes to its owner
//   focus    true when `then` gives a control the focus
//
// There is one visit at a time. The next one ends it, whatever it was waiting
// for. So does this editor's own wheel, touch, pointer or key, and the function
// a visit returns. While a visit has a focus to give, typing has nowhere to go
// yet: it is lost, and only Escape, Tab or a key in a text field ends the visit.
import { prefersReducedMotion } from '../../motion'

const OWN_INPUT = ['wheel', 'touchmove', 'pointerdown', 'keydown', 'compositionstart']
const SLOT = '[data-block-slot]'
const TEXT_FIELD = 'input, textarea, select, [contenteditable="true"]'

let current = null
// Counts the visits and this editor's own moves: what came last wins.
let moves = 0
// Counts the visits alone, for a dialog that hands the focus back (`Modal`).
export let visits = 0

// A drawer that opens on the way keeps the focus itself until then, off its
// first button (the BlockSlot hook).
export const hasFocusToGive = () => !!current?.givesFocus && !current.signal.aborted

const endsWait = ({ type, key, target }) =>
  type !== 'keydown' || key === 'Escape' || key === 'Tab' || !!target.closest?.(TEXT_FIELD)

// A key held since before the visit is no new move. Nor is the answer to the
// alert a refused save opens over the form.
OWN_INPUT.forEach(type => window.addEventListener(type, event => {
  if (event.repeat || event.target.closest?.('dialog[open]')) return
  if (hasFocusToGive() && !endsWait(event)) return
  moves++
  current?.abort()
}, { capture: true, passive: true }))

// The text being composed (an input method, a dead key): losing the focus
// would end the composition halfway.
let composing = null
document.addEventListener('compositionstart', ({ target }) => { composing = target }, true)
document.addEventListener('compositionend', () => { composing = null }, true)

export default function visitBlock(uid, then, { inside = false, ref, drawers = true, focus = false } = {}) {
  return startVisit(async signal => {
    let block = findBlock(uid)
    const missing = !block
    if (missing) {
      then?.(null)
      askFor(uid, signal)
      await blockMounted(uid, signal)
      block = findBlock(uid)
      if (signal.aborted || !block) return
    }
    // Nothing in a block field the form hides can be shown.
    if (block.closest('.blocks-wrapper')?.hidden) {
      then?.(null)
      return
    }
    const within = (ref && findBlock(ref)) || (inside && block) || around(block)
    let shown = await open(block, within, drawers, signal)
    if (signal.aborted) return
    // A patch can have drawn it anew meanwhile.
    if (shown && !shown.isConnected) shown = findBlock(uid)
    // To a block that was not there it is a jump: the way there is not drawn.
    if (shown) await arrive(shown, then?.(shown), signal, missing)
    else then?.(null)
  }, focus)
}

// An entry field is always there, though maybe on another form tab.
export function visitField(field, then) {
  return startVisit(async signal => {
    showTab(field)
    await arrive(field, then?.(field), signal)
  })
}

// For an action whose reply names the block to go to (an insert, an undo): it
// has its place in the order from the start. What this returns goes there,
// unless something has come since. Of two undos in a row, both answers count.
export function expectVisit() {
  current?.abort()
  let place = moves
  return uid => {
    if (place !== moves) return
    visitBlock(uid)
    place = moves
  }
}

// Resolves once the block is drawn. Its hook is called in the middle of the
// patch that draws it: what awaits this goes on when the whole patch is in.
export function blockMounted(uid, signal) {
  return next(document, 'brando:block-mounted', signal, ({ detail }) => detail.uid === uid)
}

// The placeholder that stands for the block can come after the visit has begun:
// with the blocks of a long entry, or when a colleague adds a block. It says so
// in the middle of a patch.
function askFor(uid, signal) {
  const ask = () => signal.aborted || document
    .querySelector(`[data-block-placeholder][data-blocks~="${CSS.escape(uid)}"]`)
    ?.dispatchEvent(new CustomEvent('brando:show-block', { bubbles: true, detail: { uid } }))
  document.addEventListener('brando:block-placeholder', ({ detail }) => {
    if (detail.blocks.includes(uid)) Promise.resolve().then(ask)
  }, { signal })
  ask()
}

function startVisit(run, givesFocus = false) {
  current?.abort()
  moves++
  visits++
  const visit = Object.assign(new AbortController(), { givesFocus })
  const { signal } = visit
  const end = () => visit.abort()
  current = visit
  // The form asks as it mounts, before the hooks inside it have: begin once
  // the whole patch is in.
  Promise.resolve().then(() => signal.aborted || run(signal)).finally(end)
  return end
}

// Resolves with the next such event, or when the visit ends.
function next(target, type, signal, matches = () => true) {
  return new Promise(resolve => {
    const heard = event => {
      if (!matches(event)) return
      target.removeEventListener(type, heard, true)
      resolve()
    }
    target.addEventListener(type, heard, { capture: true, signal })
    signal?.addEventListener('abort', resolve, { once: true })
  })
}

// A collection (a region, a footnote's blocks) is a block too, with a drawer
// in place of a frame.
function findBlock(uid) {
  const block = document.getElementById(`base-block-${uid}`) || document.getElementById(`slot-${uid}`)
  return block?.matches('.deleted') ? null : block
}

// A drawer sits beside its owner, not in it. An entry field's note is that
// field's.
function around(el) {
  if (!el.matches(SLOT)) return el.parentElement.closest(`.base-block, ${SLOT}`)
  const parent = el.parentElement.dataset.parent_uid
  return parent ? findBlock(parent) : fieldText(el)?.closest('.field-wrapper') ?? null
}

const slotName = slot => slot.querySelector(':scope > form input[name$="[slot_name]"]')?.value || ''

const fieldText = slot =>
  slot.closest('.brando-form')?.querySelector(`[data-footnote-field="${CSS.escape(slotName(slot))}"]`)

function showTab(el) {
  const panel = el.closest('[data-form-tab-panel]')
  if (!panel || panel.getClientRects().length) return
  panel.closest('.brando-form')
    .querySelector(`[data-form-tab="${CSS.escape(panel.dataset.tabName)}"]`)
    ?.dispatchEvent(new CustomEvent('b:form-tab', { bubbles: true }))
}

// Opens `within` and what is around it, for `block`.
async function open(block, within, drawers, signal) {
  showTab(block)
  let shown = block
  let blocks = []
  let slots = []
  for (let el = within; el; el = around(el)) {
    if (el.matches(SLOT)) {
      const { drawer, opening } = slotControls(el)
      if (drawer.matches('.visible')) continue
      if (drawers && opening) {
        slots.unshift(el)
        continue
      }
      shown = null
    } else if (!shown || (el !== block && el.matches('.disabled'))) {
      shown = el
    } else {
      blocks.push(el)
      continue
    }
    // Nothing further in can be shown.
    blocks = []
    slots = []
  }

  // The field a drawer belongs to can be on another tab than the drawer.
  if (shown && shown !== block) showTab(shown)

  // From the inside out, so that a frame grows to its full height at once.
  // Open in this editor's own view (`uiCommands.js`): looking is no edit.
  const growing = blocks.flatMap(el => {
    if (el.matches('.collapsed')) el.dispatchEvent(new CustomEvent('brando:block-open', { bubbles: true }))
    if (!el.hasAttribute('data-block-motion')) return []
    return el.querySelector(':scope > .block').getAnimations().map(animation => animation.finished)
  })
  // Until the outermost frame has grown, the page can be too short to scroll
  // to what is in it.
  if (growing.length) await Promise.allSettled(growing)
  for (const slot of slots) {
    if (await openSlot(slot, signal)) continue
    const closed = drawnNow(slot)
    return closed && around(closed)
  }
  return shown
}

// A patch can draw a collection anew while its drawer is being opened.
const drawnNow = slot => slot.isConnected ? slot : findBlock(slot.dataset.blockSlot)

// How a collection's drawer is opened and closed: what to push, and to whom.
// `opening` is null when nothing here can open it.
function slotControls(slot) {
  const { blockSlot: uid, slotKind } = slot.dataset
  const drawer = slot.querySelector(':scope > .block-slot-drawer')
  const name = slotName(slot)
  // Without a block it belongs to an entry field, and the block field around it
  // only stores it: the form opens it, and the drawer closes itself.
  const parent = slot.parentElement.dataset.parent_uid
  const owner = parent ? findBlock(parent)?.querySelector(':scope > .block') : slot.closest('.brando-form')
  const block = parent && owner && `#${CSS.escape(owner.id)}`

  let control
  let opening
  if (slotKind === 'footnote') {
    // A marker pasted into another text can share the note's uid, but only the
    // original one can open it. The text may not be drawn yet: its input has
    // the marker too.
    const text = parent ? owner?.querySelector(`[data-footnote-ref="${CSS.escape(name)}"]`) : fieldText(slot)
    if (text?.querySelector('.tiptap-text').value.includes(`data-footnote-uid="${uid}"`)) control = text
    const number = text?.querySelector(`.tiptap-footnote[data-footnote-uid="${CSS.escape(uid)}"]`)?.dataset.number
    opening = {
      to: block || text?.closest('form'),
      event: 'open_footnote',
      value: { uid, number, [parent ? 'ref_name' : 'field']: name },
    }
  } else {
    control = owner?.querySelector(`.block-region-entry[phx-value-ref_name="${CSS.escape(name)}"]`)
    opening = { to: block, event: 'open_block_slot', value: { ref_name: name } }
  }

  return {
    drawer,
    opening: control && !control.matches(':disabled') && !control.closest('[inert]') ? opening : null,
    closing: { to: block || drawer, event: 'close_block_slot', value: parent ? { slot_uid: uid } : {} },
  }
}

// Opens a collection's drawer, and says whether it shows. One drawn anew
// meanwhile is asked for again. So is an entry field's note: its block field
// opens it after the form has answered, and the second answer comes after
// that. A drawer that is still closed then has been refused.
async function openSlot(slot, signal) {
  for (let asked = 0; !signal.aborted; asked++) {
    const current = drawnNow(slot)
    if (!current) return false
    const { drawer, opening, closing } = slotControls(current)
    if (drawer.matches('.visible')) return true
    if (!opening || asked === 2) return false
    await askToOpen(drawer, opening, closing, signal)
  }
  return false
}

// Goes on as soon as the patch opens the drawer, before the dialog's default
// focus on the next frames, or when the answer is in without one.
function askToOpen(drawer, opening, closing, signal) {
  // The drawer asks for itself (the BlockSlot hook). LiveView then keeps it
  // from patches until it has been answered.
  const push = (request, answered) => drawer.dispatchEvent(
    new CustomEvent('brando:slot:push', { detail: { ...request, answered } }))

  return new Promise(resolve => {
    let finished = false
    const observer = new MutationObserver(() => {
      if (drawer.matches('.visible')) finish()
    })
    const finish = () => {
      // The answer still comes to a visit that was given up.
      if (finished) return
      finished = true
      observer.disconnect()
      signal.removeEventListener('abort', finish)
      // Cancel in request order, before the next visit can open this or
      // another drawer: the late patch then never shows.
      if (signal.aborted && drawer.isConnected) push(closing)
      resolve()
    }
    signal.addEventListener('abort', finish)
    observer.observe(drawer, { attributes: true, attributeFilter: ['class'] })
    push(opening, finish)
  })
}

// The page glides to where it is going, unless it would pass a placeholder that
// shows: its block is asked for on the way, and the answer moves the page and ends
// the glide halfway.
export const scrollBehavior = () => prefersReducedMotion() ||
  [...document.querySelectorAll('[data-block-placeholder]')].some(el => el.getClientRects().length > 0) ? 'instant' : 'smooth'

async function arrive(block, place, signal, jump = false) {
  const { to, align = 'start', instant = jump, focus } = (await place) || {}
  if (signal.aborted) return
  const target = to?.getClientRects().length ? to : block
  target.scrollIntoView({ block: align, inline: 'nearest', behavior: instant ? 'instant' : scrollBehavior() })
  if (!focus) return

  // The form is inert under an alert, and closing it hands the focus back to
  // the button that was pressed.
  const alert = document.querySelector('dialog.admin-dialog[open]')
  if (alert) await next(alert, 'close', signal)
  if (signal.aborted || composing?.isConnected) return

  if (!focus.matches('[data-name="TipTap"]')) {
    focus.focus({ preventScroll: true })
    return
  }
  // The editor has to bind to the shared text before it can take the focus.
  const activated = next(focus, 'brando:tiptap:activated', signal)
  focus.dispatchEvent(new CustomEvent('brando:tiptap:activate', { detail: { signal } }))
  await activated
}
