import * as Y from 'yjs'
import { richText } from './richText.js'
import { plainText } from './plainText.js'
import { flushInput } from '../hooks/Form/saveForm.js'

const decode = value => Uint8Array.from(atob(value), c => c.charCodeAt(0))
function encode(bytes) {
  let binary = ''
  for (let i = 0; i < bytes.length; i += 8192) binary += String.fromCharCode(...bytes.subarray(i, i + 8192))
  return btoa(binary)
}

const remote = Symbol('session')
const plain = input => input.matches?.('textarea, input[type=text], input[type=email], input[type=url], input[type=tel], input[type=phone]') &&
  !input.readOnly && !input.disabled && !input.closest('.cm-editor, .code-editor')

export function sharedText(hook) {
  const bindings = new Map()
  const deferred = new Map()
  const root = hook.el
  const epoch = root.dataset.textSession
  const mixed = new Set(root.dataset.textMixed?.split(' '))
  const events = new AbortController()
  const on = (name, fn) => root.addEventListener(name, fn, { signal: events.signal })

  // A plain binding replays typing into Y.Text synchronously on bind (or
  // compositionend). Once its update is on the ordered LiveView connection,
  // collection can follow it without waiting for another round trip.
  const unsent = field => field.composing || (field.pending && field.changed)
  const waiting = () => [...bindings.values()].some(field => unsent(field) && field.reconcile())
  function resume() {
    if (!deferred.size || waiting()) return
    const actions = [...deferred.values()]
    deferred.clear()
    for (const action of actions) action()
  }

  function release(input) {
    const field = bindings.get(input)
    if (!field) return
    if (unsent(field)) deferred.clear()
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
    if (events.signal.aborted || root.dataset.textSession !== epoch || !root.contains(input)) return false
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
        if (!input.isConnected || events.signal.aborted || root.dataset.textSession !== epoch || bindings.has(input)) return
        if (tiptap) tiptap.restartEditor()
        else if (input === document.activeElement) bind(input)
      })
      return false
    }
    bindings.set(input, field)
    input.brandoText = field

    function push(payload, reply) {
      return hook.pushEventTo(form.getAttribute('phx-target') || form, 'shared_text', { path, ...payload }, reply)
    }

    // Release cancels a collection waiting on this edit. Return the input to
    // ordinary validation, even if a click already took the focus away.
    function fallback(unsupported) {
      release(input)
      if (tiptap) tiptap.startEditor(null, unsupported)
      if (field.changed) {
        input.dispatchEvent(new Event('input', { bubbles: true }))
        flushInput(input)
      }
    }

    // The callback form of pushEventTo never calls back on a dropped push.
    // Its promise also reports a missing target or a rejected request.
    push({ bind: true }).then(([result]) => {
      if (bindings.get(input) !== field || !field.reconcile()) return
      const reply = result?.value?.reply
      if (reply?.unsupported && reply.name) {
        // The saved patch arrived while the old binding owned the input.
        // Keep only the replacement's identity to follow its next reset.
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
      field.name = reply.name
      // A projection has its own clocks. A permission change or a new
      // subscriber never needs the history of another field to catch up.
      const doc = field.doc = new Y.Doc()
      try {
        Y.applyUpdate(doc, decode(reply.snapshot), remote)
      } catch {
        return fallback()
      }
      doc.on('update', (bytes, origin) => {
        if (origin === remote) return
        push({ name: field.name, update: encode(bytes) }, ack => {
          if (ack?.error && bindings.get(input) === field) {
            release(input)
            if (tiptap) tiptap.restartEditor()
            else if (input.isConnected) bind(input)
          }
        })
      })
      if (tiptap) {
        field.binding = richText(doc, reply, push)
        input.value = reply.value
        tiptap.startEditor(field.binding)
      } else {
        if (field.waiting) {
          field.waiting = false
          input.readOnly = false
        }
        field.binding = field.pending
        field.pending = null
        field.binding.bind(doc, reply.name, reply.deletion)
        resume()
      }
    })
    return true
  }

  on('focusin', event => bind(event.target))
  // Tiptap edits a hidden input. Its editor can commit the composition in
  // a microtask at compositionend, after the plain input's own handler.
  const composingField = target => bindings.get(target) ||
    bindings.get(target.closest?.('[phx-hook="Brando.TipTap"]')?.querySelector('.tiptap-text'))
  on('compositionstart', ({ target }) => {
    const field = composingField(target)
    if (field) field.composing = true
  })
  on('compositionend', ({ target }) => {
    const field = composingField(target)
    if (!field) return
    field.composing = false
    queueMicrotask(resume)
  })
  for (const event of ['input', 'change']) on(event, e => {
    const field = bindings.get(e.target)
    if (!field) return
    // The ordinary debounced phx-change would send a stale whole value.
    e.stopPropagation()
    field.changed = true
    field.binding?.input?.()
  })

  const updates = hook.handleEvent('b:text', ({ name, update }) => {
    for (const field of bindings.values()) {
      if (field.name === name) field.binding?.remote(() => Y.applyUpdate(field.doc, decode(update), remote))
    }
  })
  const cursors = hook.handleEvent('b:text:cursor', payload => {
    for (const field of bindings.values()) {
      if (field.name === payload.name) field.binding?.receive?.(payload)
    }
  })
  const reset = hook.handleEvent('b:text:reset', ({ names }) => {
    for (const [input, field] of bindings) {
      if (names.includes(field.name) && field.reconcile()) {
        release(input)
        if (field.tiptap) field.tiptap.restartEditor()
        else if (input.isConnected) bind(input)
      }
    }
  })
  if (root.contains(document.activeElement)) bind(document.activeElement)
  return {
    bind,
    release,
    defer(key, action) {
      if (!waiting()) return false
      deferred.set(key, action)
      return true
    },
    updated() {
      for (const field of bindings.values()) field.reconcile()
    },
    destroy() {
      events.abort()
      deferred.clear()
      hook.removeHandleEvent(updates)
      hook.removeHandleEvent(reset)
      hook.removeHandleEvent(cursors)
      for (const input of bindings.keys()) release(input)
    },
  }
}
