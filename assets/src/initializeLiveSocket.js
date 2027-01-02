import { LiveSocket } from 'phoenix_live_view'
import AdminSocket from './adminSocket'
import { keepDropped } from './hooks/SortableBlocks'
import { afterPatch, beforePatch, rowDropped, rowHeld } from './hooks/shared/heldRow'
import { holdPlace, keepPlaces, placeAdded } from './keepPlaces'
import watchLine from './line'
import pending from './Presence/pending'
import { forget } from './Presence/theirs'
import { holdsAny } from './Presence/unstored'

// Classes SortableJS owns at runtime, on elements that live inside the
// LiveView-rendered tree.
//
// A drag is client-only state: Sortable adds these after the server rendered
// the element, so they are absent from the markup LiveView diffs against. Any
// patch landing mid-drag — a debounced validate, a live-preview refresh, the
// position handshake — restores the server's `class` and takes them with it.
// The drop indicator snaps back to looking like an ordinary block while the
// drag is still running, and the drag itself keeps working, which is what makes
// it read as a rendering glitch rather than a lost class.
//
// Carrying them onto the incoming element is the documented way to hold
// client-owned classes across a patch, and it costs nothing when no drag is in
// progress: an element that does not have them stays untouched.
const SORTABLE_RUNTIME_CLASSES = [
  'is-sorting', // ghostClass — the drop indicator
  'sortable-chosen', // chosenClass — the picked-up element
  'sortable-ghost', // ghostClass default, for sortables that don't override it
  'drag-item', // dragClass
  'sortable-fallback', // fallbackClass
  'sortable-drag',
]

// Every list sends these from its own element (Sortable), before its hook has them
document.addEventListener('start', rowHeld, true)
document.addEventListener('end', rowDropped, true)

// Block inputs while another editor's changes arrive (field presence,
// #2992): see `Presence/pendingInputs.js`.
window.addEventListener('pagehide', pending.clear)
document.addEventListener('input', ({ target }) => pending.typed(target), true)
document.addEventListener('phx:push', pending.pushed, true)
document.addEventListener('focusin', ({ target }) => pending.focused(target), true)

document.addEventListener(
  'focusout',
  ({ target }) => {
    pending.unfocused(target)
    // after LiveView has flushed the field's own debounced change
    if (target?.closest?.('[data-block-uid]')) {
      const widget = target.closest('[phx-hook]') || target
      setTimeout(() => {
        if (!widget.contains(document.activeElement)) pending.left(widget)
      }, 0)
    }
  },
  true
)

// This browser tab, across reloads and reconnects: an entry's form is
// edited in one tab per user, and the tab that edits keeps doing so when it
// reconnects (`BrandoAdmin.LiveView.Form.Tabs`).
//
// The id lives in sessionStorage, which a duplicated tab (and a window a
// script opens) copies. While a page is open its tab says so (`OPEN_KEY`),
// and says it no more as it goes (`pagehide`, which a reload passes through
// too): a page that finds the flag set is a copy of a tab still open, and
// takes an id of its own. Every join counts (`brando_tab_seq`), so that the
// server knows a tab's newest process from an old one it hasn't dropped yet.
const TAB_KEY = 'brando:tab'
const OPEN_KEY = 'brando:tab-open'
const SEQ_KEY = 'brando:tab-seq'

let tab
let seq = 0
try {
  tab = sessionStorage.getItem(TAB_KEY)
  if (!tab || sessionStorage.getItem(OPEN_KEY)) {
    tab = crypto.randomUUID()
    sessionStorage.setItem(TAB_KEY, tab)
    sessionStorage.removeItem(SEQ_KEY)
  }
  seq = parseInt(sessionStorage.getItem(SEQ_KEY) || '0', 10) || 0
  sessionStorage.setItem(OPEN_KEY, '1')
  window.addEventListener('pagehide', () => sessionStorage.removeItem(OPEN_KEY))
  window.addEventListener('pageshow', ({ persisted }) => {
    if (persisted) sessionStorage.setItem(OPEN_KEY, '1')
  })
} catch {
  tab = undefined
}

const nextSeq = () => {
  seq += 1
  try {
    sessionStorage.setItem(SEQ_KEY, String(seq))
  } catch {}
  return seq
}

// Close, on a form another of the editor's tabs edits. A browser closes only
// a tab a script opened; otherwise the button's navigation goes on.
window.addEventListener('brando:close-tab', () => window.close())

// Accept the server's reply as soon as it has the entire link, even if
// the editor is still typing in the dialog. Its preview can then update too.
function sameLink(from, to) {
  const fields = from.querySelectorAll('input[name]')
  const next = to.querySelectorAll('input[name]')
  return fields.length === next.length && Array.from(fields).every((field, index) => {
    const other = next[index]
    return field.name === other.name && field.value === other.value && field.checked === other.checked
  })
}

// LiveView skips the focused input. On Globals, let an untouched one take
// the saved value too. Typing still waiting for its debounce must go with
// the base it was typed against, even if another save beats it to the server.
function patchGlobalSet(from, to) {
  const keepBase = () => {
    const base = 'global_set[base]'
    to.elements.namedItem(base).value = from.elements.namedItem(base).value
  }

  // A colour pick changes its hidden input right away, but the picker
  // holds its input event back while the editor drags.
  const colorPicker = '[phx-hook="Brando.ColorPicker"]'
  for (const picker of from.querySelectorAll(colorPicker)) {
    const input = picker.querySelector('input[type="hidden"]')
    if (input.value === (picker.dataset.color || '')) continue
    const variable = picker.closest('.variable')
    const next = to.querySelector(`#${variable.id} ${colorPicker}`)
    if (!next || (next.dataset.color || '') === input.value) continue
    next.querySelector('input[type="hidden"]').value = input.value
    next.dataset.color = picker.dataset.color || ''
    keepBase()
  }

  const active = document.activeElement
  const richText = active?.closest('[phx-hook="Brando.TipTap"]')?.querySelector('.tiptap-text')
  const input = richText || active
  if (input?.form !== from || !input.name) return

  // The link is one value. Patching its other controls would splice a
  // saved destination into local text, or even remove the URL being typed.
  const link = input.closest('.input-link')
  if (link && input.type === 'text' && input.value !== input.defaultValue) {
    const variable = link.closest('.variable')
    const incoming = to.querySelector(`#${variable.id} .input-link`)
    if (!incoming) return
    if (!sameLink(link, incoming)) {
      incoming.replaceWith(link.cloneNode(true))
      keepBase()
      return
    }
  }

  const next = to.elements.namedItem(input.name)
  if (!next) return
  if (richText) {
    if (!pending.keepsRichText(input, next)) return
  } else {
    if (!['text', 'textarea'].includes(input.type)) return
    if (input.value === input.defaultValue || input.value === next.value) {
      input.value = input.defaultValue = next.value
      return
    }
  }
  keepBase()
}

// LiveView 1.2.17 and 1.2.18 give an input that was answered before its form its loading
// state back, and nothing takes it away again: after a save it can stay read-only. It is
// mended in phoenix_live_view#4552. Delete with the release after 1.2.18: "an input that is
// answered before its form is done loading" (publish-input.spec.js) passes without it then.
const LOADING = ['data-phx-ref-loading', 'data-phx-readonly', 'data-phx-disabled', 'data-phx-disable-with-restore']
function keepAnswered(from, to) {
  if (!to.hasAttribute('data-phx-ref-loading') || from.hasAttribute('data-phx-ref-loading') || !from.hasAttribute('data-phx-ref-lock')) return
  if (to.dataset.phxReadonly === 'false') to.removeAttribute('readonly')
  if (to.dataset.phxDisabled === 'false') to.removeAttribute('disabled')
  if (to.dataset.phxDisableWithRestore) to.textContent = to.dataset.phxDisableWithRestore
  for (const name of [...to.classList]) if (/^phx-\w+-loading$/.test(name)) to.classList.remove(name)
  for (const name of LOADING) to.removeAttribute(name)
}

// A settings screen goes on to another entry in the same form, with the content
// language. LiveView leaves the focused input alone and the page keeps text that
// is on its way, but this is the first entry's (`hooks/Form/draftRecovery.js`
// holds it): every input takes what the second one has.
let switched = null
function ofAnotherEntry(from, to) {
  const { entryId } = from.dataset || {}
  if (entryId && to.dataset.entryId && entryId !== to.dataset.entryId) {
    switched = from
    queueMicrotask(() => { switched = null })
  }
  if (!switched?.contains(from) || !['INPUT', 'TEXTAREA'].includes(from.tagName)) return false
  if (from === document.activeElement && !['checkbox', 'radio', 'file'].includes(from.type)) from.value = to.value
  forget(from)
  return true
}

export default (hooks) => {
  let csrfToken = document
    .querySelector("meta[name='csrf-token']")
    ?.getAttribute('content')
  let liveSocket = new LiveSocket('/live', AdminSocket, {
    hooks: hooks,
    // A function, so every join (a reconnect, a live navigation) sends the
    // tab as it is now. brando_asks_for_blocks: a long entry's later blocks are
    // drawn when this script asks for them (`hooks/BlockField`). brando_context:
    // the site and environment of the page load, which the sticky views keep
    // (Brando.Tenant.LiveView)
    params: () => ({
      _csrf_token: csrfToken,
      brando_tab: tab,
      brando_tab_seq: nextSeq(),
      brando_asks_for_blocks: true,
      brando_context: document.querySelector('meta[name="brando_context"]')?.content,
    }),
    timeout: 70000,
    dom: {
      onPatchStart(container) {
        holdPlace()
        beforePatch(container)
      },
      onNodeAdded: placeAdded,
      onPatchEnd() {
        placeAdded()
        afterPatch()
      },
      onBeforeElUpdated(from, to) {
        keepAnswered(from, to)
        keepDropped(from, to)
        keepPlaces(from, to)
        for (const className of SORTABLE_RUNTIME_CLASSES) {
          if (from.classList.contains(className)) to.classList.add(className)
        }
        // Collapsed, but opened in this editor's own view (`uiCommands.js`)
        if (to.hasAttribute('data-visit-open')) to.classList.remove('collapsed')
        if (ofAnotherEntry(from, to)) return
        // A row that is moved keeps its input, by its id, and gives it another name
        if (from.brandoText && from.brandoText.reconcile(to) && (from.id || from.name === to.name)) {
          to.value = from.value
          if (from.tagName === 'TEXTAREA') to.textContent = from.value
          else to.setAttribute('value', from.value)
        } else if (['INPUT', 'TEXTAREA', 'SELECT'].includes(from.tagName)) {
          pending.patching(from, to)
        }
        // morphdom draws the value of one that was empty, and not its default (`Presence/drawn.js`).
        // Its text is a node, and a new one has the browser work out the style of a long list again
        if (from.tagName === 'TEXTAREA' && from !== document.activeElement && from.defaultValue !== to.defaultValue) {
          from.defaultValue = to.defaultValue
        }
        if (from.tagName === 'FORM' && from.id.startsWith('global-set-form-')) patchGlobalSet(from, to)
      },
    },
    metadata: {
      click: (e, el) => {
        return {
          shiftKey: e.shiftKey,
          metaKey: e.metaKey,
          altKey: e.altKey,
          ctrlKey: e.ctrlKey,
        }
      },
      keydown: (e, el) => {
        return {
          key: e.key,
          metaKey: e.metaKey,
          shiftKey: e.shiftKey,
          repeat: e.repeat,
        }
      },
    },
  })

  watchLine(liveSocket, () => holdsAny() || window.BrandoUploads?.pending)
  // connect if there are any LiveViews on the page
  liveSocket.connect()

  // expose liveSocket on window for web console debug logs and latency simulation:
  window.liveSocket = liveSocket
  return liveSocket
}
