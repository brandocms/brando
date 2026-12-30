// Editors' notes in the entry editor (`Brando.Notes`, the NotesDrawer
// component). The server sends one `b:notes` event whenever the notes
// change; everything the editor shows for them is drawn from it here, so a
// note never re-renders a block:
//
// * a count on each block with open notes: sticky `data-note-count` and
//   `data-note-label` on the block's note button, drawn by CSS (Notes.css);
// * a count on entry field labels with open notes, the same way;
// * the amber highlight of marked text: one stylesheet keyed on the open
//   notes' ids, so the editors' DOM is never touched.
//
// Sticky attributes go through `hook.js()` (DOM.putSticky), so LiveView
// patches keep them. A block drawn later (the editor loads after the entry,
// inserts, restores) gets its count then (`brando:block-mounted`).
//
// It also opens the panel, starts a note from a block's button, a field
// label's button (fixed beside its label, offered on hover or field focus) or a
// text selection, and goes to a note's place when one is clicked.
import visitBlock, { visitField } from '../hooks/Form/visitBlock'
import { beside } from '../hooks/PushSource'
import { fieldName, fieldPath } from './fieldPath'

const COUNT = 'data-note-count'
const LABEL = 'data-note-label'
const LOCATED = 'is-note-located'
const LOCATED_MS = 2600

export default function notes(hook) {
  const root = hook.el
  let state = { panel: root.dataset.notes || null, enabled: false, blocks: {}, fields: {}, marks: [], labels: {} }
  let decoratedBlocks = new Set()
  let decoratedFields = new Set()
  let fieldsDrawn = false
  let offeredButton

  const style = document.createElement('style')
  style.dataset.notesHighlights = ''
  document.head.appendChild(style)

  const panel = () => (state.panel ? document.getElementById(state.panel) : null)
  const mainForm = () => root.querySelector('form.main-form')
  const toggleButton = () => root.querySelector('.form-tool-notes')
  const isOpen = () => !!panel()?.classList.contains('is-open')
  const narrow = () => window.matchMedia('(max-width: 768px)').matches

  // --- Panel

  function open() {
    const el = panel()
    if (!el) return
    const js = hook.js()
    js.removeAttribute(el, 'inert')
    js.addClass(el, 'is-open')
    const toggle = toggleButton()
    if (toggle) js.setAttribute(toggle, 'aria-expanded', 'true')
  }

  function close() {
    const el = panel()
    if (!el) return
    const js = hook.js()
    const returnFocus = el.contains(document.activeElement)
    js.setAttribute(el, 'inert', '')
    js.removeClass(el, 'is-open')
    const toggle = toggleButton()
    if (toggle) {
      js.setAttribute(toggle, 'aria-expanded', 'false')
      if (returnFocus) toggle.focus({ preventScroll: true })
    }
  }

  function compose(anchor) {
    if (!state.enabled || !panel()) return
    open()
    beside(hook).pushEventTo(`#${CSS.escape(state.panel)}`, 'compose', anchor)
  }

  // --- Anchors

  const blockOf = el => el?.closest?.('.block[data-block-uid]:not(.ref_block)')

  function blockLabel(block) {
    const toolbar = block.querySelector('.block-toolbar')
    const name = toolbar?.querySelector('.block-name')
    const text = (name || toolbar?.querySelector('.block-type'))?.textContent || ''
    return text.replace(/<[^>]*>/g, '').replace(/\s+/g, ' ').replace(/\s*\|\s*$/, '').trim()
  }

  function innerField(el) {
    const variable = el.closest('.variable[data-id]')
    if (variable?.dataset.id) return `var:${variable.dataset.id}`
    const ref = el.closest('.ref-block[data-block-uid]')
    if (ref?.dataset.blockUid) return `ref:${ref.dataset.blockUid}`
    return null
  }

  function labelText(wrapper) {
    const label = wrapper.querySelector(':scope > .label-wrapper label')
    return (label?.querySelector(':scope > span')?.textContent || label?.textContent || '').replace(/\s+/g, ' ').trim()
  }

  function fieldAnchor(wrapper) {
    if (!wrapper) return null
    const text = labelText(wrapper)
    const block = blockOf(wrapper)

    if (block) {
      const path = innerField(wrapper)
      if (!path) return null
      const name = blockLabel(block)
      return { block_uid: block.dataset.blockUid, field_path: path, anchor_label: [name, text].filter(Boolean).join(' · ') }
    }

    const label = wrapper.querySelector(':scope > .label-wrapper [data-field-presence]')
    const path = label && fieldPath(mainForm(), label.getAttribute('data-field-presence'))
    return path ? { field_path: path, anchor_label: text } : null
  }

  function textAnchor(el) {
    const block = blockOf(el)
    if (!block) return null
    const wrapper = el.closest('.field-wrapper')
    const name = blockLabel(block)
    const field = wrapper ? labelText(wrapper) : ''
    return {
      block_uid: block.dataset.blockUid,
      field_path: innerField(el) || undefined,
      anchor_label: [name, field].filter(Boolean).join(' · '),
    }
  }

  // --- Decorations

  function setCount(js, el, info) {
    if (info) {
      if (el.getAttribute(COUNT) !== String(info.count)) js.setAttribute(el, COUNT, String(info.count))
      if (el.getAttribute(LABEL) !== info.label) js.setAttribute(el, LABEL, info.label)
    } else if (el.hasAttribute(COUNT)) {
      js.removeAttribute(el, COUNT)
      js.removeAttribute(el, LABEL)
    }
  }

  function blockButton(uid) {
    return document.getElementById(`block-${uid}`)?.querySelector('[data-block-note]') || null
  }

  function decorateBlockUid(js, uid) {
    const button = blockButton(uid)
    if (button) setCount(js, button, state.blocks[uid])
  }

  // The label of the entry field a note is on
  function fieldLabel(path) {
    const form = mainForm()
    const entry = form?.querySelector('input[name$="[__force_change]"]')?.name.split('[')[0]
    const name = entry && fieldName(form, entry, path)
    return name ? form.querySelector(`.label-wrapper > [data-field-presence="${CSS.escape(name)}"]`)?.parentElement : null
  }

  // A row's field can have notes by its key, and older ones by its place
  const both = (one, other) => {
    if (!one) return other
    const count = one.count + other.count
    return { count, label: other.label.replace(String(other.count), String(count)) }
  }

  function applyFields() {
    const paths = Object.entries(state.fields)
    if (!paths.length && !decoratedFields.size) return
    const js = hook.js()
    const counts = new Map()
    for (const [path, info] of paths) {
      const label = fieldLabel(path)
      if (label) counts.set(label, both(counts.get(label), info))
    }
    new Set([...decoratedFields, ...counts.keys()]).forEach(label => {
      if (label.isConnected) setCount(js, label, counts.get(label))
    })
    decoratedFields = new Set(counts.keys())
  }

  function apply() {
    const js = hook.js()
    const uids = new Set([...decoratedBlocks, ...Object.keys(state.blocks)])
    uids.forEach(uid => decorateBlockUid(js, uid))
    decoratedBlocks = new Set(Object.keys(state.blocks))
    applyFields()
  }

  function highlight() {
    const selectors = state.marks.map(
      ({ uid, id }) => `#${CSS.escape(`block-${uid}`)} [data-brando-note="${Number(id)}"]`
    )
    style.textContent = selectors.length
      ? `${selectors.join(',\n')} { background: var(--brando-note); box-shadow: inset 0 -2px 0 var(--brando-note-line); border-radius: 2px; }`
      : ''
  }

  // --- Field note buttons: created on demand in a fixed, ignored label slot

  function ensureFieldButton(wrapper, slot) {
    if (slot.querySelector('.field-note-add')) return
    const button = document.createElement('button')
    button.type = 'button'
    button.className = 'field-note-add'
    const text = state.labels.add || 'Add note'
    button.setAttribute('aria-label', text)
    button.dataset.tooltip = text
    const icon = document.createElement('span')
    icon.setAttribute('data-icon', '')
    icon.className = 'lucide-message-square-plus'
    icon.setAttribute('aria-hidden', 'true')
    button.append(icon)
    button.addEventListener('pointerdown', event => event.preventDefault())
    button.addEventListener('click', event => {
      event.preventDefault()
      event.stopPropagation()
      const anchor = fieldAnchor(wrapper)
      if (anchor) compose(anchor)
    })
    slot.append(button)
  }

  function offerFieldButton(target, fromFocus = false) {
    if (!state.enabled || !target?.closest) return
    const wrapper = target.closest('.field-wrapper')
    if (!wrapper) return
    if (wrapper.closest('[data-notes-panel], .block-config-carried, .tiptap-editor-shell.expanded')) return
    const labelWrapper = wrapper.querySelector(':scope > .label-wrapper')
    const slot = labelWrapper?.querySelector(':scope > .field-note-slot')
    if (!slot || labelWrapper.classList.contains('hidden') || !fieldAnchor(wrapper)) return
    if (!fromFocus && !labelWrapper.contains(target)) return
    // Each visited label keeps its own button. Moving the pointer to another
    // field never relocates a focused button or changes the row's geometry.
    ensureFieldButton(wrapper, slot)
    if (!fromFocus) {
      const button = slot.querySelector('.field-note-add')
      if (offeredButton && offeredButton !== button) delete offeredButton.dataset.noteOffered
      offeredButton = button
      button.dataset.noteOffered = ''
    }
  }

  // --- Locating a note's place

  // Marks the field or block the note is on, and says where to go.
  function reveal(el, to = el) {
    if (narrow()) close()
    hook.js().addClass(el, LOCATED)
    setTimeout(() => el.isConnected && hook.js().removeClass(el, LOCATED), LOCATED_MS)
    return { to, align: 'center' }
  }

  const refOf = path => path?.startsWith('ref:') ? path.slice(4) : null

  // The marked text, the variable or the ref the note is on, in its block
  function revealIn(block, path, noteId) {
    const mark = noteId ? block.querySelector(`[data-brando-note="${CSS.escape(noteId)}"]`) : null
    if (path?.startsWith('var:')) {
      const variable = block.querySelector(`.variable[data-id="${CSS.escape(path.slice(4))}"]`)
      const field = variable?.closest('.field-wrapper')
      return reveal(field || block, mark || field || variable || block)
    }
    return reveal(block, mark || document.getElementById(`base-block-${refOf(path)}`) || block)
  }

  function locate({ blockUid, fieldPath: path, noteId }) {
    if (blockUid) {
      visitBlock(blockUid, block => block && revealIn(block, path, noteId), { inside: !!path, ref: refOf(path) })
    } else if (path) {
      const wrapper = fieldLabel(path)?.closest('.field-wrapper')
      if (wrapper) visitField(wrapper, () => reveal(wrapper))
    }
  }

  function flashThreads(uid) {
    const el = panel()
    if (!el) return
    const threads = el.querySelectorAll(`.note-thread[data-note-block="${CSS.escape(uid)}"]`)
    threads.forEach(thread => {
      thread.classList.remove('is-flash')
      void thread.offsetWidth
      thread.classList.add('is-flash')
    })
  }

  // --- Events

  const onToggle = () => (isOpen() ? close() : open())
  const onClose = () => close()
  const onBlockMounted = ({ detail: { uid } }) => {
    if (state.blocks[uid]) decorateBlockUid(hook.js(), uid)
  }
  const onLocate = event => locate(event.target.closest('[data-block-uid], [data-field-path]')?.dataset || {})

  const onClick = event => {
    const button = event.target.closest?.('[data-block-note]')
    if (!button || !root.contains(button)) return
    const block = blockOf(button)
    if (!block) return
    const uid = block.dataset.blockUid
    compose({ block_uid: uid, anchor_label: blockLabel(block) })
    if (state.blocks[uid]) requestAnimationFrame(() => flashThreads(uid))
  }

  const onPointerOver = event => offerFieldButton(event.target)
  const onPointerOut = event => {
    if (offeredButton && !offeredButton.closest('.field-wrapper')?.contains(event.relatedTarget)) {
      delete offeredButton.dataset.noteOffered
      offeredButton = null
    }
  }
  const onFocusIn = event => offerFieldButton(event.target, true)

  const onKeydown = event => {
    if (event.key === 'Escape' && isOpen() && panel()?.contains(event.target) && !event.defaultPrevented) close()
  }

  root.addEventListener('brando:notes:toggle', onToggle)
  root.addEventListener('brando:notes:close', onClose)
  root.addEventListener('brando:notes:locate', onLocate)
  root.addEventListener('brando:block-mounted', onBlockMounted)
  root.addEventListener('brando:rows-drawn', applyFields)
  root.addEventListener('click', onClick)
  root.addEventListener('pointerover', onPointerOver)
  root.addEventListener('pointerout', onPointerOut)
  root.addEventListener('focusin', onFocusIn)
  root.addEventListener('keydown', onKeydown)

  hook.handleEvent('b:notes', payload => {
    state = { ...state, ...payload }
    apply()
    highlight()
  })

  hook.handleEvent('b:notes:created', ({ id }) => {
    requestAnimationFrame(() => document.querySelector(`.note-thread[data-note-id="${id}"]`)?.scrollIntoView({ block: 'nearest' }))
  })

  return {
    apply,

    // A field has been drawn. A row's come together.
    decorateField() {
      if (fieldsDrawn) return
      fieldsDrawn = true
      queueMicrotask(() => {
        fieldsDrawn = false
        applyFields()
      })
    },

    // "Add note" for selected text, in block-owned rich text only: block
    // renders are where the mark is stripped before it reaches the site.
    canAddText(el) {
      return state.enabled && !!panel() && !!el.closest('.blocks-wrapper') && !!blockOf(el)
    },

    composeText(el, extra) {
      const anchor = textAnchor(el)
      if (anchor) compose({ ...anchor, ...extra })
    },

    destroy() {
      root.removeEventListener('brando:notes:toggle', onToggle)
      root.removeEventListener('brando:notes:close', onClose)
      root.removeEventListener('brando:notes:locate', onLocate)
      root.removeEventListener('brando:block-mounted', onBlockMounted)
      root.removeEventListener('brando:rows-drawn', applyFields)
      root.removeEventListener('click', onClick)
      root.removeEventListener('pointerover', onPointerOver)
      root.removeEventListener('pointerout', onPointerOut)
      root.removeEventListener('focusin', onFocusIn)
      root.removeEventListener('keydown', onKeydown)
      root.querySelectorAll('.field-note-add').forEach(button => button.remove())
      style.remove()
    },
  }
}
