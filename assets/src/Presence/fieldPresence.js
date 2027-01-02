// Field presence: which field of which block another editor is in.
//
// This is where the form keeps each colleague's place: the block and the field
// in it, or the entry field. A block is marked when the word of who is in it
// arrives, and again whenever it is drawn (`brando:block-mounted`). The place
// a colleague left stays known, so that following them has somewhere to go
// (`follow.js`).
//
// Two editors can work in one block, so nothing is locked. Only the field
// another editor is in gets their colour and first name; the block's toolbar
// says "Name · Field". Decorations go through LiveView's sticky JS commands
// (`hook.js()` — setAttribute et al funnel into DOM.putSticky), so the patcher
// re-applies them after every morphdom pass. The colour, the outline and the
// labels are pure CSS keyed off the sticky attributes (inline styles and
// injected child nodes are not covered by the sticky mechanism); see
// Block.css.

// Six editor colours, `--brando-presence-0`…`5` in tokens.css, in the order of
// the `data-presence-color-index` palette in Block.css. The entry fields'
// presence avatar still takes its glow as a custom property, mixed from the
// same token so it matches the editor's avatar.
const PRESENCE_SLOTS = 6

export function getPresenceColorIndex(userId) {
  const els = document.querySelectorAll('.page-presences [data-presence-user-id]')
  const ids = Array.from(els).map(el => el.dataset.presenceUserId)
  const idx = ids.indexOf(String(userId))
  return Math.max(0, idx) % PRESENCE_SLOTS
}

export function getPresenceColor(userId, alpha = 0.6) {
  return `color-mix(in srgb, var(--brando-presence-${getPresenceColorIndex(userId)}) ${Math.round(alpha * 100)}%, transparent)`
}

// The label of the entry input that another editor's page calls `name`. A
// row has its number in the names of its inputs, which is each page's own,
// so in its place is the row's name (`EntryRows.shared_name/2`).
export function entryLabel(name) {
  const labelled = name => document.querySelector(`[data-field-presence="${CSS.escape(name)}"]`)
  const [, list, row, input] = name.match(/^(.+)\[((?:id|new)-[^\]]*)\](.*)$/) || []
  if (!row) return labelled(name)
  const number = document.querySelector(
    `[data-row-name="${CSS.escape(row)}"] > input[name^="${CSS.escape(list)}["][name$="[_persistent_id]"]`
  )
  return number && labelled(`${list}[${number.value}]${input}`)
}

function blockEl(uid) {
  return document.querySelector(`[data-block-uid="${CSS.escape(uid)}"] > .block`)
}

// The block's own toolbar comes before its children's in document order.
function toolbarEl(uid) {
  return blockEl(uid)?.querySelector('.block-toolbar')
}

// Where a toolbar shows who is in the block, beside its actions.
function presenceEl(toolbar) {
  return toolbar?.querySelector(':scope > .block-presence')
}

const oneLine = text => (text || '').replace(/\s+/g, ' ').trim()

const FIELD_ATTRS = ['data-field-presence-user', 'data-presence-name', 'data-presence-color-index']
const BLOCK_ATTRS = ['data-block-presence-user', 'data-presence-color-index']
const TOOLBAR_ATTRS = ['data-presence-label', 'data-presence-tag', 'data-presence-color-index', 'data-toolbar-presence-user', 'title']

function clear(js, el, attrs, classes = []) {
  if (classes.length) js.removeClass(el, classes)
  attrs.forEach(attr => js.removeAttribute(el, attr))
}

// What this page calls a field: a form field by its wrapper, or a ref by its block element.
function labelOf(el) {
  const label = el.classList.contains('ref_block')
    ? el.querySelector(':scope > .block-toolbar .block-name')?.textContent?.trim() || el.dataset.blockType
    : el.querySelector('.control-label > span')?.textContent?.trim()
  return label || null
}

// The field an event happened in, inside a block: a form field (its wrapper
// id) or a ref (its block element id), with a label to show others.
export function fieldOf(blockEl, target) {
  const wrapper = target && target.closest && target.closest('.field-wrapper')
  if (wrapper && blockEl.contains(wrapper) && wrapper.id) return { field: wrapper.id, label: labelOf(wrapper) }

  const ref = target && target.closest && target.closest('.ref_block')
  if (ref && blockEl.contains(ref) && ref.id) return { field: ref.id, label: labelOf(ref) }

  return { field: null, label: null }
}

function mark(js, { uid, userId, field, label, name }) {
  // one place per user — clear their previous field and block first
  clearMarks(js, userId)

  const colorIndex = String(getPresenceColorIndex(userId))
  const firstName = (name || '').trim().split(/\s+/)[0] || ''

  const block = blockEl(uid)
  if (block) {
    js.setAttribute(block, 'data-block-presence-user', String(userId))
    js.setAttribute(block, 'data-presence-color-index', colorIndex)
  }

  const fieldEl = field && document.getElementById(field)
  const toolbar = toolbarEl(uid)
  if (toolbar && firstName) {
    js.setAttribute(toolbar, 'data-toolbar-presence-user', String(userId))
    js.setAttribute(toolbar, 'data-presence-color-index', colorIndex)
    // The label truncates beside the actions; its title has it whole.
    // In this editor's own language, where the page has the field.
    const shown = (fieldEl && labelOf(fieldEl)) || label
    const text = shown ? `${firstName} · ${oneLine(shown)}` : firstName
    const presence = presenceEl(toolbar)
    if (presence) {
      js.setAttribute(presence, 'data-presence-label', text)
      js.setAttribute(presence, 'title', text)
      js.setAttribute(presence, 'data-toolbar-presence-user', String(userId))
    }
  }

  if (fieldEl && block && block.contains(fieldEl)) {
    js.setAttribute(fieldEl, 'data-field-presence-user', String(userId))
    js.setAttribute(fieldEl, 'data-presence-name', firstName)
    js.setAttribute(fieldEl, 'data-presence-color-index', colorIndex)

    // A ref shows the name in its own toolbar: the ref clips anything drawn
    // over its edge.
    const refToolbar = fieldEl.classList.contains('ref_block') && fieldEl.querySelector('.block-toolbar')
    if (refToolbar && firstName) {
      js.setAttribute(refToolbar, 'data-toolbar-presence-user', String(userId))
      js.setAttribute(refToolbar, 'data-presence-color-index', colorIndex)
      const presence = presenceEl(refToolbar)
      if (presence) {
        js.setAttribute(presence, 'data-presence-tag', firstName)
        js.setAttribute(presence, 'title', name || firstName)
        js.setAttribute(presence, 'data-toolbar-presence-user', String(userId))
      }
    }
  }
}

function clearMarks(js, userId) {
  const id = String(userId)
  document
    .querySelectorAll(`[data-block-presence-user="${CSS.escape(id)}"]`)
    .forEach(el => clear(js, el, BLOCK_ATTRS))
  document
    .querySelectorAll(`[data-toolbar-presence-user="${CSS.escape(id)}"]`)
    .forEach(el => clear(js, el, TOOLBAR_ATTRS))
  document
    .querySelectorAll(`[data-field-presence-user="${CSS.escape(id)}"]`)
    .forEach(el => clear(js, el, FIELD_ATTRS))
}

export default function fieldPresence(hook) {
  // userId -> { uid, userId, field, label, name, here }, or { el } for an entry field
  const places = new Map()

  const onBlockMounted = ({ target, detail }) => {
    places.forEach(place => {
      const drawn = place.uid === detail.uid || target.contains(document.getElementById(place.field))
      if (place.here && drawn) mark(hook.js(), place)
    })
  }
  hook.el.addEventListener('brando:block-mounted', onBlockMounted)

  return {
    place: userId => places.get(String(userId)),

    inBlock({ uid, user_id: userId, field, label, name }) {
      const place = { uid, userId, field, label, name, here: true }
      places.set(String(userId), place)
      mark(hook.js(), place)
    },

    leftBlock(uid, userId) {
      const place = places.get(String(userId))
      if (place?.uid === uid) place.here = false
      if (blockEl(uid)?.getAttribute('data-block-presence-user') === String(userId)) clearMarks(hook.js(), userId)
    },

    inField(userId, el) {
      if (el) places.set(String(userId), { el })
    },

    gone(userId) {
      places.delete(String(userId))
      clearMarks(hook.js(), userId)
    },

    // No word comes of who leaves while the connection is lost. Who is still
    // here says where they are again when this form is back.
    disconnected() {
      places.forEach((place, userId) => {
        place.here = false
        clearMarks(hook.js(), userId)
      })
    },

    destroy: () => hook.el.removeEventListener('brando:block-mounted', onBlockMounted),
  }
}
