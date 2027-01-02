import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import watchLine, { keepPage, lineIsLost, pageIsOver } from '../../assets/src/line.js'

// The line to the server as a page sees it (`assets/src/line.js`): when it says that there
// is none, and what it does instead of LiveView's load of a new page. The socket is a
// stand-in, and time is the test's.

function setup(t, { holds = () => false, answers = true } = {}) {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const page = new EventTarget()
  const before = { window: globalThis.window, fetch: globalThis.fetch }
  Object.assign(globalThis, { window: page, fetch: () => page.fetch() })
  t.after(() => Object.assign(globalThis, before))
  page.location = { href: 'https://example.com/admin/pages/update/1', pathname: '/admin/pages/update/1' }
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
    online: () => socket.tried++,
  }
  const view = {
    id: 'page', connected: true, destroyed: false, channel: { topic: 'lv:page' },
    isConnected: () => view.connected, isDestroyed: () => view.destroyed, isJoinPending: () => view.pending,
    el: { contains: form => form === view.form },
  }
  const loads = []
  page.location.reload = () => loads.push(view)
  // As LiveView's: it waits by itself, and then takes the page with what is in it
  const storage = new Map()
  const liveSocket = {
    main: view, roots: { page: view }, pendingLink: null,
    sessionStorage: { getItem: key => storage.get(key) ?? null, setItem: (key, value) => storage.set(key, String(value)), removeItem: key => storage.delete(key) },
    getSocket: () => socket,
    reloadWithJitter() {
      socket.connected = false
      setTimeout(() => { view.destroyed = true; loads.push("LiveView's own") }, 5000)
    },
    unload() { view.destroyed = true },
    redirect(...to) { this.unload(); loads.push(to) },
    historyRedirect(...to) { loads.push(to) },
    newRootView: el => ({ join: () => joined.push(el) }),
  }
  const joined = []
  watchLine(liveSocket, holds)
  const wait = async ms => {
    t.mock.timers.tick(ms)
    for (let i = 0; i < 5; i++) await Promise.resolve()
  }
  return {
    page, socket, view, told, loads, wait, liveSocket, storage, joined,
    isIn: () => { view.connected = true; on.message({ topic: 'lv:page', payload: { response: { rendered: {} } } }) },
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

test('a page that holds something is refused three times, and says that the server will not have it back', async t => {
  let holds = true
  const { liveSocket, view, loads, told, wait, isIn, page } = setup(t, { holds: () => holds })
  view.connected = false
  for (const over of [false, false, true]) {
    liveSocket.reloadWithJitter(view)
    assert.equal(!!pageIsOver(), over)
  }
  await wait(60000)
  assert.deepEqual([loads, told], [[], [false]])
  pageIsOver()()
  assert.deepEqual(loads, [view], 'its editor loads it')

  // The server was only starting
  isIn()
  assert.deepEqual([pageIsOver(), told.length], [null, 2])

  // And one with nothing in it goes by itself, in the same moment as it is asked
  holds = false
  view.connected = false
  liveSocket.reloadWithJitter(view)
  page.fetch = async () => ({ type: 'basic', status: 200 })
  await wait(10000)
  assert.deepEqual(loads, [view, view])
})

test('a redirect takes no page that holds something and wants in again, and nothing in it is taken down', async t => {
  let holds = true
  const { liveSocket, view, loads, isIn } = setup(t, { holds: () => holds })
  const login = ['/admin/login', null, null]
  view.connected = false
  liveSocket.redirect(...login)
  assert.deepEqual([loads, view.destroyed, !!pageIsOver()], [[], false, true])
  pageIsOver()()
  assert.deepEqual([loads, view.destroyed], [[login], false], 'the browser asks, and one can stay')
  // From a page that is in, it asks too
  isIn()
  liveSocket.redirect(...login)
  assert.deepEqual([loads.length, view.destroyed, pageIsOver()], [2, false, null])
  holds = false
  view.connected = false
  liveSocket.redirect(...login)
  assert.deepEqual([loads.length, view.destroyed], [3, true])
})

test('a live redirect takes no page that holds something and wants in again, and leads on one that is in', async t => {
  const { liveSocket, view, loads } = setup(t, { holds: () => true })
  const [server, click] = [new Event('phx:server-navigate'), new Event('click')]
  for (const [event, connected, pending, goes] of [
    [server, false, true, false], [server, true, true, false], [server, true, false, true], [click, false, true, true],
  ]) {
    loads.length = 0
    Object.assign(view, { connected, pending })
    liveSocket.historyRedirect(event, '/admin/pages')
    assert.equal(loads.length === 1, goes)
  }
})

test('the browser asks for as long as the page holds something', t => {
  let holds = true
  const { page } = setup(t, { holds: () => holds })
  const leaves = () => {
    const event = new Event('beforeunload', { cancelable: true })
    page.dispatchEvent(event)
    return !event.defaultPrevented
  }
  assert.equal(leaves(), false)
  holds = false
  assert.equal(leaves(), true)
})

test('a page that has been loaded again and again waits longer, until it is in', async t => {
  const { liveSocket, view, loads, wait, isIn } = setup(t)
  view.connected = false
  for (let i = 1; i <= 10; i++) {
    liveSocket.reloadWithJitter(view)
    await wait(10000)
    assert.equal(loads.length, i)
  }
  liveSocket.reloadWithJitter(view)
  await wait(29999)
  assert.equal(loads.length, 10)
  await wait(30001)
  assert.equal(loads.length, 11)

  isIn()
  view.connected = false
  liveSocket.reloadWithJitter(view)
  await wait(10000)
  assert.equal(loads.length, 12)
})

test('what LiveView has given up beside the page joins again, also when that comes after the page is in', async t => {
  const { liveSocket, isIn, joined, wait } = setup(t)
  const root = (id, { destroyed = true, sticky = true, isConnected = true, connected = false } = {}) => {
    const view = { id, destroyed, connected, isDestroyed: () => view.destroyed, isConnected: () => view.connected, el: { id, isConnected, hasAttribute: () => sticky } }
    return view
  }
  const views = [
    root('uploads'), root('nav', { destroyed: false }), root('palette', { destroyed: false, connected: true }),
    root('before', { sticky: false }), root('gone', { isConnected: false }),
  ]
  for (const view of views) liveSocket.roots[view.id] = view
  liveSocket.newRootView = el => ({ join: () => {
    joined.push(el.id)
    liveSocket.roots[el.id] = root(el.id, { destroyed: false, connected: true })
  } })
  liveSocket.main.el.hasAttribute = () => false
  isIn()
  assert.deepEqual(joined, ['uploads'])

  // Its third refusal comes now
  views[1].destroyed = true
  await wait(5000)
  assert.deepEqual(joined, ['uploads', 'nav'])
  await wait(3600 * 1000)
  assert.deepEqual(joined, ['uploads', 'nav'])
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
  assert.match(source, /\n {2}isJoinPending\(\)/)
  for (const name of ['redirect\\(to, flash, reloadToken\\)', 'historyRedirect\\(e, href,', 'unload\\(\\)', 'newRootView\\(el,']) assert.match(source, new RegExp(`\\n {2}${name}`))
})
