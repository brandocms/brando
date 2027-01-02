import { draw } from './drawn.js'

// The inputs one writes a text in. `Input.phone` has a type of its own
export const TEXTS = 'textarea, input[type=text], input[type=email], input[type=url], input[type=tel], input[type=phone]'

// DOM and Y.Text both count UTF-16 code units. Never split a surrogate
// pair at either end of a replacement (two emoji can share a high half).
export function splice(before, after, range) {
  if (range && range.before === before) {
    let { start, end, inputType } = range
    const removed = before.length - after.length
    if (start === end && removed > 0) {
      if (inputType?.endsWith('Backward')) start -= removed
      else if (inputType?.endsWith('Forward')) end += removed
    }
    const to = end - removed
    if (start >= 0 && to >= start && end <= before.length &&
        !/[\ud800-\udbff]/.test(before[start - 1]) && !/[\udc00-\udfff]/.test(before[end]) &&
        before.slice(0, start) === after.slice(0, start) && before.slice(end) === after.slice(to)) {
      return { from: start, remove: end - start, insert: after.slice(start, to) }
    }
  }
  let from = 0
  const limit = Math.min(before.length, after.length)
  while (from < limit && before[from] === after[from]) from++
  if (from && /[\ud800-\udbff]/.test(before[from - 1])) from--
  let same = 0
  while (same < limit - from && before.at(-same - 1) === after.at(-same - 1)) same++
  if (same && /[\udc00-\udfff]/.test(before.at(-same))) same--
  return { from, remove: before.length - from - same, insert: after.slice(from, after.length - same) }
}

// Start listening at focus. The first beforeinput and even the start of
// an IME composition can precede the reply carrying the Y.Text.
export function plainText(input) {
  let initial = input.value
  let doc, text, undo, deletion, Y
  let composing = false
  let undoing = false
  const waiting = []
  let range
  const beforeInput = event => {
    if (!composing && input.selectionStart != null) {
      range = { before: input.value, start: input.selectionStart, end: input.selectionEnd, inputType: event.inputType }
    }
  }

  function show() {
    const value = text.toString()
    if (input.value !== value) {
      draw(input, value)
      input.dispatchEvent(new Event('autosize:update'))
    }
  }

  function type() {
    if (!text || composing || undoing) return
    const current = text.toString()
    const before = initial ?? current
    initial = undefined
    if (before === input.value) {
      range = null
      show()
      return
    }
    const { from, remove, insert } = splice(before, input.value, range)
    range = null
    doc.transact(() => {
      if (before === current) {
        if (remove) text.delete(from, remove)
        if (insert) text.insert(from, insert)
        return
      }
      // A bind can come back after typing began. Only remove characters
      // from the original prefix and suffix still in the snapshot. Preserve
      // the intervening peer edit, including insertions inside a selection.
      // Only use the last deletion when it explains the whole change
      // since focus. A length difference alone cannot identify the range.
      const [start, count] = deletion ?? []
      const peerRange = count === before.length - current.length
        ? { before, start, end: start + count } : null
      const peer = splice(before, current, peerRange)
      const end = peer.from + peer.remove
      const shift = peer.insert.length - peer.remove
      const right = Math.max(from, end)
      if (from + remove > right) text.delete(right + shift, from + remove - right)
      const left = Math.min(from + remove, peer.from)
      if (left > from) text.delete(from, left - from)
      if (insert) text.insert(from < peer.from ? from : right + shift, insert)
    }, input)
    show()
  }

  function remote(apply) {
    if (composing) { waiting.push(apply); return }
    const range = input.selectionStart == null ? [] : [input.selectionStart, input.selectionEnd]
    const direction = input.selectionDirection
    const anchors = range.map(index => Y.createRelativePositionFromTypeIndex(text, index, -1))
    apply()
    show()
    if (anchors.length) {
      const [start, end] = anchors.map(pos => Y.createAbsolutePositionFromRelativePosition(pos, doc)?.index ?? 0)
      input.setSelectionRange(start, end, direction)
    }
  }

  const begin = () => { composing = true; range = null }
  const end = () => {
    composing = false
    type()
    waiting.splice(0).forEach(remote)
  }
  const key = event => {
    if (!undo || composing || !(event.metaKey || event.ctrlKey) || event.altKey || event.key.toLowerCase() !== 'z') return
    event.preventDefault()
    event.stopPropagation()
    const before = input.value
    remote(() => event.shiftKey ? undo.redo() : undo.undo())
    // It is typing to everybody else: what is held until it is stored has the text from now.
    // The text has it already. An input with other line breaks would be a change to that.
    undoing = true
    if (input.value !== before) input.dispatchEvent(new Event('input', { bubbles: true }))
    undoing = false
  }
  input.addEventListener('beforeinput', beforeInput)
  input.addEventListener('compositionstart', begin)
  input.addEventListener('compositionend', end)
  input.addEventListener('keydown', key)
  return {
    bind(snapshot, name, lastDeletion, yjs) {
      Y = yjs
      doc = snapshot
      text = doc.getText(name)
      undo = new Y.UndoManager(text, { trackedOrigins: new Set([input]) })
      deletion = lastDeletion
      type()
    },
    remote,
    input: type,
    destroy() {
      input.removeEventListener('beforeinput', beforeInput)
      input.removeEventListener('compositionstart', begin)
      input.removeEventListener('compositionend', end)
      input.removeEventListener('keydown', key)
      undo?.destroy()
    },
  }
}
