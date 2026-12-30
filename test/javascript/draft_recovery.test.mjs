import { test } from 'node:test'
import assert from 'node:assert/strict'
import draftRecovery from '../../assets/src/hooks/Form/draftRecovery.js'
import publishInput from '../../assets/src/hooks/PublishInput/index.js'

// The page's side of storing what is typed (`hooks/Form/draftRecovery.js`): it
// numbers what goes to the server, holds the typing until the server says a
// number is stored, and sends the rest again when it is back. What is held and
// how is `unstored.test.mjs`. The form is a stand-in with the DOM the hook uses.

let pages = 0

function editor(t, { page = `page_form_${++pages}`, main = form('main'), enabled = true } = {}) {
  const listeners = new Map()
  const handlers = new Map()
  const sent = []
  const classes = new Set()
  const source = Object.assign(new EventTarget(), {})
  const previous = { window: globalThis.window, document: globalThis.document }
  t.after(() => Object.assign(globalThis, previous))
  globalThis.window = {
    location: { pathname: '/admin/pages/update/1', href: 'https://example.com/admin/pages/update/1' },
    addEventListener: (name, fn) => listeners.set(name, fn),
    removeEventListener: name => listeners.delete(name),
    confirm: () => false,
  }
  globalThis.document = { dispatchEvent: event => sent.push({ flushed: event.type }), activeElement: null }
  const el = {
    id: page,
    dataset: { draftEnabled: enabled ? 'true' : undefined, draftFormId: 'page_form', entryId: '1' },
    querySelector: () => source,
    contains: () => false,
    addEventListener: (name, fn) => listeners.set(name, fn),
    removeEventListener: name => listeners.delete(name),
  }
  let sequence = 0
  const hook = {
    el,
    $form: main,
    stamp: () => `page:${sequence}`,
    handleEvent: (name, fn) => handlers.set(name, fn),
    js: () => ({
      addClass: (_el, name) => classes.add(name),
      removeClass: (_el, name) => classes.delete(name),
      push: (_el, event, { value }) => sent.push({ event, ...value }),
    }),
  }
  const recovery = draftRecovery(hook)

  const type = (input, value) => {
    input.value = value
    sequence++
    recovery.typed(input, hook.stamp())
  }
  // What LiveView does to push an input's change
  const push = input => {
    const data = new Map([['__entry_draft', 'a token']])
    data.set = (key, value) => Map.prototype.set.call(data, key, value)
    listeners.get('formdata')({ target: input.form, formData: data })
    listeners.get('phx:push')({ target: input, detail: { eventType: 'change' } })
    listeners.get('phx:push')({ target: input.form, detail: { eventType: 'change' } })
    return data
  }
  const unloads = () => {
    let prevented = false
    listeners.get('beforeunload')({ preventDefault: () => { prevented = true } })
    return prevented
  }
  return {
    el, sent, classes, recovery, type, push, unloads,
    tell: event => handlers.get('b:recovery')({ id: 'page_form', ...event }),
    leave: kind => listeners.get('phx:page-loading-start')({ detail: { kind } }),
    again: () => sent.filter(({ event }) => event === 'unstored').map(({ inputs }) => inputs.map(({ name, value }) => [name, value])),
  }
}

function form(name, block) {
  const el = {
    name, brandoInputRevision: 0, elements: [], dataset: { entry: 'page' },
    getAttribute: attribute => ({
      id: block ? `child_block_form-${block}` : 'page_form_form', 'phx-change': block ? 'validate_block' : 'validate',
    })[attribute],
    querySelectorAll: () => [],
  }
  el.elements.namedItem = () => null
  return el
}

const input = (owner, name, block) => ({
  name, value: '', type: 'text', form: owner, dataset: {},
  hasAttribute: () => false,
  closest: selector => (block && selector !== '[data-row-key]' ? { dataset: { blockField: 'page[blocks]' } } : null),
})

test('a page where nothing was typed says so when it is back, and warns of nothing', t => {
  const e = editor(t)
  assert.equal(e.unloads(), false)
  e.recovery.disconnected()
  e.recovery.reconnected()
  assert.deepEqual(e.again(), [[]])
})

test('typing holds the page until the push that carried it is stored', t => {
  const main = form('main')
  const e = editor(t, { main })
  const title = input(main, 'page[title]')

  e.type(title, 'A')
  assert.equal(e.unloads(), true)
  assert.equal(e.classes.has('draft-pending'), true)

  const first = Number(e.push(title).get('__entry_push'))
  e.type(title, 'AB')
  e.tell({ stored: first })
  assert.equal(e.unloads(), true, 'the letter typed since is not stored')

  const second = Number(e.push(title).get('__entry_push'))
  assert.ok(second > first)
  e.tell({ stored: second })
  assert.equal(e.unloads(), false)
  assert.equal(e.classes.has('draft-pending'), false)
})

test('what is sent again says which draft the page had when it was typed', t => {
  const main = form('main')
  const draft = { value: 'first' }
  main.elements.namedItem = name => (name === '__entry_draft' ? draft : null)
  const e = editor(t, { main })
  const title = input(main, 'page[title]')
  e.type(title, 'A')
  e.recovery.disconnected()
  // The page is drawn by another process by now
  draft.value = 'second'
  e.type(title, 'AB')
  e.recovery.reconnected()
  const [again] = e.sent.filter(({ event }) => event === 'unstored')
  assert.equal(again.draft, 'first')

  e.tell({ stored: again.push })
  e.type(title, 'ABC')
  e.recovery.disconnected()
  e.recovery.reconnected()
  assert.equal(e.sent.findLast(({ event }) => event === 'unstored').draft, 'second')
})

test("a word for another form on the page changes nothing", t => {
  const main = form('main')
  const e = editor(t, { main })
  const title = input(main, 'page[title]')
  e.type(title, 'A')
  const number = Number(e.push(title).get('__entry_push'))
  e.tell({ id: 'other_form', stored: number })
  assert.equal(e.unloads(), true)
})

test("a block's form says which input of the page it brings", t => {
  const block = form('block', 'b1')
  const e = editor(t)
  const text = input(block, 'entry_block[block][description]', 'b1')
  e.type(text, 'Intro')
  const data = e.push(text)
  assert.equal(data.get('__entry_operation'), 'page:1')
  assert.ok(Number(data.get('__entry_push')) > 0)
})

test('a page that is back sends what it typed, before and while it was away', t => {
  const main = form('main')
  const block = form('block', 'b1')
  const e = editor(t, { main })
  const title = input(main, 'page[title]')
  e.type(title, 'Sent, and never answered')
  const lost = Number(e.push(title).get('__entry_push'))
  e.recovery.disconnected()
  e.type(input(block, 'entry_block[block][description]', 'b1'), 'Offline')
  e.recovery.reconnected()

  assert.deepEqual(e.again(), [[
    ['page[title]', 'Sent, and never answered'],
    ['entry_block[block][description]', 'Offline'],
  ]])

  // The number of a process that is gone means nothing to the next one
  e.tell({ stored: lost })
  assert.equal(e.unloads(), true)
  e.tell({ stored: e.sent.find(({ event }) => event === 'unstored').push })
  assert.equal(e.unloads(), false)
})

test('what the server keeps elsewhere is let go of', t => {
  const main = form('main')
  const e = editor(t, { main })
  e.type(input(main, 'page[title]'), 'A')
  e.recovery.reconnected()
  const [{ key }] = e.sent.at(-1).inputs
  e.tell({ forget: [key] })
  assert.equal(e.unloads(), false)
})

test('a tab that another one takes over from sends what it has, first what its widgets hold back', t => {
  const main = form('main')
  const e = editor(t, { main })
  e.type(input(main, 'page[title]'), 'A')
  e.tell({ release: true })
  assert.deepEqual(e.sent.map(({ flushed, event }) => flushed ?? event), ['brando:flush', 'unstored'])
  assert.deepEqual(e.again(), [[['page[title]', 'A']]])
})

test('a form that LiveView draws from the start sends what the one before it held', t => {
  const page = 'replaced_form'
  const first = form('main')
  const before = editor(t, { page, main: first })
  before.type(input(first, 'page[title]'), 'A')
  before.recovery.disconnected()
  before.recovery.destroy()

  const after = editor(t, { page })
  assert.deepEqual(after.again(), [[['page[title]', 'A']]])
  after.leave('redirect')
  after.recovery.destroy()

  assert.deepEqual(editor(t, { page }).again(), [], 'another visit to the page starts afresh')
})

test('a settings screen that goes on to another entry leaves the typing of the first', t => {
  const main = form('main')
  const e = editor(t, { main })
  e.type(input(main, 'page[title]'), 'A')
  e.el.dataset.entryId = '2'
  e.recovery.updated()
  assert.equal(e.unloads(), false)
})

test('a form whose work is stored nowhere holds nothing', t => {
  const main = form('main')
  const e = editor(t, { main, enabled: false })
  e.type(input(main, 'page[title]'), 'A')
  assert.equal(e.unloads(), false)
})

test("a push doesn't name the draft the page has: only the form it is back with does", t => {
  const main = form('main')
  const e = editor(t, { main })
  const title = input(main, 'page[title]')
  e.type(title, 'A')
  const data = e.push(title)
  assert.equal(data.has('__entry_draft'), false)
  assert.match(data.get('__entry_push'), /^\d+$/)
})

test('shared text is held by the update that carries it', async t => {
  const main = form('main')
  const e = editor(t, { main })
  const title = input(main, 'page[title]')
  e.type(title, 'A')
  const number = e.recovery.number()
  e.recovery.sent(title, number)
  assert.equal(e.unloads(), true)
  e.tell({ stored: number })
  assert.equal(e.unloads(), false)
})

test('a held patch and the reply unlocking it publish only the final form', async () => {
  const sent = []
  let checked = false
  const el = { value: '', isConnected: true, dispatchEvent: () => sent.push([el.value, checked]) }
  const hook = { ...publishInput(), el }
  const patch = value => {
    hook.beforeUpdate()
    el.value = value
    hook.updated()
  }

  patch('1')
  checked = true
  await Promise.resolve()
  assert.deepEqual(sent, [['1', true]])

  // undoRefs briefly restores the older form before the reply puts it back.
  checked = false
  patch('')
  checked = true
  patch('1')
  await Promise.resolve()
  assert.deepEqual(sent, [['1', true]])
})
