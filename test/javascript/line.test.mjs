import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import watchLine, { keepPage, lineIsLost } from '../../assets/src/line.js'

// The line to the server as a page sees it (`assets/src/line.js`): when it says that there
// is none, and what it does instead of LiveView's load of a new page. The socket is a
// stand-in, and time is the test's.

function setup(t, { holds = () => false, answers = true } = {}) {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const page = new EventTarget()
  const before = { window: globalThis.window, fetch: globalThis.fetch }
  Object.assign(globalThis, { window: page, fetch: () => page.fetch() })
  t.after(() => Object.assign(globalThis, before))
  page.location = { href: 'https://example.com/admin/pages/update/1' }
  page.fetch = async () => {
    if (answers === false) throw new TypeError('Failed to fetch')
    return { type: 'basic', status: answers === true ? 200 : answers }
  }
  const told = [], on = {}
  page.addEventListener('brando:line', () => told.push(lineIsLost()))
  const socket = {
    connected: true, broken: 0, pings: 0, tried: 0,
    isConnected: () => socket.connected,
    onMessage: listener => { on.message = listener },
    onOpen: listener => { on.open = listener },
    ping: () => { socket.pings++; socket.onSent() },
    breakOff: () => { socket.broken++; socket.connected = false },
    handleVisibilityChange: () => socket.tried++,
  }
  const view = {
    connected: true, destroyed: false, isConnected: () => view.connected, isDestroyed: () => view.destroyed,
    el: { contains: form => form === view.form },
  }
  const loads = []
  const liveSocket = { getSocket: () => socket, reloadWithJitter: view => loads.push(view) }
  watchLine(liveSocket, holds)
  const wait = async ms => {
    t.mock.timers.tick(ms)
    for (let i = 0; i < 5; i++) await Promise.resolve()
  }
  return {
    page, socket, view, told, loads, wait, liveSocket,
    send: () => socket.onSent(), hear: () => on.message(), open: () => { socket.connected = true; on.open() },
  }
}

test('a page that has sent something and hears nothing says so after eight seconds', async t => {
  const { send, hear, wait, told, socket } = setup(t)
  send()
  await wait(4000)
  send()
  assert.deepEqual([told, socket.pings], [[], 1], 'the server can be slow with one thing: the line is asked itself')
  await wait(4000)
  assert.deepEqual(told, [true])
  hear()
  assert.deepEqual(told, [true, false])
  await wait(60000)
  assert.deepEqual(told, [true, false], 'nothing is sent, and nothing is waited for')
})

test('a page with a form that is closed for good is left as it is', async t => {
  const { view, socket, loads, wait, liveSocket } = setup(t)
  view.form = {}
  keepPage(view.form)
  liveSocket.reloadWithJitter(view, () => {})
  await wait(10000)
  assert.deepEqual([socket.broken, loads], [0, []])
  // The next page has another
  view.form = null
  liveSocket.reloadWithJitter(view, () => {})
  view.connected = false
  await wait(10000)
  assert.deepEqual([socket.broken, loads], [1, [view]])
})

test('an answer in time says nothing', async t => {
  const { send, hear, wait, told } = setup(t)
  for (let i = 0; i < 5; i++) {
    send()
    await wait(3000)
    hear()
  }
  await wait(10000)
  assert.deepEqual(told, [])
})

test('the browser knows at once of a network that goes, and of one that is there again', async t => {
  const { page, socket, told, wait, hear, open } = setup(t)
  page.dispatchEvent(new Event('offline'))
  assert.deepEqual(told, [true])

  // A connection from before can be dead and not know it
  page.dispatchEvent(new Event('online'))
  hear()
  await wait(5000)
  assert.equal(socket.broken, 0)
  page.dispatchEvent(new Event('offline'))
  page.dispatchEvent(new Event('online'))
  await wait(5000)
  assert.equal(socket.broken, 1)

  page.dispatchEvent(new Event('online'))
  assert.equal(socket.tried, 1, 'it does not wait for its turn')
  open()
  assert.equal(told.at(-1), false)
})

test('a push without an answer breaks the connection, and the page connects again', async t => {
  const { liveSocket, view, socket, loads, wait } = setup(t)
  liveSocket.reloadWithJitter(view, () => {})
  assert.equal(socket.broken, 1)
  view.connected = true
  await wait(10000)
  assert.deepEqual(loads, [])
})

test('a page that is refused is loaded anew when it holds nothing and the server answers', async t => {
  for (const [holds, answers, loaded] of [
    [false, true, 1],
    [true, true, 0],
    // Nobody is there, or only what stands in front of a server that isn't
    [false, false, 0],
    [false, 502, 0],
    [false, 404, 1],
  ]) {
    await t.test(`holds ${holds}, answers ${answers}`, async t => {
      const { liveSocket, view, loads, socket, wait } = setup(t, { holds: () => holds, answers })
      view.connected = false
      liveSocket.reloadWithJitter(view)
      assert.equal(socket.broken, 0, 'Phoenix joins again over the same connection')
      await wait(4999)
      assert.equal(loads.length, 0)
      await wait(5001)
      assert.equal(loads.length, loaded)
    })
  }
})

test('a page that is in again, or has gone on to another, is not loaded', async t => {
  for (const state of [{ connected: true }, { connected: false, destroyed: true }]) {
    await t.test(JSON.stringify(state), async t => {
      const { liveSocket, view, loads, wait } = setup(t)
      view.connected = false
      liveSocket.reloadWithJitter(view)
      Object.assign(view, state)
      await wait(10000)
      assert.deepEqual(loads, [])
    })
  }
})

test('what is written while the server is asked stays', async t => {
  let holds = false
  const { liveSocket, view, loads, page, wait } = setup(t, { holds: () => holds })
  view.connected = false
  page.fetch = async () => { holds = true; return { type: 'basic', status: 200 } }
  liveSocket.reloadWithJitter(view)
  await wait(10000)
  assert.deepEqual(loads, [])
})

// There is no public way to this in LiveView
test('LiveView asks for a new page where the page expects it, and says why of an unanswered push alone', async () => {
  const at = ['deps', 'e2e/deps', 'assets/node_modules']
    .map(dir => new URL(`../../${dir}/phoenix_live_view/priv/static/phoenix_live_view.esm.js`, import.meta.url))
  const source = (await Promise.all(at.map(path => readFile(path, 'utf8').catch(() => null)))).find(Boolean)
  assert.ok(source, 'phoenix_live_view.esm.js not found: install the deps first')
  assert.match(source, /\n {2}reloadWithJitter\(view, log\)/)
  assert.equal(source.match(/\.reloadWithJitter\(this(\.main)?\)/g).length, 3)
  assert.equal(source.match(/\.reloadWithJitter\(this, \(\) =>/g).length, 1)
})
