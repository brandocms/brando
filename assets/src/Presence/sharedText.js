import * as Y from 'yjs'
import { richText } from './richText.js'

const decode = value => Uint8Array.from(atob(value), c => c.charCodeAt(0))
function encode(bytes) {
  let binary = ''
  for (let i = 0; i < bytes.length; i += 8192) binary += String.fromCharCode(...bytes.subarray(i, i + 8192))
  return btoa(binary)
}

const remote = Symbol('session')

// A projection has its own clocks. A permission change or a new
// subscriber never needs the history of another field to catch up.
export function attach(field, reply, push, reset, joined = () => {}) {
  const { input, tiptap } = field
  field.name = reply.name
  const doc = field.doc = new Y.Doc()
  try {
    Y.applyUpdate(doc, decode(reply.snapshot), remote)
  } catch {
    return false
  }
  field.remote = update => field.binding.remote(() => Y.applyUpdate(doc, decode(update), remote))
  doc.on('update', (bytes, origin) => {
    if (origin === remote) return
    push({ name: field.name, update: encode(bytes) }, ack => {
      if (ack?.error) reset()
    })
  })
  if (tiptap) {
    field.binding = richText(doc, reply, push)
    tiptap.whenComposed(() => {
      if (input.brandoText !== field) return
      input.value = reply.value
      tiptap.startEditor(field.binding, false, carried => {
        field.pendingClear?.()
        joined(carried)
      })
    })
  } else {
    if (field.waiting) {
      field.waiting = false
      input.readOnly = false
    }
    field.binding = field.pending
    field.pending = null
    field.binding.bind(doc, reply.name, reply.deletion, Y)
    joined()
  }
  return true
}
