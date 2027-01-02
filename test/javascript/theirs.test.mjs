import assert from 'node:assert/strict'
import { afterEach, test } from 'node:test'
import { drawing, forget, giveBack, leave, lost, note, own, typedSince } from '../../assets/src/Presence/theirs.js'

const attributes = (attrs = { 'phx-debounce': '120' }) =>
  ({ attrs, getAttribute(name) { return this.attrs[name] ?? null }, setAttribute(name, value) { this.attrs[name] = String(value) } })
const input = value =>
  ({ ...attributes(), name: 'title', value, defaultValue: value, dataset: {}, isConnected: true, closest: () => null, contains(el) { return el === this } })

// The input as the server has it
const server = value => ({ ...attributes(), value, defaultValue: value, dataset: {}, closest: () => null })
// LiveView's copy of it, in one of a card or a form that waits for an answer. What the server
// draws goes in that, and with the answer in the page
const copy = el => ({ ...el, attrs: { ...el.attrs }, dataset: { ...el.dataset }, isConnected: false })

// As LiveView does: the input with the focus keeps its text, and gets the attributes
function draw(from, to) {
  drawing(from, to)
  Object.assign(from, { attrs: { ...to.attrs }, dataset: { ...to.dataset } })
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
    focus: el => {
      leave()
      document.activeElement = el ?? null
    },
    give: (settled = () => true) => giveBack(settled, (el, value) => { el.value = value }),
  }
}

afterEach(() => { page().give() })

// As `show` in `draftRecovery.js`
const show = (el, value) => {
  if (typedSince(el)) return false
  Object.assign(el, { value, defaultValue: value })
  return true
}

test('an input that nobody has typed in shows a colleague\'s text, with the cursor in it', () => {
  for (const block of [null, {}]) {
    const title = input('')
    title.closest = selector => selector === '[data-block-uid]' ? block : null
    const { focus, give } = page()
    focus(title)
    drawing(title, server('by Bo'), show)
    assert.equal(title.value, 'by Bo')

    // Typed in, until its editor has left it
    type(title, 'by Ann')
    drawing(title, server('by Bo, again'), show)
    assert.equal(title.value, 'by Ann')
    focus()
    give()
    focus(title)
    drawing(title, server('by Bo, at last'), show)
    assert.equal(title.value, 'by Bo, at last')
  }
})

test('what is typed over a colleague\'s text goes out once its editor pauses, and any other at once', () => {
  const title = input('')
  const waits = () => title.getAttribute('phx-debounce')
  const { focus } = page()
  focus(title)
  type(title, 'by Ann')
  draw(title, server('by Bo'))
  assert.equal(waits(), '1000')
  draw(title, server('by Bo'))
  assert.equal(waits(), '1000')
  draw(title, server('by Ann'))
  assert.equal(waits(), '120')

  // The server has kept it apart, and draws nothing
  note(title, 'by Bo')
  assert.equal(waits(), '1000')
  // One that goes out when it is left
  title.setAttribute('phx-debounce', 'blur')
  note(title, 'by Bo')
  assert.equal(waits(), 'blur')
})

// The input has the focus all the while, and the browser says that it has lost it
test('its editor has left it with the window', () => {
  const title = input('')
  const { focus, give } = page()
  focus(title)
  type(title, 'by Ann')
  drawing(title, server('by Bo'), show)
  leave()
  // The server hasn't what was typed yet
  give(() => false)
  assert.equal(title.value, 'by Ann')
  give()
  assert.equal(title.value, 'by Bo')
  drawing(title, server('by Bo, again'), show)
  assert.equal(title.value, 'by Bo, again')
})

test('a colleague\'s text is shown when its editor leaves the input', () => {
  const title = input('')
  const { focus, give } = page()
  focus(title)
  type(title, 'by Ann')
  drawing(title, server('by Bo'), show)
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

test('an input nobody is in and one that is gone are left alone', () => {
  const [still, gone] = [input('still'), input('gone')]
  const { focus, give } = page()
  drawing(still, server('by Bo'))
  focus(gone)
  drawing(gone, server('by Bo'))
  gone.isConnected = false
  focus()
  give()
  assert.deepEqual([still.value, gone.value], ['still', 'gone'])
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
