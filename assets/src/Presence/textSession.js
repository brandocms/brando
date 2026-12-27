import { plainText } from './plainText.js'
import saveForm, { flushInput } from '../hooks/Form/saveForm.js'

const plain = input => input.matches?.('textarea, input[type=text], input[type=email], input[type=url], input[type=tel], input[type=phone]') &&
  !input.readOnly && !input.disabled && !input.closest('.cm-editor, .code-editor')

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

  const unsent = field => (field.pending && field.changed) || field.pendingClear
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

  // LiveView can reuse the same input name and element for a different
  // row. Its ancestors have already been patched when the input is visited.
  function identity(input) {
    const row = input.closest('[data-row-key], [data-table-row-key]')
    return [root.dataset.textSession, input.form?.id, row?.dataset.rowKey ?? row?.dataset.tableRowKey, input.name].join('/')
  }

  function bind(input, tiptap) {
    const form = input.form
    if (!epoch || !current() || !root.contains(input)) return false
    if ((!tiptap && !plain(input)) || !input.name || !form || bindings.has(input)) return false
    if (form !== hook.$form && form.getAttribute('phx-change') !== 'validate_block') return false
    const path = input.name.match(/[^\[\]]+/g)
    const key = identity(input)
    const field = {
      input, path, tiptap,
      current: () => input.isConnected && root.contains(input) && input.form === form && identity(input) === key,
    }
    if (!tiptap) field.pending = plainText(input)
    // A plain input cannot merge typing into a rich document. Wait only
    // when another form can bind this same column as rich text.
    if (!tiptap && form === hook.$form && path.length === 2 && mixed.has(path[1])) {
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
        if (tiptap) tiptap.restartEditor()
        else if (input === document.activeElement) bind(input)
      })
      return false
    }
    bindings.set(input, field)
    input.brandoText = field

    function push(payload, reply) {
      if (payload.update) hook.markInput()
      return hook.pushEventTo(form.getAttribute('phx-target') || form, 'shared_text', { path, ...payload }, reply)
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
    field.connect = () => {
      if (!field.reconcile()) return
      push({ bind: true }).then(([result]) => {
        if (bindings.get(input) !== field || !field.reconcile()) return
        const reply = result?.value?.reply
        if (reply?.unsupported && reply.name) {
          // The saved patch arrived while the old binding owned the input.
          // Keep only the replacement's identity to follow its next reset.
          input.value = reply.value
          if (field.pendingClear) {
            field.pendingClear = null
            cancel()
          }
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
        if (!library.attach(field, reply, push, () => resetField(field))) return fallback()
        resume()
      })
    }
    if (library) field.connect()
    return true
  }

  function resetField(field) {
    const { input, tiptap } = field
    if (bindings.get(input) !== field || !field.reconcile()) return
    release(input)
    if (tiptap) tiptap.restartEditor()
    else if (input.isConnected) bind(input)
  }

  // A transformer sends the selected values in update_field only when the
  // multi-select's reply dispatches b:validate. LiveView resolves loadingComplete
  // in the same patch, so its promise callbacks run after that push.
  on('phx:push', ({ target, detail }) => {
    if (!['select_option', 'reset', 'clear_invalid_options', 'add_preset'].includes(detail.event)) return
    if (!target.closest('[phx-hook="Brando.TransformerFields"] [data-component=":multi_select"]')) return
    selections.set(detail.loadingComplete, target)
    hook.markInput()
    detail.loadingComplete.then(() => {
      selections.delete(detail.loadingComplete)
      resume()
    })
  })

  // LiveView can only release loading on a control still in the document.
  function checkSelections() {
    for (const [reply, target] of selections) {
      if (root.contains(target)) continue
      selections.delete(reply)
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
    start()
    on('focusin', event => bind(event.target))
    for (const event of ['input', 'change']) on(event, e => {
      const field = bindings.get(e.target)
      if (!field) return
      // The ordinary debounced phx-change would send a stale whole value.
      e.stopPropagation()
      field.changed = true
      // Reset to default can clear a caption before its editor exists.
      // Apply that command to the bound document before releasing Save.
      if (field.tiptap && !field.binding && e.target.value === '') {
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
        if (field.name === name) field.remote?.(update)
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
      // The reply itself may remove its button. Let loadingComplete run first.
      if (selections.size) queueMicrotask(checkSelections)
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
