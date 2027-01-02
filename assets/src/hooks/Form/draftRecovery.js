import { draw } from '../../Presence/drawn.js'
import pendingInputs from '../../Presence/pending.js'
import { TEXTS } from '../../Presence/plainText.js'
import { giveBack, inUse, leave, note, own, typedSince } from '../../Presence/theirs.js'
import { forget, moved, unstoredOn } from '../../Presence/unstored.js'
import { flushChanges } from './saveForm.js'

// The download already contains the full, formatted JSON. Mirror its UTF-8
// bytes as text whenever the link changes, including while the inspector is open.
function showDraftPayload() {
  const payload = this.el.closest('.draft-selected-content').querySelector('.draft-raw-content pre')
  const binary = atob(this.el.getAttribute('href').split(',')[1])
  const bytes = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i)
  payload.textContent = new TextDecoder().decode(bytes)
}

export const DraftPayload = { mounted: showDraftPayload, updated: showDraftPayload }

const isRich = input => input.classList?.contains('tiptap-text')
// One that is typed together is its editors' (`brandoText`)
const isText = input => (isRich(input) || input.matches?.(`${TEXTS}, input[type=number]`)) && !input.brandoText

// What a colleague has in an input, which its editor can still be in. A date, a colour and
// code are drawn by their widgets too (`brando:heard`).
const showIn = (input, value) => {
  if (input.brandoText) return
  if (isRich(input)) {
    pendingInputs.answered(input)
    draw(input, value)
    input.closest('[phx-hook="Brando.TipTap"]')?.dispatchEvent(new CustomEvent('brando:tiptap:sync'))
    return
  }
  const { selectionStart, selectionEnd, selectionDirection } = input
  delete input.dataset.entryRetained
  draw(input, value)
  if (selectionStart != null) input.setSelectionRange(selectionStart, selectionEnd, selectionDirection)
  input.dispatchEvent(new Event('autosize:update'))
}

// The first wait before what the server could not keep is sent again, and the
// longest: each is twice the one before
const RETRY_MS = 30000
const MAX_RETRY_MS = 10 * 60000

// The server stores what is typed, about a second after it has it. Until it
// says so the page holds it (`Presence/unstored.js`): the server answers each
// push by its number once what it changed is stored. When the page is back
// after a lost connection, or another of the editor's tabs takes over, what is
// still held is sent once more.
export default function draftRecovery(hook) {
  // An address names one document: the entry, or with `copy` a working copy of one of
  // its revisions
  const documentAt = href => {
    const { pathname, searchParams } = new URL(href, window.location.href)
    return [pathname, searchParams.get('copy')].filter(Boolean).join('?')
  }
  const address = (href = window.location.href) => `${documentAt(href)}#${hook.el.id}`
  let page = address()
  const buffer = unstoredOn(page, () => hook.$form)
  // A new entry that is saved is the same one, with an ID. A settings screen goes
  // on to another entry in the same form, with the content language: what is held
  // is the first one's. A new entry after that has nothing of it.
  const follow = () => {
    const { entryId } = hook.el.dataset
    if (buffer.entry && !entryId) buffer.clear()
    else if (buffer.entry && buffer.entry !== entryId) buffer.leave(buffer.entry)
    buffer.entry = entryId
  }
  follow()
  // The push that is being put together, and the form it is of
  let push = null
  // From a lost connection until everything held is sent again, and once the
  // page is left: nothing goes by itself
  let away = false
  // What a page that is back has sent, by its number, until the server has stored it. The
  // page is drawn with what was saved first, and with what the session has by then.
  let back = 0
  // Where the server leads the page: to the entry this new one was saved as, or the
  // one this working copy is over in, or to a working copy its editor opens
  let leadsTo = null
  // The server has asked for all that is held, and has not answered yet
  let asked = false
  const enabled = () => hook.el.dataset.draftEnabled === 'true'
  const ours = ({ id }) => id === hook.el.dataset.draftFormId
  // Only typing that isn't stored warrants a warning. Sticky state survives
  // unrelated patches.
  let shown = null
  const showPending = () => {
    if (shown === buffer.waiting) return
    shown = buffer.waiting
    hook.js()[shown ? 'addClass' : 'removeClass'](hook.el, 'draft-pending')
  }
  // The database can be back though the connection never went. The server's alert
  // about it (`b:alert`) closes when all of it has gone through.
  let told = buffer.refused
  let retry = null
  let wait = RETRY_MS
  const tryAgain = () => {
    if (buffer.refused) {
      told = true
      retry ??= setTimeout(() => {
        retry = null
        wait = Math.min(wait * 2, MAX_RETRY_MS)
        if (!away) send(buffer.refusedAgain())
      }, wait)
      return
    }
    clearTimeout(retry)
    retry = null
    wait = RETRY_MS
    if (told) window.dispatchEvent(new CustomEvent('brando:alert-over', { detail: { id: 'unstored' } }))
    told = false
  }

  const isOurs = form => form === hook.$form || form?.getAttribute?.('phx-change') === 'validate_block'

  // LiveView, a save and a rich text's commit all read the form through
  // FormData. A block's form says which input of the page it was too.
  const onFormData = ({ target, formData }) => {
    if (!isOurs(target)) return
    push = { number: buffer.number(), form: target }
    formData.set('__entry_push', String(push.number))
    // Which draft the page has is for the form it is back with, which LiveView
    // makes from a copy
    formData.delete('__entry_draft')
    if (target !== hook.$form && hook.stamp) formData.set('__entry_operation', hook.stamp())
  }
  // `phx:push` follows in the same task, for the input that changed and then
  // for its form
  const onPush = ({ target, detail }) => {
    if (!push || detail.eventType !== 'change' || target.form !== push.form) return
    const typed = says(target)
    // Beside the form, where it takes up half of what it does in there
    if (typed && detail.payload) detail.payload.meta.__entry_typed = typed
    buffer.sent(push.number, { input: target })
    push = null
  }

  // What was typed in a text, for the server to see whether a colleague has another there
  // that its editor hasn't seen. A text that is typed together has both, and what is chosen
  // is chosen with what there is before one's eyes.
  const says = input => isText(input) ? buffer.says(input) : null

  // `part`: the page holds more than this
  const send = ({ number, inputs, part } = buffer.again()) => {
    // Pushed from an empty element: a push locks its element until the reply,
    // and a lock around the block fields drops blocks LiveView adds meanwhile
    const source = hook.el.querySelector(':scope > [data-draft-capture]')
    if (source) hook.js().push(source, 'unstored', { value: { inputs, push: number, part } })
  }

  const sendLeft = everything => {
    const left = buffer.left(everything)
    if (left) send(left)
  }

  const beforeUnload = event => {
    if (buffer.waiting) { event.preventDefault(); event.returnValue = '' }
  }
  const beforeNavigate = event => {
    if (!buffer.waiting || event.defaultPrevented || event.button !== 0) return
    // A control the server answers by navigating away, such as the content
    // language switch's languages, says so with `data-leaves-form`; a
    // modifier key leaves this tab with it too, and opens a link elsewhere.
    const leaves = event.target.closest('[data-leaves-form]')
    const link = leaves ? null : event.target.closest('a[data-phx-link]')
    if (!leaves && (!link || link.hasAttribute('download') || link.target === '_blank')) return
    if (link && (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey)) return
    if (link && address(link.href) === page) return
    if (window.confirm(hook.el.dataset.draftLeaveMessage)) buffer.clear()
    else {
      event.preventDefault()
      event.stopImmediatePropagation()
    }
  }
  // The first save of a new entry patches the address, not the form
  const onNavigate = ({ detail }) => {
    if (detail.pop && !detail.patch) pendingInputs.turned()
    if (!detail.patch) return
    moved(page, address())
    page = address()
  }
  // Another page has nothing to do with what this one holds, but for the one the
  // server leads it to: that is where it goes on
  const onLoading = ({ detail }) => {
    if (detail?.kind !== 'redirect') return
    away = true
    pendingInputs.turned()
    if (leadsTo && address(detail.to) === address(leadsTo)) {
      // In the page of a working copy the inputs are the copy's
      if (documentAt(leadsTo).includes('?')) buffer.leave(buffer.entry)
      moved(page, address(leadsTo))
    } else forget(page)
  }

  // LiveView drops what an input holds back when the input goes in a patch, and
  // the server may have nothing to say after it. A block that moved has given its
  // typing to its new element by then (`Presence/pendingInputs.js`).
  const onPatch = () => {
    if (buffer.waiting) queueMicrotask(() => {
      if (away) return
      sendLeft()
      showPending()
    })
  }

  // After what LiveView, or a card, does when an input is left
  const giveTheirs = () => setTimeout(() => { if (enabled()) giveBack(buffer.settled, showIn) })
  const onLeave = ({ target, relatedTarget }) => {
    // The dialog for a link gives the focus back to the text once it has closed
    leave(relatedTarget ?? target.closest('#tiptap-link-dialog'))
    giveTheirs()
  }

  const copyContent = async event => {
    const button = event.target.closest('[data-draft-copy]')
    if (!button || !hook.el.contains(button)) return
    const source = document.getElementById(button.dataset.draftCopy)
    if (!source || !hook.el.contains(source)) return

    try {
      const diffs = source.querySelectorAll('.admin-text-diff')
      // Copy the recovery side only; deleted lines belong to the saved entry.
      const text = diffs.length ? [...diffs].map(diff => [
        diff.querySelector('h4').textContent,
        ...[...diff.querySelectorAll('.text-diff-line:not(.is-del) .text-diff-text')].map(line => line.textContent),
      ].join('\n')).join('\n\n') : source.tagName === 'PRE' ? source.textContent : source.innerText
      await navigator.clipboard.writeText(text)
      if (button.isConnected) hook.js().setAttribute(button, 'data-copy-state', 'copied')
    } catch {
      // Clipboard permission can be unavailable; leave the content selected.
      const range = document.createRange()
      range.selectNodeContents(source)
      const selection = window.getSelection()
      selection.removeAllRanges()
      selection.addRange(range)
      if (button.isConnected) hook.js().setAttribute(button, 'data-copy-state', 'failed')
    }
  }
  hook.el.addEventListener('formdata', onFormData)
  hook.el.addEventListener('phx:push', onPush)
  hook.el.addEventListener('focusout', onLeave)
  hook.el.addEventListener('click', copyContent)
  window.addEventListener('beforeunload', beforeUnload)
  window.addEventListener('click', beforeNavigate, true)
  window.addEventListener('phx:navigate', onNavigate)
  window.addEventListener('phx:page-loading-start', onLoading)
  window.addEventListener('phx:update', onPatch)
  hook.handleEvent('b:recovery', event => {
    if (!ours(event)) return
    const { unheardInputs: unheard, inputs: typed } = buffer
    const instead = new Set()
    // Its editor goes on with their own in the text they are in, unless the page is back
    const show = (input, value, back) => {
      if (!back && isText(input) && inUse(input)) return note(input, value, true)
      instead.add(input)
      showIn(input, value)
    }
    if (event.answers) buffer.answered(event.answers, show)
    if (event.stored || event.saved) buffer.stored(event.stored, event.keep)
    if (event.stored >= back) back = 0
    if (event.forget) buffer.release(event.forget, event.stamps, event.shows, show)
    if (event.hold) buffer.hold(event.hold)
    if (event.leads_to) leadsTo = event.leads_to
    // Another of the editor's tabs takes over editing, or the page is led to the
    // entry it made: the server asks for all that is typed, also what a widget
    // still holds back, and takes no change after that. A page that is just back
    // sends everything by itself.
    if (event.release) flushChanges(hook.el)
    if (!away) {
      if (event.release) send()
      else sendLeft(asked && event.forget && !leadsTo)
    }
    if (event.release || event.forget) asked = !!event.release
    giveTheirs()
    tryAgain()
    showPending()
    // No reply to a change will come for these, and a shared text is asked for
    // (`textSession.js`). A widget draws what the server has once its own is stored, or at
    // once where that hasn't gone in (`instead`).
    const heard = unheard.filter(input => !buffer.unheard(input))
    heard.forEach(pendingInputs.answered)
    for (const input of new Set([...heard, ...typed.filter(input => !buffer.keeps(input))])) {
      input.dispatchEvent(new CustomEvent('brando:heard', { bubbles: true, detail: { instead: instead.has(input) } }))
    }
  })
  // The form before this one went as LiveView drew the page again, with typing
  // in it that isn't stored
  const before = buffer.again()
  if (before.inputs.length) send(before)

  return {
    get waiting() { return buffer.waiting },
    // Before a save that closes the editor, which takes along what the server has
    mayClose: () => !buffer.refused || window.confirm(hook.el.dataset.draftLeaveMessage),
    typed(input, stamp) {
      if (!enabled()) return
      own(input)
      buffer.typed(input, stamp, hook.$form.elements.namedItem('__entry_draft')?.value ?? null)
      showPending()
    },
    // The server has all that was typed in `input`, a text. It can have another's there since.
    settled: input => enabled() && isText(input) && buffer.settled(input),
    // The server has `value` in the input that its editor is in. What it has from before
    // the last they typed is no one's: a block isn't drawn with that once it has it.
    // `noted`: it had another than theirs there already.
    show(input, value, noted) {
      if (!enabled() || !buffer.where(input)) return true
      const inBlock = input.closest('[data-block-uid]')
      if (inBlock && buffer.had(input, value)) return true
      const follows = !noted && isRich(input) && !inBlock
      if (!isText(input) || typedSince(input) && !follows || !buffer.settled(input)) return false
      if (back) note(input, value)
      else showIn(input, value)
      return true
    },
    follows: buffer.follows,
    takenBack(input) {
      buffer.takenBack(input)
      showPending()
    },
    // A push that is not LiveView's own of a form's change: its number
    number: () => buffer.number(),
    // Returns what goes along with it (`says`)
    sent(input, number = push?.number) {
      const typed = says(input)
      if (number) buffer.sent(number, { input })
      push = null
      return typed
    },
    // What that push had of the input, a change of a shared text, isn't in the text that
    // there is now (`textSession.js`)
    sentBack(input, number) {
      const typed = away ? null : buffer.sentBack(input, number)
      if (typed) send(typed)
    },
    updated() {
      follow()
      if (!away) sendLeft()
      showPending()
    },
    disconnected() {
      hook.js().addClass(hook.el, 'draft-offline')
      away = true
      back = Infinity
      buffer.lost()
      pendingInputs.lost()
      showPending()
    },
    reconnected() {
      hook.js().removeClass(hook.el, 'draft-offline')
      away = false
      const held = buffer.again()
      back = held.number
      send(held)
    },
    destroy() {
      clearTimeout(retry)
      hook.el.removeEventListener('formdata', onFormData)
      hook.el.removeEventListener('phx:push', onPush)
      hook.el.removeEventListener('focusout', onLeave)
      hook.el.removeEventListener('click', copyContent)
      window.removeEventListener('beforeunload', beforeUnload)
      window.removeEventListener('click', beforeNavigate, true)
      window.removeEventListener('phx:navigate', onNavigate)
      window.removeEventListener('phx:page-loading-start', onLoading)
      window.removeEventListener('phx:update', onPatch)
    },
  }
}
