import assert from 'node:assert/strict'
import { afterEach, test } from 'node:test'
import { drawing, forget, giveBack, lost, own } from '../../assets/src/Presence/theirs.js'

const input = value =>
  ({ value, defaultValue: value, dataset: {}, isConnected: true, closest: () => null, contains(el) { return el === this } })

// The input as the server has it
const server = value => ({ value, defaultValue: value, dataset: {}, closest: () => null })
// LiveView's copy of it, in one of a card or a form that waits for an answer. What the server
// draws goes in that, and with the answer in the page
const copy = el => ({ ...el, dataset: { ...el.dataset }, isConnected: false })

// As LiveView does: the input with the focus keeps its text, and gets the attributes
function draw(from, to) {
  drawing(from, to)
  from.dataset = { ...to.dataset }
  if (from !== document.activeElement) Object.assign(from, { value: to.value, defaultValue: to.defaultValue })
}

function type(el, value) {
  el.value = value
  own(el)
}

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
  const title = input('')
  const { focus, give } = page()
  focus(title)
  type(title, 'by Ann')
  const copied = copy(title)
  draw(copied, server('by Bo'))
  draw(title, copied)
  assert.equal(title.value, 'by Ann')
  focus()
  give()
  assert.equal(title.value, 'by Bo')
})

test('what the server has drawn nothing in meanwhile goes on as it is when the answer comes', () => {
  const title = input('')
  const { focus, give } = page()
  focus(title)
  // Ann has typed nothing, and then something
  for (const typed of ['', 'by Ann']) {
    if (typed) type(title, typed)
    draw(title, server('by Bo'))
    draw(title, copy(title))
  }
  // It has been shown since the copy was made
  const copied = copy(title)
  focus()
  give()
  draw(title, copied)
  assert.equal(title.value, 'by Bo')

  // A letter that was in the copy has been deleted
  focus(title)
  type(title, 'by Box')
  const late = copy(title)
  type(title, 'by Bo')
  draw(title, late)
  focus()
  give()
  assert.equal(title.value, 'by Bo')
})

// It can be one that the server has put in the copy, there or in the place of another, and one
// in a portal, which LiveView draws from a copy of its own
test('what its editor hasn\'t typed in has what the server says', () => {
  const name = input('Editors')
  const { focus, give } = page()
  const added = copy(input(''))
  draw(name, added)
  assert.deepEqual([name.value, name.defaultValue], ['', ''])

  focus(name)
  type(name, 'Edi')
  draw(name, { ...added, value: 'Writers', defaultValue: 'Writers' })
  focus()
  give()
  assert.equal(name.value, 'Writers')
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

test('what was noted before the connection was lost is not shown after it', () => {
  const title = input('')
  const { focus, give } = page()
  focus(title)
  type(title, 'by A')
  type(title, 'by Ann')
  drawing(title, server('by A'))
  lost()
  focus()
  give()
  assert.equal(title.value, 'by Ann')
})
