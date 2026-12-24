import * as Y from 'yjs'

// DOM and Y.Text both count UTF-16 code units. Never split a surrogate
// pair at either end of a replacement (two emoji can share a high half).
export function splice(before, after) {
  let from = 0
  const limit = Math.min(before.length, after.length)
  while (from < limit && before[from] === after[from]) from++
  if (from && /[\ud800-\udbff]/.test(before[from - 1])) from--
  let same = 0
  while (same < limit - from && before.at(-same - 1) === after.at(-same - 1)) same++
  if (same && /[\udc00-\udfff]/.test(before.at(-same))) same--
  return { from, remove: before.length - from - same, insert: after.slice(from, after.length - same) }
}

export function plainText(input, doc, name, initial) {
  const text = doc.getText(name)
  const undo = new Y.UndoManager(text, { trackedOrigins: new Set([input]) })
  let composing = false
  let waiting = []

  function show() {
    const value = text.toString()
    if (input.value !== value) {
      input.value = value
      input.dispatchEvent(new Event('autosize:update'))
    }
  }

  function type(before = text.toString()) {
    const { from, remove, insert } = splice(before, input.value)
    doc.transact(() => {
      const start = Math.min(from, text.length)
      if (remove) text.delete(start, Math.min(remove, text.length - start))
      if (insert) text.insert(start, insert)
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

  const begin = () => { composing = true }
  const end = () => {
    composing = false
    type()
    waiting.splice(0).forEach(remote)
  }
  const key = event => {
    if (composing || !(event.metaKey || event.ctrlKey) || event.altKey || event.key.toLowerCase() !== 'z') return
    event.preventDefault()
    event.stopPropagation()
    remote(() => event.shiftKey ? undo.redo() : undo.undo())
  }
  input.addEventListener('compositionstart', begin)
  input.addEventListener('compositionend', end)
  input.addEventListener('keydown', key)
  if (initial !== input.value) type(initial)
  else show()
  return {
    remote,
    input: () => { if (!composing) type() },
    destroy() {
      input.removeEventListener('compositionstart', begin)
      input.removeEventListener('compositionend', end)
      input.removeEventListener('keydown', key)
      undo.destroy()
    },
  }
}
