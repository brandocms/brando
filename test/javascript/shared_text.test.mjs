import test from 'node:test'
import assert from 'node:assert/strict'
import * as Y from '../../assets/node_modules/yjs/dist/yjs.mjs'
import { plainText, splice } from '../../assets/src/Presence/plainText.js'

function textInput(value = '') {
  return Object.assign(new EventTarget(), {
    value, selectionStart: 0, selectionEnd: 0,
    setSelectionRange(start, end) { this.selectionStart = start; this.selectionEnd = end },
  })
}

function editor(doc) {
  const input = textInput()
  const field = plainText(input)
  field.bind(doc, 'title', null, Y)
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

test("a colleague's typing is what the server has in the input, also in the one with the focus", () => {
  const left = new Y.Doc(), right = new Y.Doc()
  left.getText('title').insert(0, 'ab')
  Y.applyUpdate(right, Y.encodeStateAsUpdate(left))
  const a = editor(left), b = editor(right)
  b.type('ab by a colleague')
  a.receive(Y.encodeStateAsUpdate(right))
  assert.deepEqual([a.input.value, a.input.defaultValue], ['ab by a colleague', 'ab by a colleague'])
  a.type('ab by a colleague, and hers')
  assert.equal(a.input.defaultValue, 'ab by a colleague')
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

test('deleting opposite ends of repeated text removes different items and undo restores only my item', () => {
  const left = new Y.Doc(), right = new Y.Doc()
  left.getText('title').insert(0, 'aaaa')
  Y.applyUpdate(right, Y.encodeStateAsUpdate(left))
  const a = editor(left), b = editor(right)
  for (const [client, at, inputType] of [[a, 0, 'deleteContentForward'], [b, 4, 'deleteContentBackward']]) {
    client.input.setSelectionRange(at, at)
    client.input.dispatchEvent(Object.assign(new Event('beforeinput'), { inputType }))
    client.type('aaa')
  }
  a.receive(Y.encodeStateAsUpdate(right))
  b.receive(Y.encodeStateAsUpdate(left))
  assert.equal(a.input.value, 'aa')
  assert.equal(b.input.value, 'aa')
  a.input.dispatchEvent(Object.assign(new Event('keydown'), { key: 'z', ctrlKey: true }))
  b.receive(Y.encodeStateAsUpdate(left))
  assert.equal(b.input.value, 'aaa')
})

test('typing before bind targets only text present at focus', () => {
  const doc = new Y.Doc()
  doc.getText('title').insert(0, 'Zabc')
  const input = Object.assign(new EventTarget(), { value: 'abc' })
  const field = plainText(input)
  input.value = 'q'
  field.bind(doc, 'title', null, Y)
  assert.equal(input.value, 'Zq')
})

// For what holds the typing until it is stored, and a slug beside the title
test('an undo and a redo that change the text are typing, and one that changes nothing is none', () => {
  const doc = new Y.Doc()
  doc.getText('title').insert(0, 'ab')
  const a = editor(doc)
  const heard = []
  a.input.addEventListener('input', () => heard.push(a.input.value))
  const press = shiftKey => a.input.dispatchEvent(Object.assign(new Event('keydown'), { key: 'z', ctrlKey: true, shiftKey }))
  press(false)
  a.type('abc')
  press(false)
  press(false)
  press(true)
  press(true)
  assert.deepEqual(heard, ['ab', 'abc'])
})

// A textarea has one kind of line break, and a stored text can have another
test('a redo is there after the undo of typing in a text with other line breaks', () => {
  const doc = new Y.Doc()
  doc.getText('title').insert(0, 'a\r\nb')
  let value = ''
  const input = textInput()
  Object.defineProperty(input, 'value', { get: () => value, set: text => { value = text.replace(/\r\n/g, '\n') } })
  const field = plainText(input)
  field.bind(doc, 'title', null, Y)
  input.addEventListener('input', () => field.input())
  const press = shiftKey => input.dispatchEvent(Object.assign(new Event('keydown'), { key: 'z', ctrlKey: true, shiftKey }))
  input.value = 'a\nbc'
  field.input()
  press(false)
  assert.equal(input.value, 'a\nb')
  press(true)
  assert.equal(input.value, 'a\nbc')
  field.destroy()
})

test('a pending bind uses both deletion ranges and undo only restores the waiting editor’s item', () => {
  for (const [at, peer] of [[0, 3], [3, 0], [0, 0]]) {
    const input = textInput('aaaa')
    input.setSelectionRange(at, at)
    const field = plainText(input)
    input.dispatchEvent(Object.assign(new Event('beforeinput'), { inputType: 'deleteContentForward' }))
    input.value = 'aaa'
    field.input()
    const doc = new Y.Doc()
    doc.getText('title').insert(0, 'aaa')
    field.bind(doc, 'title', [peer, 1], Y)
    assert.equal(input.value, at === peer ? 'aaa' : 'aa')
    input.dispatchEvent(Object.assign(new Event('keydown'), { key: 'z', ctrlKey: true }))
    assert.equal(input.value, 'aaa')
    field.destroy()
  }
})

test('an IME composition started before bind finishes before merging the peer edit', () => {
  const input = Object.assign(new EventTarget(), { value: 'ab' })
  const field = plainText(input)
  input.dispatchEvent(new Event('compositionstart'))
  input.value = 'abご'
  field.input()
  const doc = new Y.Doc()
  doc.getText('title').insert(0, '🙂ab')
  field.bind(doc, 'title', null, Y)
  assert.equal(input.value, 'abご')
  input.value = 'ab語'
  input.dispatchEvent(new Event('compositionend'))
  assert.equal(input.value, '🙂ab語')
  field.destroy()
})
