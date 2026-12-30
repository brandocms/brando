import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

// What one input's change sends of the entry's lists
// (`assets/src/hooks/Form/oneInput.js`), loaded as the other hook tests load
// dependency-free source.
const source = await readFile(new URL('../../assets/src/hooks/Form/oneInput.js', import.meta.url), 'utf8')
const { default: readForOneInput, ONE_INPUT } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
)

// Elements with just the DOM the hook asks for
const element = (parentElement, props = {}) => ({
  parentElement,
  closest(selector) {
    for (let el = this; el; el = el.parentElement) if (el.matches?.(selector)) return el
    return null
  },
  matches(selector) {
    return selector === '[data-row-key]' ? !!this.key : !!this.sort
  },
  contains(other) {
    for (let el = other; el; el = el.parentElement) if (el === this) return true
    return false
  },
  ...props,
})

// A form with a title, a list of stops, picks inside the stops and variables
// without keys. `target` is its input `name`, the `at`th by that name.
function setup(name, at = 0) {
  const form = Object.assign(new EventTarget(), { elements: [] })
  const input = (parent, name, props = {}) => {
    const el = element(parent, { name, form, type: 'text', tagName: 'INPUT', value: `${name}!`, ...props })
    form.elements.push(el)
    return el
  }
  input(null, 'tour[__force_change]')
  input(null, 'tour[title]')
  input(null, '_rows_rev', { type: 'hidden' })
  for (const [n, key] of ['id-7', 'id-9', 'new-3'].entries()) {
    const row = element(null, { key })
    const cell = element(row)
    input(row, `tour[stops][${n}][id]`, { type: 'hidden' })
    input(row, 'tour[sort_stop_ids][]', { type: 'hidden', sort: true, value: `${n}` })
    input(cell, `tour[stops][${n}][label]`)
    input(cell, `tour[stops][${n}][cover_id]`, { type: 'hidden' })
    input(row, 'tour[drop_stop_ids][]', { tagName: 'BUTTON', type: 'button', value: `${n}` })
    for (const at of [0, 1]) {
      const pick = element(cell, { key: `id-${n}${at}` })
      input(pick, `tour[stops][${n}][picks][${at}][id]`, { type: 'hidden' })
      input(element(pick), `tour[stops][${n}][picks][${at}][note]`)
    }
  }
  input(null, 'tour[drop_stop_ids][]', { type: 'hidden', value: '' })
  input(null, 'tour[tags][]')
  input(element(null), 'tour[vars][0][value]')

  readForOneInput(form)
  return { form, target: form.elements.filter(el => el.name === name).at(at) }
}

// Node's events have no DOM path: a form's come from it, whatever it is about
const dispatch = (form, type, target, props) => {
  const event = Object.defineProperty(new Event(type), 'target', { value: target })
  form.dispatchEvent(Object.assign(event, props))
}

function read(form) {
  const formData = new FormData()
  for (const { name, value, type } of form.elements) if (type !== 'button') formData.append(name, value)
  dispatch(form, 'formdata', form, { formData })
  return [...formData.keys()]
}

const names = (name, at) => {
  const { form, target } = setup(name, at)
  dispatch(form, ONE_INPUT, target)
  return read(form)
}
const all = () => read(setup().form)
const outside = ['tour[__force_change]', 'tour[title]', '_rows_rev', 'tour[drop_stop_ids][]', 'tour[tags][]', 'tour[vars][0][value]']

test('an input in a row sends its own row', () => {
  assert.deepEqual(names('tour[stops][1][label]').toSorted(), [
    ...outside,
    'tour[stops][1][id]',
    'tour[stops][1][label]',
    'tour[stops][1][cover_id]',
  ].toSorted())
})

test('an input in a row inside a row sends both of them', () => {
  assert.deepEqual(names('tour[stops][1][picks][1][note]').toSorted(), [
    ...outside,
    'tour[stops][1][id]',
    'tour[stops][1][label]',
    'tour[stops][1][cover_id]',
    'tour[stops][1][picks][1][id]',
    'tour[stops][1][picks][1][note]',
  ].toSorted())
})

test('an input of the entry sends no row', () => {
  assert.deepEqual(names('tour[title]').toSorted(), outside.toSorted())
})

test('a remove button sends the row it is in', () => {
  const rows = names('tour[drop_stop_ids][]', 2).filter(name => name.startsWith('tour[stops]'))
  assert.deepEqual(rows, ['tour[stops][2][id]', 'tour[stops][2][label]', 'tour[stops][2][cover_id]'])
})

test('a new order sends which row is where, and no values', () => {
  const sorted = names('tour[sort_stop_ids][]', 1)
  assert.deepEqual(sorted.filter(name => name === 'tour[sort_stop_ids][]').length, 3)
  for (const n of [0, 1, 2]) assert.ok(sorted.includes(`tour[stops][${n}][id]`))
  assert.ok(!sorted.includes('tour[stops][0][label]'))
  assert.ok(!sorted.includes('tour[stops][2][cover_id]'))
})

test('a control that can be about any row sends them all', () => {
  assert.deepEqual(names('tour[__force_change]'), all())
  // Beside the rows, by a row's place
  assert.deepEqual(names('tour[drop_stop_ids][]', -1), all())
  // In a row without a key, told by its place
  assert.deepEqual(names('tour[vars][0][value]'), all())
})

test('only the next reading leaves rows out, and only at once', async () => {
  const { form, target } = setup('tour[title]')
  dispatch(form, ONE_INPUT, target)
  assert.deepEqual(read(form).toSorted(), outside.toSorted())
  assert.deepEqual(read(form), all())

  // Nothing read the form: the connection was lost before the push
  dispatch(form, ONE_INPUT, target)
  await Promise.resolve()
  assert.deepEqual(read(form), all())
})
