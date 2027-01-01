/**
 * The admin's keyboard shortcuts at run time: one capturing `keydown` on the
 * window for the modified ones (⌘K works in a text field and over a dialog),
 * and one in the bubbling phase for the single keys and sequences (`?`,
 * `g` then `d`), so a widget that takes a letter for itself can still
 * `preventDefault()` it first. What there is lives in `./registry.js`.
 *
 * A hook that owns a shortcut binds its handler while it is mounted:
 *
 *   this.unbindFilter = bindShortcut('filter', () => input.focus())
 *
 * A handler that returns `false` did nothing, and the key goes on as typed.
 *
 * Single keys and sequences never fire while typing (inputs, textareas,
 * contenteditable, CodeMirror, TipTap) or while a dialog has the focus, and
 * not at all when the user has turned them off on the shortcut sheet: that is
 * kept in this browser, per user (`characterKeysEnabled`). Nor does what is typed
 * on when the field has gone away under it (`writesNowhere`).
 */
import {
  SHORTCUTS,
  createSequencer,
  firstUsable,
  isCharacterShortcut,
  isTextTarget,
  inDialog,
  matches,
} from './registry'
import { flushPendingEdits } from '../hooks/Form/saveForm.js'
import { besideBlocks } from '../hooks/PushSource/index.js'

const handlers = new Map()
const sequencer = createSequencer()
let installed = false

export function bindShortcut(id, handler) {
  handlers.set(id, handler)
  return () => {
    if (handlers.get(id) === handler) handlers.delete(id)
  }
}

function userId() {
  return document.querySelector('meta[name="user_id"]')?.getAttribute('content') || 'anonymous'
}

function storageKey() {
  return `brando:shortcuts:character-keys:${userId()}`
}

// The choice made on this page when the browser would not store it (private
// mode, a full store, storage turned off). Cleared once a choice is stored,
// so one made in another tab applies here again.
let pageChoice = null

export function characterKeysEnabled() {
  if (pageChoice !== null) return pageChoice
  try {
    return localStorage.getItem(storageKey()) !== 'off'
  } catch {
    return true
  }
}

export function setCharacterKeysEnabled(enabled) {
  pageChoice = enabled
  try {
    if (enabled) localStorage.removeItem(storageKey())
    else localStorage.setItem(storageKey(), 'off')
    pageChoice = null
  } catch {
    // The choice lasts for this page only.
  }
  sequencer.reset()
}

// A modal <dialog> makes the rest of the page inert, wherever the focus is.
function modalDialogOpen() {
  try {
    return !!document.querySelector('dialog:modal')
  } catch {
    return false
  }
}

// Where a "go to" shortcut leads for this user: the sidebar is their menu, so
// a screen they may not open has no link there, and no shortcut either.
export function destination(shortcut) {
  if (shortcut.menu) {
    const link = document.querySelector(`#nav [data-menu-key="${shortcut.menu}"] dd a[href]`)
    return link ? link.getAttribute('href') : null
  }
  if (shortcut.always) return shortcut.href
  return document.querySelector(`#nav a[href="${shortcut.href}"]`) ? shortcut.href : null
}

function navigate(app, href) {
  if (!href) return false
  if (app?.liveSocket?.isConnected?.()) app.liveSocket.js().navigate(href)
  else window.location.assign(href)
  return true
}

function createUrl() {
  return document.querySelector('#brando-main[data-create-url]')?.dataset.createUrl || null
}

function previewToggle() {
  return firstUsable(document.querySelectorAll('[data-toggle-preview]'))
}

// Whether the shortcut can do anything for this user on this page. The sheet
// leaves out the "go to" rows that lead nowhere.
export function available(shortcut) {
  if (shortcut.id.startsWith('go-')) return !!destination(shortcut)
  return true
}

// The block field the editor last worked in (a click, a key or the focus in
// it), which undoes its own last block moved or deleted, and redoes its own
// last move undone. Only while it shows: ⌘Z and ⌘⇧Z never change a block
// field in a hidden tab.
let lastBlockField = null

function noteBlockField(event) {
  const field = event.target?.closest?.('[data-undo]')
  if (field && field !== lastBlockField?.deref()) lastBlockField = new WeakRef(field)
}

function blockUndoTarget() {
  const field = lastBlockField?.deref()
  if (!field?.isConnected) return null
  const shows = typeof field.checkVisibility === 'function' ? field.checkVisibility() : field.offsetParent !== null
  return shows ? field : null
}

function builtIn(app, id) {
  const shortcut = SHORTCUTS.find(s => s.id === id)
  if (id.startsWith('go-')) return () => navigate(app, destination(shortcut))
  if (id === 'new-entry') return () => navigate(app, createUrl())
  if (id === 'undo' || id === 'redo') {
    return event => {
      const field = blockUndoTarget()
      if (!field || !app?.liveSocket) return false
      // With nothing to undo or redo the key is still the block editor's:
      // the browser's own would take back (or redo) typing in a field that
      // has lost the focus, out of sight. A held key's repeats are too, and
      // change nothing: each would take one more change back, past the one
      // the editor meant.
      if (field.dataset[`${id}At`] && !event?.repeat) app.liveSocket.execJS(besideBlocks(field) || field, field.dataset[id])
      return true
    }
  }
  if (id === 'preview') {
    return () => {
      const toggle = previewToggle()
      if (!toggle || !app?.liveSocket) return false
      const execute = () => app.liveSocket.execJS(toggle, toggle.dataset.togglePreview)
      // The shortcut bypasses the preview chooser's click commands.
      const form = toggle.closest('.brando-form')?.querySelector('form.main-form')
      if (!form || toggle.classList.contains('active')) execute()
      else flushPendingEdits(form, () => {
        if (toggle.isConnected && !toggle.disabled && !toggle.classList.contains('active')) execute()
      }, 'preview')
      return true
    }
  }
  return null
}

function run(app, id, event) {
  const handler = handlers.get(id) || builtIn(app, id)
  if (!handler) return false
  return handler(event) !== false
}

const chords = SHORTCUTS.filter(shortcut => shortcut.dispatch && !isCharacterShortcut(shortcut))

function target(event) {
  return (event.composedPath && event.composedPath()[0]) || event.target
}

// The field somebody writes in, for as long as it has the focus. A colleague can take
// out the row or the block it is in, and the letters that were meant for it are no
// shortcuts then, nor is a space to scroll by: they do nothing until the editor has put
// the cursor somewhere. What they press with ⌘, Ctrl or Alt is meant.
let writing = null

const gone = el => !el.getClientRects().length

function noteWriting({ type, target: el }) {
  if (type === 'focusin') writing = isTextTarget(el) ? el : null
  // A click in the field they are in, too, or beside it: that moves the focus by itself
  else if (type === 'pointerdown') writing = writing === document.activeElement ? writing : null
  // Chromium sends a focusout for a field that is being taken out, too
  else setTimeout(() => { if (el === writing && el !== document.activeElement && !gone(el)) writing = null })
}

function writesNowhere(event) {
  if (event.ctrlKey || event.metaKey || event.altKey || /^F\d+$/.test(event.key)) return false
  const leaves = event.key === 'Tab' || event.key === 'Escape'
  const el = target(event)
  if (isTextTarget(el)) writing = leaves || (event.key === 'Enter' && el.tagName === 'INPUT') ? null : el
  else if (leaves) writing = null
  return !!writing && gone(writing) && [null, document.body].includes(document.activeElement)
}

export default function installShortcuts(app) {
  if (installed) return
  installed = true

  for (const type of ['pointerdown', 'focusin', 'keydown']) document.addEventListener(type, noteBlockField, true)
  for (const type of ['pointerdown', 'focusin', 'focusout']) document.addEventListener(type, noteWriting, true)
  window.addEventListener('phx:page-loading-start', ({ detail }) => { if (detail?.kind === 'redirect') writing = null })
  window.addEventListener('keydown', event => {
    if (!writesNowhere(event)) return
    event.preventDefault()
    event.stopImmediatePropagation()
  }, true)

  window.addEventListener(
    'keydown',
    event => {
      if (event.isComposing) return
      const shortcut = chords.find(candidate => matches(candidate, event))
      if (!shortcut) return
      const el = target(event)
      if (!shortcut.inText && (isTextTarget(el) || isTextTarget(document.activeElement))) return
      if (!shortcut.inModal && (inDialog(document.activeElement) || modalDialogOpen())) return
      if (run(app, shortcut.id, event)) {
        event.preventDefault()
        event.stopPropagation()
      }
    },
    true
  )

  window.addEventListener('keydown', event => {
    if (event.defaultPrevented || event.isComposing || event.repeat) return
    // Admin screens only: not the login page or frontend edit mode
    if (!document.getElementById('brando-main')) return
    const el = target(event)
    if (
      isTextTarget(el) ||
      isTextTarget(document.activeElement) ||
      inDialog(el) ||
      inDialog(document.activeElement) ||
      modalDialogOpen() ||
      !characterKeysEnabled()
    ) {
      sequencer.reset()
      return
    }
    const result = sequencer.feed(event)
    if (result?.id && run(app, result.id, event)) event.preventDefault()
  })
}
