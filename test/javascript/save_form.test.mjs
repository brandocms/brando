import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import ofForm from '../../assets/src/hooks/Form/ofForm.js'
import watchLine from '../../assets/src/line.js'
import saveForm, { PHX_PRIVATE, PHX_HAS_SUBMITTED } from '../../assets/src/hooks/Form/saveForm.js'

// The save button and ⌘S save by pushing the entry form's fields, not by
// submitting the form (`assets/src/hooks/Form/saveForm.js`).

function setup(t, { saveEvent = 'save_form', active = null } = {}) {
  const pushed = []
  const dispatched = []
  const saveSource = { id: 'page_form-save-source' }
  const wrapper = { contains: el => el !== null, querySelector: selector => (selector === '[data-save-source]' ? saveSource : null) }
  const inputs = [{ name: 'page[title]' }, { name: 'page[uri]' }]
  const form = {
    dataset: saveEvent ? { saveEvent } : {},
    elements: inputs,
    values: [['page[title]', 'Title'], ['upload', { file: true }]],
    closest: () => wrapper,
    dispatchEvent: event => dispatched.push(event),
  }
  t.mock.method(globalThis, 'FormData', function (form) { return form.values })
  const previous = globalThis.document
  const flushed = []
  globalThis.document = { activeElement: active, body: {}, dispatchEvent: event => flushed.push({ event, pushedBefore: pushed.length }) }
  t.after(() => { globalThis.document = previous })
  const hook = {
    js: () => ({ push: (el, event, { value }) => pushed.push({ el, event, value }) }),
    pushEventTo: (el, event, value) => pushed.push({ el, event, value, fromHook: true }),
  }
  return { hook, form, inputs, saveSource, pushed, dispatched, flushed }
}

test('pushes the fields from the save source, not the hook element, with the token', t => {
  const s = setup(t)
  saveForm(s.hook, s.form, { token: 7 })
  assert.deepEqual(s.pushed, [{ el: s.saveSource, event: 'save_form', value: { form: 'page%5Btitle%5D=Title', token: 7 } }])
})

test('⌘S says in the same push to stay, instead of pushing that from the hook element', t => {
  const s = setup(t)
  saveForm(s.hook, s.form, { stay: true })
  assert.deepEqual(s.pushed, [{ el: s.saveSource, event: 'save_form', value: { form: 'page%5Btitle%5D=Title', stay: true } }])
})

test('without a connection nothing is saved, and the page says that there is none', t => {
  const s = setup(t)
  const page = new EventTarget()
  const previous = globalThis.window
  globalThis.window = page
  let connected = false, told = 0
  t.after(() => { globalThis.window = previous; connected = true })
  watchLine({ getSocket: () => ({ isConnected: () => connected, onMessage() {}, onOpen() {} }) }, () => false)
  page.addEventListener('brando:line', () => told++)
  saveForm(s.hook, s.form, { stay: true })
  saveForm(s.hook, s.form)
  assert.deepEqual([s.pushed.length, s.flushed.length, told], [0, 0, 2])
  connected = true
  saveForm(s.hook, s.form)
  assert.deepEqual([s.pushed.length, told], [1, 2])
})

test('a save that closes the editor is not made when the editor would rather stay', t => {
  const s = setup(t)
  let asked = 0
  ofForm(s.form).mayClose = () => { asked++; return false }
  for (const options of [undefined, {}, { mode: 'new' }]) saveForm(s.hook, s.form, options)
  assert.deepEqual([s.pushed.length, asked], [0, 3])

  for (const options of [{ stay: true }, { mode: 'minor' }, { token: 7 }]) saveForm(s.hook, s.form, options)
  assert.deepEqual([s.pushed.length, asked], [3, 3])
  ofForm(s.form).mayClose = () => true
  saveForm(s.hook, s.form)
  assert.equal(s.pushed.length, 4)
})

test('the collection and its write report the input revision even when a second shortcut intervenes', t => {
  const s = setup(t)
  ofForm(s.form).inputRevision = 1
  saveForm(s.hook, s.form)
  ofForm(s.form).inputRevision++
  saveForm(s.hook, s.form, { stay: true })
  saveForm(s.hook, s.form, { token: 7 })
  assert.deepEqual(s.pushed.map(({ value }) => value.input_revision), [1, 2, 2])
})

test('marks the form submitted, so errors show for untouched fields, and tells the form of the save', t => {
  const s = setup(t)
  saveForm(s.hook, s.form)
  for (const input of s.inputs) assert.equal(input.phxPrivate['phx-has-submitted'], true)
  assert.equal(s.form.phxPrivate['phx-has-submitted'], true)
  assert.deepEqual(s.dispatched.map(event => event.type), ['brando:save'])
})

test('flushes the focused input with a blur marked as a flush, keeping the focus', t => {
  const events = []
  const input = { tagName: 'INPUT', dispatchEvent: event => events.push(event) }
  const s = setup(t, { active: input })
  saveForm(s.hook, s.form)
  assert.equal(events.length, 1)
  assert.equal(events[0].type, 'blur')
  assert.equal(events[0].brandoFlush, true)
  assert.equal(globalThis.document.activeElement, input)
})

test("flushes a widget's hidden input when its editor has the focus", t => {
  const events = []
  const hidden = { dispatchEvent: event => events.push(event) }
  const editor = { tagName: 'DIV', closest: () => ({ querySelector: () => hidden }) }
  const s = setup(t, { active: editor })
  saveForm(s.hook, s.form)
  assert.deepEqual(events.map(event => event.type), ['blur'])
})

test('widgets that hold a change back are asked for it before the save is pushed', t => {
  const s = setup(t)
  saveForm(s.hook, s.form)
  assert.deepEqual(s.flushed.map(({ event, pushedBefore }) => [event.type, pushedBefore]), [['brando:flush', 0]])
  assert.equal(s.pushed.length, 1)
})

test('a collection scopes the widget flush and leaves focus in another form alone', t => {
  const events = []
  const input = { tagName: 'INPUT', dispatchEvent: event => events.push(event) }
  const s = setup(t, { active: input })
  const root = s.form.closest()
  root.contains = el => el !== input
  saveForm(s.hook, s.form)
  assert.equal(s.flushed[0].event.detail?.root, root)
  assert.deepEqual(events, [])
})

test('a form that takes no save event is submitted', t => {
  const s = setup(t, { saveEvent: null })
  saveForm(s.hook, s.form)
  assert.deepEqual(s.pushed, [])
  assert.deepEqual(s.dispatched.map(event => event.type), ['submit'])
})

// Marking inputs submitted writes LiveView's private DOM keys, which are
// internals: this fails when a LiveView upgrade renames them.
test("the keys it marks inputs submitted with are LiveView's own", async () => {
  const candidates = [
    '../../deps/phoenix_live_view/priv/static/phoenix_live_view.esm.js',
    '../../e2e/deps/phoenix_live_view/priv/static/phoenix_live_view.esm.js',
    '../../assets/node_modules/phoenix_live_view/priv/static/phoenix_live_view.esm.js',
  ]

  let liveView = null
  for (const path of candidates) {
    liveView = await readFile(new URL(path, import.meta.url), 'utf8').catch(() => null)
    if (liveView) break
  }

  assert.ok(liveView, 'phoenix_live_view.esm.js not found: install the deps first')
  assert.match(liveView, new RegExp(`var PHX_PRIVATE = "${PHX_PRIVATE}";`))
  assert.match(liveView, new RegExp(`var PHX_HAS_SUBMITTED = "${PHX_HAS_SUBMITTED}";`))
  assert.match(liveView, /isUsedInput\(el\) \{\s+return [^}]*PHX_HAS_SUBMITTED/)
})
