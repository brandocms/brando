import test from 'node:test'
import assert from 'node:assert/strict'
import * as Y from '../../assets/node_modules/yjs/dist/yjs.mjs'
import { textSession } from '../../assets/src/Presence/textSession.js'
import * as sharedText from '../../assets/src/Presence/sharedText.js'
import { forget, unstoredOn } from '../../assets/src/Presence/unstored.js'
import saveForm, { flushPendingEdits, guardCollection } from '../../assets/src/hooks/Form/saveForm.js'

// A form with real Y.Text bindings. Only bind replies are delivered: an
// already sent update must never need its acknowledgement to let a save go.
function setup(t) {
  const previous = globalThis.document
  globalThis.document = new EventTarget()
  t.after(() => { globalThis.document = previous })
  t.mock.method(globalThis, 'FormData', function (form) { return [['title', form.title]] })

  return function editor({ load = () => Promise.resolve(sharedText), epoch = 'first', draftRecovery } = {}) {
    const sent = [], notices = [], handlers = {}, requests = new Map(), told = {}, answers = []
    const root = {
      dataset: { textSession: epoch },
      contains: el => !!el?.isConnected,
      closest: () => null,
      querySelector: () => null,
      addEventListener: (event, fn) => { handlers[event] = fn },
    }
    const form = Object.assign(new EventTarget(), {
      id: 'entry', title: 'Original', elements: [], dataset: { saveEvent: 'save_form', entry: 'entry' },
      closest: () => root, isConnected: true, getAttribute: () => null,
    })
    const hook = {
      el: root, $form: form, draftRecovery, handleEvent(name, fn) { told[name] = fn }, removeHandleEvent() {},
      markInput: t.mock.fn(),
      collectionRefused: saving => notices.push(saving ? 'retry' : 'retry collection'),
      pushEventTo(_target, event, payload, reply) {
        if (event === 'save_form') return sent.push(payload)
        const name = payload.path.at(-1)
        if (payload.bind) return new Promise(resolve => requests.set(name, resolve))
        sent.push(name)
        answers.push(reply)
      },
    }
    const connect = () => {
      const session = textSession(hook, load)
      root.brandoSession = session
      t.after(() => session.destroy())
      return session
    }
    const session = connect()
    const open = (name, tiptap) => {
      const input = Object.assign(new EventTarget(), {
        name: 'entry[' + name + ']', value: '', form, isConnected: true,
        matches: () => true, closest: () => null, hasAttribute: () => false,
      })
      session.bind(input, tiptap)
      const emit = type => {
        const event = new Event(type, { bubbles: true })
        input.dispatchEvent(event)
        handlers[type]?.(event)
      }
      const snapshot = Buffer.from(Y.encodeStateAsUpdate(new Y.Doc())).toString('base64')
      const reply = { name, kind: 'plain', snapshot }
      return {
        input, emit,
        type(value) { input.value = value; emit('input') },
        answer(result = [{ status: 'fulfilled', value: { reply } }]) { requests.get(name)(result) },
      }
    }
    const pick = (field = { isConnected: true }) => {
      const target = { closest: () => ({ querySelector: () => field }), isConnected: true }
      const loading = Promise.withResolvers()
      const locked = Promise.withResolvers()
      const detail = {
        event: 'select_option', loadingComplete: loading.promise,
        lock(el) {
          assert.equal(el, field)
          return locked.promise
        },
      }
      handlers['phx:push']({ target, detail })
      return {
        target, field,
        resolve() {
          if (target.isConnected) loading.resolve()
          if (field.isConnected) locked.resolve()
        },
      }
    }
    return { root, form, sent, notices, answers, told, pick, open, session, hook, connect, markInput: hook.markInput, save: opts => saveForm(hook, form, opts) }
  }
}

test('a repeated save collects once, after edits made while waiting, and reads the form then', async t => {
  const { open, save, form, sent } = setup(t)()
  const first = open('first')
  first.type('a')
  await save({ stay: true })
  await save({ stay: true })
  const next = open('next')
  next.type('b')
  open('untouched')
  first.answer()
  await Promise.resolve()
  assert.deepEqual(sent, ['first'])
  first.type('again')
  document.addEventListener('brando:flush', () => { form.title = 'Latest' })
  next.answer()
  await Promise.resolve()
  assert.deepEqual(sent, ['first', 'first', 'next', { form: 'title=Latest', stay: true }])
})

test('a page that is back asks for the text once the server has answered, and a save waits for what was typed', async t => {
  const { open, save, sent, hook, form, session } = setup(t)()
  const buffer = unstoredOn('entry', () => form)
  t.after(() => forget('entry'))
  hook.draftRecovery = { number: () => 1, sent() {}, takenBack() {} }
  const title = open('title')
  buffer.lost()
  buffer.typed(title.input, 's:1')
  await session.ready
  title.type('a')
  await save({ stay: true })
  assert.throws(() => title.answer(), 'nothing is asked for yet')

  const [{ key, stamp }] = buffer.again().inputs
  buffer.answered([[key, stamp, true]])
  title.emit('brando:heard')
  title.answer()
  await Promise.resolve()
  assert.deepEqual(sent, ['title', { form: 'title=Original', stay: true }])
})

test('what is typed and taken back before the text is there is held no longer', async t => {
  const { open, hook, sent } = setup(t)()
  const taken = []
  hook.draftRecovery = { number: () => 1, sent() {}, takenBack: input => taken.push(input.name) }
  await Promise.resolve()
  for (const [name, values] of [['back', ['a', '']], ['kept', ['a']], ['untouched', []]]) {
    const field = open(name)
    for (const value of values) field.type(value)
    field.answer()
    await Promise.resolve()
  }
  assert.deepEqual([taken, sent], [['entry[back]'], ['kept']])
})

// What the page holds until the server has stored it, by the push that has it
// (`Presence/unstored.js`)
const holding = () => {
  const again = []
  let [held, numbers] = [null, 0]
  const sent = ({ value }, number) => { held = { value, number } }
  const sentBack = ({ value }, number) => {
    if (held?.number !== number) return
    again.push(held.value)
    sent({ value }, ++numbers)
  }
  return { again, draftRecovery: { takenBack() {}, number: () => ++numbers, sent, sentBack } }
}

const textOf = value => {
  const doc = new Y.Doc()
  doc.getText('headline').insert(0, value)
  return Buffer.from(Y.encodeStateAsUpdate(doc)).toString('base64')
}
const bound = (name, value) => [{ status: 'fulfilled', value: { reply: { name, kind: 'plain', snapshot: textOf(value) } } }]

// A rich text's editor is there some time after the answer, and has what was typed in the
// one before it. `ready` is when it is, with whether that could go in the shared text.
const richAnswer = [{ status: 'fulfilled', value: { reply: { name: 'body', kind: 'rich', snapshot: textOf(''), value: '<p></p>', cursors: [], user: { id: 1, name: 'Ann' } } } }]
async function richText(t) {
  globalThis.getComputedStyle = () => ({ getPropertyValue: () => '' })
  t.after(() => { delete globalThis.getComputedStyle })
  const back = []
  const page = setup(t)({ draftRecovery: { number: () => 1, sent() {}, takenBack: () => back.push('taken back'), sentBack: (_input, number) => back.push(number) } })
  document.querySelectorAll = () => []
  const tiptap = { whenComposed: action => action(), startEditor: t.mock.fn(), clearEditor: t.mock.fn(() => true) }
  const field = page.open('body', tiptap)
  await page.session.ready
  const ready = carried => tiptap.startEditor.mock.calls.at(-1).arguments[2](carried)
  return { ...page, back, tiptap, field, ready }
}

test('a save waits for what was typed until the editor of the shared text has it', async t => {
  const { field, save, sent, back, ready } = await richText(t)
  field.type('<p>Ann</p>')
  await save({ stay: true })
  field.answer(richAnswer)
  await Promise.resolve()
  assert.deepEqual([sent, back], [[], []], 'the editor is not there yet')
  ready(true)
  assert.deepEqual([sent, back], [[{ form: 'title=Original', stay: true }], ['taken back']])
})

test('what was typed where a colleague has changed the same goes as typing', async t => {
  const { field, back, ready } = await richText(t)
  field.type('<p>aXc</p>')
  field.answer(richAnswer)
  await Promise.resolve()
  ready(false)
  assert.deepEqual(back, [null])
})

test('a text whose session did not answer in time is asked for again, and a save waits for it', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const { field, save, sent, ready, tiptap } = await richText(t)
  field.type('<p>Ann</p>')
  await save({ stay: true })
  const busy = async () => {
    field.answer([{ status: 'fulfilled', value: { reply: { again: 'It could not be opened' } } }])
    await Promise.resolve()
  }
  await busy()
  assert.deepEqual([sent, tiptap.startEditor.mock.callCount()], [[], 0])
  t.mock.timers.tick(2000)
  field.answer(richAnswer)
  await Promise.resolve()
  ready(true)
  assert.deepEqual(sent, [{ form: 'title=Original', stay: true }])
})

test('a text whose session never answers is read-only after five times, and says why', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const { field, tiptap } = await richText(t)
  for (let i = 0; i < 5; i++) {
    assert.equal(tiptap.startEditor.mock.callCount(), 0)
    field.answer([{ status: 'fulfilled', value: { reply: { again: 'It could not be opened' } } }])
    await Promise.resolve()
    t.mock.timers.tick(2000)
  }
  assert.deepEqual(tiptap.startEditor.mock.calls.at(-1).arguments, [null, 'It could not be opened'])
})

test('a text that turns out not to be shared holds no save back, and what was typed in it goes as typing', async t => {
  const { field, save, sent, notices, back, tiptap } = await richText(t)
  field.type('<p>Ann</p>')
  await save({ stay: true })
  const reply = { name: 'body', unsupported: 'It has a table', value: '<table></table>' }
  field.answer([{ status: 'fulfilled', value: { reply } }])
  await Promise.resolve()
  assert.deepEqual([sent, notices, back], [[], ['retry'], [null]])
  assert.equal(field.input.value, '<table></table>')
  assert.deepEqual(tiptap.startEditor.mock.calls.at(-1).arguments, [null, 'It has a table'])
  await save({ stay: true })
  assert.deepEqual(sent, [{ form: 'title=Original', stay: true }])
})

test('letters that were sent go as typing when the text is replaced, before one types on in the new one', async t => {
  const { again, draftRecovery } = holding()
  const { open, session, told, answers } = setup(t)({ draftRecovery })
  const field = open('headline')
  await session.ready
  field.answer(bound('headline', ''))
  await Promise.resolve()
  field.type('abx')
  field.type('abxy')
  told['b:text:reset']({ names: ['headline'] })
  assert.deepEqual(again, ['abxy'])

  // The text there is now has the next letter alone
  field.type('abxyz')
  field.answer(bound('headline', 'Q'))
  await Promise.resolve()
  assert.equal(field.input.value, 'Qz')
  // Two have been refused by now, which had that already
  answers.slice(0, 2).forEach(answer => answer({ error: true }))
  assert.deepEqual(again, ['abxy'])
})

test('letters that are refused go as typing once, also when the input has gone meanwhile', async t => {
  for (const gone of [false, true]) {
    const { again, draftRecovery } = holding()
    const { open, session, answers } = setup(t)({ draftRecovery })
    const field = open('headline')
    await session.ready
    field.answer(bound('headline', ''))
    await Promise.resolve()
    field.type('ab')
    field.type('abc')
    if (gone) {
      field.input.isConnected = false
      session.updated()
    }
    answers.forEach(answer => answer({ error: true }))
    assert.deepEqual(again, ['abc'])
  }
})

test('only this editor’s shared updates count as input during a save', async t => {
  const { open, markInput, session } = setup(t)()
  const field = open('headline')
  await session.ready
  field.answer()
  await Promise.resolve()
  const other = new Y.Doc()
  other.getText('headline').insert(0, 'Peer')
  field.input.brandoText.remote(Buffer.from(Y.encodeStateAsUpdate(other)).toString('base64'))
  assert.equal(field.input.value, 'Peer')
  assert.equal(markInput.mock.callCount(), 0)
  field.type('Peer and me')
  assert.equal(markInput.mock.callCount(), 1)
  field.emit('compositionstart')
  assert.equal(markInput.mock.callCount(), 2)
})

test('a write drops a repeated shortcut waiting on a bind but keeps the edit and other actions', async t => {
  const { open, form, sent, save } = setup(t)()
  await save({ stay: true })
  const field = open('headline')
  field.type('Edited')
  await save()
  flushPendingEdits(form, () => sent.push('preview'), 'preview')
  await save({ token: 7 })
  field.answer()
  await Promise.resolve()
  assert.deepEqual(sent, [
    { form: 'title=Original', stay: true }, { form: 'title=Original', token: 7 }, 'headline', 'preview',
  ])
  await save()
  assert.deepEqual(sent.at(-1), { form: 'title=Original' })
})

test('a tokened write leaves a later save and a separate form free', async t => {
  const editor = setup(t)
  const one = editor(), two = editor()
  const field = one.open('pending')
  field.type('pending')
  await one.save({ token: 7 })
  await one.save()
  await two.save()
  assert.deepEqual(one.sent, [{ form: 'title=Original', token: 7 }])
  assert.deepEqual(two.sent, [{ form: 'title=Original' }])
  field.answer()
  await Promise.resolve()
  assert.deepEqual(one.sent.slice(1), ['pending', { form: 'title=Original' }])
})

test('another collection shares the flush, with its own latest request and no save side effects', async t => {
  const { open, form, sent, save } = setup(t)()
  const field = open('headline')
  field.type('Edited')
  form.addEventListener('brando:save', () => sent.push('saving'))
  flushPendingEdits(form, () => sent.push('first target'), 'preview')
  flushPendingEdits(form, () => sent.push('last target'), 'preview')
  await save()
  assert.deepEqual(sent, [])
  field.answer()
  await Promise.resolve()
  assert.deepEqual(sent, ['headline', 'last target', 'saving', { form: 'title=Original' }])
})

test('a repeated shortcut held by composition cannot start another save after the write', async t => {
  const { open, form, sent, save } = setup(t)({ epoch: '' })
  const field = open('title')
  save({ stay: true })
  field.emit('compositionstart')
  save()
  flushPendingEdits(form, () => sent.push('preview'), 'preview')
  save({ token: 7 })
  field.emit('compositionend')
  await Promise.resolve()
  assert.deepEqual(sent, [
    { form: 'title=Original', stay: true }, { form: 'title=Original', token: 7 }, 'preview',
  ])
})

test('a native submit repeats only once after binding and flushes the latest widget value', async t => {
  const { open, form, sent, session } = setup(t)()
  const field = open('title')
  await session.ready
  field.type('Waiting')
  form.addEventListener('submit', e => guardCollection(form, e))
  const button = { form }
  form.addEventListener('submit', event => sent.push([form.title, event.submitter]))
  form.requestSubmit = submitter => form.dispatchEvent(Object.assign(new Event('submit', { cancelable: true }), { submitter }))
  document.addEventListener('brando:flush', () => { form.title = 'Flushed' })
  assert.equal(form.requestSubmit(button), false)
  assert.equal(form.requestSubmit(button), false)
  assert.deepEqual(sent, [])
  field.answer()
  await Promise.resolve()
  assert.deepEqual(sent, ['title', ['Flushed', button]])
})

test('a session that ends while flushing a widget cannot start collection', async t => {
  const { form, root, session, sent } = setup(t)()
  await session.ready
  document.addEventListener('brando:flush', () => {
    session.destroy()
    root.brandoSession = null
  })
  flushPendingEdits(form, () => sent.push('preview'))
  assert.deepEqual(sent, [])
})

for (const reason of ['disconnect', 'removed', 'refused']) {
  test(reason + ' drops the queued preview click and allows the next one', async t => {
    const { open, form, sent, notices, session, connect } = setup(t)()
    const field = open('headline')
    await session.ready
    field.type('Pending')
    const button = Object.assign(new EventTarget(), {
      dataset: { collectEntry: 'preview' }, isConnected: true, closest: () => button,
      click: () => button.dispatchEvent(new Event('click', { cancelable: true })),
    })
    button.addEventListener('click', event => guardCollection(form, event))
    button.addEventListener('click', () => sent.push('preview'))
    assert.equal(button.click(), false)
    if (reason === 'disconnect') { session.destroy(); await connect().ready }
    if (reason === 'removed') button.isConnected = false
    field.answer(reason === 'refused' ? [] : undefined)
    await Promise.resolve()
    assert.deepEqual(notices, reason === 'refused' ? ['retry collection'] : [])
    assert.ok(!sent.includes('preview'))
    button.isConnected = true
    assert.equal(button.click(), true)
    assert.equal(sent.at(-1), 'preview')
  })
}

test('collection waits for an IME edit past the bind reply and sees the committed value', async t => {
  const { open, form, sent } = setup(t)()
  const field = open('headline')
  field.emit('compositionstart')
  field.type('ご')
  await flushPendingEdits(form, () => sent.push(field.input.value))
  field.answer()
  await Promise.resolve()
  assert.deepEqual(sent, [])
  field.input.value = '語'
  field.emit('compositionend')
  await Promise.resolve()
  assert.deepEqual(sent, ['headline', '語'])
})

test('a dropped connection cannot submit from the old session, even if its reply arrives after rejoining', async t => {
  const { open, root, session, connect, save, sent } = setup(t)()
  const field = open('headline')
  field.type('Unsaved')
  await save()
  session.destroy()
  root.brandoSession = null
  await save()
  connect()
  field.answer()
  await Promise.resolve()
  assert.deepEqual(sent, [])
  await save()
  assert.deepEqual(sent, [{ form: 'title=Original' }])
})

for (const reason of ['epoch changed', 'removed', 'reused row', 'rejected', 'missing target', 'refused', 'invalid snapshot']) {
  test(reason + ' cancels the waiting save and leaves the next attempt free', async t => {
    const { open, root, session, connect, save, sent } = setup(t)()
    const field = open('headline')
    field.type('Unsaved')
    await save()
    if (reason === 'epoch changed') root.dataset.textSession = 'second'
    if (reason === 'removed') field.input.isConnected = false
    if (reason === 'reused row') field.input.name = 'entry[other]'
    const failure = {
      rejected: [{ status: 'rejected', reason: 'lost' }],
      'missing target': [],
      refused: [{ status: 'fulfilled', value: { reply: { error: true } } }],
      'invalid snapshot': [{ status: 'fulfilled', value: { reply: { name: 'headline', kind: 'plain', snapshot: '!' } } }],
    }
    field.answer(failure[reason])
    await Promise.resolve()
    assert.deepEqual(sent, [])
    assert.equal(field.input.brandoText, undefined)
    if (reason === 'epoch changed') { session.destroy(); connect() }
    await save()
    assert.deepEqual(sent, [{ form: 'title=Original' }])
  })
}

test('a removed caption cancels its pending reset and cannot clear the replacement editor', async t => {
  const { open, save, sent, notices, session } = setup(t)()
  const tiptap = { startEditor: t.mock.fn(), clearEditor: t.mock.fn() }
  const caption = open('caption', tiptap)
  caption.type('')
  await save({ mode: 'new' })
  assert.deepEqual(sent, [])

  // The reply is in flight when the same input is used for another row.
  caption.answer()
  session.release(caption.input)
  caption.input.value = '<p>Replacement</p>'
  session.bind(caption.input, tiptap)
  await Promise.resolve()
  assert.equal(tiptap.startEditor.mock.callCount(), 0)
  assert.equal(tiptap.clearEditor.mock.callCount(), 0)
  assert.equal(caption.input.value, '<p>Replacement</p>')
  assert.deepEqual(notices, ['retry'])
  save()
  assert.deepEqual(sent, [{ form: 'title=Original' }])
})

test('a rejected import cancels a pending save once and a retry sends the edit with the new choice', async t => {
  const { promise, reject } = Promise.withResolvers()
  const load = t.mock.fn(() => Promise.resolve(sharedText))
  load.mock.mockImplementationOnce(() => promise)
  t.mock.method(console, 'error', () => {})
  const { save, sent, notices, open, session } = setup(t)({ load })
  const field = open('headline')
  field.type('Typed before the import')
  save({ mode: 'minor' })
  save({ mode: 'minor' })
  reject(new Error('offline'))
  await session.ready
  assert.deepEqual(sent, [])
  assert.deepEqual(notices, ['retry'])
  assert.equal(field.input.value, 'Typed before the import')
  save()
  await session.ready
  field.answer()
  await Promise.resolve()
  assert.deepEqual(sent, ['headline', { form: 'title=Original' }])
})

for (const result of ['resolves', 'rejects']) {
  test('an import that ' + result + ' after disconnect cannot resume or refuse a save in the new session', async t => {
    const { promise, resolve, reject } = Promise.withResolvers()
    const load = t.mock.fn(() => Promise.resolve(sharedText))
    load.mock.mockImplementationOnce(() => promise)
    const { save, sent, notices, open, root, connect, session } = setup(t)({ load })
    open('headline').type('Typed')
    save({ mode: 'new' })
    session.destroy()
    root.brandoSession = null
    save()
    connect()
    if (result === 'resolves') resolve(sharedText)
    else reject(new Error('offline'))
    await session.ready
    assert.deepEqual(notices, [])
    assert.deepEqual(sent, [])
    save()
    assert.deepEqual(sent, [{ form: 'title=Original' }])
  })
}

test('a review collection waits for typing while its continuation does not', async t => {
  const { save, sent, open } = setup(t)()
  const field = open('headline')
  field.type('Typed')
  await save({ token: 1, collect: true })
  assert.deepEqual(sent, [])
  field.answer()
  await Promise.resolve()
  open('another').type('Later')
  save({ token: 2 })
  assert.deepEqual(sent, ['headline', { form: 'title=Original', token: 1 }, { form: 'title=Original', token: 2 }])
})

test('a transformer waits for both multi-select replies before resuming a save and a preview', async t => {
  const { pick, sent, form, save, session } = setup(t)({ epoch: '' })
  const first = pick(), second = pick()
  save()
  save()
  flushPendingEdits(form, () => sent.push('preview'))
  assert.deepEqual(sent, [])
  first.resolve()
  first.target.isConnected = false
  session.updated()
  await Promise.resolve()
  assert.deepEqual(sent, [])
  second.resolve()
  await Promise.resolve()
  assert.deepEqual(sent, [{ form: 'title=Original' }, 'preview'])
})

test('a disappearing option button still waits for its field’s latest reply, even with no change', async t => {
  const { pick, save, sent, session } = setup(t)({ epoch: '' })
  const first = pick(), second = pick(first.field)
  save({ stay: true })
  first.resolve()
  second.target.isConnected = false
  session.updated()
  await Promise.resolve()
  assert.deepEqual(sent, [])
  second.resolve()
  await Promise.resolve()
  assert.deepEqual(sent, [{ form: 'title=Original', stay: true }])
  save()
  assert.equal(sent.length, 2)
})

test('a removed transformer control cannot keep later saves waiting on a lost reply', async t => {
  const { pick, save, sent, session } = setup(t)({ epoch: '' })
  const { target, field } = pick()
  save({ mode: 'new' })
  target.isConnected = false
  field.isConnected = false
  session.updated()
  await Promise.resolve()
  save()
  assert.deepEqual(sent, [{ form: 'title=Original' }])
})

test('without sharing, composition holds the widget flush and never loads Yjs', async t => {
  const load = t.mock.fn()
  const { save, sent, open } = setup(t)({ epoch: '', load })
  const field = open('headline')
  document.addEventListener('brando:flush', () => sent.push(field.input.value))
  field.emit('compositionstart')
  field.type('ご')
  save({ stay: true })
  save()
  assert.deepEqual(sent, [])
  field.type('語')
  field.emit('compositionend')
  await Promise.resolve()
  assert.equal(load.mock.callCount(), 0)
  assert.deepEqual(sent, ['語', { form: 'title=Original' }])
})

test('a field returned to ordinary validation keeps waiting for the IME commit', async t => {
  const { open, save, sent, session } = setup(t)()
  const field = open('headline')
  field.emit('compositionstart')
  field.type('ご')
  await session.ready
  field.answer([])
  await Promise.resolve()
  assert.equal(field.input.brandoText, undefined)
  document.addEventListener('brando:flush', () => sent.push(field.input.value))
  save()
  assert.deepEqual(sent, [])
  field.input.value = '語'
  field.emit('compositionend')
  await Promise.resolve()
  assert.deepEqual(sent, ['語', { form: 'title=Original' }])
})

test('a removed ordinary input drops its waiting save without blocking the replacement', t => {
  const { open, save, sent, session } = setup(t)({ epoch: '' })
  const field = open('headline')
  field.emit('compositionstart')
  save({ mode: 'new' })
  field.input.isConnected = false
  session.updated()
  save()
  assert.deepEqual(sent, [{ form: 'title=Original' }])
})
