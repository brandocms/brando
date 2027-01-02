import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import watchLine, { keepPage, lineIsLost, pageIsOver } from '../../assets/src/line.js'
import { holdsAny, letGo, unstoredOn } from '../../assets/src/Presence/unstored.js'

// The line to the server as a page sees it (`assets/src/line.js`): when it says that there
// is none, and what it does instead of LiveView's load of a new page. The socket is a
// stand-in, and time is the test's.

function setup(t, { holds = () => false, answers = true } = {}) {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const page = new EventTarget()
  const before = { window: globalThis.window, document: globalThis.document, fetch: globalThis.fetch }
  const form = { dataset: { draftLeaveMessage: 'Leave?' } }
  Object.assign(globalThis, { window: page, document: { querySelector: () => form }, fetch: () => page.fetch() })
  t.after(() => {
    letGo()
    // The next page has a line
    on.open()
    Object.assign(globalThis, before)
  })
  const asked = []
  Object.assign(page, { history: { state: { id: 'page' } }, leaves: false, confirm: words => { asked.push(words); return page.leaves } })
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
    page, socket, view, told, loads, wait, liveSocket, storage, joined, asked,
    isIn: () => { view.connected = true; on.message({ topic: 'lv:page', payload: { response: { rendered: {} } } }) },
    send: () => socket.onSent(), hear: () => on.message(), open: () => { socket.connected = true; on.open() },
  }
}

// An entry's form with something typed that isn't stored
function typed(path = '/admin/pages/update/1') {
  const form = { id: 'page_form_form', elements: [], dataset: { entry: 'page' }, getAttribute: () => 'page_form_form' }
  const buffer = unstoredOn(`${path}#page_form`, () => form)
  buffer.leadsTo = null
  buffer.form = form
  buffer.typed({ name: 'page[title]', value: 'A', type: 'text', form, dataset: {}, hasAttribute: () => false, closest: () => null }, 'page:1', null)
  return buffer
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

const before = (page, detail) => {
  const event = new CustomEvent('phx:before-navigate', { cancelable: true, detail })
  page.dispatchEvent(event)
  return !event.defaultPrevented
}
const list = 'https://example.com/admin/pages'
const entry = 'https://example.com/admin/pages/update/1'

test('without a line a link, and Back and Forward, ask once about what is typed', t => {
  const { page, asked, liveSocket, loads } = setup(t, { holds: holdsAny })
  page.dispatchEvent(new Event('offline'))
  assert.equal(before(page, { href: list, pop: true }), true)
  assert.deepEqual(asked, [], 'what is stored is not asked about')

  const buffer = typed()
  for (const pop of [false, true]) assert.equal(before(page, { href: list, pop }), false)
  assert.deepEqual([asked, buffer.waiting], [['Leave?', 'Leave?'], true])

  page.leaves = true
  assert.equal(before(page, { href: list, pop: false }), true)
  liveSocket.historyRedirect(new Event('click'), list)
  assert.deepEqual([asked.length, loads.length, holdsAny()], [3, 1, false])
})

test('a patch is not asked about in the same entry, but where it leads to another', t => {
  const { page, view, asked } = setup(t, { holds: holdsAny })
  page.dispatchEvent(new Event('offline'))
  typed()
  const tab = `${entry}?tab=2`
  assert.equal(before(page, { href: tab, patch: true, pop: true }), true)
  assert.equal(before(page, { href: tab, patch: true, pop: false }), true)
  assert.equal(asked.length, 0)
  // Back to what the address was before the first save, or to a working copy
  for (const href of ['https://example.com/admin/pages/create', `${entry}?revision=1&copy=c`]) {
    assert.equal(before(page, { href, patch: true, pop: true }), false)
  }
  // LiveView draws the page anew: it was loaded again since, or isn't connected
  page.history.state.id = 'an older page'
  assert.equal(before(page, { href: tab, patch: true, pop: true }), false)
  page.history.state.id = 'page'
  view.connected = false
  assert.equal(before(page, { href: tab, patch: true, pop: true }), false)
  assert.equal(asked.length, 4)
})

const pressIn = (page, pressed = () => {}) => leaves => {
  const event = new Event('click', { cancelable: true })
  const button = { click: pressed }
  Object.defineProperty(event, 'target', { value: { closest: selector => selector === '[data-leaves-form]' && leaves ? button : null } })
  page.dispatchEvent(event)
  return !event.defaultPrevented
}

test('without a line a command that leads away asks, and so does a button that the server answers by leading away', t => {
  const { page, asked, liveSocket, loads, socket } = setup(t, { holds: holdsAny })
  page.dispatchEvent(new Event('offline'))
  typed()
  const press = pressIn(page)
  liveSocket.historyRedirect(new Event('phx:exec'), list)
  assert.deepEqual([loads, asked.length, socket.broken], [[], 1, 0])
  assert.deepEqual([press(false), asked.length], [true, 1])
  assert.deepEqual([press(true), asked.length], [false, 2])
  page.leaves = true
  assert.deepEqual([press(true), press(true), asked.length], [true, true, 3])
  liveSocket.historyRedirect(new Event('phx:server-navigate'), list)
  assert.deepEqual([loads.length, asked.length], [1, 3])
})

test('each way out has what is typed stored first, and then goes, without a question', async t => {
  const { page, asked, liveSocket, loads, wait } = setup(t, { holds: holdsAny })
  let stores = 0
  const went = []
  page.addEventListener('brando:store', () => stores++)
  page.navigation = { currentEntry: { key: 'the list' }, traverseTo: key => went.push(key) }
  liveSocket.js = () => ({ navigate: href => went.push(href), patch: href => went.push(`patch ${href}`) })
  const ways = {
    [list]: () => before(page, { href: list, pop: false }),
    [`patch ${list}`]: () => before(page, { href: list, patch: true, pop: false }),
    'the list': () => {
      const stays = before(page, { href: list, pop: true })
      // LiveView puts the address back, which takes a moment
      setImmediate(() => page.dispatchEvent(new Event('popstate')))
      return stays
    },
    'the button': () => pressIn(page, () => went.push('the button'))(true),
  }
  for (const [where, leave] of Object.entries(ways)) {
    went.length = stores = 0
    const buffer = typed()
    assert.equal(leave(), false)
    page.dispatchEvent(new Event('phx:b:recovery'))
    await wait(1000)
    assert.deepEqual([went, stores], [[], 2], 'what is typed on is stored too')
    buffer.clear()
    page.dispatchEvent(new Event('phx:b:recovery'))
    await wait(0)
    await new Promise(done => setImmediate(done))
    assert.deepEqual([went, asked], [[where], []])
  }
  const buffer = typed()
  liveSocket.historyRedirect(new Event('phx:exec'), list)
  // Another click meanwhile
  liveSocket.historyRedirect(new Event('phx:exec'), entry)
  assert.equal(loads.length, 0)
  buffer.clear()
  page.dispatchEvent(new Event('phx:b:recovery'))
  await wait(5000)
  assert.deepEqual([loads.map(([, href]) => href), asked], [[entry], []])
})

test('one who leaves is asked when it is not stored in two seconds, when the line goes, and when it can not be', async t => {
  const { page, asked, liveSocket, loads, wait } = setup(t, { holds: holdsAny })
  const leave = () => liveSocket.historyRedirect(new Event('phx:exec'), list)
  const buffer = typed()
  leave()
  await wait(1000)
  leave()
  await wait(999)
  assert.equal(asked.length, 0)
  await wait(1)
  assert.deepEqual([asked.length, loads, buffer.waiting], [1, [], true])
  await wait(5000)
  assert.equal(asked.length, 1, 'one who stays is left in peace')

  leave()
  page.dispatchEvent(new Event('offline'))
  assert.equal(asked.length, 2)
  page.leaves = true
  leave()
  assert.deepEqual([asked.length, loads.length], [3, 1])
})

test('a secret, which is stored nowhere, is asked about at once, and so is text in a form that is closed', t => {
  const { asked, liveSocket, view } = setup(t, { holds: holdsAny })
  const buffer = typed()
  buffer.sent(7, { form: buffer.form })
  buffer.stored(7, [{ name: 'page[title]', rows: [] }])
  assert.equal(buffer.waiting, true)
  liveSocket.historyRedirect(new Event('phx:exec'), list)
  assert.equal(asked.length, 1)

  buffer.clear()
  typed()
  view.form = {}
  keepPage(view.form)
  liveSocket.historyRedirect(new Event('phx:exec'), list)
  assert.equal(asked.length, 2)
})

test('where the server leads a page that is in, one goes along or stays by connecting again', t => {
  const { page, view, asked, liveSocket, loads, socket } = setup(t, { holds: holdsAny })
  const server = new Event('phx:server-navigate')
  for (const go of [to => liveSocket.historyRedirect(server, to), to => liveSocket.redirect(to, null, null)]) {
    loads.length = asked.length = 0
    Object.assign(page, { leaves: false })
    Object.assign(socket, { broken: 0, connected: true })
    const buffer = typed()
    go(list)
    assert.deepEqual([loads, asked.length, socket.broken, pageIsOver(), view.destroyed], [[], 1, 1, null, false])
    page.leaves = true
    go(list)
    assert.deepEqual([loads.length, asked.length, socket.broken, buffer.waiting], [1, 2, 1, false])
  }
  // The page that it leads to has what is typed
  loads.length = asked.length = 0
  typed().leadsTo = '/admin/pages/update/7'
  liveSocket.historyRedirect(server, 'https://example.com/admin/pages/update/7')
  assert.deepEqual([loads.length, asked.length, holdsAny()], [1, 0, true])
})

test('a page that the server will not have back says so, and its editor goes when ready', async t => {
  const server = new Event('phx:server-navigate')
  for (const [name, go] of [['live', live => live.historyRedirect(server, list)], ['whole', live => live.redirect(list, null, null)]]) {
    for (const state of [{ connected: false, pending: false }, { connected: true, pending: true }]) {
      await t.test(`${name}, ${JSON.stringify(state)}`, t => {
        const { page, view, asked, liveSocket, loads, socket, isIn } = setup(t, { holds: holdsAny })
        typed()
        Object.assign(view, state)
        go(liveSocket)
        assert.deepEqual([loads, asked, view.destroyed, socket.broken, !!pageIsOver()], [[], [], false, 0, true])
        pageIsOver()()
        assert.deepEqual([loads, asked.length], [[], 1])
        page.leaves = true
        pageIsOver()()
        assert.equal(loads.length, 1)
        isIn()
        assert.equal(pageIsOver(), null)
      })
    }
  }
})

test('a file on its way goes along to another page, and is asked about where the page is loaded', t => {
  const { view, asked, liveSocket, loads } = setup(t, { holds: () => true })
  view.pending = true
  liveSocket.historyRedirect(new Event('phx:server-navigate'), list)
  assert.deepEqual([loads.length, pageIsOver()], [1, null])
  view.pending = false
  liveSocket.redirect('/admin/login', null, null)
  assert.deepEqual([loads.length, asked, view.destroyed], [2, [], false], 'the browser asks, and one can stay')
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
