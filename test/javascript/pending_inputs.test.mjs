import { test } from 'node:test'
import assert from 'node:assert/strict'
import pendingInputs from '../../assets/src/Presence/pendingInputs.js'
import { forget, leave, note, own } from '../../assets/src/Presence/theirs.js'
import unstored, { samePlace } from '../../assets/src/Presence/unstored.js'

// What is typed while LiveView patches the page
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

function setup() {
  const clock = { now: 1000, active: null }
  const buffer = unstored(() => null)
  const inputs = pendingInputs({
    now: () => clock.now, activeElement: () => clock.active, heldIn: buffer.heldIn, where: buffer.where, samePlace,
  })
  let stamps = 0
  const type = (input, value) => {
    input.value = value
    inputs.typed(input)
    buffer.typed(input, `s:${++stamps}`)
  }
  // The server has had it, and has stored it if it says so
  const push = (input, stored) => {
    const number = buffer.number()
    buffer.sent(number, { input })
    if (stored) buffer.stored(number)
  }
  return { clock, buffer, inputs, type, push }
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

test('a page that is back takes what it had stored before the connection went, and no echo from before typing again', () => {
  const { clock, inputs } = setup()
  const el = input('<p>Saved</p>', { entry: true })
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

test('inputs outside blocks and without the focus are left to LiveView', () => {
  const { clock, inputs } = setup()
  const outside = { ...input('Mine'), closest: () => null }
  clock.active = outside
  assert.equal(patch(inputs, outside, 'Theirs').value, 'Theirs')

  const unfocused = input('Mine')
  clock.active = null
  assert.equal(patch(inputs, unfocused, 'Theirs').value, 'Theirs')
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
  const { clock, inputs } = setup()
  const el = Object.assign(input('<p>One</p>', { entry: true }), { name: 'text', dataset: {}, getAttribute: () => null })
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
})

test("an entry's rich text takes the server's value once its editor is left", () => {
  const { clock, inputs } = setup()
  const el = input('<p>Typed</p>', { entry: true })
  inputs.typed(el)
  clock.active = null
  assert.equal(patch(inputs, el, '<p>Saved</p>').value, '<p>Saved</p>')
})

// A block element mounted again: a new element, whose inputs LiveView
// rendered from the server, holding `inputs`: its own, and those of the
// blocks inside it, whose elements were made first
function blockElement(inputs, uid = 'uid') {
  const el = { querySelectorAll: () => inputs }
  const form = { elements: inputs.filter(input => !input.block), getAttribute: name => ({ 'phx-change': 'validate_block', id: `child_block_form-${uid}` })[name] }
  form.elements.namedItem = name => form.elements.find(el => el.name === name) ?? null
  for (const input of form.elements) Object.assign(input, { block: el, form: input.form ?? form })
  return el
}

// Its element is taken out of the page
const went = (inputs, el, uid = 'uid') => {
  el.querySelectorAll().forEach(input => { input.isConnected = false })
  inputs.went(el, uid)
}

// `value`: what the server rendered into it
function textInput(name, value, type = 'text') {
  const el = input(value)
  const closest = el.closest
  return Object.assign(el, {
    name,
    type,
    defaultValue: value,
    dataset: {},
    sent: [],
    hasAttribute: () => false,
    closest(sel) { return sel === '[phx-hook="Brando.Block"]' ? this.block : ['[data-list][data-card]', '[data-block-field]', '[data-table-row-key], [data-list-row-key]'].includes(sel) ? null : closest(sel) },
    dispatchEvent(event) { this.sent.push([event.type, this.value]) },
    focus() { this.focused = true },
    setSelectionRange(start) {
      if (!['text', 'search', 'url', 'tel', 'password', 'textarea'].includes(this.type)) throw new Error('InvalidStateError')
      this.caret = start
    },
  })
}

// Block `uid` with one input
function oneText(value, uid) {
  const text = textInput('child_block[vars][0][value]', value)
  return { text, el: blockElement([text], uid) }
}

test('text still on its way when its block mounts again is put back and sent from the new block', () => {
  const { clock, buffer, inputs, type, push } = setup()
  const block = () => {
    const [name, role] = [['0', 'Bob'], ['1', 'Developer']].map(([i, value]) => textInput(`child_block[vars][${i}][value]`, value))
    return { name, role, el: blockElement([name, role]) }
  }
  const before = block()
  inputs.focused(before.name)
  type(before.name, 'Bobby')

  // the element goes with the focus in it, before the debounce sends it
  clock.now = 1100
  went(inputs, before.el)

  clock.now = 1300
  const { name, role, el } = block()
  inputs.came(el, 'uid')
  assert.equal(name.value, 'Bobby')
  assert.deepEqual(name.sent, [['input', 'Bobby']])
  assert.equal(name.focused, true)
  assert.equal(name.caret, 5)
  // untouched, and nothing sent for it
  assert.deepEqual(role.sent, [])

  // until the server has it, as after an undo
  buffer.typed(name, 's:0')
  push(name, true)
  went(inputs, el)
  const again = block()
  inputs.came(again.el, 'uid')
  assert.equal(again.name.value, 'Bob')
})

test('a block mounted again with what was typed sends nothing, and the focus stays where it went', () => {
  const { clock, inputs, type, push } = setup()
  const before = oneText('Bob')
  type(before.text, 'Bobby')
  // the editor left the field (a drag handle took the focus): its change was sent
  push(before.text)
  inputs.unfocused(before.text)
  inputs.focused({ tagName: 'BUTTON' })
  clock.now = 1500
  went(inputs, before.el)

  const after = oneText('Bobby')
  inputs.came(after.el, 'uid')
  assert.deepEqual(after.text.sent, [])
  assert.equal(after.text.focused, undefined)
})

// Chrome takes the focus from an element as it takes it out of the page
test('an input that lost the focus as its block went gets it back in the new block', () => {
  const { clock, inputs, type } = setup()
  const before = oneText('Bob')
  inputs.focused(before.text)
  type(before.text, 'Bobby')

  clock.now = 1100
  inputs.unfocused(before.text)
  went(inputs, before.el)

  clock.now = 1300
  const after = oneText('Bobby')
  inputs.came(after.el, 'uid')
  assert.equal(after.text.focused, true)
})

test('what was typed in a block goes on in that block alone, however long ago it was', () => {
  const { clock, inputs, type } = setup()
  const before = oneText('Bob')
  type(before.text, 'Bobby')
  clock.now = 60000
  went(inputs, before.el)
  for (const [uid, value] of [['other', 'Bob'], ['uid', 'Bobby']]) {
    const after = oneText('Bob', uid)
    inputs.came(after.el, uid)
    assert.equal(after.text.value, value)
  }
})

// A multi block's children render inside its element, under the same input
// names as its own fields
test("a child block's text is carried to the child, never to its parent's field of the same name", () => {
  const { clock, inputs, type } = setup()
  const blocks = () => {
    const child = oneText('Bob', 'child')
    const heading = textInput('child_block[vars][0][value]', 'Heading')
    return { child, heading, parent: blockElement([heading, child.text], 'parent') }
  }
  const before = blocks()
  inputs.focused(before.child.text)
  type(before.child.text, 'Bobby')

  clock.now = 1100
  went(inputs, before.parent, 'parent')
  went(inputs, before.child.el, 'child')
  // LiveView mounts the parent's hook first
  const { child, heading, parent } = blocks()
  inputs.came(parent, 'parent')
  assert.equal(heading.value, 'Heading')
  assert.deepEqual(heading.sent, [])
  assert.equal(child.text.value, 'Bob')

  inputs.came(child.el, 'child')
  assert.equal(child.text.value, 'Bobby')
  assert.deepEqual(child.text.sent, [['input', 'Bobby']])
})

test("text the server holds and another editor has since replaced is not put back over theirs", () => {
  const { clock, inputs, type, push } = setup()
  const before = oneText('Bob')
  clock.active = before.text
  inputs.focused(before.text)
  type(before.text, 'Bobby')
  push(before.text)

  clock.now = 1600
  went(inputs, before.el)
  clock.active = null
  const after = oneText('Robert')
  inputs.came(after.el, 'uid')
  assert.equal(after.text.value, 'Robert')
  assert.deepEqual(after.text.sent, [])
  assert.equal(after.text.focused, true)
})

// The server sees from what it was typed over that its editor hasn't seen the other one
test("what hasn't gone to the server goes on where the new block has another editor's", () => {
  const { buffer, inputs, type } = setup()
  const before = oneText('Bob')
  type(before.text, 'Bobby')
  went(inputs, before.el)

  const after = oneText('Robert')
  inputs.came(after.el, 'uid')
  assert.deepEqual(after.text.sent, [['input', 'Bobby']])
  buffer.typed(after.text, 's:2')
  assert.equal(buffer.says(after.text).was, 'Bob')
})

test("a render of an earlier keystroke of this editor's is replaced", () => {
  const { inputs, type, push } = setup()
  const before = oneText('Bob')
  type(before.text, 'Bobb')
  push(before.text)
  type(before.text, 'Bobby')
  push(before.text)
  went(inputs, before.el)

  const after = oneText('Bobb')
  inputs.came(after.el, 'uid')
  assert.equal(after.text.value, 'Bobby')
})

test('the focus goes along however long ago it was typed in, and with nothing typed', () => {
  const { clock, inputs } = setup()
  const before = oneText('Bob')
  inputs.focused(before.text)
  clock.now = 60000
  went(inputs, before.el)
  const after = oneText('Robert')
  inputs.came(after.el, 'uid')
  assert.equal(after.text.focused, true)
  assert.equal(after.text.value, 'Robert')
  assert.deepEqual(after.text.sent, [])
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
    now: () => 1000, activeElement: () => clock.active, heldIn: buffer.heldIn, where: buffer.where, samePlace,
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
  const inputs = pendingInputs({ now: () => 1000, activeElement: () => null, heldIn: buffer.heldIn, where: buffer.where, samePlace })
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
  const { clock, inputs, type } = setup()
  const block = () => {
    const opacity = textInput('child_block[data][opacity]', '1', 'number')
    return { opacity, el: blockElement([opacity]) }
  }
  const before = block()
  inputs.focused(before.opacity)
  type(before.opacity, '0.5')
  clock.now = 1100
  went(inputs, before.el)

  const { opacity, el } = block()
  inputs.came(el, 'uid')
  assert.equal(opacity.value, '0.5')
  assert.equal(opacity.focused, true)
  assert.equal(opacity.caret, undefined)
})

test("rich text still on its way is put back in the new block's input and shown by its editor", () => {
  const { clock, inputs, type } = setup()
  const before = blockRichText('<p>Old</p>')
  type(before.text, '<p>Old and new</p>')
  clock.now = 1100
  went(inputs, before.el)

  const { text, el } = blockRichText('<p>Old</p>')
  inputs.came(el, 'uid')
  assert.equal(text.value, '<p>Old and new</p>')
  assert.deepEqual(text.sent, [['input', '<p>Old and new</p>']])
  assert.deepEqual(text.editor.events, ['brando:tiptap:sync'])
  assert.equal(text.focused, undefined)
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
  return { text: el, el: blockElement([el]) }
}

test('what was typed in a block of the entry is not carried to that block of a working copy', () => {
  const { buffer, inputs, type } = setup()
  const block = () => {
    const it = oneText('Bob')
    inputs.came(it.el, 'uid')
    return it
  }
  const [first, late] = [block(), block()]
  for (const { text } of [first, late]) {
    inputs.focused(text)
    type(text, 'Bobby')
  }

  went(inputs, first.el)
  buffer.leave('1')
  inputs.turned()
  const copy = block()
  assert.equal(copy.text.value, 'Bob')

  // its hook is destroyed when the copy is there already
  went(inputs, late.el)
  const again = block()
  assert.deepEqual([again.text.value, again.text.focused], ['Bob', undefined])

  // in the copy it is as before
  type(copy.text, 'Bobby')
  went(inputs, copy.el)
  assert.equal(block().text.value, 'Bobby')
})

test('nothing is carried to the next page', () => {
  const { buffer, inputs, type } = setup()
  const before = oneText('')
  inputs.focused(before.text)
  type(before.text, 'one')
  went(inputs, before.el)
  buffer.clear()
  inputs.clear()
  const after = oneText('')
  inputs.came(after.el, 'uid')
  assert.deepEqual([after.text.value, after.text.focused], ['', undefined])
})
