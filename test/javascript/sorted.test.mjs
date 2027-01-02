import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

const source = await readFile(new URL('../../assets/src/hooks/shared/sorted.js', import.meta.url), 'utf8')
const { rememberOrder, sorted } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`)

// A sort input in the list `list`, which counts the events it sends
const sortInput = list => {
  list.querySelector ??= () => null
  const input = Object.assign(new EventTarget(), { sent: 0, closest: selector => (selector === '[data-row-key]' ? null : list) })
  input.addEventListener('input', () => { input.sent += 1 })
  return input
}
const row = inputs => ({ querySelectorAll: () => inputs })

test('a new order goes out on the sort input of the row that moved', () => {
  const list = {}
  const input = sortInput(list)
  assert.equal(sorted(row([input]), list), true)
  assert.equal(input.sent, 1)
})

test('a list inside the row keeps its sort inputs to itself', () => {
  const list = {}
  const [inner, outer] = [sortInput({}), sortInput(list)]
  assert.equal(sorted(row([inner, outer]), list), true)
  assert.deepEqual([inner.sent, outer.sent], [0, 1])
  assert.equal(sorted(row([inner]), list), false)
  assert.equal(inner.sent, 0)
})

// A list with these rows, as a drag finds it. `copy` is what follows the pointer.
function listOf(keys, { copy, sort = 'tour[sort_stop_ids][]' } = {}) {
  const list = { appended: [], append: el => list.appended.push(el), querySelector: () => list.appended[0] ?? null }
  const input = (key, name) => Object.assign(new EventTarget(), {
    key,
    name,
    closest: selector => (selector === '[data-row-key]' ? key && { dataset: { rowKey: key } } : list),
  })
  list.inputs = [...keys.map(key => input(key, sort)), ...(copy ? [input(copy, '')] : [])]
  list.querySelectorAll = () => list.inputs
  return list
}

test('a drag leaves the order the list was drawn in, by its rows’ keys', t => {
  globalThis.document = { createElement: () => ({ setAttribute() {} }) }
  t.after(() => { delete globalThis.document })
  const list = listOf(['id-7', 'id-9', 'new-3'], { copy: 'id-9' })
  rememberOrder(list)
  const [order] = list.appended
  assert.equal(order.name, 'tour[_drawn_sort_stop_ids]')
  assert.deepEqual(JSON.parse(order.value), { order: ['id-7', 'id-9', 'new-3'], moved: [] })

  // The next one, before the list is drawn again, starts from the same
  list.inputs.reverse()
  rememberOrder(list)
  assert.deepEqual(list.appended, [order])

  // And says which rows have been dragged since, also one that is back where it was
  for (const key of ['new-3', 'id-7', 'new-3']) sorted(row([list.inputs.find(input => input.key === key)]), list)
  assert.deepEqual(JSON.parse(order.value), { order: ['id-7', 'id-9', 'new-3'], moved: ['id-7', 'new-3'] })

  const nested = listOf(['id-1'], { sort: 'tour[stops][4][sort_pick_ids][]' })
  rememberOrder(nested)
  assert.equal(nested.appended[0].name, 'tour[stops][4][_drawn_sort_pick_ids]')

  const nameless = listOf(['id-1', null])
  rememberOrder(nameless)
  assert.deepEqual(nameless.appended, [])
})
