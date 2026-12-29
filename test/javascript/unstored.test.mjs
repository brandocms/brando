import { test } from 'node:test'
import assert from 'node:assert/strict'
import unstored, { rowKeys, unstoredOn, forget } from '../../assets/src/Presence/unstored.js'

// What the page holds until the server says it is stored
// (`assets/src/Presence/unstored.js`). The forms are stand-ins with the parts
// of the DOM the module reads.

function form({ block } = {}) {
  const el = {
    elements: [],
    getAttribute: name => (name === 'phx-change' ? (block ? 'validate_block' : 'validate') : null),
    querySelector: () => null,
    closest: () => (block ? { dataset: { blockUid: block } } : null),
  }
  el.elements.namedItem = name => {
    const found = el.elements.filter(input => input.name === name)
    return found.length > 1 ? found : found[0] ?? null
  }
  el.block = block
  return el
}

function input(owner, name, value, { type = 'text', rows = [], own = false, checked = true } = {}) {
  let row = null
  for (const [rowKey, rowName] of rows) {
    const parent = row
    row = { dataset: { rowKey, ...(rowName && { rowName }) }, parentElement: { closest: () => parent } }
  }
  const el = {
    name, value, type, checked, form: owner,
    hasAttribute: attribute => attribute === 'phx-change' && own,
    closest: selector => (selector === '[data-row-key]' ? row : owner.block ? { dataset: { blockUid: owner.block } } : null),
  }
  owner.elements.push(el)
  return el
}

const again = buffer => buffer.again().inputs.map(({ form, rows, name, value }) => ({ form, rows, name, value }))

test('an input is held from its first keystroke until the push that carried it is stored', () => {
  const main = form()
  const buffer = unstored(() => main)
  const title = input(main, 'page[title]', 'A')

  buffer.typed(title, 's:1')
  assert.equal(buffer.waiting, true)

  const first = buffer.number()
  buffer.sent(first, { input: title })
  title.value = 'AB'
  buffer.typed(title, 's:2')
  buffer.stored(first)
  assert.equal(buffer.waiting, true, 'the letter typed after the push is not stored')

  const second = buffer.number()
  buffer.sent(second, { input: title })
  buffer.stored(first)
  assert.equal(buffer.waiting, true)
  buffer.stored(second)
  assert.equal(buffer.waiting, false)
})

test('a push of one input does not carry another that still waits', () => {
  const main = form()
  const buffer = unstored(() => main)
  const title = input(main, 'page[title]', 'A')
  const uri = input(main, 'page[uri]', 'a')
  buffer.typed(title, 's:1')
  buffer.typed(uri, 's:2')

  const number = buffer.number()
  buffer.sent(number, { input: uri })
  buffer.stored(number)
  assert.deepEqual(again(buffer), [{ form: 'main', rows: [], name: 'page[title]', value: 'A' }])
})

test('a push of the whole form carries all of it, and nothing of a block', () => {
  const main = form()
  const block = form({ block: 'b1' })
  const buffer = unstored(() => main)
  buffer.typed(input(main, 'page[title]', 'A'), 's:1')
  buffer.typed(input(block, 'entry_block[block][description]', 'Intro'), 's:2')

  const number = buffer.number()
  buffer.sent(number, { form: main })
  buffer.stored(number)
  assert.deepEqual(again(buffer), [{ form: 'b1', rows: [], name: 'entry_block[block][description]', value: 'Intro' }])
})

test('a row is told by its key, wherever it has moved, and by its first name once it is saved', () => {
  const main = form()
  const buffer = unstored(() => main)
  buffer.typed(input(main, 'page[quotes][1][text]', 'A', { rows: [['new-1', 'new-1']] }), 's:1')
  buffer.typed(input(main, 'page[quotes][0][text]', 'AB', { rows: [['id-4', 'new-1']] }), 's:2')
  buffer.typed(input(main, 'page[quotes][1][text]', 'Other', { rows: [['id-5']] }), 's:3')

  assert.deepEqual(again(buffer), [
    { form: 'main', rows: ['id-4'], name: 'page[quotes][0][text]', value: 'AB' },
    { form: 'main', rows: ['id-5'], name: 'page[quotes][1][text]', value: 'Other' },
  ])
})

test('a row inside a row, and one without a key', () => {
  const main = form()
  assert.deepEqual(rowKeys(input(main, 'page[a][0][b][1][url]', '', { rows: [['id-1'], ['id-2']] })), ['id-1', 'id-2'])
  assert.deepEqual(rowKeys(input(main, 'page[title]', '')), [])
  assert.equal(rowKeys(input(main, 'page[a][0][url]', '')), null)
})

test("a block's variable is told by the names its form has for it", () => {
  const main = form()
  const block = form({ block: 'b1' })
  const buffer = unstored(() => main)
  input(block, 'entry_block[block][vars][2][id]', '7', { type: 'hidden' })
  input(block, 'entry_block[block][vars][2][key]', 'heading', { type: 'hidden' })
  buffer.typed(input(block, 'entry_block[block][vars][2][value]', 'Typed'), 's:1')

  assert.deepEqual(again(buffer), [
    { form: 'b1', rows: [{ id: '7', key: 'heading' }], name: 'entry_block[block][vars][2][value]', value: 'Typed' },
  ])
})

test('typing outlives the element, and is sent again with its own stamp', () => {
  const main = form()
  let block = form({ block: 'gone' })
  const buffer = unstored(() => main)
  buffer.typed(input(block, 'child_block[description]', 'Offline'), 'stream:4')
  const early = buffer.number()
  buffer.sent(early, { form: block })
  block = null
  buffer.lost()
  buffer.stored(early)

  const { number, inputs } = buffer.again()
  assert.ok(number > early)
  assert.equal(inputs.length, 1)
  assert.deepEqual([inputs[0].form, inputs[0].value, inputs[0].stamp], ['gone', 'Offline', 'stream:4'])
  buffer.stored(number)
  assert.equal(buffer.waiting, false)
})

test('what the server keeps for the editor to look at is let go of here', () => {
  const main = form()
  const buffer = unstored(() => main)
  buffer.typed(input(main, 'page[title]', 'A'), 's:1')
  buffer.typed(input(main, 'page[uri]', 'a'), 's:2')
  const { inputs } = buffer.again()
  buffer.release([inputs[0].key])
  assert.deepEqual(again(buffer).map(({ name }) => name), ['page[uri]'])
})

test('passwords, files, internal inputs and those with an event of their own are never held', () => {
  const main = form()
  const buffer = unstored(() => main)
  buffer.typed(input(main, 'user[secret]', 'x', { type: 'password' }), 's:1')
  buffer.typed(input(main, 'user[password]', 'x'), 's:2')
  buffer.typed(input(main, 'user[new_password_confirmation]', 'x'), 's:3')
  buffer.typed(input(main, 'user[avatar]', 'C:\\x', { type: 'file' }), 's:4')
  buffer.typed(input(main, 'user[__force_change]', 'x', { type: 'hidden' }), 's:5')
  buffer.typed(input(main, '_form_rev', '2', { type: 'hidden' }), 's:6')
  buffer.typed(input(main, 'q', 'x', { own: true }), 's:7')
  buffer.typed({ ...input(main, 'loose', 'x'), form: null }, 's:8')
  assert.equal(buffer.waiting, false)
})

test('checkboxes and selections are held as the form sends them', () => {
  const main = form()
  const buffer = unstored(() => main)
  input(main, 'page[featured]', 'false', { type: 'hidden' })
  const box = input(main, 'page[featured]', 'true', { type: 'checkbox' })
  buffer.typed(box, 's:1')
  assert.equal(again(buffer)[0].value, 'true')
  box.checked = false
  buffer.typed(box, 's:2')
  assert.equal(again(buffer)[0].value, 'false')

  buffer.clear()
  input(main, 'page[tags][]', 'a', { type: 'checkbox' })
  input(main, 'page[tags][]', 'b', { type: 'checkbox', checked: false })
  buffer.typed(input(main, 'page[tags][]', 'c', { type: 'checkbox' }), 's:3')
  assert.deepEqual(again(buffer)[0].value, ['a', 'c'])

  buffer.clear()
  const select = input(main, 'page[many][]', '', { type: 'select-multiple' })
  select.selectedOptions = [{ value: '1' }, { value: '2' }]
  buffer.typed(select, 's:4')
  assert.deepEqual(again(buffer)[0].value, ['1', '2'])
})

test('a form drawn from the start goes on with what the one before it held, until the editor leaves', () => {
  const first = form()
  unstoredOn('page/1', () => first).typed(input(first, 'page[title]', 'A'), 's:1')

  const second = form()
  const buffer = unstoredOn('page/1', () => second)
  assert.equal(buffer.waiting, true)
  buffer.typed(input(second, 'page[uri]', 'a'), 't:1')
  assert.equal(again(buffer).length, 2)
  assert.equal(unstoredOn('page/2', () => second).waiting, false)

  forget('page/1')
  assert.equal(unstoredOn('page/1', () => second).waiting, false)
  forget('page/1')
  forget('page/2')
})
