import { test } from 'node:test'
import assert from 'node:assert/strict'
import { draw, write } from '../../assets/src/Presence/drawn.js'
import pendingInputs from '../../assets/src/Presence/pendingInputs.js'
import unstored, { print, rowKeys, unstoredOn, forget, samePlace } from '../../assets/src/Presence/unstored.js'

// What the page holds until the server says it is stored
// (`assets/src/Presence/unstored.js`). The forms are stand-ins with the parts
// of the DOM the module reads.

function form({ block, entry = 'page' } = {}) {
  const id = block ? `entry_block_form-${block}` : 'page_form_form'
  const el = {
    id,
    elements: [],
    dataset: { entry },
    getAttribute: name => ({ id, 'phx-change': block ? 'validate_block' : 'validate' })[name],
  }
  el.elements.namedItem = name => {
    const found = el.elements.filter(input => input.name === name)
    return found.length > 1 ? found : found[0] ?? null
  }
  el.block = block
  return el
}

function input(owner, name, value, { type = 'text', rows = [], own = false, checked = true, card = null, option } = {}) {
  let row = null
  for (const [rowKey, rowName] of rows) {
    const parent = row
    row = { dataset: { rowKey, ...(rowName && { rowName }) }, parentElement: { closest: () => parent } }
  }
  const el = {
    name, value, type, checked, form: owner, defaultValue: value, defaultChecked: checked, dataset: {}, setAttribute() {}, toggleAttribute() {},
    hasAttribute: attribute => attribute === 'phx-change' && own,
    closest: selector => selector === '[data-list][data-card]' ? card : selector === '[data-option]' ? option : (selector === '[data-row-key]' ? row : owner.block ? { dataset: { blockUid: 'a-ref', blockField: 'page[blocks]' } } : null),
  }
  owner.elements.push(el)
  return el
}

const again = buffer => buffer.again().inputs.map(({ form, rows, name, value }) => ({ form, rows, name, value }))

test('typing in what is no input, a rich text is one, holds nothing', () => {
  const buffer = unstored(() => form())
  buffer.typed({ dataset: {} }, 's:1')
  assert.equal(buffer.waiting, false)
})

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

test('an input says what it showed before the typing in it that is held', () => {
  const main = form()
  const buffer = unstored(() => main)
  const title = input(main, 'page[title]', 'Drawn')
  const uri = input(main, 'page[uri]', 'uri', { type: 'hidden' })
  const was = () => Object.fromEntries(buffer.again().inputs.map(({ name, was }) => [name, was]))
  const type = value => { title.value = value; buffer.typed(title, 's:1') }
  // The server draws both but in the one with the focus
  const drawn = value => { title.value = title.defaultValue = value }

  type('Drawn, t')
  type('Drawn, typed')
  // A widget of its own says nothing of what it wrote over
  uri.value = 'typed'
  buffer.typed(uri, 's:2')
  assert.deepEqual(was(), { 'page[title]': 'Drawn', 'page[uri]': undefined })

  // Her own comes back from the server before it is stored
  const push = buffer.number()
  buffer.sent(push, { form: main })
  drawn('Drawn, typed')
  type('Drawn, typed, more')
  assert.equal(was()['page[title]'], 'Drawn')

  // A colleague's hasn't been typed by her
  drawn('By a colleague')
  type('Over that')
  assert.equal(was()['page[title]'], 'By a colleague')

  // It is stored, and typed in again. A block draws none of its own back.
  const last = buffer.number()
  buffer.sent(last, { form: main })
  buffer.stored(last)
  type('Over that, more')
  assert.deepEqual(was(), { 'page[title]': 'Over that' })
  uri.value = 'typed, more'
  buffer.typed(uri, 's:3')
  assert.equal(was()['page[uri]'], undefined)
})

test('an input says what the page has sent from it without an answer, each time by its stamp', () => {
  const main = form()
  const buffer = unstored(() => main)
  const title = input(main, 'page[title]', 'Drawn')
  const uri = input(main, 'page[uri]', 'uri')
  let stamps = 0
  const type = value => { title.value = value; buffer.typed(title, `s:${++stamps}`) }
  const push = () => { const number = buffer.number(); buffer.sent(number, { form: main }); return number }
  const again = () => {
    const [{ value, was, pushed }] = buffer.again().inputs
    return { value, was, pushed }
  }

  type('A')
  const first = push()
  type('AB')
  push()
  // One of another input has it too
  push()
  type('ABC')
  assert.deepEqual(again(), { value: 'ABC', was: 'Drawn', pushed: [['s:1', 'A'], ['s:2', 'AB']] })

  // That push was one as well. The first is answered, which none of it was in.
  type('ABCD')
  buffer.stored(first)
  const sent = [['s:1', 'A'], ['s:2', 'AB'], ['s:3', 'ABC']]
  assert.deepEqual(again(), { value: 'ABCD', was: 'Drawn', pushed: sent })

  // Another tab goes on with what this one had
  const other = unstored(() => main)
  other.hold(JSON.parse(JSON.stringify(buffer.again().inputs)))
  title.value = 'ABCDE'
  other.typed(title, 't:1')
  assert.deepEqual(other.again().inputs[0].pushed, [...sent, ['s:4', 'ABCD']])

  buffer.stored(push())
  type('Again')
  buffer.typed(uri, 's:10')
  assert.deepEqual(buffer.again().inputs.map(({ pushed }) => pushed), [undefined, undefined])
})

test('what was sent before a colleague was drawn there is no longer what an input showed', () => {
  const main = form()
  const buffer = unstored(() => main)
  const of = rowsOf(main, 'rowKey', '[data-row-key]')
  const label = of(0, 'page[links][0][label]', 'Drawn')
  const sent = (value, stamp) => {
    label.value = value
    buffer.typed(label, stamp)
    buffer.sent(buffer.number(), { form: main })
  }
  const says = input => ({ was: input.was, pushed: input.pushed })

  sent('A', 's:1')
  label.value = label.defaultValue = 'B'
  label.value = 'BC'
  buffer.typed(label, 's:2')
  assert.deepEqual(says(buffer.again().inputs[0]), { was: 'B', pushed: undefined })

  sent('BCD', 's:3')
  label.value = label.defaultValue = 'C'
  buffer.typed(of(0, 'page[drop_links_ids][]', '0', { type: 'button' }), 's:4')
  const { holds } = buffer.again().inputs.find(({ holds }) => holds)
  assert.deepEqual(says(holds[0]), { was: 'C', pushed: undefined })
})

test('an input says so much of what was sent from it, and no more', () => {
  const main = form()
  const buffer = unstored(() => main)
  const title = input(main, 'page[title]', 'Drawn')
  for (let n = 1; n < 60; n++) {
    title.value = n % 2 ? 'x'.repeat(2000) : String(n)
    buffer.typed(title, `s:${n}`)
    buffer.sent(buffer.number(), { input: title })
  }
  const [{ pushed }] = buffer.again().inputs
  assert.equal(pushed.length, 50)
  assert.deepEqual(pushed.at(-1), ['s:59', print('x'.repeat(2000))])
})

test('what is stored was not what an input shows when a colleague is drawn there already', () => {
  const main = form()
  const buffer = unstored(() => main)
  const title = input(main, 'page[title]', 'Drawn')
  title.value = 'Hers'
  buffer.typed(title, 's:1')
  const push = buffer.number()
  buffer.sent(push, { form: main })
  title.value = title.defaultValue = 'By a colleague'
  buffer.stored(push)
  title.value = 'Over that'
  buffer.typed(title, 's:2')
  assert.equal(buffer.again().inputs[0].was, 'By a colleague')
})

// `TypedInput.shows?/2` makes the same of what the field has
test('a long text says what it showed by its size and a checksum', () => {
  assert.equal(print('a'.repeat(1000)), 'a'.repeat(1000))
  assert.deepEqual(print('Lang tekst, æøå. '.repeat(100)), { size: 2000, sum: 4096505517 })
  assert.deepEqual(print(['a', 'b']), ['a', 'b'])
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

// A row without a name of its own, as one that is stored in its entry, goes by its place
test('typing in an element that another row has now is held in that row', () => {
  const main = form()
  const buffer = unstored(() => main)
  const text = input(main, 'page[quotes][0][text]', 'In A', { rows: [['id-1']] })
  buffer.typed(text, 's:1')
  buffer.sent(buffer.number(), { input: text })
  text.closest('[data-row-key]').dataset.rowKey = 'id-2'
  text.value = 'In B'
  buffer.typed(text, 's:2')
  assert.deepEqual(again(buffer).map(({ rows, value }) => [rows, value]), [[['id-1'], 'In A'], [['id-2'], 'In B']])
})

// The parameters of an HTML block have no name but the key that is typed in them
test('typing in a row of a block that has only a key is sent for that row when another has its element', () => {
  const block = form({ block: 'b1' })
  const buffer = unstored(() => form())
  const param = 'entry_block[block][refs][0][data][data][params][1]'
  const key = input(block, `${param}[key]`, 'b')
  const label = input(block, `${param}[label]`, 'In b')
  buffer.typed(label, 's:1')
  key.value = 'c'
  assert.deepEqual(buffer.left().inputs.map(({ rows, value }) => [rows.at(-1).key, value]), [['b', 'In b']])
  label.value = 'In c'
  buffer.typed(label, 's:2')
  assert.deepEqual(again(buffer).map(({ rows, value }) => [rows.at(-1).key, value]), [['b', 'In b'], ['c', 'In c']])
})

test('a push of an element that another row has got meanwhile carries nothing of the first', () => {
  const main = form()
  const buffer = unstored(() => main)
  const text = input(main, 'page[quotes][0][text]', 'In A', { rows: [['id-1']] })
  buffer.typed(text, 's:1')
  text.closest('[data-row-key]').dataset.rowKey = 'id-2'
  const number = buffer.number()
  buffer.sent(number, { input: text })
  buffer.stored(number)
  assert.equal(buffer.waiting, true)
})

test('an input is in the same row of a block when a save gives the row an ID', () => {
  const block = form({ block: 'b1' })
  const buffer = unstored(() => form())
  const row = 'entry_block[block][vars][2]'
  const id = input(block, `${row}[id]`, '', { type: 'hidden' })
  input(block, `${row}[key]`, 'heading', { type: 'hidden' })
  const text = input(block, `${row}[value]`, 'Typed')
  buffer.typed(text, 's:1')
  id.value = '7'
  const number = buffer.number()
  buffer.sent(number, { input: text })
  text.value = 'Typed on'
  buffer.typed(text, 's:2')
  assert.deepEqual(buffer.again().inputs.map(({ rows, value }) => [rows, value]), [[[{ id: '7', key: 'heading' }], 'Typed on']])
})

test('a row inside a row, and one without a key', () => {
  const main = form()
  assert.deepEqual(rowKeys(input(main, 'page[a][0][b][1][url]', '', { rows: [['id-1'], ['id-2']] })), ['id-1', 'id-2'])
  assert.deepEqual(rowKeys(input(main, 'page[title]', '')), [])
  assert.equal(rowKeys(input(main, 'page[a][0][url]', '')), null)
})

test('typing in rows without a name is held for each of them, and says that it has none', () => {
  const main = form()
  const buffer = unstored(() => main)
  buffer.typed(input(main, 'page[vars][0][value]', 'First'), 's:1')
  buffer.typed(input(main, 'page[vars][1][value]', 'Second'), 's:2')
  buffer.typed(input(main, 'page[vars][1][options][0][value]', 'An option', { rows: [['id-1']] }), 's:3')
  // Positions among them say nothing
  buffer.typed(input(main, 'page[sort_var_ids][]', '0', { type: 'hidden' }), 's:4')
  assert.deepEqual(again(buffer), [
    { form: 'main', rows: null, name: 'page[vars][0][value]', value: 'First' },
    { form: 'main', rows: null, name: 'page[vars][1][value]', value: 'Second' },
    { form: 'main', rows: null, name: 'page[vars][1][options][0][value]', value: 'An option' },
  ])
})

test("an option of a form builder's field is told by the value it had", () => {
  const main = form()
  const buffer = unstored(() => main)
  const [web, app] = ['web', 'app'].map(option => ({ dataset: { option, optionName: option } }))
  const rows = [['id-1']]
  buffer.typed(input(main, 'page[fields][0][option_rows][0][label]', 'Site', { rows, option: web }), 's:1')
  buffer.typed(input(main, 'page[fields][0][option_rows][1][label]', 'Phone', { rows, option: app }), 's:2')
  buffer.typed(input(main, 'page[fields][3][option_rows][1][label]', 'No row', { option: app }), 's:3')
  assert.deepEqual(again(buffer).map(({ rows, value }) => [rows, value]), [
    [['id-1', 'web'], 'Site'], [['id-1', 'app'], 'Phone'], [null, 'No row'],
  ])
})

// The answer to one keystroke comes while the next one waits for its push
test('an input is in the same option when its value is another', () => {
  const main = form()
  const buffer = unstored(() => main)
  const option = { dataset: { option: 'web', optionName: 'web' } }
  const value = input(main, 'page[fields][0][option_rows][0][value]', 's', { rows: [['id-1']], option })
  buffer.typed(value, 's:1')
  buffer.sent(buffer.number(), { input: value })
  value.value = 'si'
  buffer.typed(value, 's:2')
  option.dataset.option = 's'
  assert.equal(buffer.left(), null)
  value.value = 'sit'
  buffer.typed(value, 's:3')
  assert.deepEqual(again(buffer).map(({ rows, value }) => [rows, value]), [[['id-1', 's'], 'sit']])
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
  assert.equal(buffer.again().inputs[0].field, 'blocks')
})

const card = (list, key) => ({ dataset: { list, card: key } })

test("each card's inputs are held in its row, apart from the entry's own", () => {
  const main = form()
  const buffer = unstored(() => main)
  const [first, second] = [card('slides', 'row-1'), card('slides', 'row-2')]
  buffer.typed(input(main, 'page[title]', 'The page'), 's:1')
  buffer.typed(input(main, 'transformer_item[title]', 'First', { card: first }), 's:2')
  buffer.typed(input(main, 'transformer_item[title]', 'Second', { card: second }), 's:3')
  buffer.typed(input(main, 'transformer_item[tags][]', 'red', { card: first }), 's:4')
  input(main, 'transformer_item[tags][]', 'blue', { card: second })

  assert.deepEqual(again(buffer), [
    { form: 'main', rows: [], name: 'page[title]', value: 'The page' },
    { form: 'main', rows: ['row-1'], name: 'page[slides][0][title]', value: 'First' },
    { form: 'main', rows: ['row-2'], name: 'page[slides][0][title]', value: 'Second' },
    { form: 'main', rows: ['row-1'], name: 'page[slides][0][tags][]', value: ['red'] },
  ])
})

test('an editor that goes on to another card holds the typing in each', () => {
  const main = form()
  const buffer = unstored(() => main)
  const shown = card('slides', 'row-1')
  const title = input(main, 'transformer_item[title]', 'First', { card: shown })
  buffer.typed(title, 's:1')
  shown.dataset.card = 'row-2'
  title.value = 'Second'
  buffer.typed(title, 's:2')
  assert.deepEqual(again(buffer).map(({ rows, value }) => [rows, value]), [[['row-1'], 'First'], [['row-2'], 'Second']])
})

test("an input that isn't the entry's or a block's own is not held", () => {
  const main = form()
  const block = form({ block: 'b1' })
  const buffer = unstored(() => main)
  for (const name of ['q', 'transformer_item[title]', 'pages[title]']) buffer.typed(input(main, name, 'Typed'), 's:1')
  for (const name of ['q', 'page[title]']) buffer.typed(input(block, name, 'Typed'), 's:2')
  assert.equal(buffer.waiting, false)
})

test('typing in two variables with one key is held for each', () => {
  const block = form({ block: 'b1' })
  const buffer = unstored(() => form())
  for (const index of [0, 1]) {
    input(block, `entry_block[block][vars][${index}][key]`, 'photo', { type: 'hidden' })
    buffer.typed(input(block, `entry_block[block][vars][${index}][value]`, `Typed ${index}`), `s:${index}`)
  }
  assert.deepEqual(again(buffer).map(({ value }) => value), ['Typed 0', 'Typed 1'])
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

// A change of a shared text (`textSession.js`) whose row is gone
test('what the server could not take is sent by itself, unless a later push has it', () => {
  const main = form()
  const block = form({ block: 'b1' })
  const buffer = unstored(() => main)
  const cell = input(block, 'entry_block[block][table_rows][1][vars][0][value]', 'In')
  const type = (value, stamp) => {
    cell.value = value
    buffer.typed(cell, stamp)
    const push = buffer.number()
    buffer.sent(push, { input: cell })
    return push
  }
  const pushes = [type('In the', 's:1'), type('In the second', 's:2')]
  assert.equal(buffer.sentBack(cell, pushes[0]), null)
  const { number, inputs, part } = buffer.sentBack(cell, pushes[1])
  assert.deepEqual([inputs.map(({ value }) => value), part], [['In the second'], true])
  assert.equal(buffer.sentBack(cell, pushes[1]), null)
  // It is held until that is stored
  buffer.stored(pushes[1])
  assert.equal(buffer.waiting, true)
  buffer.stored(number)
  assert.equal(buffer.waiting, false)
})

test('typing whose input has left the page before its push went is sent by itself, once', () => {
  const main = form()
  const block = form({ block: 'b1' })
  const buffer = unstored(() => main)
  const gone = input(block, 'entry_block[block][description]', 'Last keystroke')
  const text = input(main, 'page[quotes][0][text]', 'In A', { rows: [['id-1']] })
  const title = input(main, 'page[title]', 'Waits for its push')
  for (const el of [gone, text, title]) buffer.typed(el, 's:1')
  assert.equal(buffer.left(), null)

  gone.isConnected = false
  text.closest('[data-row-key]').dataset.rowKey = 'id-2'
  const { number, inputs } = buffer.left()
  assert.deepEqual(inputs.map(({ value }) => value), ['Last keystroke', 'In A'])
  assert.equal(buffer.left(), null)
  buffer.stored(number)
  assert.deepEqual(again(buffer).map(({ value }) => value), ['Waits for its push'])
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

test("what a colleague has instead is shown in an input that has nothing newer", () => {
  const main = form()
  const buffer = unstored(() => main)
  const title = input(main, 'page[title]', 'Typed')
  const uri = input(main, 'page[uri]', 'typed')
  for (const field of [title, uri]) buffer.typed(field, 's:1')
  const { inputs } = buffer.again()
  uri.value = 'typed since'
  const shown = []
  const show = (field, value) => { shown.push([field.name, value]); draw(field, value) }
  buffer.release(inputs.map(({ key }) => key), ['s:1', 's:1'], ['Theirs', 'theirs'], show)
  assert.deepEqual(shown, [['page[title]', 'Theirs']])

  title.value = 'Typed over it'
  buffer.typed(title, 's:3')
  assert.equal(buffer.again().inputs[0].was, 'Theirs')
})

test('what is typed since an input was sent stays, when the server keeps what was sent', () => {
  const main = form()
  const buffer = unstored(() => main)
  const title = input(main, 'page[title]', 'A')
  buffer.typed(title, 's:1')
  const { inputs: [{ key, stamp }] } = buffer.again()
  title.value = 'AB'
  buffer.typed(title, 's:2')
  buffer.release([key], [stamp])
  assert.deepEqual(again(buffer).map(({ value }) => value), ['AB'])
  buffer.release([key], ['s:2'])
  assert.equal(buffer.waiting, false)
})

test('what the server could put nowhere stays, whatever else is stored, and is not sent again by itself', () => {
  const main = form()
  const buffer = unstored(() => main)
  const [title, uri] = ['title', 'uri'].map(name => input(main, `page[${name}]`, 'Offline'))
  buffer.typed(title, 's:1')
  buffer.typed(uri, 's:2')
  title.isConnected = false
  const { number, inputs } = buffer.again()
  title.value = 'Typed since'
  buffer.typed(uri, 's:3')

  const other = { key: 'theirs', form: 'b1', name: 'entry_block[block][description]', value: 'From another tab', stamp: 't:1' }
  buffer.hold([...inputs, other])
  buffer.stored(number)
  buffer.stored(undefined)
  assert.equal(buffer.left(), null)

  const sent = buffer.again()
  assert.deepEqual(sent.inputs.map(({ name, stamp }) => [name, stamp]), [
    ['page[title]', 's:1'], ['page[uri]', 's:3'], ['entry_block[block][description]', 't:1'],
  ])
  assert.deepEqual(JSON.parse(JSON.stringify(sent.inputs[2])), other)
  buffer.stored(sent.number)
  assert.equal(buffer.waiting, false)
})

test('what another tab handed over can be typed on in here', () => {
  const main = form()
  const buffer = unstored(() => main)
  const title = input(main, 'page[title]', 'Drawn')
  title.value = 'From another tab'
  const other = unstored(() => main)
  other.typed(title, 't:1')
  buffer.hold(JSON.parse(JSON.stringify(other.again().inputs)))
  title.value = 'From another tab, and more'
  buffer.typed(title, 's:1')
  const [{ value, was }] = buffer.again().inputs
  assert.deepEqual([value, was], ['From another tab, and more', 'Drawn'])
})

test('typing another tab handed over, which has no input here, stops nothing', () => {
  const main = form()
  const buffer = unstored(() => main)
  const theirs = { key: 'theirs', form: 'b1', name: 'entry_block[block][description]', value: 'From another tab', stamp: 't:1' }
  buffer.hold([theirs])
  buffer.again()
  buffer.lost()
  const title = input(main, 'page[title]', 'Mine')
  buffer.typed(title, 's:1')
  title.isConnected = false
  assert.deepEqual(buffer.left().inputs.map(({ value }) => value), ['Mine'])
  assert.deepEqual(again(buffer).map(({ value }) => value), ['From another tab', 'Mine'])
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
  select.options = ['1', '2', '3'].map(value => ({ value, selected: value !== '3', defaultSelected: false }))
  buffer.typed(select, 's:4')
  assert.deepEqual(again(buffer)[0].value, ['1', '2'])
})

test('a list of hidden inputs is held as all of them, also when it is emptied', () => {
  const main = form()
  const buffer = unstored(() => main)
  const empty = input(main, 'page[tags][]', '', { type: 'hidden' })
  input(main, 'page[tags][]', '2', { type: 'hidden' })
  buffer.typed(empty, 's:1')
  assert.deepEqual(again(buffer)[0].value, ['', '2'])
})

test('what the server stores nowhere stays here until it is saved or corrected', () => {
  const main = form({ entry: 'article' })
  const buffer = unstored(() => main)
  const text = input(main, 'article[quotes][1][text]', '<a onclick>', { rows: [['id-5']] })
  const title = input(main, 'article[title]', 'A')
  buffer.typed(text, 's:1')
  buffer.typed(title, 's:2')
  const number = buffer.number()
  buffer.sent(number, { form: main })
  buffer.stored(number, [{ name: 'article[quotes][][text]', rows: ['id-6'] }, { name: 'article[title]', rows: [] }])
  assert.deepEqual(again(buffer).map(({ name }) => name), ['article[title]'])

  buffer.typed(text, 's:3')
  const next = buffer.number()
  buffer.sent(next, { form: main })
  buffer.stored(next, [{ name: 'article[quotes][][text]', rows: ['id-5'] }])
  assert.equal(buffer.waiting, true)
  buffer.stored(undefined, [])
  assert.equal(buffer.waiting, false)
})

// Three rows of one list, that share a parent, and an input in a row of it
function rowsOf(owner, name, selector, order = {}) {
  const list = { closest: () => null, querySelector: () => order.drawn && { value: JSON.stringify({ order: order.drawn, moved: [] }) } }
  const keys = ['id-1', 'id-2', 'new-3']
  const drawn = keys.map(key => {
    const inputs = new Set()
    return { dataset: { [name]: key }, parentElement: list, inputs, contains: el => inputs.has(el) }
  })
  return (index, ...args) => {
    const el = input(owner, ...args)
    drawn[index].inputs.add(el)
    const { closest } = el
    el.closest = asked => (asked.split(', ').includes(selector) ? drawn[index] : asked === '[data-row-key]' ? null : closest(asked))
    return el
  }
}

test("a drag says which rows are moved, and the order all of them have in the page", () => {
  const main = form()
  const buffer = unstored(() => main)
  const of = rowsOf(main, 'rowKey', '[data-row-key]')
  // The last row dragged to the top. A row's number is its own, not its place
  const sorts = [2, 0, 1].map(index => {
    of(index, `page[links][${index + 7}][label]`, 'x')
    return of(index, 'page[sort_links_ids][]', String(index + 7), { type: 'hidden' })
  })
  buffer.typed(sorts[0], 's:1')
  const changes = () => buffer.again().inputs.map(({ list, order, moved, taken, rows }) => ({ list, order, moved, taken, rows }))
  const order = ['new-3', 'id-1', 'id-2']
  assert.deepEqual(changes(), [{ list: 'links', order, moved: ['new-3'], taken: undefined, rows: [] }])

  // Another before that is stored: both of them are
  buffer.typed(sorts[2], 's:2')
  assert.deepEqual(changes(), [{ list: 'links', order, moved: ['new-3', 'id-2'], taken: undefined, rows: [] }])
  buffer.clear()
  buffer.typed(sorts[1], 's:3')
  assert.deepEqual(changes().map(({ moved }) => moved), [['id-1']])
})

// `rememberOrder` in hooks/shared/sorted.js says how the page had drawn the list
// when it was dragged in
test('a drag the page has been drawn with since is not made again with the next one', () => {
  const main = form()
  const buffer = unstored(() => main)
  const order = { drawn: ['id-1', 'id-2', 'new-3'] }
  const of = rowsOf(main, 'rowKey', '[data-row-key]', order)
  const drag = (...places) => {
    main.elements.length = 0
    const [sort] = places.map(index => {
      of(index, `page[links][${index}][label]`, 'x')
      return of(index, 'page[sort_links_ids][]', String(index), { type: 'hidden' })
    })
    return row => buffer.typed(places[0] === row ? sort : of(row, 'page[sort_links_ids][]', String(row), { type: 'hidden' }), 's:1')
  }
  const moved = () => buffer.again().inputs.map(({ moved }) => moved)
  drag(2, 0, 1)(2)
  // The answer hasn't come: both are to be made
  drag(1, 2, 0)(1)
  assert.deepEqual(moved(), [['new-3', 'id-2']])

  buffer.clear()
  drag(2, 0, 1)(2)
  order.drawn = ['new-3', 'id-1', 'id-2']
  drag(1, 2, 0)(1)
  assert.deepEqual(moved(), [['id-2']])
})

test('a row that is taken out is named', () => {
  const main = form()
  const buffer = unstored(() => main)
  const of = rowsOf(main, 'rowKey', '[data-row-key]')
  // A list has a button in each row, or a checkbox
  const drops = [0, 1, 2].map(index => {
    of(index, `page[links][${index}][label]`, 'x')
    return of(index, 'page[drop_links_ids][]', String(index), { type: 'button' })
  })
  buffer.typed(drops[1], 's:1')
  buffer.typed(drops[0], 's:2')
  buffer.typed(of(2, 'page[drop_links_ids][]', '2', { type: 'checkbox', checked: false }), 's:3')
  const sent = buffer.again().inputs.map(({ list, taken, order }) => [list, taken, order])
  assert.deepEqual(sent, [['links', 'id-2', undefined], ['links', 'id-1', undefined], ['links', null, undefined]])

  // With what its inputs had shown, as a colleague can have typed in one since
  const holds = buffer.again().inputs.map(({ holds }) => holds)
  assert.deepEqual(holds, [
    [{ name: 'page[links][1][label]', rows: ['id-2'], was: 'x' }],
    [{ name: 'page[links][0][label]', rows: ['id-1'], was: 'x' }],
    undefined,
  ])
})

test('a row that is taken out says what each of its inputs had shown, whatever kind it is', () => {
  const main = form()
  const buffer = unstored(() => main)
  const of = rowsOf(main, 'rowKey', '[data-row-key]')
  const hidden = { type: 'hidden' }
  // Rich text and a picker nobody has touched, and one that was typed in and not stored
  of(0, 'page[links][0][text]', '<p>Drawn</p>', hidden)
  const typed = of(0, 'page[links][0][colour]', '#fff', hidden)
  // A checkbox after its hidden twin
  of(0, 'page[links][0][on]', 'false', hidden)
  of(0, 'page[links][0][on]', 'true', { type: 'checkbox', checked: true })
  write(typed, '#000')
  buffer.typed(typed, 's:1')
  buffer.typed(of(0, 'page[drop_links_ids][]', '0', { type: 'button' }), 's:2')
  const { holds } = buffer.again().inputs.find(({ holds }) => holds)
  assert.deepEqual(Object.fromEntries(holds.map(({ name, was }) => [name.match(/(\w+)\]$/)[1], was])), {
    text: '<p>Drawn</p>', colour: '#fff', on: 'true',
  })
})

test('a row that is taken out says what was sent from its inputs without an answer', () => {
  const main = form()
  const buffer = unstored(() => main)
  const of = rowsOf(main, 'rowKey', '[data-row-key]')
  const label = of(0, 'page[links][0][label]', 'Drawn')
  label.value = 'Typed'
  buffer.typed(label, 's:1')
  buffer.sent(buffer.number(), { form: main })
  buffer.typed(of(0, 'page[drop_links_ids][]', '0', { type: 'button' }), 's:2')
  const { holds } = buffer.again().inputs.find(({ holds }) => holds)
  assert.deepEqual(holds.map(({ was, pushed }) => [was, pushed]), [['Drawn', [['s:1', 'Typed']]]])
})

test("the rows of a block's table are moved and taken out the same way", () => {
  const block = form({ block: 'b1' })
  const buffer = unstored(() => form())
  const of = rowsOf(block, 'tableRowKey', '[data-table-row-key]')
  const name = 'entry_block[block]'
  const [sort] = [1, 0, 2].map(index => {
    of(index, `${name}[table_rows][${index}][id]`, 'x', { type: 'hidden' })
    return of(index, `${name}[sort_table_row_ids][]`, String(index), { type: 'hidden' })
  })
  buffer.typed(sort, 's:1')
  buffer.typed(of(2, `${name}[drop_table_row_ids][]`, '2', { type: 'button' }), 's:2')
  const sent = buffer.again().inputs.map(({ form, field, list, drawn, value }) => ({ form, field, list, drawn, value }))
  const rows = { form: 'b1', field: 'blocks', list: 'table_rows', drawn: ['id-1', 'id-2', 'new-3'] }
  assert.deepEqual(sent, [{ ...rows, value: ['1', '0', '2'] }, { ...rows, value: ['2'] }])
})

test("the pictures of a block's gallery are moved and taken out the same way, in the ref they are in", () => {
  const block = form({ block: 'b1' })
  const buffer = unstored(() => form())
  const of = rowsOf(block, 'listRowKey', '[data-list-row-key]')
  const ref = 'entry_block[block][refs][1]'
  input(block, `${ref}[uid]`, 'r1', { type: 'hidden' })
  const [sort] = [1, 0, 2].map(index => {
    of(index, `${ref}[gallery][gallery_objects][${index}][uid]`, 'x', { type: 'hidden' })
    return of(index, `${ref}[gallery][sort_gallery_object_ids][]`, String(index), { type: 'hidden' })
  })
  buffer.typed(sort, 's:1')
  buffer.typed(of(2, `${ref}[gallery][drop_gallery_object_ids][]`, '2', { type: 'button' }), 's:2')
  const sent = buffer.again().inputs.map(({ form, list, drawn, value, rows }) => ({ form, list, drawn, value, rows }))
  const of1 = { form: 'b1', list: 'gallery_objects', drawn: ['id-1', 'id-2', 'new-3'], rows: [{ uid: 'r1' }] }
  assert.deepEqual(sent, [{ ...of1, value: ['1', '0', '2'] }, { ...of1, value: ['2'] }])
})

test("a drag in a list of a block whose rows have no names is not held as something that was typed", () => {
  const block = form({ block: 'b1' })
  const buffer = unstored(() => form())
  for (const change of ['sort', 'drop']) {
    const row = input(block, `entry_block[block][refs][0][data][data][${change}_param_ids][]`, '1', { type: 'hidden' })
    row.closest = selector => selector === '[data-block-field]' ? { dataset: { blockField: 'page[blocks]' } } : null
    buffer.typed(row, 's:1')
  }
  assert.equal(buffer.waiting, false)
})

test('a slug that follows its source goes with it, until the source is stored', () => {
  const main = form()
  const buffer = unstored(() => main)
  const title = input(main, 'page[title]', 'Ab')
  buffer.follows(title, 'page[uri]', 'none')
  assert.equal(buffer.waiting, false)
  buffer.typed(title, 's:1')
  buffer.follows(title, 'page[uri]', 'ab')
  assert.deepEqual(buffer.again().inputs[0].follows, { 'page[uri]': 'ab' })
  buffer.typed(title, 's:2')
  assert.equal(buffer.again().inputs[0].follows, undefined)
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

// A page that is back from a server that stopped. LiveView draws it with what was saved,
// and then with what the new session has.
test('what is typed stays in every control until the server that is back has answered', async t => {
  const controls = {
    'a rich text of the entry': { name: 'page[intro]', type: 'hidden', rich: true },
    'a field of the entry': { name: 'page[title]' },
    'a rich text in a block': { name: 'entry_block[block][refs][0][data][text]', type: 'hidden', rich: true, block: 'b1' },
    'a field in a block': { name: 'entry_block[block][vars][0][value]', block: 'b1' },
  }
  for (const [control, { name, block, rich, type }] of Object.entries(controls)) {
    for (const focus of [true, false]) {
      await t.test(`${control}, ${focus ? 'with' : 'without'} the focus`, () => {
        let active = null
        const main = form()
        const buffer = unstored(() => main)
        const inputs = pendingInputs({
          activeElement: () => active, unheard: (from, to) => buffer.unheard(from, to), holds: buffer.holds,
        })
        const control = (owner, value) => {
          const el = input(owner, name, value, { type })
          const closest = el.closest
          el.tagName = 'INPUT'
          el.dataset = {}
          el.setAttribute = (_name, value) => { el.attribute = value }
          el.classList = { contains: is => rich && is === 'tiptap-text' }
          const editor = { contains: el => el === active && el === editor.text, dataset: { tiptapType: block ? 'block' : 'rich_text' }, text: {}, dispatchEvent() {} }
          el.editor = editor
          el.closest = selector => selector === '[phx-hook="Brando.TipTap"]' ? (rich ? editor : null) : selector === '[data-block-uid]' ? (block ? {} : null) : closest(selector)
          return el
        }
        const owner = block ? form({ block }) : main
        const el = control(owner, 'Saved')
        const type_ = value => {
          el.value = value
          inputs.typed(el)
          buffer.typed(el, `s:${value}`)
        }
        // What the control has once LiveView has drawn `value` in it. It leaves a focused
        // input that isn't hidden alone by itself.
        const drawn = value => {
          const to = control(block ? form({ block }) : form(), value)
          inputs.patching(el, to)
          return to.value
        }

        if (focus) active = rich ? el.editor.text : el
        type_('Saved, before')
        const push = buffer.number()
        buffer.sent(push, { input: el })
        buffer.stored(push)
        inputs.answered(el)

        // The server stops, and it is typed on
        buffer.lost()
        type_('Saved, before, in the gap')
        assert.equal(drawn('Saved'), 'Saved, before, in the gap', 'what was saved')
        const { number } = buffer.again()
        assert.equal(drawn('Saved'), 'Saved, before, in the gap', 'once more, before the answer')
        assert.equal(drawn('Saved, before'), 'Saved, before, in the gap', 'what the draft had')
        assert.equal(drawn("A colleague's"), 'Saved, before, in the gap', "the answer says whose stays")

        // The answer: it is stored, and what is drawn from here on is newer
        buffer.stored(number)
        inputs.answered(el)
        assert.equal(drawn("A colleague's"), "A colleague's")
      })
    }
  }
})

test('what a colleague has there instead is drawn once the server has said so', () => {
  const main = form()
  const buffer = unstored(() => main)
  const title = input(main, 'page[title]', 'Saved')
  buffer.lost()
  title.value = 'Hers'
  buffer.typed(title, 's:1')
  const [{ key }] = buffer.again().inputs
  const drawn = input(form(), 'page[title]', "A colleague's")
  assert.equal(buffer.unheard(title, drawn), true)
  assert.deepEqual(buffer.unheardInputs, [title])
  buffer.release([key], ['s:1'], ["A colleague's"], (input, value) => { input.value = value })
  assert.equal(buffer.unheard(title, drawn), false)
  assert.equal(title.value, "A colleague's")
})

const show = (input, value) => { input.value = input.defaultValue = value }
const title = value => input(form(), 'page[title]', value)

// A page that is back: `typed` has gone in the push that `again` gives
function returned(typed) {
  const main = form()
  const buffer = unstored(() => main)
  const field = input(main, 'page[title]', 'Saved')
  buffer.lost()
  field.value = typed
  buffer.typed(field, 's:1')
  const { number, inputs: [{ key, stamp }] } = buffer.again()
  return { buffer, field, number, key, stamp }
}

test('the answer to what a page sent ends the waiting, before any of it is stored', () => {
  const { buffer, field, key, stamp } = returned('Hers')
  buffer.answered([[key, 's:0', true]], show)
  assert.equal(buffer.unheard(field, title('Saved')), true, 'an answer about what was sent before')
  buffer.answered([[key, stamp, true]], show)
  assert.deepEqual([field.value, buffer.waiting], ['Hers', true])
  assert.equal(buffer.unheard(field, title("A colleague's")), false, 'what is drawn from here on is newer')
})

// What each kind of control has when it is drawn with `value`, the one that is changed last
const kinds = {
  'a decimal': (owner, value) => [input(owner, 'page[price]', value)],
  'an integer': (owner, value) => [input(owner, 'page[year]', value, { type: 'number' })],
  'a date': (owner, value) => [input(owner, 'page[on]', value, { type: 'date' })],
  'a long text': (owner, value) => [input(owner, 'page[text]', value, { type: 'textarea' })],
  'a select': (owner, value, options) => {
    const el = input(owner, 'page[status]', value, { type: 'select-one' })
    el.options = options.map(option => {
      const its = { value: option, selected: option === value, defaultSelected: option === value }
      return Object.assign(its, { toggleAttribute: (_name, on) => { its.selected = its.defaultSelected = on } })
    })
    Object.defineProperty(el, 'selectedOptions', { get: () => el.options.filter(({ selected }) => selected) })
    return [el]
  },
  'a switch': (owner, value) => [
    input(owner, 'page[on]', 'false', { type: 'hidden' }),
    input(owner, 'page[on]', 'true', { type: 'checkbox', checked: value === 'true' }),
  ],
  'radio buttons': (owner, value, options) => options.map(option => input(owner, 'page[size]', option, { type: 'radio', checked: option === value })),
}
const change = (control, [...els], value) => {
  const el = control === 'radio buttons' ? els.find(el => el.value === value) : els.at(-1)
  if (control === 'a select') for (const option of el.options) option.selected = option.value === value
  else if (control === 'radio buttons') for (const other of els) other.checked = other === el
  else if (control === 'a switch') el.checked = value === 'true'
  else el.value = value
  return el
}

test('where its own has not gone in, the page shows what LiveView drew there last', async t => {
  const values = {
    'a decimal': ['10', '12', '15.00'], 'an integer': ['10', '12', '15'], 'a date': ['2027-01-01', '2027-01-02', '2027-01-03'],
    'a long text': ['Saved', 'Hers', 'His'], 'a select': ['a', 'b', 'c'], 'radio buttons': ['a', 'b', 'c'],
    'a switch': ['false', 'true', 'false'],
  }
  for (const [control, [saved, hers, his]] of Object.entries(values)) {
    for (const went of [false, true]) {
      await t.test(`${control} that ${went ? 'has' : "hasn't"} gone in`, () => {
        const main = form()
        const buffer = unstored(() => main)
        const inputs = pendingInputs({ activeElement: () => null, unheard: buffer.unheard, holds: buffer.holds })
        const els = kinds[control](main, saved, values[control])
        buffer.lost()
        const el = change(control, els, hers)
        buffer.typed(el, 's:1')
        // LiveView goes through the controls one by one: first with what was saved, then
        // with what the session has
        for (const value of [saved, his]) {
          const drawn = kinds[control](form(), value, values[control])
          els.forEach((from, i) => inputs.patching(from, drawn[i]))
        }
        const [{ key, stamp }] = buffer.again().inputs
        const shown = []
        buffer.answered([[key, stamp, went]], (input, value) => shown.push([input, value]))
        assert.deepEqual(shown, went ? [] : [[el, his]])
        assert.equal(buffer.unheard(el), false)
      })
    }
  }
})

test('what the page put in the copy LiveView draws in is not drawn by it', () => {
  const { buffer, field, key, stamp } = returned('Hers')
  const inputs = pendingInputs({ activeElement: () => null, onPage: () => field, unheard: buffer.unheard, holds: buffer.holds })
  const copy = Object.assign(title('Saved'), { isConnected: false })
  const drawn = title("A colleague's")
  inputs.patching(copy, drawn)
  assert.equal(drawn.value, 'Hers')
  inputs.patching(field, drawn)
  buffer.answered([[key, stamp, false]], show)
  assert.equal(field.value, "A colleague's")
})

test('where nothing was drawn over it, as in an input that is new, the page shows what that was drawn with', () => {
  const { buffer, field, key, stamp } = returned('Hers')
  buffer.answered([[key, stamp, false]], show)
  assert.equal(field.value, 'Saved')
})

test('what is there instead is what the editor types on in', () => {
  const { buffer, field, number, key, stamp } = returned('Hers')
  buffer.unheard(field, title("A colleague's"))
  buffer.answered([[key, stamp, false]], show)
  assert.equal(field.value, "A colleague's")
  buffer.stored(number)
  assert.equal(field.defaultValue, "A colleague's", 'that it was stored once is no news of what is there')
  field.value = "A colleague's, and hers"
  buffer.typed(field, 's:2')
  assert.equal(buffer.again().inputs[0].was, "A colleague's")
})

test('what goes to a draft stays on the page until it is there, and then shows what was drawn last', () => {
  const { buffer, field, key, stamp } = returned('Hers')
  for (const value of ["A colleague's", "A colleague's, and more"]) assert.equal(buffer.unheard(field, title(value)), true)
  assert.equal(field.value, 'Hers')
  buffer.release([key], [stamp], ["A colleague's"], show)
  assert.deepEqual([field.value, buffer.waiting], ["A colleague's, and more", false])
})

test('what is typed before the answer comes is heard of with it, and stays', () => {
  const answers = {
    'it has gone in': ({ buffer, key, stamp }) => buffer.answered([[key, stamp, true]], show),
    "it hasn't": ({ buffer, key, stamp }) => buffer.answered([[key, stamp, false]], show),
    'it is in a draft': ({ buffer, key, stamp }) => buffer.release([key], [stamp], ["A colleague's"], show),
    'it went nowhere': ({ buffer, key, stamp }) => buffer.hold([{ key, stamp }]),
    'an older server says only that it is stored': ({ buffer, number }) => buffer.stored(number),
  }
  for (const [answer, give] of Object.entries(answers)) {
    const page = returned('Hers')
    const { buffer, field } = page
    field.value = 'Hers, and more'
    buffer.typed(field, 's:2')
    buffer.unheard(field, title("A colleague's"))
    give(page)
    assert.deepEqual([field.value, buffer.unheard(field), buffer.waiting], ['Hers, and more', false, true], answer)
  }
})

test('a part of a form that LiveView draws by itself is no other than it', () => {
  const { buffer, field } = returned('Hers')
  const alone = Object.assign(title('Restored'), { form: null })
  alone.getRootNode = () => ({ querySelectorAll: () => [alone] })
  assert.equal(buffer.unheard(field, alone), true)
})

test('a variable that is drawn without a name it had is told by its place, and a row that can move is not', () => {
  const buffer = unstored(() => form())
  const at = (list, index, ids) => {
    const owner = form({ block: 'b1' })
    const row = `child_block${list}[${index}]`
    for (const [name, value] of Object.entries(ids)) input(owner, `${row}[${name}]`, value, { type: 'hidden' })
    return buffer.where(input(owner, `${row}[value]`, 'Hers'))
  }
  const saved = at('[vars]', 0, { id: '7' })
  assert.equal(samePlace(saved, at('[vars]', 0, { key: 'name' })), true)
  assert.equal(samePlace(saved, at('[vars]', 1, { key: 'role' })), false)
  assert.equal(samePlace(saved, at('[vars]', 0, { id: '8' })), false)
  assert.equal(samePlace(at('[table_rows]', 0, { id: '7' }), at('[table_rows]', 0, { sync_uid: 'one' })), false)
})

test('another row drawn in the element of one is not taken for it', () => {
  const block = form({ block: 'b1' })
  const buffer = unstored(() => form())
  const rowIn = (owner, uid, value) => {
    input(owner, 'entry_block[block][table_rows][0][sync_uid]', uid, { type: 'hidden' })
    return input(owner, 'entry_block[block][table_rows][0][vars][0][value]', value)
  }
  const cell = rowIn(block, 'one', 'Saved')
  buffer.lost()
  cell.value = 'Hers'
  buffer.typed(cell, 's:1')
  assert.equal(buffer.unheard(cell, rowIn(form({ block: 'b1' }), 'one', 'Saved')), true)
  assert.equal(buffer.unheard(cell, rowIn(form({ block: 'b1' }), 'two', 'Another')), false)
})

test('what was typed in a block is found again after the block has moved, and has no ids', () => {
  const buffer = unstored(() => form())
  const variable = (owner, ids) => {
    for (const [name, value] of Object.entries(ids)) input(owner, `entry_block[block][vars][0][${name}]`, value, { type: 'hidden' })
    return input(owner, 'entry_block[block][vars][0][value]', 'Hers')
  }
  buffer.typed(variable(form({ block: 'b1' }), { id: '7', key: 'name' }), 's:1')
  assert.equal(buffer.holds(variable(form({ block: 'b1' }), { key: 'name' })), true)
  assert.equal(buffer.holds(variable(form({ block: 'b1' }), { key: 'role' })), false)
  assert.equal(buffer.holds(variable(form({ block: 'b2' }), { key: 'name' })), false)
})

// A colleague's is drawn in the new element, and what was typed is put back in it
// (`pendingInputs.js`)
test('what was typed in a block that moves goes on from what it was typed over', () => {
  const buffer = unstored(() => form())
  const variable = (ids, value) => {
    const owner = form({ block: 'b1' })
    for (const [name, value] of Object.entries(ids)) input(owner, `entry_block[block][vars][0][${name}]`, value, { type: 'hidden' })
    return input(owner, 'entry_block[block][vars][0][value]', value)
  }
  const type = (el, value, stamp) => {
    el.value = value
    buffer.typed(el, stamp)
  }
  const before = variable({ id: '7', key: 'name' }, 'Saved')
  type(before, 'Hers', 's:1')
  buffer.sent(buffer.number(), { input: before })
  type(before, 'Hers, and', 's:2')

  before.isConnected = false
  const after = variable({ key: 'name' }, 'By a colleague')
  type(after, 'Hers, and', 's:3')
  assert.deepEqual([buffer.says(after).was, buffer.says(after).pushed], ['Saved', [['s:1', 'Hers']]])
  type(after, 'Hers, and on', 's:4')
  assert.equal(buffer.says(after).was, 'Saved')
  assert.equal(buffer.again().inputs.length, 1)

  // That one has been seen
  after.value = after.defaultValue = 'By a colleague, again'
  type(after, 'By a colleague, again, and her', 's:5')
  assert.equal(buffer.says(after).was, 'By a colleague, again')
})

test('what is typed in a row goes by the name its input has now', () => {
  const main = form()
  const buffer = unstored(() => main)
  const of = rowsOf(main, 'rowKey', '[data-row-key]')
  of(0, 'page[links][0][label]', 'First')
  const label = of(1, 'page[links][1][label]', 'Saved')
  label.value = 'Hers'
  buffer.typed(label, 's:1')
  label.name = 'page[links][0][label]'
  assert.deepEqual([buffer.says(label).name, buffer.says(label).was], ['page[links][0][label]', 'Saved'])
})

// A code field shows what was typed in it until that is stored, whatever its input is drawn with
test('a widget that goes on showing what was typed in it has shown nothing else', () => {
  const main = form()
  const buffer = unstored(() => main)
  const code = input(main, 'page[code]', 'Saved', { type: 'textarea' })
  const type = (value, stamp) => {
    code.value = value
    buffer.typed(code, stamp)
  }
  type('Hers', 's:1')
  code.value = code.defaultValue = 'By a colleague'
  assert.equal(buffer.keeps(code), true)
  code.value = 'Hers'
  type('Hers, and on', 's:2')
  assert.equal(buffer.says(code).was, 'Saved')
})
