import { beforeEach, test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

// What marks a block draws it when the block is (`brando:block-mounted`):
// the word of who is in it, or what its translation needs, can be there first.
const load = async (path, stubs = '') => {
  const source = stubs + (await readFile(new URL(`../../assets/src/${path}`, import.meta.url), 'utf8')).replace(/^import .*$/gm, '')
  return (await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`)).default
}
const fieldPresence = await load('Presence/fieldPresence.js')
const translationWork = await load('hooks/TranslationWork/index.js')
const blockSlot = await load('hooks/BlockSlot/index.js', 'const Modal = () => ({ mounted() {} }); const hasFocusToGive = () => false;')

let blocks

const blockEl = () => {
  const attributes = {}
  return {
    attributes,
    isConnected: true,
    contains: () => false,
    querySelector: () => null,
    getAttribute: name => attributes[name] ?? null,
    hasAttribute: name => name in attributes,
  }
}
const js = {
  setAttribute: (el, name, value) => { el.attributes[name] = value },
  removeAttribute: (el, name) => { delete el.attributes[name] },
}
const mount = (form, uid) => {
  const el = (blocks[uid] = blockEl())
  const event = new CustomEvent('brando:block-mounted', { detail: { uid } })
  Object.defineProperty(event, 'target', { value: el })
  form.dispatchEvent(event)
  return el
}

beforeEach(() => {
  blocks = {}
  globalThis.CSS = { escape: value => value }
  const marked = selector => {
    const [, name, value] = selector.match(/^\[(data-[a-z-]+)="(.*)"\]$/) || []
    return Object.values(blocks).filter(el => name && el.attributes[name] === value)
  }
  globalThis.document = {
    getElementById: () => null,
    querySelector: selector => blocks[selector.match(/^\[data-block-uid="(.*)"\] > \.block$/)?.[1]] || null,
    querySelectorAll: marked,
  }
})

test('a colleague shows in a block drawn after the word of them, and drawn again', () => {
  const el = new EventTarget()
  const presence = fieldPresence({ el, js: () => js })
  presence.inBlock({ uid: 'a', user_id: 7, field: null, label: null, name: 'Ingrid Berg' })
  assert.equal(presence.place(7).uid, 'a')

  assert.equal(mount(el, 'a').attributes['data-block-presence-user'], '7')
  assert.equal(mount(el, 'a').attributes['data-block-presence-user'], '7')
  assert.deepEqual(mount(el, 'b').attributes, {})

  presence.leftBlock('a', 7)
  assert.deepEqual(blocks.a.attributes, {})
  assert.deepEqual(mount(el, 'a').attributes, {})
  assert.equal(presence.place(7).uid, 'a', 'following them starts where they last were')

  presence.gone(7)
  assert.equal(presence.place(7), undefined)
})

test('a colleague is not drawn from before the connection was lost', () => {
  const el = new EventTarget()
  const presence = fieldPresence({ el, js: () => js })
  mount(el, 'a')
  presence.inBlock({ uid: 'a', user_id: 7, field: null, label: null, name: 'Ingrid Berg' })
  assert.equal(blocks.a.attributes['data-block-presence-user'], '7')

  presence.disconnected()
  assert.deepEqual(blocks.a.attributes, {})
  assert.deepEqual(mount(el, 'a').attributes, {}, 'the blocks are drawn anew when it is back')
  assert.equal(presence.place(7).uid, 'a')

  presence.inBlock({ uid: 'a', user_id: 7, field: null, label: null, name: 'Ingrid Berg' })
  assert.equal(blocks.a.attributes['data-block-presence-user'], '7')
})

test('a collection says when it is drawn, as a block does', () => {
  const el = Object.assign(new EventTarget(), { parentElement: { dataset: { blockSlot: 'notes' } } })
  const heard = []
  el.addEventListener('brando:block-mounted', ({ bubbles, detail }) => heard.push([bubbles, detail.uid]))
  const hook = { ...blockSlot({}), el }
  hook.mounted()
  assert.deepEqual(heard, [[true, 'notes']])
})

test('a block with open translation work is marked when it is drawn', () => {
  const form = new EventTarget()
  const dataset = { blocks: '["a"]', notes: '{"b": "Waits for a page"}' }
  const hook = { ...translationWork(), el: { dataset, closest: () => form }, js: () => js }
  hook.mounted()
  assert.deepEqual(mount(form, 'a').attributes, { 'data-translation-work': 'true' })
  assert.deepEqual(mount(form, 'b').attributes, { 'data-translation-note': 'Waits for a page' })
  assert.deepEqual(mount(form, 'c').attributes, {})

  dataset.blocks = '["c"]'
  dataset.notes = '{}'
  hook.updated()
  assert.deepEqual([blocks.a, blocks.b, blocks.c].map(el => el.attributes), [{}, {}, { 'data-translation-work': 'true' }])

  hook.destroyed()
  assert.deepEqual(blocks.c.attributes, {})
  assert.deepEqual(mount(form, 'c').attributes, {})
})
