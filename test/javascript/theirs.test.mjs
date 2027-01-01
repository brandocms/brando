import assert from 'node:assert/strict'
import { afterEach, test } from 'node:test'
import { drawing, giveBack } from '../../assets/src/Presence/theirs.js'

const input = (value, id = 'title') => ({ id, value, isConnected: true, closest: () => null, contains(el) { return el === this } })

// What the page does with its inputs, and what each shows then
function page(...inputs) {
  globalThis.document = { activeElement: null, getElementById: id => inputs.find(el => el.id === id) }
  return {
    focus: el => { document.activeElement = el ?? null },
    give: (settled = () => true) => giveBack(settled, (el, value) => { el.value = value }),
  }
}

afterEach(() => { page().give() })

test('a colleague\'s text is shown when its editor leaves the input', () => {
  const title = input('by Ann')
  const { focus, give } = page(title)
  focus(title)
  drawing(title, 'by Bo')
  give()
  assert.equal(title.value, 'by Ann')
  focus()
  give()
  assert.equal(title.value, 'by Bo')
})

test('also when the card around the input was waiting for an answer, and LiveView drew a copy of it', () => {
  const title = input('by Ann')
  const { focus, give } = page(title)
  focus(title)
  drawing({ ...input('by Ann'), isConnected: false }, 'by Bo')
  focus()
  give()
  assert.equal(title.value, 'by Bo')
})

test('what its editor typed stays until the server has it, and then what the server drew last counts', () => {
  const title = input('by Ann')
  const { focus, give } = page(title)
  focus(title)
  // An echo of what was typed first
  drawing(title, 'by An')
  focus()
  give(() => false)
  assert.equal(title.value, 'by Ann')
  drawing(title, 'by Ann')
  give()
  assert.equal(title.value, 'by Ann')
})

test('what was typed over a colleague\'s text stays', () => {
  const title = input('by Ann')
  const { focus, give } = page(title)
  focus(title)
  drawing(title, 'by Bo')
  title.value = 'by Ann after all'
  focus()
  give()
  assert.equal(title.value, 'by Ann after all')
})

test('an input nobody is in, a block\'s, and one that is gone are left alone', () => {
  const [still, block, gone] = [input('still', 'still'), input('block', 'block'), input('gone', 'gone')]
  block.closest = selector => selector === '[data-block-uid]' ? {} : null
  const { focus, give } = page(still, block, gone)
  drawing(still, 'by Bo')
  for (const el of [block, gone]) {
    focus(el)
    drawing(el, 'by Bo')
  }
  gone.isConnected = false
  focus()
  give()
  assert.deepEqual([still.value, block.value, gone.value], ['still', 'block', 'gone'])
})
