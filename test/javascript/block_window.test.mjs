import { beforeEach, test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

// Which blocks a long entry asks for as it is scrolled, and when (the BlockWindow
// hook), and which ones it wants back after a lost connection. The page is stood
// in for: block-window.spec.js has the browser and the server.
const load = async (path, stubs = '') => {
  const source = stubs + (await readFile(new URL(`../../assets/src/${path}`, import.meta.url), 'utf8')).replace(/^import .*$/gm, '')
  return import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}#${Math.random()}`)
}

let frames
let observer
let dragged
let waiting
let unknown
let blocks
let outline
let field
let hook
let sent
let shown

// Two frames: the observer has seen the page as it is at the end of the first.
const frame = () => {
  for (let i = 0; i < 2; i++) frames.splice(0).forEach(run => run())
}

const placeholder = (uid, top, { shown: visible = true, notes } = {}) => {
  const el = {
    uid,
    isConnected: true,
    dataset: { blockPlaceholder: uid, notes },
    matches: () => true,
    getClientRects: () => visible ? [{ top, bottom: top + 100 }] : [],
  }
  waiting.push(el)
  return el
}

const near = (...els) => observer.changed(els.map(target => ({ target, isIntersecting: true })))
const far = (...els) => observer.changed(els.map(target => ({ target, isIntersecting: false })))
const fire = (type, detail, target) => {
  const event = new CustomEvent(type, { detail })
  if (target) Object.defineProperty(event, 'target', { value: target })
  field.dispatchEvent(event)
}
// The server's answer: the blocks it has are on the page.
const answer = (request = sent.at(-1).request) => {
  sent.find(one => one.request === request).uids.filter(uid => !unknown.includes(uid)).forEach(uid => {
    const el = waiting.find(one => one.uid === uid)
    if (el) el.isConnected = false
  })
  waiting = waiting.filter(el => el.isConnected)
  shown({ request })
}
const asked = () => sent.splice(0).map(({ uids }) => uids.join(' '))

beforeEach(async () => {
  frames = []
  waiting = []
  unknown = []
  blocks = []
  outline = []
  sent = []
  dragged = null
  globalThis.window = Object.assign(new EventTarget(), { innerHeight: 800 })
  globalThis.document = Object.assign(new EventTarget(), { head: { appendChild: el => el }, createElement: () => ({ remove() {} }) })
  globalThis.CSS = { escape: value => value }
  Object.defineProperty(globalThis, 'navigator', { value: { platform: 'Linux' }, configurable: true })
  globalThis.requestAnimationFrame = run => frames.push(run)
  globalThis.cancelAnimationFrame = () => { frames = [] }
  globalThis.IntersectionObserver = class {
    constructor(changed, options) { this.changed = changed; this.options = options; observer = this; this.watched = new Set() }
    observe(el) { this.watched.add(el) }
    unobserve(el) { this.watched.delete(el) }
    disconnect() {}
  }
  globalThis.testStubs = { get dragged() { return dragged }, renumbered: 0 }
  const hooks = await load('hooks/BlockWindow/index.js', `
    const Sortable = globalThis.testStubs
    const renumberFootnotes = () => { globalThis.testStubs.renumbered++ }
    const isMacPlatform = platform => /mac/i.test(platform)
    const expect = () => {}, expected = () => {}, BLOCK = '.blocks-content [data-uid]'
  `)
  field = Object.assign(new EventTarget(), {
    querySelectorAll: selector => selector.endsWith('[data-uid]') ? [...blocks, ...(selector === '[data-uid]' ? outline : [])] : waiting,
  })
  hook = Object.assign(hooks.default(), {
    el: { parentElement: field },
    liveSocket: { isConnected: () => true },
    handleEvent: (_event, callback) => { shown = callback },
    pushEventTo: (_el, event, payload) => { assert.equal(event, 'show_blocks'); sent.push(payload) },
  })
  hook.mounted()
})

test('what is near is asked for, the nearest first, one set at a time', () => {
  const [a, b, c, d] = [placeholder('a', 1500), placeholder('b', 300), placeholder('c', 900), placeholder('d', 2600)]
  near(a, b)
  assert.deepEqual(asked(), ['b a'], 'on the screen, then below it')

  near(c, d)
  far(d)
  frame()
  assert.deepEqual(asked(), [], 'while the first set is on its way')
})

test('the next set is what is near when the first has come', () => {
  const [a, b, c] = [placeholder('a', 300), placeholder('b', 900), placeholder('c', 1700)]
  near(a)
  near(b, c)
  far(b)
  answer()
  assert.equal(sent.length, 1, 'once the page has been drawn')
  frame()
  assert.deepEqual(sent.map(({ uids }) => uids.join(' ')), ['a', 'c'], 'not what was passed on the way')

  answer()
  frame()
  assert.equal(sent.length, 2, 'nothing is near')
})

test('a block that is not shown is not asked for until it is', () => {
  const closed = placeholder('a', 0, { shown: false })
  near(closed)
  assert.deepEqual(asked(), [])
  closed.getClientRects = () => [{ top: 0, bottom: 100 }]
  near(closed)
  assert.deepEqual(asked(), ['a'])
})

test('nothing is asked for while a block is dragged', () => {
  dragged = {}
  near(placeholder('a', 300))
  assert.deepEqual(asked(), [])
  // In any block field: what is under way in one holds the others back too.
  // Sortable lets go after it has said so.
  document.dispatchEvent(new Event('end'))
  dragged = null
  frame()
  assert.deepEqual(asked(), ['a'])
})

test('a block the server does not have is not asked for over and over', () => {
  unknown = ['gone']
  const gone = placeholder('gone', 1000)
  near(gone, placeholder('known', 900))
  answer()
  frame()
  answer()
  frame()
  near(gone)
  window.dispatchEvent(Object.assign(new Event('keydown'), { key: 'f', ctrlKey: true }))
  frame()
  assert.deepEqual(asked(), ['known gone', 'gone'], 'the nearest always comes, so that is all')

  // Its placeholder has changed, so the server has it now. So may one that comes back.
  fire('brando:block-placeholder', { blocks: ['gone'] }, gone)
  frame()
  answer()
  frame()
  assert.deepEqual(asked(), ['gone'])
  hook.disconnected()
  hook.reconnected()
  frame()
  assert.deepEqual(asked(), ['gone'])
})

test('a visit asks at once, and does not end the wait for what is near', () => {
  near(placeholder('a', 300))
  fire('brando:show-block', { uid: 'x' })
  assert.deepEqual(sent.map(({ uids }) => uids), [['a'], ['x']])
  const first = sent[0].request
  near(placeholder('b', 400))
  answer(sent[1].request)
  frame()
  assert.equal(sent.length, 2)
  answer(first)
  frame()
  assert.deepEqual(sent[2].uids, ['b'])
})

test('a request that was lost with the connection is made again', () => {
  near(placeholder('a', 300))
  hook.disconnected()
  hook.reconnected()
  frame()
  assert.deepEqual(asked(), ['a', 'a'])

  hook.liveSocket.isConnected = () => false
  hook.disconnected()
  near(placeholder('b', 300))
  assert.deepEqual(asked(), [])
})

test('a placeholder that comes back takes the room its block had, not that of its line in the outline', () => {
  const one = (uid, offsetHeight) => ({ dataset: { uid }, offsetHeight })
  blocks = [one('a', 400), one('hidden', 0)]
  outline = [one('a', 40)]
  hook.disconnected()
  assert.equal(hook.rooms.textContent.trim(), '#placeholder-a { height: 400px }')
})

test("the browser's find brings the rest, a set at a time", () => {
  for (let i = 0; i < 45; i++) placeholder(`p${i}`, 1000 + i * 100, { shown: i !== 3 })
  const find = props => window.dispatchEvent(Object.assign(new Event('keydown'), { key: 'f', ...props }))
  find({ metaKey: true })
  find({ ctrlKey: true, shiftKey: true })
  assert.equal(sent.length, 0)

  find({ ctrlKey: true })
  assert.equal(sent[0].uids.length, 20)
  assert.equal(sent[0].uids[0], 'p0')
  answer()
  frame()
  answer()
  frame()
  assert.deepEqual(sent.map(({ uids }) => uids.length), [20, 20, 4])
  answer()
  frame()
  assert.equal(sent.length, 3)
  assert.deepEqual(waiting.map(({ uid }) => uid), ['p3'], 'it cannot be found while it is hidden')
})

test('a placeholder with notes has the footnotes numbered again, once a patch', async () => {
  const a = placeholder('a', 300)
  fire('brando:block-placeholder', { blocks: ['a'], notes: false }, a)
  assert.ok(observer.watched.has(a))
  await Promise.resolve()
  assert.equal(testStubs.renumbered, 0)
  fire('brando:block-placeholder', { blocks: ['a'], notes: true }, a)
  fire('brando:block-placeholder', { blocks: ['b'], notes: true }, a)
  await Promise.resolve()
  assert.equal(testStubs.renumbered, 1)
})

test('a page that comes back wants the focus, then the screen, then what was typed in', async () => {
  const stubs = `const BLOCK = '.blocks-content [data-uid]'\nconst blocksTypedIn = view => view.typedIn\n`
  const blocksInUse = (await load('hooks/BlockWindow/inUse.js', stubs)).default
  assert.deepEqual(blocksInUse(undefined), {}, 'the socket itself')
  assert.deepEqual(blocksInUse({ querySelector: () => null }), {}, 'a page with no blocks yet')

  const wrapper = (uid, top) => ({ dataset: { uid }, getClientRects: () => [{ top, bottom: top + 100 }] })
  const [focused, above, seen, below] = [wrapper('focused', 4000), wrapper('above', -200), wrapper('seen', 100), wrapper('below', 900)]
  document.activeElement = { closest: () => focused }
  const view = {
    querySelector: () => ({}),
    contains: () => true,
    querySelectorAll: () => [focused, above, seen, below],
    typedIn: ['seen', ...Array.from({ length: 60 }, (_, i) => `typed${i}`)],
  }
  const { brando_blocks: uids } = blocksInUse(view)
  assert.deepEqual(uids.slice(0, 4), ['focused', 'seen', 'typed0', 'typed1'])
  assert.equal(uids.length, 40)

  document.activeElement = { closest: () => null }
  assert.deepEqual(blocksInUse({ ...view, typedIn: [] }).brando_blocks, ['seen'])
})

test('the block in the middle of the screen is held where it is, on the page and in a drawer', async () => {
  const { expect, expected, patchStarts, patchEnds } = await load('hooks/BlockWindow/place.js')
  const scrolled = []
  const scrolls = (name, el) => Object.assign(el, { scrollBy: ({ top, behavior }) => scrolled.push([name, top, behavior]) })
  scrolls('page', window)
  document.body = {}
  // Longer than itself, but nothing scrolls it
  const frame = { scrollHeight: 900, clientHeight: 800, overflowY: 'hidden', parentElement: document.body }
  const content = scrolls('drawer', { scrollHeight: 900, clientHeight: 600, overflowY: 'auto', parentElement: frame })
  globalThis.getComputedStyle = el => el

  // `[top, bottom]` before the patch and after it, in the order of the page
  const patch = (...blocks) => {
    let at = 0
    const els = blocks.map(([before, after, drawer]) => ({
      parentElement: drawer ? content : frame,
      closest: () => drawer || null,
      getBoundingClientRect: () => { const [top, bottom] = [before, after][at] || [0, 0]; return { top, bottom } },
      getClientRects: () => [before, after][at] ? [1] : [],
    }))
    document.querySelectorAll = () => els
    patchStarts()
    at = 1
    patchEnds()
    return scrolled.splice(0)
  }
  const above = [[-300, 100], [-300, 500]]

  assert.deepEqual(patch(above, [[100, 700], [500, 1100]]), [], 'nothing is on its way')
  expect('blocks')
  assert.deepEqual(patch(above, [[100, 700], [500, 1100]]), [['page', 400, 'instant']])
  assert.deepEqual(patch([[-900, 700], [-900, 1100]], above, [[100, 700], [500, 1100]]), [['page', 400, 'instant']],
    'the block, not the container around it')
  assert.deepEqual(patch([[-900, 700], [-900, 1200]], [[-300, 390], [-300, 890]], [[410, 700], [910, 1200]]), [['page', 500, 'instant']],
    'between two, the one below: the one above can grow')
  assert.deepEqual(patch([[-100, 900], [-100, 1300]], [[600, 900], [1000, 1300]]), [],
    'the block itself, where it has its own content there')
  assert.deepEqual(patch([[0, 0], [0, 0]], [[500, 700], [800, 1000]]), [['page', 300, 'instant']], 'one that is not shown')
  assert.deepEqual(patch([[100, 700], null]), [], 'one the patch hides')

  const drawer = {}
  assert.deepEqual(patch([[100, 700], [120, 720]], [...above, drawer], [[100, 700], [500, 1100], drawer]),
    [['page', 20, 'instant'], ['drawer', 400, 'instant']])

  expected('blocks')
  assert.deepEqual(patch(above, [[100, 700], [500, 1100]]), [])
})
