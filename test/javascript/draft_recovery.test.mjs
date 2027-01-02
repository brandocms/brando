import { test } from 'node:test'
import assert from 'node:assert/strict'
import draftRecovery from '../../assets/src/hooks/Form/draftRecovery.js'
import publishInput from '../../assets/src/hooks/PublishInput/index.js'
import { drawing } from '../../assets/src/Presence/theirs.js'
import { keeps, unheard } from '../../assets/src/Presence/unstored.js'

// Those of an input, of which nothing is asked here
const attributes = { getAttribute: () => null, setAttribute() {} }

// The page's side of storing what is typed (`hooks/Form/draftRecovery.js`): it
// numbers what goes to the server, holds the typing until the server says a
// number is stored, and sends the rest again when it is back. What is held and
// how is `unstored.test.mjs`. The form is a stand-in with the DOM the hook uses.

let pages = 0

function editor(t, { page = `page_form_${++pages}`, main = form('main'), enabled = true, id = '1', search = '' } = {}) {
  const pathname = id ? `/admin/pages/update/${id}` : '/admin/pages/create'
  const listeners = new Map()
  const handlers = new Map()
  const sent = []
  const classes = new Set()
  const source = Object.assign(new EventTarget(), {})
  const previous = { window: globalThis.window, document: globalThis.document }
  globalThis.window = {
    location: { pathname, href: `https://example.com${pathname}${search}` },
    addEventListener: (name, fn) => listeners.set(name, fn),
    removeEventListener: name => listeners.delete(name),
    dispatchEvent: event => sent.push({ window: event.type, ...event.detail }),
    confirm: () => false,
  }
  globalThis.document = { dispatchEvent: event => sent.push({ flushed: event.type }), activeElement: null }
  const el = {
    id: page,
    dataset: { draftEnabled: enabled ? 'true' : undefined, draftFormId: 'page_form', ...(id && { entryId: id }) },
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
  const { window } = globalThis
  t.after(() => {
    Object.assign(globalThis, { window })
    recovery.destroy()
    Object.assign(globalThis, previous)
  })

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
  // `line.js` asks that before the page goes
  const unloads = () => recovery.waiting
  return {
    el, main, sent, classes, recovery, type, push, unloads,
    tell: event => handlers.get('b:recovery')({ id: 'page_form', ...event }),
    // The first save of a new entry patches the form to it, and then the address
    created: id => {
      el.dataset.entryId = id
      recovery.updated()
      const href = `/admin/pages/update/${id}`
      Object.assign(window.location, { pathname: href, href: `https://example.com${href}` })
      listeners.get('phx:navigate')?.({ detail: { patch: true, href, pop: false } })
    },
    patched: () => listeners.get('phx:update')?.(),
    // The focus goes `to` another element, or out of the page. Resolves when that has been seen to
    blur: (to, target = { closest: () => null }) => {
      if (!to) document.activeElement = null
      listeners.get('focusout')({ target, relatedTarget: to ?? null })
      return new Promise(resolve => setTimeout(resolve))
    },
    save: () => listeners.get('brando:save')(),
    leave: (kind, to) => listeners.get('phx:page-loading-start')({ detail: { kind, to } }),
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
  contains: () => false,
  dispatchEvent() {},
  closest: selector => (block && !['[data-row-key]', '[phx-hook="Brando.TipTap"]'].includes(selector) ? { dataset: { blockField: 'page[blocks]' } } : null),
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
  assert.deepEqual(again.inputs.map(({ draft }) => draft), ['first'])

  e.tell({ stored: again.push })
  e.type(title, 'ABC')
  e.recovery.disconnected()
  e.recovery.reconnected()
  const { inputs } = e.sent.findLast(({ event }) => event === 'unstored')
  assert.deepEqual(inputs.map(({ draft }) => draft), ['second'])
})

// A revision is opened as a working copy while the page holds a secret of the
// entry's, which no draft may have
test('each input says which draft the page had when it was typed in', t => {
  const main = form('main')
  const draft = { value: 'entry' }
  main.elements.namedItem = name => (name === '__entry_draft' ? draft : null)
  const e = editor(t, { main })
  const [code, title] = ['code', 'title'].map(name => input(main, `page[${name}]`))
  const of = () => Object.fromEntries(e.sent.findLast(({ event }) => event === 'unstored').inputs.map(({ name, draft }) => [name, draft]))
  e.type(code, 'Secret')
  const number = Number(e.push(code).get('__entry_push'))
  e.tell({ stored: number, keep: [{ name: 'page[code]', rows: [] }] })

  draft.value = 'copy'
  e.type(title, 'In the copy')
  e.recovery.disconnected()
  e.recovery.reconnected()
  assert.deepEqual(of(), { 'page[code]': 'entry', 'page[title]': 'copy' })

  // The form had the first one, and this is another
  e.tell({ stored: e.sent.at(-1).push, keep: [{ name: 'page[code]', rows: [] }] })
  e.type(code, "The copy's")
  e.recovery.disconnected()
  e.recovery.reconnected()
  assert.deepEqual(of(), { 'page[code]': 'copy' })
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

test('typing in a block that is taken out of the page before its push went is sent when the page next hears', t => {
  const block = form('block', 'b1')
  const e = editor(t)
  const text = input(block, 'entry_block[block][description]', 'b1')
  e.type(text, 'Sent')
  const number = Number(e.push(text).get('__entry_push'))
  e.type(text, 'Sent, and not')
  text.isConnected = false
  e.tell({ stored: number })
  assert.deepEqual(e.again(), [[['entry_block[block][description]', 'Sent, and not']]])
  assert.equal(e.unloads(), true)
  e.tell({ stored: e.sent.at(-1).push })
  assert.equal(e.unloads(), false)
})

// LiveView drops what an input held back, when its element goes in a patch
test('typing whose block goes in a patch before its push went is sent, though the server says nothing', async t => {
  const block = form('block', 'b1')
  const e = editor(t)
  const text = input(block, 'entry_block[block][description]', 'b1')
  e.type(text, 'Not sent')
  e.patched()
  await null
  assert.deepEqual(e.again(), [], 'its push is still to come')
  text.isConnected = false
  e.patched()
  await null
  assert.deepEqual(e.again(), [[['entry_block[block][description]', 'Not sent']]])
  e.tell({ stored: e.sent.at(-1).push })
  assert.equal(e.unloads(), false)
})

test("a page that is back sends typing in a block it hasn't drawn yet with the rest", async t => {
  const main = form('main')
  const e = editor(t, { main })
  e.recovery.disconnected()
  const text = input(form('block', 'b1'), 'entry_block[block][description]', 'b1')
  e.type(text, 'In a block')
  e.type(input(main, 'page[title]'), 'In a field')
  text.isConnected = false
  e.patched()
  e.recovery.updated()
  e.recovery.reconnected()
  await null
  assert.deepEqual(e.again(), [[['entry_block[block][description]', 'In a block'], ['page[title]', 'In a field']]])
})

test('what the server could not keep is sent again after a while, less and less often, until it could', t => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const main = form('main')
  const e = editor(t, { main })
  e.type(input(main, 'page[title]'), 'A')
  e.recovery.reconnected()
  e.type(input(main, 'page[uri]'), 'on its way')
  const pushes = () => e.sent.filter(({ event }) => event === 'unstored')
  const refuse = () => e.tell({ hold: pushes().at(-1).inputs })
  const over = () => e.sent.filter(sent => sent.window === 'brando:alert-over')
  refuse()

  let sent = 1
  for (const seconds of [30, 60, 120]) {
    t.mock.timers.tick(seconds * 1000 - 1)
    assert.equal(pushes().length, sent)
    t.mock.timers.tick(1)
    assert.equal(pushes().length, ++sent)
    const { part, inputs } = pushes().at(-1)
    assert.deepEqual([part, inputs.map(({ name }) => name)], [true, ['page[title]']])
    assert.equal(e.recovery.mayClose(), false, 'not before the server has said so')
    if (seconds < 120) refuse()
  }

  assert.deepEqual(over(), [])
  e.tell({ stored: pushes().at(-1).push })
  assert.deepEqual(over().map(({ id }) => id), ['unstored'])
  t.mock.timers.tick(3600 * 1000)
  assert.equal(pushes().length, sent)
})

test('without a connection it is left for when the page is back', t => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const main = form('main')
  const e = editor(t, { main })
  e.type(input(main, 'page[title]'), 'A')
  e.recovery.reconnected()
  e.tell({ hold: e.sent.at(-1).inputs })
  e.recovery.disconnected()
  t.mock.timers.tick(3600 * 1000)
  assert.equal(e.again().length, 1)
  e.recovery.reconnected()
  assert.equal(e.again().length, 2)
})

test('a save that closes the editor asks first when the server could not keep what was typed', t => {
  const main = form('main')
  const e = editor(t, { main })
  const asked = []
  window.confirm = message => { asked.push(message); return false }
  e.el.dataset.draftLeaveMessage = 'Leave?'
  e.type(input(main, 'page[title]'), 'A')
  assert.equal(e.recovery.mayClose(), true, 'the save takes it')
  e.recovery.reconnected()
  e.tell({ hold: e.sent.at(-1).inputs })
  assert.equal(e.recovery.mayClose(), false)
  window.confirm = () => true
  assert.equal(e.recovery.mayClose(), true)
  assert.deepEqual(asked, ['Leave?'])
  assert.equal(e.unloads(), true, 'the save can be refused')
})

// Whatever push it was in: the server counts the last ones after the save
test('a page that leaves after a save holds only what was typed since it asked for that', t => {
  const main = form('main')
  const e = editor(t, { main })
  const [title, uri] = ['title', 'uri'].map(name => input(main, `page[${name}]`))
  e.type(title, 'A')
  e.push(title)
  e.type(uri, 'a')
  e.save()
  e.tell({ saved: true })
  assert.equal(e.unloads(), true, 'a page that stays hears what is stored')
  e.tell({ leaves: true })
  assert.equal(e.unloads(), false)

  e.type(title, 'AB')
  e.type(uri, 'ab')
  e.save()
  e.type(title, 'ABC')
  e.tell({ leaves: true })
  e.recovery.reconnected()
  assert.deepEqual(e.again().at(-1), [['page[title]', 'ABC']])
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

test('what the server could not keep warns on leaving, and is sent when the page is back again', t => {
  const main = form('main')
  const e = editor(t, { main })
  e.type(input(main, 'page[title]'), 'A')
  e.recovery.reconnected()
  const { push, inputs } = e.sent.at(-1)
  e.tell({ forget: [], hold: inputs })
  e.tell({ stored: push })
  assert.equal(e.unloads(), true)
  e.recovery.disconnected()
  e.recovery.reconnected()
  assert.deepEqual(e.again(), [[['page[title]', 'A']], [['page[title]', 'A']]])
})

test('a tab that another one takes over from sends what it has, first what its widgets hold back', t => {
  const main = form('main')
  const e = editor(t, { main })
  e.type(input(main, 'page[title]'), 'A')
  e.tell({ release: true })
  assert.deepEqual(e.sent.map(({ flushed, event }) => flushed ?? event), ['brando:flush', 'unstored'])
  assert.deepEqual(e.again(), [[['page[title]', 'A']]])
})

test('a tab that another one takes over from sends what was typed after it was asked too', t => {
  const main = form('main')
  const e = editor(t, { main })
  const title = input(main, 'page[title]')
  e.type(title, 'A')
  e.tell({ release: true })
  const { inputs: [{ key, stamp }] } = e.sent.at(-1)
  e.type(title, 'AB')
  e.tell({ forget: [key], stamps: [stamp] })
  assert.deepEqual(e.again(), [[['page[title]', 'A']], [['page[title]', 'AB']]])
  e.tell({ forget: [key], stamps: [e.sent.at(-1).inputs[0].stamp] })
  assert.equal(e.unloads(), false)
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

// The content language is the account's: another tab can have switched it while
// this page was away, and each language has an entry of its own
test('typing on a settings screen that comes back with another entry is sent with the entry it was in', t => {
  const main = form('main')
  const e = editor(t, { main })
  const title = input(main, 'page[title]')
  e.recovery.disconnected()
  e.type(title, 'A, offline')
  e.el.dataset.entryId = '2'
  e.recovery.updated()
  assert.equal(e.unloads(), true)
  e.recovery.reconnected()
  const of = () => e.sent.at(-1).inputs.map(({ entry, name, value }) => [entry, name, value])
  assert.deepEqual(of(), [['1', 'page[title]', 'A, offline']])

  // The same field of the entry that is shown now is another input
  e.type(title, 'B')
  const first = e.sent.at(-1)
  e.tell({ forget: first.inputs.map(({ key }) => key), stamps: first.inputs.map(({ stamp }) => stamp) })
  assert.equal(e.unloads(), true)
  e.recovery.disconnected()
  e.recovery.reconnected()
  assert.deepEqual(of(), [[undefined, 'page[title]', 'B']])
})

test('typing that waits when a settings screen goes on to another entry is sent at once', t => {
  const main = form('main')
  const e = editor(t, { main })
  e.type(input(main, 'page[title]'), 'A')
  e.el.dataset.entryId = '2'
  e.recovery.updated()
  assert.deepEqual(e.sent.map(({ event, part, inputs }) => [event, part, inputs[0].entry]), [['unstored', true, '1']])
})

test('a new entry goes on holding what is typed once it is saved, at its new address too', t => {
  const page = 'created_form'
  const main = form('main')
  const e = editor(t, { page, main, id: null })
  e.type(input(main, 'page[title]'), 'Typed during the save')
  e.created('7')
  assert.equal(e.unloads(), true)

  e.recovery.disconnected()
  e.type(input(main, 'page[uri]'), 'typed-offline')
  e.recovery.updated()
  e.recovery.destroy()
  const typed = [[['page[title]', 'Typed during the save'], ['page[uri]', 'typed-offline']]]

  // Its blocks are loaded again, and the form with them
  const after = editor(t, { page, id: '7' })
  assert.deepEqual(after.again(), typed)
  after.leave('redirect')
  assert.deepEqual(editor(t, { page, id: null }).again(), [], 'the next new entry starts afresh')
})

test('a page that is back with another form and nothing held takes typing as any page does', t => {
  const page = 'redrawn_form'
  const before = editor(t, { page })
  before.recovery.disconnected()
  before.recovery.destroy()

  const main = form('main')
  const after = editor(t, { page, main })
  assert.deepEqual(after.again(), [])
  const title = input(main, 'page[title]')
  after.type(title, 'Typed since')
  assert.equal(unheard(title), false)
})

// A date, a colour and code are drawn by their widgets
test('a widget keeps what was typed in it until the last of that is stored, and is told then', t => {
  const main = form('main')
  const e = editor(t, { main })
  const code = input(main, 'page[wrapper]')
  const told = []
  code.dispatchEvent = ({ type, detail }) => told.push([type, detail.instead, keeps(code)])
  e.type(code, 'One')
  const first = Number(e.push(code).get('__entry_push'))
  e.type(code, 'One two')
  assert.equal(keeps(code), true)
  e.tell({ stored: first })
  assert.deepEqual(told, [])
  e.tell({ stored: Number(e.push(code).get('__entry_push')) })
  assert.deepEqual(told, [['brando:heard', false, false]])
  // Another element with the same name shows what it is drawn with
  e.type(code, 'One two three')
  assert.equal(keeps(input(main, 'page[wrapper]')), false)
})

// A row that isn't saved is taken out of the page and put in again when LiveView draws that
test('a widget that is drawn anew while the page waits is told of the answer, and once', t => {
  const main = form('main')
  const e = editor(t, { main })
  const date = input(main, 'page[on]')
  e.recovery.disconnected()
  e.type(date, '2027-02-02')
  e.recovery.reconnected()
  const [{ key, stamp }] = e.sent.findLast(({ event }) => event === 'unstored').inputs

  Object.assign(date, { isConnected: false, form: null })
  const anew = input(main, 'page[on]')
  const told = []
  anew.dispatchEvent = ({ type }) => told.push(type)
  assert.equal(unheard(anew), true)
  e.tell({ answers: [[key, stamp, true]] })
  e.tell({ stored: 1 })
  assert.deepEqual(told, ['brando:heard'])
})

// "Save and continue" on a new entry, whose answer never came. The page draws a
// blank form when it is back, so a block of the entry is gone from it.
test('a page that is led to the entry its lost first save made sends all it holds at once', t => {
  const main = form('main')
  const block = form('block', 'b1')
  const e = editor(t, { main, id: null })
  e.recovery.disconnected()
  const text = input(block, 'entry_block[block][description]', 'b1')
  e.type(input(main, 'page[title]'), 'Offline')
  e.type(input(main, 'page[uri]'), 'offline')
  e.type(text, 'In the block')

  // LiveView patches the page, tells it what came meanwhile, and that it is back
  text.isConnected = false
  e.recovery.updated()
  e.patched()
  e.tell({ release: true })
  e.recovery.reconnected()
  const all = [['page[title]', 'Offline'], ['page[uri]', 'offline'], ['entry_block[block][description]', 'In the block']]
  assert.deepEqual(e.again(), [all])
  assert.equal(e.sent.at(-1).part, undefined)
})

test('a page that goes on to the entry it made takes along what was typed until it left', t => {
  const page = 'led_form'
  const main = form('main')
  const e = editor(t, { page, main, id: null })
  const [title, uri] = ['title', 'uri'].map(name => input(main, `page[${name}]`))
  e.recovery.disconnected()
  e.type(title, 'Offline')
  e.type(uri, 'offline')
  e.recovery.reconnected()
  const { inputs } = e.sent.at(-1)
  e.type(title, 'Offline, and on')
  e.tell({ forget: inputs.map(({ key }) => key), stamps: inputs.map(({ stamp }) => stamp), leads_to: '/admin/pages/update/7' })
  assert.equal(e.unloads(), true)
  e.leave('redirect', 'https://example.com/admin/pages/update/7')
  e.recovery.destroy()

  assert.deepEqual(editor(t, { page, id: '7' }).again(), [[['page[title]', 'Offline, and on']]])
  assert.deepEqual(editor(t, { page, id: null }).again(), [], 'the next new entry starts afresh')
})

test('what an editor typed before the connection was lost doesn\'t keep a colleague\'s text from its input', async t => {
  const e = editor(t)
  const given = () => new Promise(resolve => setTimeout(resolve))
  const title = Object.assign(input(e.main, 'page[title]'), {
    isConnected: true, matches: () => true, contains: el => el === title, dispatchEvent() {}, ...attributes,
  })
  document.activeElement = title
  e.type(title, 'by Ann')
  e.tell({ stored: Number(e.push(title).get('__entry_push')) })
  assert.equal(e.recovery.show(title, 'by Bo'), false)
  e.recovery.disconnected()
  // What was saved is drawn first
  assert.equal(e.recovery.show(title, 'saved'), true)
  e.recovery.reconnected()
  assert.equal(e.recovery.show(title, 'by Bo'), true)
  assert.equal(title.value, 'by Ann')
  e.tell({ stored: e.sent.at(-1).push })
  await given()
  assert.equal(title.value, 'by Bo')
  e.recovery.show(title, 'by Bo, and on')
  assert.equal(title.value, 'by Bo, and on')

  e.recovery.disconnected()
  e.type(title, 'by Ann again')
  e.recovery.reconnected()
  assert.equal(e.recovery.show(title, 'by Bo'), false)
  e.tell({ stored: e.sent.at(-1).push })
  await given()
  assert.equal(title.value, 'by Ann again')
})

// A text with the focus, and what LiveView does to it
function focusedText(e, owner, name, block, parts = {}) {
  const attrs = { 'phx-debounce': '120' }
  const it = {
    attrs, getAttribute: name => attrs[name] ?? null, setAttribute: (name, value) => { attrs[name] = String(value) },
    removeAttribute: name => { delete attrs[name] },
  }
  const el = Object.assign(input(owner, name, block), it, {
    isConnected: true, matches: () => true, contains: to => to === el, value: 'Before', defaultValue: 'Before', ...parts,
  })
  document.activeElement = el
  const draw = value => drawing(el, { ...it, value, defaultValue: value, dataset: {} }, e.recovery.show)
  const stored = () => e.tell({ stored: Number(e.push(el).get('__entry_push')) })
  return { el, draw, stored }
}

// A block isn't drawn with what its editor has typed once the server has that
test('a text shows what the server has when its editor leaves it, and never one of their own from before', async t => {
  const cases = {
    'the answers to what was typed': [['type', 'Hello'], ['push'], ['type', 'Hello world'], ['draw', 'Hello'], ['draw', 'Hello world'], ['stored'], 'Hello world'],
    'the answer to the first of it': [['type', 'Hel'], ['push'], ['type', 'Hello'], ['draw', 'Hel'], ['stored'], 'Hello'],
    "a colleague's": [['type', 'Hers'], ['stored'], ['draw', 'His'], ['draw', 'His'], 'His'],
    'what there was before it, with an answer to something else': [['type', 'Hers'], ['draw', 'Before'], ['stored'], 'Hers'],
    'that again, once the server has hers': [['type', 'Hers'], ['stored'], ['draw', 'Before'], 'Before'],
    "a colleague's before the server had hers": [['type', 'Hers'], ['draw', 'His'], ['push'], ['draw', 'Hers'], ['stored'], 'Hers'],
    "a colleague's that she has typed over, drawn again": [['draw', 'His'], ['type', 'Hers'], ['draw', 'His'], ['stored'], 'Hers'],
  }
  for (const [what, steps] of Object.entries(cases)) {
    await t.test(what, async t => {
      const e = editor(t)
      const { el, draw, stored } = focusedText(e, form('block', 'u1'), 'child_block[title]', true)
      const shown = steps.pop()
      const does = { draw, stored, type: value => e.type(el, value), push: () => e.push(el) }
      for (const [step, value] of steps) does[step](value)
      await e.blur()
      assert.equal(el.value, shown)
    })
  }
})

test('a picker\'s search is nobody\'s text, and is left alone', async t => {
  const e = editor(t)
  const { el, draw } = focusedText(e, form('block', 'u1'), 'search', true)
  e.type(el, 'Before, and')
  draw('')
  e.type(el, 'Before, and after')
  assert.equal(el.attrs['phx-debounce'], '120')
  await e.blur()
  assert.equal(el.value, 'Before, and after')
})

// The server has made a draft of what was typed: each push of the text is one more
test('what is typed on in a text that is kept apart goes out once its editor pauses', async t => {
  for (const wait of ['120', null, 'blur']) {
    const e = editor(t)
    const { el, draw } = focusedText(e, form('block', 'u1'), 'child_block[title]', true)
    Object.assign(el.attrs, { 'phx-debounce': wait })
    const waits = []
    const type = async value => {
      e.type(el, value)
      waits.push(el.getAttribute('phx-debounce'))
      await new Promise(resolve => setTimeout(resolve))
      waits.push(el.getAttribute('phx-debounce'))
    }
    const paused = wait === 'blur' ? 'blur' : '1000'
    await type('Hers')
    draw('His')
    await type('Hers, on')
    assert.deepEqual(waits.splice(0), [wait, wait, wait, wait], 'nothing has been kept apart yet')

    const { key, stamp } = e.recovery.sent(el, e.recovery.number())
    e.tell({ forget: [key], stamps: [stamp], shows: ['His'] })
    await type('Hers, and on')
    draw('His, again')
    await type('Hers, and on and on')
    assert.deepEqual(waits.splice(0), [paused, wait, paused, wait])

    // It is the server's now
    draw('Hers, and on and on')
    await type('Hers, and that was it')
    assert.deepEqual(waits, [wait, wait])
  }
})

test('the toolbar of a rich text, and the dialog for its links, are where one writes in it', async t => {
  const button = {}
  const dialog = { closest: selector => selector === '#tiptap-link-dialog' ? dialog : null }
  // The dialog has closed, and the focus is on its way back
  const closed = [undefined, false, dialog]
  for (const [to, left, from] of [[button, false], [dialog, false], closed, [undefined, true], [{ closest: () => null }, true]]) {
    const e = editor(t)
    const text = focusedText(e, form('block', 'u1'), 'child_block[text]', true, { type: 'hidden', classList: { contains: name => name === 'tiptap-text' } })
    const tiptap = { contains: el => el === text.el || el === button, dispatchEvent() {} }
    const { closest } = text.el
    text.el.closest = selector => selector === '[phx-hook="Brando.TipTap"]' ? tiptap : closest(selector)
    e.type(text.el, '<p>Hers</p>')
    text.stored()
    text.draw('<p>His</p>')
    document.activeElement = to
    await e.blur(to, from)
    assert.equal(text.el.value, left ? '<p>His</p>' : '<p>Hers</p>')
  }
})

// Any other text goes on showing what was typed in it
test('a rich text of the entry follows the server once it is stored, and no longer when it was kept apart', t => {
  const e = editor(t)
  const text = Object.assign(input(e.main, 'page[text]'), {
    isConnected: true, classList: { contains: name => name === 'tiptap-text' }, contains: el => el === text, ...attributes,
  })
  document.activeElement = text
  const draw = value => drawing(text, { ...attributes, value, defaultValue: value, dataset: {} }, e.recovery.show)
  const stored = () => e.tell({ stored: Number(e.push(text).get('__entry_push')) })

  e.type(text, 'by Ann')
  stored()
  draw('by Bo')
  assert.equal(text.value, 'by Bo')

  e.type(text, 'by Ann again')
  draw('by Bo, and on')
  stored()
  draw('by Bo, and on and on')
  assert.equal(text.value, 'by Ann again')
})

// The entry and a revision of it opened as a working copy have the same form and path
test('a working copy and the entry each hold what was typed in them', t => {
  const page = 'copied_form'
  const main = form('main')
  const search = '?revision=1&copy=c1'
  const copy = editor(t, { page, main, search })
  copy.type(input(main, 'page[title]'), 'In the copy')
  copy.recovery.destroy()
  assert.deepEqual(editor(t, { page }).again(), [])
  assert.deepEqual(editor(t, { page, search: '?revision=1&copy=c2' }).again(), [])

  // Saved in another tab, it is the entry
  const again = editor(t, { page, search })
  assert.deepEqual(again.again(), [[['page[title]', 'In the copy']]])
  again.tell({ forget: [], stamps: [], leads_to: '/admin/pages/update/1' })
  again.leave('redirect', 'https://example.com/admin/pages/update/1')
  again.recovery.destroy()
  assert.deepEqual(editor(t, { page }).again(), [[['page[title]', 'In the copy']]])
})

// A secret, or markup a rich text refuses: no draft may hold it
test('what the server could keep nowhere is no longer refused once a form has it', t => {
  const page = 'secret_form'
  const main = form('main')
  const e = editor(t, { page, main, id: null })
  const code = input(main, 'page[code]')
  e.recovery.disconnected()
  e.type(code, 'Secret')
  e.recovery.reconnected()
  e.tell({ forget: [], stamps: [], hold: e.sent.at(-1).inputs, leads_to: '/admin/pages/update/7' })
  e.leave('redirect', 'https://example.com/admin/pages/update/7')
  e.recovery.destroy()

  const after = editor(t, { page, id: '7' })
  assert.equal(after.recovery.mayClose(), false)
  after.tell({ stored: after.sent.at(-1).push, keep: [{ name: 'page[code]', rows: [] }] })
  assert.equal(after.recovery.mayClose(), true)
  assert.equal(after.unloads(), true, 'it is held until the entry is saved')
  after.tell({ saved: true })
  assert.equal(after.unloads(), false)
})

test('a form without a session, which would never hear of it, holds nothing', t => {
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
  const el = { value: '', dataset: {}, isConnected: true, dispatchEvent: () => sent.push([el.value, checked]) }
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

test('a value the form has itself is not published, but by a block, which is told whose it is', async t => {
  editor(t)
  const sent = []
  const patch = async (el, value, published) => {
    const hook = { ...publishInput(), el }
    hook.beforeUpdate()
    el.value = value
    el.dataset = published ? { published: '' } : {}
    hook.updated()
    await Promise.resolve()
  }
  const inputOf = change => {
    const marks = {}
    const el = { value: '', isConnected: true, dispatchEvent: () => sent.push([change, el.value, ...Object.values(marks)]) }
    el.form = {
      getAttribute: () => change,
      setAttribute: (name, value) => { marks[name] = value },
      removeAttribute: name => { delete marks[name] },
      contains: () => true,
    }
    // What is typed beside it goes first
    el.form.text = { tagName: 'TEXTAREA', dispatchEvent: ({ type }) => sent.push([change, type, ...Object.values(marks)]) }
    return el
  }
  const [field, block] = ['validate', 'validate_block'].map(inputOf)
  await patch(field, 'picked by a colleague', true)
  await patch(field, 'picked here', false)
  document.activeElement = block.form.text
  await patch(block, 'picked by a colleague', true)
  await patch(block, 'picked here', false)
  assert.deepEqual(sent, [
    ['validate', 'picked here'],
    ['validate_block', 'picked by a colleague', 'nobody'],
    ['validate_block', 'blur'],
    ['validate_block', 'picked here', 'true'],
  ])
})
