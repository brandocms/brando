import assert from 'node:assert/strict'
import { afterEach, test } from 'node:test'
import { drawing, forget, giveBack } from '../../assets/src/Presence/theirs.js'

const input = value => ({ value, isConnected: true, closest: () => null, contains(el) { return el === this } })

// What the server sends, and an input of the copy that LiveView has of a card or a form
// that waits for an answer: it draws in that, and then what is in the page from it
const server = value => ({ value, getRootNode: () => ({ nodeType: 11 }) })
const copy = value => ({ ...input(value), isConnected: false, getRootNode: () => ({ nodeType: 1 }) })

// What the page does with its inputs, and what each shows then
function page() {
  globalThis.document = { activeElement: null }
  return {
    focus: el => { document.activeElement = el ?? null },
    give: (settled = () => true) => giveBack(settled, (el, value) => { el.value = value }),
  }
}

afterEach(() => { page().give() })

test('a colleague\'s text is shown when its editor leaves the input', () => {
  const title = input('by Ann')
  const { focus, give } = page()
  focus(title)
  drawing(title, server('by Bo'))
  give()
  assert.equal(title.value, 'by Ann')
  focus()
  give()
  assert.equal(title.value, 'by Bo')
})

test('also when what is around the input was waiting for an answer', () => {
  const title = input('by Ann')
  const { focus, give } = page()
  focus(title)
  const copied = copy('by Ann')
  drawing(copied, server('by Bo'))
  copied.value = 'by Bo'
  drawing(title, copied)
  focus()
  give()
  assert.equal(title.value, 'by Bo')
})

test('what the server has drawn nothing in meanwhile goes on as it is when the answer comes', () => {
  const title = input('by Ann')
  const { focus, give } = page()
  focus(title)
  drawing(title, server('by Bo'))
  drawing(title, copy('by Ann'))
  focus()
  give()
  assert.equal(title.value, 'by Bo')

  // It has been shown, or typed in, since the copy was made
  const copied = copy('by Ann')
  drawing(title, copied)
  assert.equal(copied.value, 'by Bo')
  focus(title)
  drawing(title, copy('by Box'))
  focus()
  give()
  assert.equal(title.value, 'by Bo')
})

test('a colleague\'s text is not shown in another entry', () => {
  const title = input('by Ann')
  const { focus, give } = page()
  focus(title)
  drawing(title, server('by Bo'))
  forget(title)
  focus()
  give()
  assert.equal(title.value, 'by Ann')
})

test('what its editor typed stays until the server has it, and then what the server drew last counts', () => {
  const title = input('by Ann')
  const { focus, give } = page()
  focus(title)
  // An echo of what was typed first
  drawing(title, server('by An'))
  focus()
  give(() => false)
  assert.equal(title.value, 'by Ann')
  drawing(title, server('by Ann'))
  give()
  assert.equal(title.value, 'by Ann')
})

test('what was typed over a colleague\'s text stays', () => {
  const title = input('by Ann')
  const { focus, give } = page()
  focus(title)
  drawing(title, server('by Bo'))
  title.value = 'by Ann after all'
  focus()
  give()
  assert.equal(title.value, 'by Ann after all')
})

test('an input nobody is in, a block\'s, and one that is gone are left alone', () => {
  const [still, block, gone] = [input('still'), input('block'), input('gone')]
  block.closest = selector => selector === '[data-block-uid]' ? {} : null
  const { focus, give } = page()
  drawing(still, server('by Bo'))
  for (const el of [block, gone]) {
    focus(el)
    drawing(el, server('by Bo'))
  }
  gone.isConnected = false
  focus()
  give()
  assert.deepEqual([still.value, block.value, gone.value], ['still', 'block', 'gone'])
})
