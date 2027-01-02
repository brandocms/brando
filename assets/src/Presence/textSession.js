import { draw } from './drawn.js'
import { plainText, TEXTS } from './plainText.js'
import { blockItems, rowKeys, unheard } from './unstored.js'
import saveForm, { flushInput } from '../hooks/Form/saveForm.js'
import { beside } from '../hooks/PushSource/index.js'

const plain = input => input.matches?.(TEXTS) &&
  !input.readOnly && !input.disabled && !input.closest('.cm-editor, .code-editor')

// What is being composed in, also since before a session began, as when the page is back
let writing = null
if (typeof document !== 'undefined' && document.addEventListener) {
  document.addEventListener('compositionstart', ({ target }) => { writing = target }, true)
  document.addEventListener('compositionend', () => { writing = null }, true)
}

// How long until a text is asked for again that its session didn't answer about in time, and
// how many times
const AGAIN_MS = 2000
const ASKED = 5

// Start tracking inputs synchronously. Only the Yjs implementation needs
// the lazy chunk: focus, typing, patches and blur can all precede it.
export function textSession(hook, load = () => import('./sharedText.js')) {
  const bindings = new Map()
  const deferred = new Map()
  const selections = new Map()
  const root = hook.el
  const epoch = root.dataset.textSession
  const mixed = new Set(root.dataset.textMixed?.split(' '))
  const events = new AbortController()
  const on = (name, fn) => root.addEventListener(name, fn, { signal: events.signal })
  const current = () => !events.signal.aborted && root.dataset.textSession === epoch && root.isConnected !== false
  let loading, library, composing

  // After a failed import, keep the edits (and their original values) for
  // a fresh attempt on Save. Sending ordinary whole values would overwrite
  // a peer's edits, or lose ours to the session's overlay.
  function start() {
    if (loading) return
    loading = load().then(module => {
      if (!current()) return
      library = module
      for (const field of bindings.values()) field.connect()
      resume()
    }, error => {
      loading = null
      if (!current()) return
      console.error('Could not load shared text', error)
      cancel()
    })
  }

  // Until it is joined, what is typed in a text is in nobody's but the page's
  const unsent = field => (!field.joined && field.changed) || field.pendingClear
  const waiting = () => composing || selections.size || (epoch && (!library ||
    [...bindings.values()].some(field => unsent(field) && field.reconcile())))
  function resume() {
    if (!deferred.size || !current() || waiting()) return
    const actions = [...deferred.values()]
    deferred.clear()
    for (const action of actions) action()
  }

  function cancel() {
    if (!deferred.size) return
    const saving = deferred.has(saveForm)
    deferred.clear()
    if (epoch && current()) hook.collectionRefused(saving)
  }

  function release(input) {
    const field = bindings.get(input)
    if (!field) return
    if (unsent(field)) cancel()
    bindings.delete(input)
    if (input.brandoText === field) delete input.brandoText
    if (field.waiting) input.readOnly = false
    field.pending?.destroy()
    field.binding?.destroy()
    field.doc?.destroy()
  }

  // The keys of the rows an input of the entry's form is in. Null when it is
  // in none.
  function rows(input, key) {
    const keys = input.form === hook.$form && rowKeys(input, key)
    return keys?.length ? keys : null
  }

  // LiveView can reuse the same input name and element for a different
  // row, and a row that moves gives its inputs other names, in the entry's form
  // and in a block's table. A new row's key becomes its id when anyone saves it;
  // its name stays. Its ancestors have already been patched when the input is
  // visited.
  function identity(input) {
    const { rowKey, tableRowKey } = input.closest('[data-row-key], [data-table-row-key]')?.dataset || {}
    const keys = rows(input, row => row.dataset.rowName ?? row.dataset.rowKey)
    const name = keys ? [...keys, input.name.replace(/\[\d+\]/g, '[]')]
      : tableRowKey ? [tableRowKey, input.name?.replace(/(\[table_rows\])\[\d+\]/, '$1[]')]
        : [rowKey, input.name]
    return [root.dataset.textSession, input.form?.id, ...name].join('/')
  }

  function bind(input, tiptap) {
    const form = input.form
    if (!epoch || !current() || !root.contains(input)) return false
    if ((!tiptap && !plain(input)) || !input.name || !form || bindings.has(input)) return false
    if (form !== hook.$form && form.getAttribute('phx-change') !== 'validate_block') return false
    const path = () => input.name.match(/[^\[\]]+/g)
    const key = identity(input)
    const field = {
      input, tiptap,
      current: () => input.isConnected && root.contains(input) && input.form === form && identity(input) === key,
    }
    if (!tiptap) field.pending = plainText(input)
    // It can tell a composition that begins from here on
    field.composed = !tiptap && composing?.target === input
    // A plain input cannot merge typing into a rich document. Wait only
    // when another form can bind this same column as rich text.
    if (!tiptap && form === hook.$form && path().length === 2 && mixed.has(path()[1])) {
      field.waiting = true
      input.readOnly = true
    }
    field.reconcile = to => {
      if (field.current()) {
        // A server lock takes over from our temporary read-only state.
        if (field.waiting && to) {
          field.waiting = !to.readOnly
          to.readOnly = true
        }
        return true
      }
      release(input)
      // Let morphdom install the new row's value before binding again.
      queueMicrotask(() => {
        if (!input.isConnected || !current() || bindings.has(input)) return
        if (tiptap) tiptap.restartEditor({ afresh: true })
        else if (input === document.activeElement) bind(input)
      })
      return false
    }
    bindings.set(input, field)
    input.brandoText = field

    function push(payload, reply) {
      if (payload.update) {
        hook.markInput()
        // Which push has the text, for the page to hear when it is stored. The
        // event that says the input changed follows or came in the same task.
        const number = hook.draftRecovery?.number()
        if (number) {
          payload = { ...payload, push: number }
          field.pushed = field.last = number
          hook.draftRecovery.sent(input, number)
          queueMicrotask(() => queueMicrotask(() => { if (field.pushed === number) field.pushed = null }))
        }
      }
      // A colleague can have moved the row, or taken out one before it, and the page
      // has yet to hear: the server finds it by its names
      const target = { path: path(), rows: form === hook.$form ? rows(input) : blockItems(input) }
      return beside(hook).pushEventTo(form.getAttribute('phx-target') || form, 'shared_text', { ...target, ...payload }, reply)
    }

    // Release cancels a collection waiting on this edit. Return the input to
    // ordinary validation, even if a click already took the focus away.
    function fallback(unsupported) {
      release(input)
      if (tiptap) tiptap.startEditor(null, unsupported)
      if (!field.changed) return
      const validate = () => {
        if (!field.current()) return
        input.dispatchEvent(new Event('input', { bubbles: true }))
        flushInput(input)
      }
      if (composing?.target === input) composing.validate = validate
      else validate()
    }

    // The callback form of pushEventTo never calls back on a dropped push.
    // Its promise also reports a missing target or a rejected request.
    // A page that is back asks when the server has answered what it sent (`brando:heard`):
    // the text has nothing of that before. What is typed meanwhile, and until this is
    // answered, goes in the shared text then.
    field.connect = () => {
      if (!library || field.asked || field.composed || unheard(input)) return
      if (!field.reconcile()) return
      field.asked = true
      push({ bind: true }).then(([result]) => {
        if (bindings.get(input) !== field || !field.reconcile()) return
        const reply = result?.value?.reply
        if (reply?.again) {
          field.tries = (field.tries ?? 0) + 1
          if (field.tries === ASKED) return fallback(reply.again)
          field.asked = false
          setTimeout(() => { if (bindings.get(input) === field) field.connect() }, AGAIN_MS)
          return
        }
        if (reply?.unsupported && reply.name) {
          // The saved patch arrived while the old binding owned the input.
          // Keep only the replacement's identity to follow its next reset.
          if (unsent(field)) {
            field.changed = false
            field.pendingClear = null
            cancel()
            // It goes as typing, and is on offer where the text has another
            hook.draftRecovery?.sentBack(input, null)
          }
          input.value = reply.value
          if (tiptap) {
            field.name = reply.name
            tiptap.startEditor(null, reply.unsupported)
          } else {
            field.waiting = false
            release(input)
          }
          return
        }
        if (!reply?.snapshot || !reply.name || reply.kind !== (tiptap ? 'rich' : 'plain')) return fallback(reply?.unsupported)
        // What was typed before this is in the text, or was taken back. Where a colleague has
        // changed the same of it (`carried`), it goes as typing.
        const joined = (carried = true) => {
          if (bindings.get(input) !== field) return
          field.joined = true
          if (!carried) hook.draftRecovery?.sentBack(input, null)
          else if (field.changed && !field.pushed && composing?.target !== input) hook.draftRecovery?.takenBack(input)
          resume()
        }
        if (!library.attach(field, reply, push, () => resetField(field), joined)) return fallback()
      })
    }
    field.connect()
    return true
  }

  // The text is another one by now, or its row is gone, and has nothing of what was sent
  // and isn't stored: that goes as typing. What is typed from here on has another push.
  function resetField(field) {
    const { input, tiptap } = field
    if (field.last) hook.draftRecovery.sentBack(input, field.last)
    if (bindings.get(input) !== field || !field.reconcile()) return
    release(input)
    if (tiptap) tiptap.restartEditor({ afresh: true })
    else if (input.isConnected) bind(input)
  }

  // A previous reply can remove the button that sent the next selection.
  // Lock the field's stable rows until its latest reply instead. The reply
  // dispatches b:validate (and so update_field) before the promise runs.
  on('phx:push', ({ target, detail }) => {
    if (!['select_option', 'reset', 'clear_invalid_options', 'add_preset'].includes(detail.event)) return
    const picker = target.closest('[phx-hook="Brando.TransformerFields"] [data-component=":multi_select"]')
    const rows = picker?.querySelector('[id$="-selected-rows"]')
    if (!rows) return
    const reply = detail.lock(rows)
    selections.set(rows, reply)
    hook.markInput()
    reply.then(() => {
      if (selections.get(rows) !== reply) return
      selections.delete(rows)
      if (root.contains(rows)) resume()
      else cancel()
    })
  })

  function checkSelections() {
    for (const rows of selections.keys()) {
      if (root.contains(rows)) continue
      selections.delete(rows)
      cancel()
    }
  }

  // An IME can still be active when a field returns to ordinary validation.
  // Track the actual editing control, including transformer inputs and
  // contenteditable editors, independently of any shared binding.
  on('compositionstart', ({ target }) => {
    const control = target.name && (target.form === hook.$form || target.form?.getAttribute('phx-change') === 'validate_block')
    if (control || target.isContentEditable) {
      // A closing save may resume before the first shared update goes out.
      hook.markInput()
      composing = { target, key: identity(target) }
    }
  })
  on('compositionend', ({ target }) => {
    if (composing?.target !== target) return
    const { validate } = composing
    composing = null
    validate?.()
    const field = bindings.get(target)
    if (field?.composed) {
      field.composed = false
      field.connect()
    }
    // Tiptap can commit the composition in a microtask at compositionend.
    queueMicrotask(resume)
  })

  function checkComposition() {
    if (!composing) return
    if (root.contains(composing.target) && identity(composing.target) === composing.key) return
    composing = null
    cancel()
  }

  const handles = []
  if (epoch) {
    if (writing && root.contains(writing)) composing = { target: writing, key: identity(writing) }
    start()
    on('focusin', event => bind(event.target))
    on('brando:heard', ({ target }) => bindings.get(target)?.connect())
    for (const event of ['input', 'change']) on(event, e => {
      const field = bindings.get(e.target)
      if (!field) return
      // The ordinary debounced phx-change would send a stale whole value.
      e.stopPropagation()
      field.changed = true
      field.connect()
      // Reset to default can clear a caption before its editor exists.
      // Apply that command to the bound document before releasing Save.
      if (field.tiptap && !field.joined && e.target.value === '') {
        field.pendingClear = () => {
          if (bindings.get(field.input) !== field || !field.reconcile()) return
          field.pendingClear = null
          if (!field.tiptap.clearEditor()) return cancel()
          resume()
        }
      }
      field.binding?.input?.()
    })
    handles.push(hook.handleEvent('b:text', ({ name, update }) => {
      for (const field of bindings.values()) {
        if (field.name !== name || !field.remote) continue
        field.remote(update)
        // The rich editor has written that in its input by now, as if it was typed here
        if (field.tiptap) draw(field.input, field.input.value)
      }
    }))
    handles.push(hook.handleEvent('b:text:cursor', payload => {
      for (const field of bindings.values()) {
        if (field.name === payload.name) field.binding?.receive?.(payload)
      }
    }))
    handles.push(hook.handleEvent('b:text:reset', ({ names }) => {
      for (const field of bindings.values()) {
        if (names.includes(field.name)) resetField(field)
      }
    }))
    if (root.contains(document.activeElement)) bind(document.activeElement)
  }
  return {
    bind,
    release,
    get ready() { return loading },
    defer(key, action) {
      checkComposition()
      checkSelections()
      if (epoch && !loading) start()
      if (!waiting()) return false
      deferred.set(key, action)
      return true
    },
    cancelDeferred(key) { deferred.delete(key) },
    updated() {
      checkComposition()
      checkSelections()
      for (const field of bindings.values()) field.reconcile()
    },
    destroy() {
      events.abort()
      deferred.clear()
      for (const handle of handles) hook.removeHandleEvent(handle)
      for (const input of bindings.keys()) release(input)
    },
  }
}
