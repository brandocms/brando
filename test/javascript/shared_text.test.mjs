import test from 'node:test'
import assert from 'node:assert/strict'
import * as Y from '../../assets/node_modules/yjs/dist/yjs.mjs'
import { plainText, splice } from '../../assets/src/Presence/plainText.js'

function editor(doc) {
  const input = Object.assign(new EventTarget(), {
    value: '', selectionStart: 0, selectionEnd: 0,
    setSelectionRange(start, end) { this.selectionStart = start; this.selectionEnd = end },
  })
  const field = plainText(input, doc, 'title', '')
  const type = value => { input.value = value; field.input() }
  const receive = update => field.remote(() => Y.applyUpdate(doc, update, 'remote'))
  return { input, type, receive, field }
}

test('emoji replacement does not split a UTF-16 surrogate pair', () => {
  assert.deepEqual(splice('x😀y', 'x😃y'), { from: 1, remove: 2, insert: '😃' })
})

test('delayed updates wait for IME, preserve the caret and survive local undo', () => {
  const left = new Y.Doc(), right = new Y.Doc()
  left.getText('title').insert(0, 'ab')
  Y.applyUpdate(right, Y.encodeStateAsUpdate(left))
  const a = editor(left), b = editor(right)
  a.input.dispatchEvent(new Event('compositionstart'))
  a.type('ab語')
  a.input.setSelectionRange(3, 3)
  b.type('🙂ab')
  a.receive(Y.encodeStateAsUpdate(right))
  assert.equal(a.input.value, 'ab語')
  a.input.dispatchEvent(new Event('compositionend'))
  assert.equal(a.input.value, '🙂ab語')
  assert.equal(a.input.selectionStart, 5)
  a.input.dispatchEvent(Object.assign(new Event('keydown'), { key: 'z', ctrlKey: true }))
  assert.equal(a.input.value, '🙂ab')
})

test('concurrent randomized edits converge under reordered and duplicate delivery', () => {
  let seed = 2992
  const random = max => (seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) % max
  const docs = [new Y.Doc(), new Y.Doc()]
  const clients = docs.map(editor)
  const pending = []
  docs.forEach((doc, i) => doc.on('update', (bytes, origin) => {
    if (origin !== 'remote') pending.push(() => clients[1 - i].receive(bytes))
  }))
  for (let i = 0; i < 300; i++) {
    const { input, type } = clients[random(2)]
    const chars = Array.from(input.value)
    chars.splice(random(chars.length + 1), random(2), ['🌱', 'x', 'ø'][random(3)])
    type(chars.join(''))
    if (pending.length && random(3)) pending.splice(random(pending.length), 1)[0]()
    if (pending.length && random(4) === 0) pending[random(pending.length)]()
  }
  pending.reverse().forEach(deliver => deliver())
  assert.equal(clients[0].input.value, clients[1].input.value)
  clients.forEach(c => c.field.destroy())
})
