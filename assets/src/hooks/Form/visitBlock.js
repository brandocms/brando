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
// (`brando:block-mounted`, which the Block hook sends).
//
//   inside   open the block itself too, for something in it
//   drawers  false leaves a closed drawer closed, and goes to its owner
//
// There is one visit at a time. The next one ends it, whatever it was waiting
// for. So does this editor's own wheel, touch, pointer or key, and the function
// a visit returns.
import { prefersReducedMotion } from '../../motion'

const OWN_INPUT = ['wheel', 'touchmove', 'pointerdown', 'keydown', 'compositionstart']
const SLOT = '[data-block-slot]'

let current = null
// Counts the visits and this editor's own moves: what came last wins.
let moves = 0

// A key held since before the visit is no new move. Nor is the answer to the
// alert a refused save opens over the form.
OWN_INPUT.forEach(type => window.addEventListener(type, ({ repeat, target }) => {
  if (repeat || target.closest?.('dialog[open]')) return
  moves++
  current?.abort()
}, { capture: true, passive: true }))

// The text being composed (an input method, a dead key): losing the focus
// would end the composition halfway.
let composing = null
document.addEventListener('compositionstart', ({ target }) => { composing = target }, true)
document.addEventListener('compositionend', () => { composing = null }, true)

export default function visitBlock(uid, then, { inside = false, drawers = true } = {}) {
  return startVisit(async signal => {
    let block = findBlock(uid)
    if (!block) {
      then?.(null)
      await blockMounted(uid, signal)
      block = findBlock(uid)
      if (signal.aborted || !block) return
    }
    // Nothing in a block field the form hides can be shown.
    if (block.closest('.blocks-wrapper')?.hidden) {
      then?.(null)
      return
    }
    let shown = await open(block, inside, drawers, signal)
    if (signal.aborted) return
    // A patch can have drawn it anew meanwhile.
    if (shown && !shown.isConnected) shown = findBlock(uid)
    if (shown) await arrive(shown, then?.(shown), signal)
    else then?.(null)
  })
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

function startVisit(run) {
  current?.abort()
  moves++
  const visit = new AbortController()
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

// A drawer sits beside its owner, not in it.
function around(el) {
  return el.matches(SLOT)
    ? findBlock(el.parentElement.dataset.parent_uid)
    : el.parentElement.closest(`.base-block, ${SLOT}`)
}

function showTab(el) {
  const panel = el.closest('[data-form-tab-panel]')
  if (!panel || panel.getClientRects().length) return
  panel.closest('.brando-form')
    .querySelector(`[data-form-tab="${CSS.escape(panel.dataset.tabName)}"]`)
    ?.dispatchEvent(new CustomEvent('b:form-tab', { bubbles: true }))
}

async function open(block, inside, drawers, signal) {
  showTab(block)
  let shown = block
  let blocks = []
  let slots = []
  for (let el = inside ? block : around(block); el; el = around(el)) {
    if (el.matches(SLOT)) {
      const slot = slotControls(el)
      if (slot.drawer.matches('.visible')) continue
      if (drawers && slot.button) {
        slots.unshift(slot)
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
    if (signal.aborted) return null
    await openSlot(slot, signal)
  }
  return shown
}

// A marker pasted into another text can share the footnote's uid, but only the
// original one can open its drawer.
function slotControls(slot) {
  const owner = findBlock(slot.parentElement.dataset.parent_uid)?.querySelector(':scope > .block')
  const name = slot.querySelector(':scope > form input[name$="[slot_name]"]')?.value
  const button = owner && name && owner.querySelector(slot.dataset.slotKind === 'footnote'
    ? `[data-footnote-ref="${CSS.escape(name)}"] .tiptap-footnote[data-footnote-uid="${CSS.escape(slot.dataset.blockSlot)}"]`
    : `.block-region-entry[phx-value-ref_name="${CSS.escape(name)}"]`)
  return {
    uid: slot.dataset.blockSlot,
    drawer: slot.querySelector(':scope > .block-slot-drawer'),
    button: button?.matches(':disabled') ? null : button,
    owner,
    name,
  }
}

// Goes on as soon as the patch opens the drawer, before the dialog's default
// focus on the next frames.
function openSlot({ uid, drawer, button, owner, name }, signal) {
  // The drawer asks for itself (the BlockSlot hook). LiveView then keeps it
  // from patches until its owner has answered.
  const ask = (event, value) => drawer.dispatchEvent(
    new CustomEvent('brando:slot:push', { detail: { to: `#${CSS.escape(owner.id)}`, event, value } }))

  return new Promise(resolve => {
    const observer = new MutationObserver(() => {
      if (drawer.matches('.visible')) finish()
    })
    const finish = () => {
      observer.disconnect()
      signal.removeEventListener('abort', finish)
      // Cancel in request order, before the next visit can open this or
      // another drawer: the late patch then never shows.
      if (signal.aborted && drawer.isConnected && owner.isConnected) ask('close_block_slot', { slot_uid: uid })
      resolve()
    }
    signal.addEventListener('abort', finish)
    observer.observe(drawer, { attributes: true, attributeFilter: ['class'] })
    // LiveView ignores clicks on a button awaiting a reply. Leave the region's
    // button free for this editor. A marker's click pushes its own event.
    if (button.matches('.tiptap-footnote')) button.click()
    else ask('open_block_slot', { ref_name: name })
  })
}

async function arrive(block, place, signal) {
  const { to, align = 'start', instant, focus } = (await place) || {}
  if (signal.aborted) return
  const target = to?.getClientRects().length ? to : block
  const behavior = instant || prefersReducedMotion() ? 'instant' : 'smooth'
  target.scrollIntoView({ block: align, inline: 'nearest', behavior })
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
  const focused = next(focus, 'focusin', signal)
  focus.dispatchEvent(new CustomEvent('brando:tiptap:activate', { detail: { signal } }))
  await focused
}
