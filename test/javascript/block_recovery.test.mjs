import { beforeEach, test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

// A new entry's blocks come back with its edit session, without what the
// server had not been sent. The hook sends that. The blocks no session has are
// in block-recovery.spec.js, and the server's part in creation_session_test.exs.
const source = await readFile(new URL('../../assets/src/hooks/BlockField/index.js', import.meta.url), 'utf8')
const module = source.replace(/^import \{ renumberFootnotes \}.*$/m, 'const renumberFootnotes = () => {}')
const { default: blockField } = await import(`data:text/javascript;base64,${Buffer.from(module).toString('base64')}`)

let forms
let stored
let pushed
let connected

const form = (id, name, value) => ({ id, fields: [[name, value]] })
const block = uid => ({ dataset: { uid } })

// The field with the blocks `connected` says it shows
const hookFor = entryId => {
  const sortable = {
    querySelectorAll: selector => {
      if (selector === 'form') return forms
      if (selector.startsWith(':scope')) return connected ? forms.map(({ id }) => block(id.split('-')[1])) : []
      return []
    }
  }

  const el = Object.assign(new EventTarget(), {
    id: 'page_form-blocks',
    dataset: entryId ? { entryId } : {},
    querySelector: () => sortable,
    contains: () => true
  })

  const hook = blockField({})
  return Object.assign(hook, { el, pushEventTo: (target, event, params) => pushed.push([target.id, event, params]) })
}

beforeEach(() => {
  stored = {}
  pushed = []
  connected = true
  forms = [
    form('entry_block_form-one', 'entry_block[block][description]', 'One'),
    form('child_block_form-two', 'child_block[description]', 'Two')
  ]

  globalThis.FormData = class {
    constructor(form) { this.fields = form.fields }
    forEach(each) { this.fields.forEach(([key, value]) => each(value, key)) }
  }
  globalThis.document = { getElementById: id => forms.find(form => form.id === id) }
  globalThis.sessionStorage = {
    getItem: key => stored[key] ?? null,
    setItem: (key, value) => { stored[key] = value },
    removeItem: key => { delete stored[key] }
  }
})

const type = (hook, form, value) => {
  form.fields[0][1] = value
  hook.el.dispatchEvent(new Event('input'))
}

test("a new entry's blocks that are back get what was typed while the connection was down", () => {
  const hook = hookFor()
  hook.mounted()
  hook.disconnected()
  type(hook, forms[1], 'Two, offline')
  // the session's blocks are drawn again as the server has them
  forms[1].fields[0][1] = 'Two'
  hook.reconnected()

  assert.deepEqual(pushed, [
    ['entry_block_form-one', 'validate_block', {
      entry_block: { block: { description: 'One' } }, _target: ['entry_block', 'block', 'uid']
    }],
    ['child_block_form-two', 'validate_block', {
      child_block: { description: 'Two, offline' }, _target: ['child_block', 'uid']
    }]
  ])
  assert.deepEqual(stored, {})
})

test('blocks no session has are asked for with what was typed offline', () => {
  const hook = hookFor()
  hook.mounted()
  hook.disconnected()
  type(hook, forms[0], 'One, offline')
  connected = false
  forms = [forms[1]]
  hook.reconnected()

  const [, event, params] = pushed.at(-1)
  assert.equal(event, 'recover_blocks')
  assert.deepEqual(params.missingUids, ['one', 'two'])
  assert.deepEqual(params.forms['entry_block_form-one'], { entry_block: { block: { description: 'One, offline' } } })
  // the only copy, until the server says it has them
  assert.equal(Object.keys(stored).length, 1)
})

test('LiveView recovers the forms of a saved entry itself, and typing after that is not kept', () => {
  const hook = hookFor('7')
  hook.mounted()
  hook.disconnected()
  hook.reconnected()
  type(hook, forms[0], 'One, online')
  assert.deepEqual(pushed, [])
  assert.deepEqual(stored, {})
})
