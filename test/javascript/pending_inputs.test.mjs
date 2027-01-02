import { test } from 'node:test'
import assert from 'node:assert/strict'
import pendingInputs from '../../assets/src/Presence/pendingInputs.js'
import { agree, draw, write } from '../../assets/src/Presence/drawn.js'
import { forget, leave, note, own } from '../../assets/src/Presence/theirs.js'
import unstored, { samePlace } from '../../assets/src/Presence/unstored.js'

// What a block input does while another editor's changes arrive
// (`assets/src/Presence/pendingInputs.js`, #2992).

const block = {}

// `entry`: an entry form's rich text field, outside any block
function input(value, { richText = false, entry = false } = {}) {
  richText ||= entry
  const editor = { contains: el => el === editor.focus, dispatchEvent() {}, dataset: { tiptapType: entry ? 'rich_text' : 'block' } }
  return {
    tagName: 'INPUT',
    type: richText ? 'hidden' : 'text',
    value,
    editor,
    classList: { contains: name => richText && name === 'tiptap-text' },
    closest: sel => (sel === '[data-block-uid]' ? (entry ? null : block) : sel === '[phx-hook="Brando.TipTap"]' && richText ? editor : null),
    setAttribute() {},
    querySelectorAll: () => [],
  }
}

// `holds`: whether the page still holds what was typed in an input (`unstored.js`)
function setup() {
  const clock = { now: 1000, active: null, holds: () => true }
  const inputs = pendingInputs({ now: () => clock.now, activeElement: () => clock.active, holds: input => clock.holds(input) })
  return { clock, inputs }
}

const patch = (inputs, el, value) => {
  const to = { value, setAttribute(_name, v) { this.attribute = v } }
  inputs.patching(el, to)
  return to
}

test('a retained entry value keeps the public fingerprint displayed by that control through later patches', () => {
  const { clock, inputs } = setup()
  const el = input('Public')
  el.name = 'project[introduction]'
  el.dataset = { entryObserved: 'public' }
  el.closest = () => null
  clock.active = el
  const formData = new Map([[el.name, el.value]])
  const target = new EventTarget()
  target.elements = { namedItem: () => el }
  el.form = target

  for (const dataset of [{ entryObserved: 'another' }, {}]) {
    inputs.patching(el, { name: el.name, value: 'Incoming', dataset })
    el.dataset = dataset
    target.dispatchEvent(Object.assign(new Event('formdata'), { formData }))
    assert.equal(formData.get('__entry_observed[introduction]'), 'public')
  }

  clock.active = null
  const next = { name: el.name, value: 'Incoming', dataset: {} }
  inputs.patching(el, next)
  el.dataset = next.dataset
  formData.clear()
  target.dispatchEvent(Object.assign(new Event('formdata'), { formData }))
  assert.equal(target.brandoRetained.size, 0)
})

test("the server's answers to this editor's own keystrokes never come back when it leaves", () => {
  const { clock, inputs } = setup()
  const el = input('')
  clock.active = el

  el.value = 'Hello'
  inputs.typed(el)
  el.value = 'Hello world'
  clock.now = 1040
  inputs.typed(el)
  // the answer to "Hello" arrives after the last keystroke, then the one to
  // "Hello world"; LiveView keeps the focused input's value either way
  clock.now = 1050
  patch(inputs, el, 'Hello')
  clock.now = 1300
  patch(inputs, el, 'Hello world')

  clock.active = null
  clock.now = 2000
  inputs.left(el)
  assert.equal(el.value, 'Hello world')
})

test("an own answer that is not the latest is not taken, even without a later equal one", () => {
  const { clock, inputs } = setup()
  const el = input('')
  clock.active = el

  el.value = 'Hel'
  inputs.typed(el)
  el.value = 'Hello'
  clock.now = 1100
  inputs.typed(el)
  clock.now = 1200
  patch(inputs, el, 'Hel')

  clock.active = null
  inputs.left(el)
  assert.equal(el.value, 'Hello')
})

test("another editor's value is taken when this editor leaves without typing again", () => {
  const { clock, inputs } = setup()
  const el = input('Mine')
  clock.active = el
  inputs.typed(el)

  clock.now = 1500
  patch(inputs, el, 'Theirs')
  assert.equal(el.value, 'Mine')

  clock.active = null
  clock.now = 1600
  inputs.left(el)
  assert.equal(el.value, 'Theirs')
})

test("typing after another editor's value arrived keeps this editor's", () => {
  const { clock, inputs } = setup()
  const el = input('Mine')
  clock.active = el

  patch(inputs, el, 'Theirs')
  clock.now = 1100
  el.value = 'Mine, later'
  inputs.typed(el)

  clock.active = null
  inputs.left(el)
  assert.equal(el.value, 'Mine, later')
})

test('what an input had before its editor typed in it is not taken for a change when it is drawn again', () => {
  for (const richText of [false, true]) {
    const { clock, inputs } = setup()
    const el = input('', { richText })
    const use = on => {
      clock.active = on ? (richText ? {} : el) : null
      if (richText) el.editor.focus = clock.active
    }
    // drawn by an answer to something typed elsewhere in the block, then
    // typed in, and drawn so again by the next such answer
    patch(inputs, el, '')
    use(true)
    el.value = 'Mine'
    inputs.typed(el)
    clock.now += 50
    patch(inputs, el, '')
    use(false)
    inputs.left(el)
    assert.equal(el.value, 'Mine')

    // a colleague takes it out once the server has had it
    patch(inputs, el, 'Mine')
    use(true)
    clock.now += 50
    patch(inputs, el, '')
    use(false)
    inputs.left(el)
    assert.equal(el.value, '')
  }
})

test('nor is what an input was made with', () => {
  const { clock, inputs } = setup()
  const el = input('Before')
  el.defaultValue = 'Before'
  clock.active = el
  el.value = 'Mine'
  inputs.typed(el)
  clock.now += 50
  patch(inputs, el, 'Before')
  clock.active = null
  inputs.left(el)
  assert.equal(el.value, 'Mine')

  const rich = input('', { richText: true })
  rich.type = 'hidden'
  draw(rich, '<p>Before</p>')
  clock.active = {}
  rich.editor.focus = clock.active
  write(rich, '<p>Mine</p>')
  inputs.typed(rich)
  clock.now += 50
  patch(inputs, rich, '<p>Before</p>')
  clock.active = null
  rich.editor.focus = null
  inputs.left(rich)
  assert.equal(rich.value, '<p>Mine</p>')
})

// The server draws no block's own typing back: it says that it has it
test('a change back to that is taken once the server has said that it has what was typed', () => {
  const { clock, inputs } = setup()
  const el = input('Before')
  el.defaultValue = 'Before'
  clock.active = el
  patch(inputs, el, 'Before')
  el.value = 'Mine'
  inputs.typed(el)
  agree(el, 'Mine')
  clock.now += 50
  patch(inputs, el, 'Before')
  clock.active = null
  inputs.left(el)
  assert.equal(el.value, 'Before')

  const rich = input('', { richText: true })
  rich.type = 'hidden'
  draw(rich, '<p>Before</p>')
  clock.active = {}
  rich.editor.focus = clock.active
  patch(inputs, rich, '<p>Before</p>')
  write(rich, '<p>Mine</p>')
  inputs.typed(rich)
  agree(rich, '<p>Mine</p>')
  clock.now += 50
  patch(inputs, rich, '<p>Before</p>')
  clock.active = null
  rich.editor.focus = null
  inputs.left(rich)
  assert.equal(rich.value, '<p>Before</p>')
})

test("a colleague's value that was typed over is not taken when it is drawn again", () => {
  const { clock, inputs } = setup()
  const el = input('Before')
  el.defaultValue = 'Before'
  clock.active = el
  patch(inputs, el, 'Theirs')
  clock.now += 50
  el.value = 'Mine'
  inputs.typed(el)
  clock.now += 50
  patch(inputs, el, 'Theirs')
  clock.active = null
  inputs.left(el)
  assert.equal(el.value, 'Mine')
})

test("a colleague's value drawn twice is still taken", () => {
  const { clock, inputs } = setup()
  const el = input('Mine')
  clock.active = el
  patch(inputs, el, 'Theirs')
  clock.now += 50
  patch(inputs, el, 'Theirs')
  clock.active = null
  inputs.left(el)
  assert.equal(el.value, 'Theirs')
})

// The focus goes first, and `left` is called in a turn of its own
test('what was noted ends with the answer that comes as the input is left', () => {
  const { clock, inputs } = setup()
  const el = input('')
  clock.active = el
  el.value = 'Mine'
  inputs.typed(el)
  clock.now += 50
  patch(inputs, el, 'Theirs')
  clock.active = null
  patch(inputs, el, 'Mine')
  inputs.left(el)
  assert.equal(el.value, 'Mine')
})

test('a value equal to the input clears what was noted before it', () => {
  const { clock, inputs } = setup()
  const el = input('Mine')
  clock.active = el

  patch(inputs, el, 'Theirs')
  // the server ends up holding what is shown (this editor's change won)
  clock.now = 1100
  patch(inputs, el, 'Mine')

  clock.active = null
  inputs.left(el)
  assert.equal(el.value, 'Mine')
})

test("a rich text input keeps what was typed against an older own value, and notes another editor's", () => {
  const { clock, inputs } = setup()
  const el = input('', { richText: true })
  clock.active = {}
  el.editor.focus = clock.active

  el.value = '<p>Hello</p>'
  inputs.typed(el)
  el.value = '<p>Hello world</p>'
  inputs.typed(el)

  // however late, an own answer never replaces it
  clock.now = 5000
  const own = patch(inputs, el, '<p>Hello</p>')
  assert.equal(own.value, '<p>Hello world</p>')

  // another editor's value while typing is kept back, then taken on leaving
  clock.now = 5100
  el.value = '<p>Hello world!</p>'
  inputs.typed(el)
  clock.now = 5200
  const theirs = patch(inputs, el, '<p>Theirs</p>')
  assert.equal(theirs.value, '<p>Hello world!</p>')

  clock.active = null
  el.editor.focus = null
  clock.now = 5300
  inputs.left(el)
  assert.equal(el.value, '<p>Theirs</p>')
})

test('a page that is back takes what it had stored before the connection went, and no echo from before typing again', () => {
  const { clock, inputs } = setup()
  const el = input('<p>Saved</p>', { richText: true })
  clock.active = el.editor.focus = {}
  const type = value => { clock.now += 10; el.value = value; inputs.typed(el) }
  type('<p>Saved and more</p>')
  inputs.sent(el, { then: done => done() })

  clock.now += 10
  inputs.lost()
  // The saved entry first, then what the session has
  for (const value of ['<p>Saved</p>', '<p>Saved and more</p>']) {
    assert.equal(patch(inputs, el, value).value, value)
    el.value = value
  }

  type('<p>Saved and more here</p>')
  assert.equal(patch(inputs, el, '<p>Saved and more</p>').value, '<p>Saved and more here</p>')
})

// LiveView draws into a copy of a form or an input that waits for an answer, and the one on
// the page gets it after that
test('what the page holds goes in the copy that is drawn in while an answer is waited for', () => {
  const main = new EventTarget()
  const field = Object.assign(input('Saved, and in the gap'), { id: 'title', isConnected: true, form: main, dataset: { entryObserved: 'saved', ownText: '' } })
  const copy = Object.assign(input('Saved'), { id: 'title', isConnected: false, form: new EventTarget(), dataset: { entryObserved: 'saved' } })
  let waits = true
  const inputs = pendingInputs({ activeElement: () => null, onPage: id => id === 'title' ? field : null, unheard: el => waits && el === field })
  const to = { value: 'Saved', dataset: { entryObserved: 'another' }, setAttribute() {} }
  inputs.patching(copy, to)
  assert.equal(to.value, 'Saved, and in the gap')
  assert.equal(to.dataset.entryRetained, 'saved')
  assert.ok(main.brandoRetained, 'the form on the page sends what it was typed over')
  assert.ok('ownText' in to.dataset)
  waits = false
  assert.equal(patch(inputs, copy, "A colleague's").value, "A colleague's")
})

test('what the page was drawn with when it was back is nobody\'s change when it is drawn again', () => {
  const clock = { now: 1000, active: null }
  let waits = true
  const inputs = pendingInputs({ now: () => clock.now, activeElement: () => clock.active, unheard: () => waits })
  const el = Object.assign(input('Before'), { defaultValue: 'Before' })
  clock.active = el
  const draws = value => inputs.patching(el, { value, dataset: {}, setAttribute() {} })
  inputs.lost()
  clock.now += 10
  el.value = 'Hers'
  inputs.typed(el)
  draws('Saved')
  waits = false
  clock.now += 10
  // The answer to what was typed elsewhere in the block
  draws('Saved')
  clock.active = null
  inputs.left(el)
  assert.equal(el.value, 'Hers')
})

test('what was typed before the connection was lost is no echo of what is typed after it', () => {
  const { clock, inputs } = setup()
  const el = input('')
  clock.active = el
  const type = value => { clock.now += 10; el.value = value; inputs.typed(el) }
  for (const value of ['A', 'AB']) type(value)
  clock.now += 10
  inputs.lost()
  type('ABC')
  clock.now += 10
  patch(inputs, el, 'A')
  clock.active = null
  inputs.left(el)
  assert.equal(el.value, 'A', 'a colleague has set it back to that')
})

test('what was noted in a field before the connection was lost is not put in it after that', () => {
  const { clock, inputs } = setup()
  const el = input('')
  clock.active = el
  el.value = 'Mine'
  inputs.typed(el)
  clock.now += 10
  patch(inputs, el, 'Theirs')
  inputs.lost()
  clock.active = null
  inputs.left(el)
  assert.equal(el.value, 'Mine')
})

// A colleague has taken it out of the list
test('a choice that is not among the options any more leaves the server\'s', () => {
  const inputs = pendingInputs({ activeElement: () => null, unheard: () => true })
  const select = (values, ...chosen) => {
    const options = values.map(value => ({
      value, selected: chosen.includes(value), toggleAttribute(_name, on) { this.selected = on },
    }))
    return { tagName: 'SELECT', options, dataset: {}, get selectedOptions() { return options.filter(({ selected }) => selected) } }
  }
  const drawn = (from, to) => { inputs.patching(from, to); return to.selectedOptions.map(({ value }) => value) }
  assert.deepEqual(drawn(select(['a', 'b', 'c'], 'b'), select(['a', 'b', 'c'], 'c')), ['b'])
  assert.deepEqual(drawn(select(['a', 'b', 'c'], 'b'), select(['a', 'c'], 'c')), ['c'])
  assert.deepEqual(drawn(select(['a', 'b', 'c']), select(['a', 'b'], 'b')), [], 'none is a choice too')
})

test('what was noted in a field is no news once LiveView has drawn another value there itself', () => {
  const { clock, inputs } = setup()
  const el = input('')
  clock.active = el
  el.value = 'Typed'
  inputs.typed(el)
  // The answer to a change that was made before the typing
  clock.now += 10
  patch(inputs, el, '')
  // Its editor is elsewhere, and the answer to the typing is drawn before the page sees to that
  clock.active = null
  clock.now += 10
  patch(inputs, el, 'Typed')
  inputs.left(el)
  assert.equal(el.value, 'Typed')
})

test('inputs outside blocks and without the focus are left to LiveView', () => {
  const { clock, inputs } = setup()
  const outside = { ...input('Mine'), closest: () => null }
  clock.active = outside
  assert.equal(patch(inputs, outside, 'Theirs').value, 'Theirs')

  const unfocused = input('Mine')
  clock.active = null
  patch(inputs, unfocused, 'Theirs')
  inputs.left(unfocused)
  assert.equal(unfocused.value, 'Mine')
})

test("an entry's rich text keeps what its editor wrote while a reply to an earlier event arrives", () => {
  const { clock, inputs } = setup()
  const el = input('', { entry: true })
  clock.active = el.editor
  el.editor.focus = el.editor

  // The answer to a change made before the typing renders the field as the
  // server had it then, while the text waits on the input's debounce
  el.value = '<p>Typed</p>'
  inputs.typed(el)
  clock.now = 1100
  assert.equal(patch(inputs, el, '').value, '<p>Typed</p>')

  // The answer to its own earlier text, however late
  el.value = '<p>Typed more</p>'
  inputs.typed(el)
  clock.now = 60000
  const to = patch(inputs, el, '<p>Typed</p>')
  assert.equal(to.value, '<p>Typed more</p>')
  assert.equal(to.attribute, '<p>Typed more</p>')
})

function pushChange(inputs, target) {
  let reply
  const loadingComplete = new Promise(resolve => { reply = resolve })
  inputs.pushed({ target, detail: { eventType: 'change', loadingComplete } })
  return async () => { reply(); await loadingComplete }
}

test("an entry's rich text waits for the latest change reply even when an earlier edit had the same HTML", async () => {
  const { clock, inputs } = setup()
  const el = input('<p>AB</p>', { entry: true })
  clock.active = el.editor
  el.editor.focus = el.editor
  inputs.typed(el)
  const earlier = pushChange(inputs, el)

  // A second edit can return to the same text in the same clock tick.
  el.value = '<p>ABC</p>'
  inputs.typed(el)
  el.value = '<p>AB</p>'
  inputs.typed(el)
  patch(inputs, el, '<p>AB</p>')
  await earlier()
  assert.equal(patch(inputs, el, '<p>Other</p>').value, '<p>AB</p>')

  const latest = pushChange(inputs, el)
  clock.now = 60000
  assert.equal(patch(inputs, el, '<p>Other</p>').value, '<p>AB</p>')
  await latest()
  assert.equal(patch(inputs, el, '<p>Other</p>').value, '<p>Other</p>')
})

test("an entry's rich text takes a value the server has from elsewhere", async () => {
  const { clock, inputs } = setup()
  const el = input('', { entry: true })
  clock.active = el.editor
  el.editor.focus = el.editor
  el.value = '<p>Typed</p>'
  inputs.typed(el)
  const reply = pushChange(inputs, el)
  clock.now = 1100
  patch(inputs, el, '<p>Typed</p>')
  await reply()

  // The server has answered, so a restore wins, however soon it comes.
  clock.now = 1150
  assert.equal(patch(inputs, el, '<p>Restored</p>').value, '<p>Restored</p>')

  // An edit handed over from another tab, with the editor still focused
  clock.now = 60000
  assert.equal(patch(inputs, el, '').value, '')
})

test("a rich text that the server has kept apart stays until its editor has left it, however long ago that was", t => {
  t.after(leave)
  for (const entry of [true, false]) {
    const { clock, inputs } = setup()
    const el = Object.assign(input('<p>One</p>', { richText: true, entry }), { name: 'text', dataset: {}, getAttribute: () => null })
    clock.active = el.editor.focus = {}
    globalThis.document = { activeElement: clock.active }
    el.value = '<p>One, and</p>'
    inputs.typed(el)
    own(el)
    note(el, '<p>One, by Bo</p>')
    inputs.answered(el)
    clock.now += 60000
    assert.equal(patch(inputs, el, '<p>Another</p>').value, '<p>One, and</p>')
    leave()
    assert.equal(patch(inputs, el, '<p>Another</p>').value, '<p>Another</p>')
    forget(el)
  }
})

test("an entry's rich text takes the server's value once its editor is left", () => {
  const { clock, inputs } = setup()
  const el = input('<p>Typed</p>', { entry: true })
  inputs.typed(el)
  clock.active = null
  assert.equal(patch(inputs, el, '<p>Saved</p>').value, '<p>Saved</p>')
})

// A block element mounted again: a new element, whose inputs LiveView
// rendered from the server (#3850)
// rendered from the server, holding `inputs`: its own, and those of the
// blocks inside it, whose elements were made first
function blockElement(inputs) {
  const el = { querySelectorAll: () => inputs }
  inputs.forEach(input => (input.block ??= el))
  return el
}

// `value`: what the server rendered into it
function textInput(name, value, type = 'text') {
  const el = input(value)
  const closest = el.closest
  return Object.assign(el, {
    name,
    type,
    defaultValue: value,
    sent: [],
    closest(sel) { return sel === '[phx-hook="Brando.Block"]' ? this.block : closest(sel) },
    dispatchEvent(event) { this.sent.push([event.type, this.value]) },
    focus() { this.focused = true },
    setSelectionRange(start) {
      if (!['text', 'search', 'url', 'tel', 'password', 'textarea'].includes(this.type)) throw new Error('InvalidStateError')
      this.caret = start
    },
  })
}

test('text still on its way when its block mounts again is put back and sent from the new block', () => {
  const { clock, inputs } = setup()
  const name = textInput('child_block[vars][0][value]', 'Bob')
  const role = textInput('child_block[vars][1][value]', 'Developer')
  inputs.focused(name)
  name.value = 'Bobby'
  inputs.typed(name)

  // the element goes with the focus in it, before the debounce sends it
  clock.now = 1100
  inputs.went(blockElement([name, role]), 'uid')

  clock.now = 1300
  const newName = textInput('child_block[vars][0][value]', 'Bob')
  const newRole = textInput('child_block[vars][1][value]', 'Developer')
  inputs.came(blockElement([newName, newRole]), 'uid')

  assert.equal(newName.value, 'Bobby')
  assert.deepEqual(newName.sent, [['input', 'Bobby']])
  assert.equal(newName.focused, true)
  assert.equal(newName.caret, 5)
  // untouched, and nothing sent for it
  assert.deepEqual(newRole.sent, [])

  // once
  const again = textInput('child_block[vars][0][value]', 'Bob')
  inputs.came(blockElement([again]), 'uid')
  assert.equal(again.value, 'Bob')
})

test('a block mounted again with what was typed sends nothing, and the focus stays where it went', () => {
  const { clock, inputs } = setup()
  const name = textInput('child_block[vars][0][value]', 'Bob')
  name.value = 'Bobby'
  inputs.typed(name)
  // the editor left the field (a drag handle took the focus): its change was sent
  inputs.unfocused(name)
  inputs.focused({ tagName: 'BUTTON' })
  clock.now = 1500
  inputs.went(blockElement([name]), 'uid')

  const newName = textInput('child_block[vars][0][value]', 'Bobby')
  inputs.came(blockElement([newName]), 'uid')
  assert.deepEqual(newName.sent, [])
  assert.equal(newName.focused, undefined)
})

// Chrome takes the focus from an element as it takes it out of the page
test('an input that lost the focus as its block went gets it back in the new block', () => {
  const { clock, inputs } = setup()
  const name = textInput('child_block[vars][0][value]', 'Bob')
  inputs.focused(name)
  name.value = 'Bobby'
  inputs.typed(name)

  clock.now = 1100
  inputs.unfocused(name)
  inputs.went(blockElement([name]), 'uid')

  clock.now = 1300
  const newName = textInput('child_block[vars][0][value]', 'Bobby')
  inputs.came(blockElement([newName]), 'uid')
  assert.equal(newName.focused, true)
})

test('what the server has is not carried, nor anything to another block', () => {
  const { clock, inputs } = setup()
  const typedIn = () => {
    const name = textInput('child_block[vars][0][value]', 'Bob')
    name.value = 'Bobby'
    inputs.typed(name)
    return name
  }
  const shown = uid => {
    const name = textInput('child_block[vars][0][value]', 'Bob')
    inputs.came(blockElement([name]), uid)
    return name.value
  }

  // However long ago it was typed
  const kept = typedIn()
  clock.now = 60000
  inputs.went(blockElement([kept]), 'uid')
  assert.equal(shown('other'), 'Bob')
  assert.equal(shown('uid'), 'Bobby')

  clock.holds = () => false
  inputs.went(blockElement([typedIn()]), 'uid')
  assert.equal(shown('uid'), 'Bob')

  // The server has it by the time the block is back, as after an undo
  clock.holds = () => true
  inputs.went(blockElement([typedIn()]), 'uid')
  clock.holds = () => false
  assert.equal(shown('uid'), 'Bob')
})

// A multi block's children render inside its element, under the same input
// names as its own fields
test("a child block's text is carried to the child, never to its parent's field of the same name", () => {
  const { clock, inputs } = setup()
  const childVar = textInput('child_block[vars][0][value]', 'Bob')
  const child = blockElement([childVar])
  const parentVar = textInput('child_block[vars][0][value]', 'Heading')
  const parent = blockElement([parentVar, childVar])
  inputs.focused(childVar)
  childVar.value = 'Bobby'
  inputs.typed(childVar)

  clock.now = 1100
  inputs.went(parent, 'parent')
  inputs.went(child, 'child')
  // LiveView mounts the parent's hook first
  const newChildVar = textInput('child_block[vars][0][value]', 'Bob')
  const newChild = blockElement([newChildVar])
  const newParentVar = textInput('child_block[vars][0][value]', 'Heading')
  const newParent = blockElement([newParentVar, newChildVar])
  inputs.came(newParent, 'parent')
  assert.equal(newParentVar.value, 'Heading')
  assert.deepEqual(newParentVar.sent, [])
  assert.equal(newChildVar.value, 'Bob')

  inputs.came(newChild, 'child')
  assert.equal(newChildVar.value, 'Bobby')
  assert.deepEqual(newChildVar.sent, [['input', 'Bobby']])
})

test("text the server holds and another editor has since replaced is not put back over theirs", () => {
  const { clock, inputs } = setup()
  const name = textInput('child_block[vars][0][value]', 'Bob')
  clock.active = name
  inputs.focused(name)
  name.value = 'Bobby'
  inputs.typed(name)
  // the server has it, then another editor's change arrives
  clock.now = 1400
  patch(inputs, name, 'Bobby')
  clock.now = 1500
  patch(inputs, name, 'Robert')

  clock.now = 1600
  inputs.went(blockElement([name]), 'uid')
  clock.active = null
  const newName = textInput('child_block[vars][0][value]', 'Robert')
  inputs.came(blockElement([newName]), 'uid')
  assert.equal(newName.value, 'Robert')
  assert.deepEqual(newName.sent, [])
  assert.equal(newName.focused, true)
})

test("a change from another editor that comes with the move is not replaced", () => {
  const { clock, inputs } = setup()
  const name = textInput('child_block[vars][0][value]', 'Bob')
  name.value = 'Bobby'
  inputs.typed(name)
  clock.now = 1100
  inputs.went(blockElement([name]), 'uid')

  const newName = textInput('child_block[vars][0][value]', 'Robert')
  inputs.came(blockElement([newName]), 'uid')
  assert.equal(newName.value, 'Robert')
  assert.deepEqual(newName.sent, [])
})

test("a render of an earlier keystroke of this editor's is replaced", () => {
  const { clock, inputs } = setup()
  const name = textInput('child_block[vars][0][value]', 'Bob')
  name.value = 'Bobb'
  inputs.typed(name)
  name.value = 'Bobby'
  inputs.typed(name)
  clock.now = 1100
  inputs.went(blockElement([name]), 'uid')

  const newName = textInput('child_block[vars][0][value]', 'Bobb')
  inputs.came(blockElement([newName]), 'uid')
  assert.equal(newName.value, 'Bobby')
})

test('the focus goes along however long ago it was typed in, and with nothing typed', () => {
  const { clock, inputs } = setup()
  clock.holds = () => false
  const name = textInput('child_block[vars][0][value]', 'Bob')
  inputs.focused(name)
  clock.now = 60000
  inputs.went(blockElement([name]), 'uid')
  const newName = textInput('child_block[vars][0][value]', 'Robert')
  inputs.came(blockElement([newName]), 'uid')
  assert.equal(newName.focused, true)
  assert.equal(newName.value, 'Robert')
  assert.deepEqual(newName.sent, [])
})

test('the focus stays where it is when a block comes back later, as when a colleague puts it back', () => {
  for (const [later, focused] of [[300, true], [2000, undefined]]) {
    const { clock, inputs } = setup()
    const name = textInput('child_block[vars][0][value]', 'Bob')
    inputs.focused(name)
    inputs.went(blockElement([name]), 'uid')
    clock.now += later
    const newName = textInput('child_block[vars][0][value]', 'Bob')
    inputs.came(blockElement([newName]), 'uid')
    assert.equal(newName.focused, focused)
  }
})

test('what was typed in a row goes to that row, wherever it is in the block that is drawn anew', () => {
  const buffer = unstored(() => null)
  const clock = { active: null }
  const inputs = pendingInputs({
    now: () => 1000, activeElement: () => clock.active, holds: buffer.holds, where: buffer.where, samePlace,
  })
  // A table of two rows with a cell each, in the order `uids`
  const table = uids => {
    const form = { elements: [], getAttribute: name => ({ 'phx-change': 'validate_block', id: 'child_block_form-b1' })[name] }
    form.elements.namedItem = name => form.elements.find(el => el.name === name) ?? null
    const cells = uids.map((uid, i) => {
      const row = `child_block[table_rows][${i}]`
      const cell = Object.assign(textInput(`${row}[vars][0][value]`, 'Saved'), { form, hasAttribute: () => false })
      form.elements.push({ name: `${row}[sync_uid]`, value: uid, form }, { name: `${row}[vars][0][key]`, value: 'name', form }, cell)
      return cell
    })
    return { cells, block: blockElement(cells) }
  }
  const type = (cell, value, stamp) => {
    cell.value = value
    inputs.typed(cell)
    buffer.typed(cell, stamp)
  }

  const before = table(['one', 'two', 'gone'])
  type(before.cells[0], 'In one', 's:1')
  inputs.focused(before.cells[1])
  type(before.cells[1], 'In two', 's:2')
  type(before.cells[2], 'In one that is gone', 's:3')
  inputs.went(before.block, 'b1')

  const after = table(['two', 'one', 'new'])
  inputs.came(after.block, 'b1')
  assert.deepEqual(after.cells.map(({ value }) => value), ['In two', 'In one', 'Saved'])
  assert.deepEqual(after.cells.map(({ sent }) => sent.length), [1, 1, 0])
  assert.deepEqual(after.cells.map(({ focused }) => focused), [true, undefined, undefined])
})

test('what was typed in one of two variables with the same key is put in neither, and goes by itself', () => {
  const buffer = unstored(() => null)
  const inputs = pendingInputs({ now: () => 1000, activeElement: () => null, holds: buffer.holds, where: buffer.where, samePlace })
  // In a block that has moved they have no ids
  const variables = ids => {
    const form = { elements: [], getAttribute: name => ({ 'phx-change': 'validate_block', id: 'child_block_form-b1' })[name] }
    form.elements.namedItem = name => form.elements.find(el => el.name === name) ?? null
    return [0, 1].map(i => {
      const row = `child_block[vars][${i}]`
      const value = Object.assign(textInput(`${row}[value]`, 'Saved'), { form, hasAttribute: () => false })
      form.elements.push({ name: `${row}[key]`, value: 'name', form }, value)
      if (ids) form.elements.push({ name: `${row}[id]`, value: ids[i], form })
      return value
    })
  }
  const before = variables(['7', '8'])
  before[1].value = 'Hers'
  inputs.typed(before[1])
  buffer.typed(before[1], 's:1')
  inputs.went(blockElement(before), 'b1')
  before[1].isConnected = false

  const after = variables()
  inputs.came(blockElement(after), 'b1')
  assert.deepEqual(after.map(({ value, sent }) => [value, sent.length]), [['Saved', 0], ['Saved', 0]])
  assert.deepEqual(buffer.left().inputs.map(({ value }) => value), ['Hers'])
})

test('the focus goes back to a carried number field, which has no caret to set', () => {
  const { clock, inputs } = setup()
  const opacity = textInput('child_block[data][opacity]', '1', 'number')
  inputs.focused(opacity)
  opacity.value = '0.5'
  inputs.typed(opacity)
  clock.now = 1100
  inputs.went(blockElement([opacity]), 'uid')

  const newOpacity = textInput('child_block[data][opacity]', '1', 'number')
  inputs.came(blockElement([newOpacity]), 'uid')
  assert.equal(newOpacity.value, '0.5')
  assert.equal(newOpacity.focused, true)
  assert.equal(newOpacity.caret, undefined)
})

test("rich text still on its way is put back in the new block's input and shown by its editor", () => {
  const { clock, inputs } = setup()
  const richText = blockRichText('<p>Old</p>')
  richText.value = '<p>Old and new</p>'
  inputs.typed(richText)
  clock.now = 1100
  inputs.went(blockElement([richText]), 'uid')

  const newRichText = blockRichText('<p>Old</p>')
  inputs.came(blockElement([newRichText]), 'uid')
  assert.equal(newRichText.value, '<p>Old and new</p>')
  assert.deepEqual(newRichText.sent, [['input', '<p>Old and new</p>']])
  assert.deepEqual(newRichText.editor.events, ['brando:tiptap:sync'])
  assert.equal(newRichText.focused, undefined)
})

// A block's rich text field: a hidden input, whose value property is its
// value attribute
function blockRichText(value) {
  const el = textInput('child_block[data][text]', value, 'hidden')
  const closest = el.closest
  el.classList = { contains: name => name === 'tiptap-text' }
  el.editor.events = []
  el.editor.dispatchEvent = event => el.editor.events.push(event.type)
  el.closest = function (sel) { return sel === '[phx-hook="Brando.TipTap"]' ? this.editor : closest.call(this, sel) }
  Object.defineProperty(el, 'defaultValue', { get() { return this.value } })
  return el
}

// What the server rendered while this editor was elsewhere is what the new
// block is compared with, not a render from an earlier visit
test('text typed after coming back to a field is carried over renders from while it was elsewhere', () => {
  const { clock, inputs } = setup()
  const name = textInput('child_block[vars][0][value]', 'B')
  clock.active = name
  inputs.focused(name)
  name.value = 'Bob'
  inputs.typed(name)
  patch(inputs, name, 'Bob')

  // left, and the server's value moves on meanwhile
  clock.active = null
  inputs.left(name)
  patch(inputs, name, 'Bobb')
  name.value = name.defaultValue = 'Bobb'

  // back, typing, and the block mounts again before the debounce
  clock.now = 1500
  clock.active = name
  inputs.focused(name)
  name.value = 'Bobby'
  inputs.typed(name)
  clock.now = 1600
  inputs.went(blockElement([name]), 'uid')
  clock.active = null

  const newName = textInput('child_block[vars][0][value]', 'Bobb')
  inputs.came(blockElement([newName]), 'uid')
  assert.equal(newName.value, 'Bobby')
})

test("rich text left before its echo is not put back over another editor's newer text", () => {
  const { clock, inputs } = setup()
  const richText = blockRichText('<p>A</p>')
  richText.value = '<p>A1</p>'
  inputs.typed(richText)

  // its editor left; another editor's text arrives through ordinary patches
  inputs.left(richText)
  clock.now = 1200
  patch(inputs, richText, '<p>B1</p>')
  richText.value = '<p>B1</p>'

  clock.now = 1400
  inputs.went(blockElement([richText]), 'uid')
  const newRichText = blockRichText('<p>B2</p>')
  inputs.came(blockElement([newRichText]), 'uid')
  assert.equal(newRichText.value, '<p>B2</p>')
  assert.deepEqual(newRichText.sent, [])
})

test('what was typed in a block of the entry is not carried to that block of a working copy', () => {
  const { inputs } = setup()
  const block = () => {
    const name = textInput('child_block[vars][0][value]', 'Bob')
    const el = blockElement([name])
    inputs.came(el, 'uid')
    return { el, name }
  }
  const [first, late] = [block(), block()]
  for (const { name } of [first, late]) {
    name.value = 'Bobby'
    inputs.typed(name)
  }

  inputs.went(first.el, 'uid')
  inputs.turned()
  const { name, el } = block()
  assert.equal(name.value, 'Bob')

  // its hook is destroyed when the copy is there already
  inputs.went(late.el, 'uid')
  assert.equal(block().name.value, 'Bob')

  // in the copy it is as before
  name.value = 'Bobby'
  inputs.typed(name)
  inputs.went(el, 'uid')
  assert.equal(block().name.value, 'Bobby')
})

test('nothing is carried to the next page', () => {
  const { inputs } = setup()
  const field = textInput('name', '')
  field.value = 'one'
  inputs.typed(field)
  inputs.went(blockElement([field]), 'uid')
  inputs.clear()
  const again = textInput('name', '')
  inputs.came(blockElement([again]), 'uid')
  assert.equal(again.value, '')
})
