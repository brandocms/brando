import * as Y from 'yjs'
import { plainText } from './plainText'

const decode = value => Uint8Array.from(atob(value), c => c.charCodeAt(0))
function encode(bytes) {
  let binary = ''
  for (let i = 0; i < bytes.length; i += 8192) binary += String.fromCharCode(...bytes.subarray(i, i + 8192))
  return btoa(binary)
}

const remote = Symbol('session')
const plain = input => input.matches?.('textarea, input[type=text], input[type=email], input[type=url]') &&
  !input.readOnly && !input.disabled && !input.closest('.cm-editor, [phx-hook="Brando.CodeMirror"]')

export function sharedText(hook) {
  const bindings = new Map()
  const root = hook.el
  const events = new AbortController()
  const on = (name, fn) => root.addEventListener(name, fn, { signal: events.signal })

  function release(input) {
    const field = bindings.get(input)
    if (!field) return
    bindings.delete(input)
    delete input.brandoText
    field.binding?.destroy()
    field.doc?.destroy()
  }

  function bind(input) {
    const form = input.form
    if (!plain(input) || !input.name || !form || bindings.has(input)) return
    if (form !== hook.$form && form.getAttribute('phx-change') !== 'validate_block') return
    const path = input.name.match(/[^\[\]]+/g)
    const field = { initial: input.value, input, path }
    bindings.set(input, field)
    input.brandoText = field

    function push(payload, reply) {
      hook.pushEventTo(form.getAttribute('phx-target') || form, 'shared_text', { path, ...payload }, reply)
    }
    push({ bind: true }, reply => {
      if (bindings.get(input) !== field || !input.isConnected) return
      if (!reply?.snapshot || reply.kind !== 'plain') {
        release(input)
        if (field.changed) input.dispatchEvent(new Event('input', { bubbles: true }))
        return
      }
      field.name = reply.name
      // A projection has its own clocks. A permission change or a new
      // subscriber never needs the history of another field to catch up.
      const doc = field.doc = new Y.Doc()
      Y.applyUpdate(doc, decode(reply.snapshot), remote)
      doc.on('update', (bytes, origin) => {
        if (origin === remote) return
        push({ name: field.name, update: encode(bytes) }, ack => {
          if (ack?.error && bindings.get(input) === field) release(input)
        })
      })
      field.binding = plainText(input, doc, reply.name, field.initial)
    })
  }

  on('focusin', event => bind(event.target))
  for (const event of ['input', 'change']) on(event, e => {
    const field = bindings.get(e.target)
    if (!field) return
    // The ordinary debounced phx-change would send a stale whole value.
    e.stopPropagation()
    field.changed = true
    field.binding?.input()
  })

  const updates = hook.handleEvent('b:text', ({ name, update }) => {
    for (const field of bindings.values()) {
      if (field.name === name) field.binding.remote(() => Y.applyUpdate(field.doc, decode(update), remote))
    }
  })
  const reset = hook.handleEvent('b:text:reset', ({ names }) => {
    for (const [input, field] of bindings) {
      if (names.includes(field.name)) {
        release(input)
        if (document.activeElement === input) bind(input)
      }
    }
  })
  if (root.contains(document.activeElement)) bind(document.activeElement)
  return {
    updated() {
      for (const [input, field] of bindings) {
        if (!input.isConnected || input.name !== field.path[0] + field.path.slice(1).map(key => '[' + key + ']').join('')) release(input)
      }
    },
    destroy() {
      events.abort()
      hook.removeHandleEvent(updates)
      hook.removeHandleEvent(reset)
      for (const input of bindings.keys()) release(input)
    },
  }
}
