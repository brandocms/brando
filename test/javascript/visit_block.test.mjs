import { beforeEach, test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

// The order of a visit to a block (`Form/visitBlock.js`), what ends one and
// what a missing block does. The page is stood in for: visit-block.spec.js and
// block-region-preview.spec.js have the browser, LiveView and the callers.
const source = (await readFile(new URL('../../assets/src/hooks/Form/visitBlock.js', import.meta.url), 'utf8'))
  .replace("import { prefersReducedMotion } from '../../motion'", 'const prefersReducedMotion = () => false')

let log
let page

class Page extends EventTarget {
  elements = {}
  isConnected = true
  getElementById(id) { return this.elements[id] || null }
  querySelectorAll() { return this.placeholder ? [this.placeholder] : [] }
  querySelector(selector) {
    if (!selector.startsWith('[data-block-placeholder]')) return this.alert || null
    return this.placeholder?.blocks.some(uid => selector.includes(`~="${uid}"`)) ? this.placeholder : null
  }
}

class Element extends EventTarget {
  isConnected = true
  parts = {}
  dataset = {}

  constructor(name, parent, ...classes) {
    super()
    this.name = name
    this.parentElement = parent || { dataset: {}, closest: () => null }
    this.classes = new Set(classes)
  }

  matches(selector) {
    return selector.split(', ').some(one => one.startsWith('.')
      ? this.classes.has(one.slice(1))
      : one === '[data-block-slot]' ? 'blockSlot' in this.dataset : one === '[data-name="TipTap"]' && this.dataset.name === 'TipTap')
  }

  closest(selector) { return this.matches(selector) ? this : this.parentElement.closest(selector) }
  querySelector(selector) { return Object.entries(this.parts).find(([part]) => selector.includes(part))?.[1] || null }
  hasAttribute() { return false }
  getClientRects() { return [1] }
  scrollIntoView({ block, behavior }) {
    log.push(`scroll ${this.name} ${block}`)
    this.jumped = behavior === 'instant'
  }
  focus() { log.push(`focus ${this.name}`) }
}

const add = (uid, parent, ...classes) => {
  const block = new Element(uid, parent, 'base-block', ...classes)
  block.id = `base-block-${uid}`
  page.elements[block.id] = block
  return block
}
const mount = uid => page.dispatchEvent(new CustomEvent('brando:block-mounted', { detail: { uid } }))
const input = (type, props) => window.dispatchEvent(Object.assign(new Event(type), props))
const settle = () => new Promise(resolve => setImmediate(resolve))

let visitBlock
let visitField
let expectVisit

beforeEach(async () => {
  log = []
  page = globalThis.document = new Page()
  globalThis.window = new EventTarget()
  globalThis.CSS = { escape: value => value }
  globalThis.MutationObserver = class {
    constructor(changed) { this.changed = changed }
    observe(el) { el.changed = this.changed }
    disconnect() {}
  }
  const module = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}#${Math.random()}`)
  visitBlock = module.default
  visitField = module.visitField
  expectVisit = module.expectVisit
})

test('a block is marked, brought into view and then focused where the caller says', async () => {
  const block = add('a')
  const field = new Element('field', block)
  visitBlock('a', at => { log.push(`then ${at.name}`); return { to: field, align: 'center', focus: field } })
  // The form asks as it mounts, in the middle of a patch.
  log.push('patched')
  await settle()
  assert.deepEqual(log, ['patched', 'then a', 'scroll field center', 'focus field'])

  log = []
  visitBlock('a')
  await settle()
  assert.deepEqual(log, ['scroll a start'], 'the top of the block, and no focus, unless told')
})

test('a missing block is reported, and gone to when it is drawn', async () => {
  const then = at => { log.push(`then ${at?.name}`) }
  visitBlock('late', then)
  await settle()
  assert.deepEqual(log, ['then undefined'])

  mount('another')
  await settle()
  assert.deepEqual(log, ['then undefined'])

  // The hook is called in the middle of the patch.
  add('late')
  mount('late')
  log.push('patched')
  await settle()
  assert.deepEqual(log, ['then undefined', 'patched', 'then late', 'scroll late start'])
})

// What stands in for blocks that are not on the page yet, saying that it is drawn
const placeholder = (...blocks) => {
  const el = Object.assign(new Element('placeholder'), { blocks })
  el.addEventListener('brando:show-block', ({ detail }) => log.push(`ask ${detail.uid}`))
  page.placeholder = el
  page.dispatchEvent(new CustomEvent('brando:block-placeholder', { detail: { blocks } }))
}

test('a block the page has a placeholder for is asked for, and jumped to', async () => {
  placeholder('box', 'inner')
  visitBlock('inner')
  await settle()
  assert.deepEqual(log, ['ask inner'])

  const inner = add('inner')
  mount('inner')
  await settle()
  assert.deepEqual(log, ['ask inner', 'scroll inner start'])
  assert.ok(inner.jumped)
})

test('the page glides to a block unless there are blocks to draw on the way', async () => {
  const block = add('a')
  const field = new Element('field')
  const jumped = []
  const visit = async () => {
    visitBlock('a')
    await settle()
    visitField(field)
    await settle()
    jumped.push([block.jumped, field.jumped])
  }
  // Their answer would move the page, and end the glide before it is there.
  placeholder('b')
  await visit()
  // In a closed drawer or a hidden field nothing is drawn.
  page.placeholder.getClientRects = () => []
  await visit()
  page.placeholder = null
  await visit()
  assert.deepEqual(jumped, [[true, true], [false, false], [false, false]])
})

test('a placeholder that comes after the visit has begun is asked too, until the visit ends', async () => {
  visitBlock('late')
  await settle()
  placeholder('other')
  await settle()
  assert.deepEqual(log, [], 'none is there for it')
  placeholder('late')
  assert.deepEqual(log, [], 'once the patch is in')
  await settle()
  assert.deepEqual(log, ['ask late'])

  input('wheel')
  placeholder('late')
  await settle()
  assert.deepEqual(log, ['ask late'])
})

test('the next visit ends the one before it, whatever that waits for', async () => {
  add('b')
  visitBlock('missing')
  visitBlock('b')
  add('missing')
  mount('missing')
  await settle()
  assert.deepEqual(log, ['scroll b start'])

  log = []
  const field = new Element('title')
  let reply
  visitBlock('b', () => new Promise(resolve => { reply = () => resolve({ focus: field }) }))
  await settle()
  visitField(field, () => ({ align: 'center' }))
  reply()
  await settle()
  assert.deepEqual(log, ['scroll title center'], 'nor does a late reply go back')
})

test('a reply that names the block goes there unless something came since the action', async () => {
  add('a')
  add('b')
  let answer = expectVisit()
  visitBlock('b')
  await settle()
  answer('a')
  await settle()
  assert.deepEqual(log, ['scroll b start'], 'another visit')

  for (const type of ['wheel', 'pointerdown', 'keydown']) {
    answer = expectVisit()
    input(type)
    answer('a')
    await settle()
    assert.deepEqual(log, ['scroll b start'], type)
  }

  // Two undos: the first answer comes when the second has been asked for.
  log = []
  expectVisit()
  answer = expectVisit()
  answer('a')
  await settle()
  answer('b')
  await settle()
  assert.deepEqual(log, ['scroll a start', 'scroll b start'])
  input('keydown')
  answer('a')
  await settle()
  assert.deepEqual(log, ['scroll a start', 'scroll b start'])
})

test("this editor's own wheel, touch, pointer or key ends a visit, and so does its caller", async () => {
  add('b')
  for (const type of ['wheel', 'touchmove', 'pointerdown', 'keydown']) {
    delete page.elements['base-block-b']
    visitBlock('b')
    input(type)
    add('b')
    mount('b')
    await settle()
    assert.deepEqual(log, [], type)
  }

  delete page.elements['base-block-b']
  visitBlock('b')()
  visitBlock('b')
  input('keydown', { repeat: true })
  add('b')
  mount('b')
  await settle()
  assert.deepEqual(log, ['scroll b start'], 'a key held since before is no new move')
})

test('the focus waits until the alert of a refused save is closed', async () => {
  const block = add('a')
  const field = new Element('field', block)
  page.alert = new Element('alert')
  visitBlock('a', () => ({ focus: field }))
  await settle()
  assert.deepEqual(log, ['scroll a start'])

  // Answering the alert is no move away from the block.
  window.closest = () => page.alert
  input('pointerdown')
  page.alert.dispatchEvent(new Event('close'))
  await settle()
  assert.deepEqual(log, ['scroll a start', 'focus field'])
})

test('the focus is not taken from a text being composed', async () => {
  const block = add('a')
  const field = new Element('field', block)
  page.dispatchEvent(new Event('compositionstart'))
  visitBlock('a', () => ({ focus: field }))
  await settle()
  assert.deepEqual(log, ['scroll a start'])

  page.dispatchEvent(new Event('compositionend'))
  visitBlock('a', () => ({ focus: field }))
  await settle()
  assert.deepEqual(log, ['scroll a start', 'scroll a start', 'focus field'])
})

test('a text that binds first keeps its visit until it has the focus', async () => {
  const text = new Element('text', add('a'))
  text.dataset.name = 'TipTap'
  const signals = []
  text.addEventListener('brando:tiptap:activate', ({ detail }) => signals.push(detail.signal))
  visitBlock('a', () => ({ focus: text }))
  await settle()
  assert.equal(signals[0].aborted, false)
  input('wheel')
  assert.equal(signals[0].aborted, true)

  // Composing elsewhere, as typing there, comes with no key of its own on
  // every keyboard.
  visitBlock('a', () => ({ focus: text }))
  await settle()
  assert.equal(signals[1].aborted, false)
  input('compositionstart')
  assert.equal(signals[1].aborted, true)
})

test('typing does not end a visit that has a focus to give, unless it is in a text field', async () => {
  const text = new Element('text', add('a'))
  const answered = {}
  const waiting = () => new Promise(resolve => { answered.now = () => resolve({ focus: text }) })
  const key = props => input('keydown', { key: 'a', ...props })
  for (const [name, move, goesOn] of [
    ['a letter', () => key(), true],
    ['Shift', () => key({ key: 'Shift' }), true],
    ['Space on a button', () => key({ key: ' ' }), true],
    ['Tab', () => key({ key: 'Tab' }), false],
    ['Escape', () => key({ key: 'Escape' }), false],
    ['a letter in another text field', () => {
      window.closest = selector => selector.startsWith('input') ? {} : null
      key()
      delete window.closest
    }, false],
    ['a pointer', () => input('pointerdown'), false],
  ]) {
    log = []
    visitBlock('a', waiting, { focus: true })
    await settle()
    move()
    answered.now()
    await settle()
    assert.deepEqual(log, goesOn ? ['scroll a start', 'focus text'] : [], name)
  }
})

// A module in a collapsed container, with a region (or a footnote) whose
// closed drawer holds the block.
const collection = () => {
  const container = add('container', null, 'collapsed')
  const owner = add('owner', container, 'collapsed')
  const frame = (owner.parts[':scope > .block'] = new Element('owner frame', owner))
  frame.id = 'block-owner'
  for (const el of [container, owner]) {
    el.addEventListener('brando:block-open', () => { log.push(`expand ${el.name}`); el.classes.delete('collapsed') })
  }
  const row = new Element('row', container)
  row.dataset.parent_uid = 'owner'
  const slot = new Element('slot', row)
  slot.dataset.blockSlot = 'slot'
  slot.dataset.slotKind = 'region'
  const drawer = new Element('drawer', slot)
  slot.parts['.block-slot-drawer'] = drawer
  slot.parts['[slot_name]'] = { value: 'sidebar' }
  frame.parts['.block-region-entry'] = new Element('button', frame)
  const answers = []
  drawer.addEventListener('brando:slot:push', ({ detail: { to, event, value, answered } }) => {
    log.push([to, event, value])
    answers.push(() => answered?.())
  })
  add('inside', drawer)
  return { slot, drawer, owner, frame, answers, open: () => { drawer.classes.add('visible'); drawer.changed() } }
}
const opening = ['#block-owner', 'open_block_slot', { ref_name: 'sidebar' }]
const closing = ['#block-owner', 'close_block_slot', { slot_uid: 'slot' }]

test('what hides a block is opened, blocks from the inside out and then the drawer', async () => {
  const { open } = collection()
  visitBlock('inside')
  await settle()
  assert.deepEqual(log, ['expand owner', 'expand container', opening])
  open()
  await settle()
  assert.deepEqual(log.at(-1), 'scroll inside start')
})

test('a ref that holds what is gone to is opened with its block', async () => {
  const block = add('a', null, 'collapsed')
  const ref = add('ref', block, 'collapsed')
  for (const el of [block, ref]) el.addEventListener('brando:block-open', () => { log.push(`expand ${el.name}`) })
  visitBlock('a', null, { inside: true, ref: 'ref' })
  await settle()
  assert.deepEqual(log, ['expand ref', 'expand a', 'scroll a start'])
})

test('a visit given up closes the drawer it asked for before the next one asks', async () => {
  const { answers } = collection()
  visitBlock('inside')
  await settle()
  log = []
  visitBlock('inside')
  await settle()
  assert.deepEqual(log, [closing, opening])

  // Its answer comes when the next has asked: closing now would undo that.
  answers[0]()
  await settle()
  assert.deepEqual(log, [closing, opening])
})

test('a drawer that is refused is asked for once more, and then left for its owner', async () => {
  const { answers } = collection()
  visitBlock('inside', at => { log.push(`then ${at.name}`) })
  await settle()
  log = []
  answers[0]()
  await settle()
  assert.deepEqual(log, [opening])
  answers[1]()
  await settle()
  assert.deepEqual(log, [opening, 'then owner', 'scroll owner start'])
})

test('a drawer drawn anew while it opens is asked for again, and one that is gone ends the visit', async () => {
  const first = collection()
  visitBlock('inside', at => { log.push(`then ${at?.name}`) })
  await settle()
  first.slot.isConnected = first.drawer.isConnected = false
  const second = collection()
  page.elements['slot-slot'] = second.slot
  log = []
  first.answers[0]()
  await settle()
  assert.deepEqual(log, [opening])
  second.open()
  await settle()
  assert.deepEqual(log, [opening, 'then inside', 'scroll inside start'])

  second.drawer.classes.delete('visible')
  visitBlock('inside', at => { log.push(`then ${at?.name}`) })
  await settle()
  second.slot.isConnected = false
  delete page.elements['slot-slot']
  log = []
  second.answers.at(-1)()
  await settle()
  assert.deepEqual(log, ['then undefined'])
})

test('a region or note in a part of the page that takes no input is left for its owner', async () => {
  const { frame } = collection()
  frame.closest = selector => selector === '[inert]' ? frame : null
  visitBlock('inside', at => { log.push(at.name) })
  await settle()
  assert.deepEqual(log, ['expand container', 'owner', 'scroll owner start'])
})

test("an entry field's note is opened by the form, once its field refers to it", async () => {
  const { slot, drawer, answers } = collection()
  const form = new Element('form', null, 'brando-form')
  const mainForm = new Element('main form', form, 'main-form')
  const field = new Element('field', mainForm)
  field.closest = selector => selector === 'form' ? mainForm : null
  form.parts['data-footnote-field="sidebar"'] = field
  field.parts['.tiptap-text'] = { value: '<p>A text</p>' }
  slot.dataset.slotKind = 'footnote'
  slot.parentElement = new Element('row', form)
  visitBlock('inside', at => { log.push(at) })
  await settle()
  assert.deepEqual(log, [null], 'no longer referred to')

  log = []
  field.parts['.tiptap-text'].value = '<p>A text<sup data-footnote-uid="slot">•</sup></p>'
  visitBlock('inside')
  await settle()
  assert.deepEqual(log, [[mainForm, 'open_footnote', { uid: 'slot', number: undefined, field: 'sidebar' }]])

  // The form has answered, the block field has yet to open it.
  answers[0]()
  await settle()
  assert.equal(log.length, 2)
  visitBlock('inside')
  assert.deepEqual(log[2], [drawer, 'close_block_slot', {}])
})

test("an entry field's note that cannot be opened is visited at its field", async () => {
  const { slot, frame } = collection()
  const form = new Element('form', null, 'brando-form')
  const wrapper = new Element('field wrapper', form, 'field-wrapper')
  const field = new Element('field', wrapper)
  field.parts['.tiptap-text'] = { value: '<p>A text<sup data-footnote-uid="slot">•</sup></p>' }
  form.parts['data-footnote-field="sidebar"'] = field
  slot.dataset.slotKind = 'footnote'
  slot.parentElement = new Element('row', form)
  // The other tab edits: this one's form takes no input.
  form.closest = selector => selector === '[inert]' ? form : form.matches(selector) ? form : null
  frame.closest = form.closest
  visitBlock('inside', at => { log.push(at?.name) })
  await settle()
  assert.deepEqual(log, ['field wrapper', 'scroll field wrapper start'])
})

test('nothing is opened in a block field the form hides', async () => {
  const { owner } = collection()
  owner.parentElement.parentElement = Object.assign(new Element('field', null, 'blocks-wrapper'), { hidden: true })
  visitBlock('inside', at => { log.push(at) })
  await settle()
  assert.deepEqual(log, [null])
})

test('a block that cannot be opened is visited at what holds it', async () => {
  const { owner, frame } = collection()
  visitBlock('inside', null, { drawers: false })
  await settle()
  assert.deepEqual(log, ['expand container', 'scroll owner start'], 'a drawer to leave closed')

  log = []
  frame.parts = {}
  visitBlock('inside', at => { log.push(at.name) })
  await settle()
  assert.deepEqual(log, ['owner', 'scroll owner start'], 'a collection nothing refers to')

  log = []
  frame.parts['.block-region-entry'] = new Element('button', frame)
  owner.parentElement.classes.add('disabled')
  visitBlock('inside')
  await settle()
  assert.deepEqual(log, ['scroll container start'], 'a deactivated container')
})
