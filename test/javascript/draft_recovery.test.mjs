import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

// The library ships unbundled source for consumer Vite builds, without a root
// ESM package declaration. Load that exact, dependency-free hook for Node tests.
async function loadHook(path) {
  const source = await readFile(new URL(`../../assets/src/hooks/${path}`, import.meta.url), 'utf8')
  return (await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`)).default
}
const draftRecovery = await loadHook('Form/draftRecovery.js')
const publishInput = await loadHook('PublishInput/index.js')

function editor(t) {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: 100000 })
  const listeners = new Map()
  const handlers = new Map()
  const sent = []
  const classes = new Set()
  const main = { values: [['page[title]', 'Working title']], matches: () => true }
  const block = { id: 'entry_block_form-abc', values: [['entry_block[text]', 'Focused text']] }
  let connected = true
  const el = {
    dataset: { draftEnabled: 'true', draftFormId: 'page_form' },
    querySelector: () => main,
    querySelectorAll: () => [block],
    addEventListener: (name, fn) => listeners.set(name, fn),
    removeEventListener: name => listeners.delete(name),
  }
  t.mock.method(globalThis, 'FormData', function (form) { return form.values })
  const previousWindow = globalThis.window
  t.after(() => {
    if (previousWindow === undefined) delete globalThis.window
    else globalThis.window = previousWindow
  })
  globalThis.window = {
    addEventListener: (name, fn) => listeners.set(name, fn),
    removeEventListener: name => listeners.delete(name),
  }
  const hook = {
    el,
    liveSocket: { isConnected: () => connected },
    pushEventTo: (_el, event, payload) => sent.push({ event, ...payload }),
    handleEvent: (name, fn) => handlers.set(name, fn),
    // Captures are pushed from their own element with `js().push`.
    js: () => ({ addClass: (_el, name) => classes.add(name), removeClass: (_el, name) => classes.delete(name), push: (_el, event, { value }) => sent.push({ event, ...value }) }),
  }
  const recovery = draftRecovery(hook)
  const emit = (name, data = {}) => handlers.get(`b:draft-${name}`)({ id: 'page_form', ...data })
  const pending = () => {
    let prevented = false
    listeners.get('beforeunload')({ preventDefault: () => { prevented = true } })
    return prevented
  }
  return {
    sent, main, recovery, emit, pending, classes,
    tick: ms => t.mock.timers.tick(ms),
    input: () => listeners.get('input')({ target: { closest: () => main } }),
    submit: () => listeners.get('submit')({ target: main }),
    // the save button and ⌘S save without a form submit (saveForm.js)
    save: () => listeners.get('brando:save')({ target: main }),
    ack: (request = sent.at(-1)) => emit('saved', request),
    disconnect() { connected = false; recovery.disconnected() },
    reconnect() { connected = true; recovery.reconnected() },
    // a heavy entry's form while its blocks load: no recovery yet
    setEnabled(on) { el.dataset.draftEnabled = on ? 'true' : undefined; recovery.updated?.() },
  }
}

test('idle editors and clean reconnects send no recovery captures', t => {
  const e = editor(t)
  e.tick(60000)
  e.disconnect()
  e.reconnect()
  e.tick(60000)
  assert.equal(e.sent.length, 0)
  assert.equal(e.pending(), false)
})

test('captures visible raw input once, three seconds after the last change', t => {
  const e = editor(t)
  e.input()
  e.tick(2000)
  e.main.values.push(['page[password]', 'excluded'])
  e.input()
  e.tick(2999)
  assert.equal(e.sent.length, 0)
  e.tick(1)
  assert.equal(e.sent.length, 1)
  assert.equal(e.sent[0].main, 'page%5Btitle%5D=Working+title')
  assert.equal(e.sent[0].blocks.abc, 'entry_block%5Btext%5D=Focused+text')
  e.ack()
  e.tick(60000)
  assert.equal(e.sent.length, 1)
  assert.equal(e.pending(), false)
})

test('continuous edits are captured at least every fifteen seconds', t => {
  const e = editor(t)
  for (let second = 0; second < 45; second++) {
    e.main.values = [['page[title]', `Edit ${second}`]]
    e.input()
    e.tick(1000)
    if ((second + 1) % 15 === 0) {
      assert.equal(e.sent.length, (second + 1) / 15)
      assert.equal(new URLSearchParams(e.sent.at(-1).main).get('page[title]'), `Edit ${second}`)
      e.ack()
    }
  }
  assert.equal(e.sent.length, 3)
})

test('server-owned changes schedule capture without DOM input', t => {
  const e = editor(t)
  e.emit('dirty')
  e.tick(3000)
  assert.equal(e.sent.length, 1)
  e.ack()
  e.tick(60000)
  assert.equal(e.sent.length, 1)
})

test('an acknowledgement preserves input edited while the capture was in flight', t => {
  const e = editor(t)
  e.input()
  e.tick(3000)
  e.tick(1000)
  e.input()
  e.ack()
  assert.equal(e.pending(), true)
  e.tick(2999)
  assert.equal(e.sent.length, 1)
  e.tick(1)
  assert.equal(e.sent.length, 2)
  e.ack()
  assert.equal(e.pending(), false)
})

test('an ignored or failed capture retries, and a late acknowledgement cannot acknowledge its replacement', t => {
  const e = editor(t)
  e.input()
  e.tick(3000)
  e.tick(11000)
  assert.equal(e.sent.length, 2)
  e.ack(e.sent[0])
  assert.equal(e.pending(), true)
  e.ack()
  assert.equal(e.pending(), false)
  e.tick(60000)
  assert.equal(e.sent.length, 2)
})

test('releasing an unchanged hidden input after Save leaves the form clean', async t => {
  const e = editor(t)
  const input = { ...publishInput(), el: { value: '1', dataset: {}, isConnected: true, dispatchEvent: e.input } }
  e.input()
  e.save()
  input.beforeUpdate()
  input.updated()
  await Promise.resolve()
  e.emit('reset', { clean: true })
  assert.equal(e.pending(), false)

  input.beforeUpdate()
  input.el.value = '2'
  input.updated()
  await Promise.resolve()
  assert.equal(e.pending(), true)
})

test('a held patch and the reply unlocking it publish only the final form', async () => {
  const sent = []
  let checked = false
  const el = { value: '', dataset: {}, isConnected: true, dispatchEvent: () => sent.push([el.value, checked]) }
  const input = { ...publishInput(), el }
  const patch = value => {
    input.beforeUpdate()
    el.value = value
    input.updated()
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

test('a value the form has itself is not published, unless its block waits for the event', async () => {
  const sent = []
  const patch = async (el, value, published) => {
    const input = { ...publishInput(), el }
    input.beforeUpdate()
    el.value = value
    el.dataset = published ? { published: '' } : {}
    input.updated()
    await Promise.resolve()
  }
  const input = change => {
    const el = { value: '', isConnected: true, dispatchEvent: () => sent.push([change, el.value]) }
    el.form = { getAttribute: () => change, setAttribute() {}, removeAttribute() {} }
    return el
  }
  const [field, block] = ['validate', 'validate_block'].map(input)
  await patch(field, 'picked by a colleague', true)
  await patch(field, 'picked here', false)
  await patch(block, 'picked', true)
  assert.deepEqual(sent, [['validate', 'picked here'], ['validate_block', 'picked']])
})

test('successful Save cancels outstanding capture work and ignores its late reply', t => {
  const e = editor(t)
  e.input()
  e.tick(3000)
  e.submit()
  e.emit('reset', { clean: true })
  e.ack()
  assert.equal(e.pending(), false)
  e.tick(60000)
  assert.equal(e.sent.length, 1)
})

test('a save from the button or ⌘S, without a form submit, also cancels capture work', t => {
  const e = editor(t)
  e.input()
  e.tick(3000)
  e.save()
  e.emit('reset', { clean: true })
  e.ack()
  assert.equal(e.pending(), false)
  e.tick(60000)
  assert.equal(e.sent.length, 1)
})

test('Save cannot acknowledge newer browser input that has not reached server validation yet', t => {
  const e = editor(t)
  e.input()
  e.tick(3000)
  e.submit()
  e.input()
  e.emit('reset', { clean: true })
  e.tick(3000)
  assert.equal(e.sent.length, 2)
  e.ack(e.sent[0])
  assert.equal(e.pending(), true)
  e.ack()
  assert.equal(e.pending(), false)
})

test('a reset with newer server changes keeps work pending', t => {
  const e = editor(t)
  e.input()
  e.submit()
  e.emit('reset', { clean: false })
  e.tick(3000)
  assert.equal(e.sent.length, 1)
  assert.equal(e.pending(), true)
})

test('offline input stays pending and is captured immediately on reconnect', t => {
  const e = editor(t)
  e.disconnect()
  e.input()
  e.tick(60000)
  assert.equal(e.sent.length, 0)
  assert.equal(e.pending(), true)
  e.reconnect()
  assert.equal(e.sent.length, 1)
  e.ack()
  assert.equal(e.pending(), false)
  e.disconnect()
  e.reconnect()
  assert.equal(e.sent.length, 1)
})

test('destroy removes scheduled work and listeners', t => {
  const e = editor(t)
  e.input()
  e.recovery.destroy()
  e.tick(60000)
  assert.equal(e.sent.length, 0)
})

test('edits waiting while recovery was off are captured once it is on', t => {
  const e = editor(t)
  e.input()
  e.disconnect()
  // reconnected to a heavy entry whose blocks are still loading
  e.setEnabled(false)
  e.reconnect()
  e.tick(60000)
  assert.equal(e.sent.length, 0)
  assert.equal(e.pending(), true)
  // the blocks arrive and recovery starts
  e.setEnabled(true)
  assert.equal(e.sent.length, 1)
  assert.ok(e.sent[0].blocks.abc, 'every block form goes with the first capture after reconnecting')
  e.ack()
  assert.equal(e.pending(), false)
})

test('turning recovery on with nothing waiting captures nothing', t => {
  const e = editor(t)
  e.setEnabled(false)
  e.setEnabled(true)
  e.tick(60000)
  assert.equal(e.sent.length, 0)
})

test('offline storage warning follows unacknowledged edits, not the connection alone', t => {
  const e = editor(t)
  e.disconnect()
  assert.equal(e.classes.has('draft-offline'), true)
  assert.equal(e.classes.has('draft-pending'), false)
  e.input()
  assert.equal(e.classes.has('draft-pending'), true)
  e.reconnect()
  e.ack()
  e.disconnect()
  assert.equal(e.classes.has('draft-pending'), false)
  e.reconnect()
  e.input()
  e.save()
  e.emit('reset', { clean: true })
  assert.equal(e.classes.has('draft-pending'), false)
})
