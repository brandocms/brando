import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

const read = name => readFile(new URL(`../../assets/src/hooks/shared/${name}.js`, import.meta.url), 'utf8')
const url = source => `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
// `keepPlaces` does so to a page (`test/javascript/tiptap/keep_places.spec.js`)
const keepPlaces = url(`export const move = (list, el, before) => list.moveBefore(el, before)
export function putInOrder(list, order) {
  const wanted = order.filter(el => list.children.includes(el))
  let placed = 0
  const now = list.children.map(el => wanted.includes(el) ? wanted[placed++] : el)
  now.forEach((el, i) => el === list.children[i] || move(list, el, list.children[i]))
}`)
const source = (await read('heldRow'))
  .replace("import Sortable from 'sortablejs'", 'const Sortable = globalThis.Sortable')
  .replace("'../../keepPlaces'", `'${keepPlaces}'`)

// As much of the DOM as a list is
class El {
  constructor(name, children = []) {
    this.name = this.id = name
    this.parentElement = null
    this.children = []
    this.append(...children)
  }

  get isConnected() { return this.page === true || !!this.parentElement?.isConnected }
  get previousElementSibling() { return this.parentElement?.children[this.place - 1] ?? null }
  get nextSibling() { return this.parentElement?.children[this.place + 1] ?? null }
  get firstChild() { return this.children[0] ?? null }
  get place() { return this.parentElement.children.indexOf(this) }
  matches() { return this.name !== 'input' }
  contains(el) { return !!el && (el === this || this.contains(el.parentElement)) }

  // An embed in it loads again when it is back
  remove() {
    if (this.isConnected) this.taken = true
    this.parentElement?.children.splice(this.place, 1)
    this.parentElement = null
  }

  insertBefore(el, next) {
    el.remove()
    this.children.splice(next ? next.place : this.children.length, 0, el)
    el.parentElement = this
  }

  moveBefore(el, next) {
    const taken = el.taken
    this.insertBefore(el, next)
    el.taken = taken
  }

  append(...els) { for (const el of els) this.insertBefore(el, null) }
  prepend(el) { this.insertBefore(el, this.firstChild) }
  after(el) { this.parentElement.insertBefore(el, this.nextSibling) }
}

const names = list => list.children.map(el => el.name).join('').replaceAll('input', '-')

// A page whose lists have these rows, one letter each, with `row` picked up in the first
async function held(t, letters, row) {
  const Sortable = globalThis.Sortable = { get: () => ({ option: () => '.row' }) }
  // The browser takes the pointer away, and Sortable ends the drag
  globalThis.document = { dispatchEvent: ({ type }) => { if (type === 'pointercancel') Sortable.dragged = null } }
  const { afterPatch, beforePatch, drawnAs, rowDropped, rowHeld } = await import(url(`${source}\n//${t.name}`))
  const lists = letters.map(rows => new El('list', [...rows].map(name => new El(name))))
  const page = Object.assign(new El('page', lists), { page: true })
  const [from] = lists
  const item = from.children.find(el => el.name === row)
  Sortable.dragged = item
  rowHeld({ item, from })
  const all = new Map(lists.flatMap(list => list.children).map(el => [el.name, el]))

  return {
    lists, item, Sortable,
    // Sortable has the row in its place among the others under the pointer
    over(list, place) {
      item.remove()
      place === 0 ? list.prepend(item) : list.children[place - 1].after(item)
    },
    // LiveView draws the lists so: a row is the element that it was
    draws(...now) {
      beforePatch(page)
      const seen = lists.map(names)
      const gone = [...all.keys()].filter(name => !now.join('').includes(name))
      for (const name of gone) { all.get(name).remove(); all.delete(name) }
      lists.forEach((list, n) => {
        if (now[n] === undefined) return list.remove()
        for (const name of now[n]) if (!all.has(name)) all.set(name, new El(name))
        for (const name of now[n]) list.moveBefore(all.get(name), null)
      })
      this.updated?.()
      afterPatch(page)
      return seen
    },
    answered: (list, order) => drawnAs(list, [...order]),
    drop() {
      const event = { item, from, to: item.parentElement ?? from, oldIndex: NaN, newIndex: NaN }
      rowDropped(event)
      return event
    },
  }
}

test('a list keeps the order its editor sees while they hold a row, and the drop is done to the one there is', async t => {
  const page = await held(t, ['abcd'], 'c')
  const [list] = page.lists
  page.over(list, 1)
  // It gets the rows as it drew them
  assert.deepEqual(page.draws('dabc'), ['abcd'])
  assert.equal(names(list), 'acbd')
  assert.deepEqual(page.draws('dabc'), ['dabc'])
  assert.equal(names(list), 'acbd')

  const { from, to, oldIndex, newIndex } = page.drop()
  assert.equal(names(list), 'dacb')
  assert.deepEqual([from === list, to === list, oldIndex, newIndex], [true, true, 3, 2])
})

test('one that is put down where it was changes nothing, and the list is as it was drawn', async t => {
  const page = await held(t, ['abcd'], 'c')
  const [list] = page.lists
  page.over(list, 0)
  page.draws('dabc')
  page.over(list, 2)
  const { oldIndex, newIndex } = page.drop()
  assert.equal(names(list), 'dabc')
  assert.deepEqual([oldIndex, newIndex], [3, 3])
})

test('a new row and one that is gone are so while another is held', async t => {
  const page = await held(t, ['abcd'], 'c')
  const [list] = page.lists
  page.over(list, 0)
  page.draws('acde')
  assert.equal(names(list), 'cade')
  page.drop()
  assert.equal(names(list), 'cade')
})

test('a drop past a row that came in meanwhile is one', async t => {
  const page = await held(t, ['abcd'], 'd')
  const [list] = page.lists
  page.draws('abcdn')
  page.over(list, 4)
  const { oldIndex, newIndex } = page.drop()
  assert.equal(names(list), 'abcnd')
  assert.deepEqual([oldIndex, newIndex], [3, 4])
})

test('a row that is put down where it was is there also beside one that came in', async t => {
  for (const [drawn, place] of [['abcdn', 3], ['nabcd', 4], ['abcnd', 4]]) {
    const page = await held(t, ['abcd'], 'd')
    const [list] = page.lists
    page.over(list, 0)
    page.draws(drawn)
    page.over(list, place)
    const { oldIndex, newIndex } = page.drop()
    assert.equal(names(list), drawn)
    assert.equal(oldIndex, newIndex)
  }
})

test('a list that the row has left is as it was drawn last', async t => {
  const page = await held(t, ['ab', 'xyz'], 'b')
  const [first, second] = page.lists
  page.over(second, 1)
  page.draws('ab', 'xyz')
  page.over(first, 0)
  // It was given to LiveView as it had drawn it, each time
  assert.deepEqual(page.draws('ab', 'zxy'), ['ab', 'xyz'])
  assert.deepEqual(page.draws('ab', 'zyx'), ['ab', 'zxy'])
  page.over(first, 1)
  page.drop()
  assert.deepEqual([names(first), names(second)], ['ab', 'zyx'])
})

test('a drop in a list that the row had left and was drawn since is told by its order', async t => {
  const page = await held(t, ['ab', 'xyz'], 'b')
  const [first, second] = page.lists
  page.over(second, 1)
  page.draws('ab', 'xyz')
  page.over(first, 0)
  page.draws('ab', 'zxy')
  page.over(second, second.children.findIndex(el => el.name === 'x') + 1)
  const { newIndex } = page.drop()
  assert.deepEqual([names(first), names(second), newIndex], ['a', 'zxby', 2])
})

test('a row whose list under the pointer goes away is where it was drawn', async t => {
  const page = await held(t, ['abcd', 'xy'], 'd')
  const [first, second] = page.lists
  page.over(second, 1)
  page.draws('abcd')
  assert.equal(names(first), 'abcd')
  const { from, to, oldIndex, newIndex } = page.drop()
  assert.equal(names(first), 'abcd')
  assert.deepEqual([from === first, to === first, oldIndex, newIndex], [true, true, 3, 3])
})

test('a row of a list that was taken down is where it was drawn', async t => {
  const page = await held(t, ['abcd'], 'c')
  const [list] = page.lists
  page.over(list, 0)
  // `VarLayout` does so as LiveView has drawn it
  page.updated = () => { page.Sortable.dragged = null }
  page.draws('abcd')
  assert.equal(names(list), 'abcd')
})

test('a row that is held is not taken out of the page', async t => {
  const page = await held(t, ['abcd', 'x'], 'c')
  const [list, other] = page.lists
  for (const [where, place] of [[list, 1], [other, 0]]) {
    page.over(where, place)
    page.item.taken = false
    page.draws('dabc', 'x')
    page.draws('abcd', 'x')
    assert.equal(page.item.taken, false)
  }
  page.drop()
  assert.equal(page.item.taken, false)
})

test('a row that is held over another list goes there, and back to its own for the event', async t => {
  const page = await held(t, ['ab', 'xy'], 'b')
  const [first, second] = page.lists
  page.over(second, 1)
  assert.deepEqual(page.draws('ab', 'yx'), ['ab', 'xy'])
  assert.deepEqual([names(first), names(second)], ['a', 'xby'])
  const { from, to, oldIndex, newIndex } = page.drop()
  assert.deepEqual([names(first), names(second)], ['a', 'yxb'])
  assert.deepEqual([from === first, to === second, oldIndex, newIndex], [true, true, 1, 2])
})

test('a row that a colleague has taken out is held no more, and the list is as it was drawn', async t => {
  const page = await held(t, ['abc'], 'b')
  const [list] = page.lists
  page.over(list, 0)
  page.draws('ca')
  assert.equal(names(list), 'ca')
  assert.equal(page.Sortable.dragged, null)
  page.draws('ac')
  assert.equal(names(list), 'ac')
})

test('one that a colleague has moved to another list is theirs', async t => {
  const page = await held(t, ['abc', 'x'], 'b')
  const [first, second] = page.lists
  page.over(first, 0)
  page.draws('ac', 'bx')
  page.over(first, 2)
  const { from, to, oldIndex, newIndex } = page.drop()
  assert.deepEqual([names(first), names(second)], ['ac', 'bx'])
  assert.deepEqual([from === to, oldIndex === newIndex], [true, true])
})

// They go by the place of a row: the first one is the first row's, whichever that is by now
test('the inputs beside the rows are nobody’s neighbours', async t => {
  const page = await held(t, ['abcd'], 'c')
  const [list] = page.lists
  for (const row of [...list.children]) row.after(new El('input'))
  page.over(list, 2)
  assert.equal(names(list), 'a-cb--d-')
  page.draws('dabc')
  page.drop()
  assert.equal(names(list).replaceAll('-', ''), 'dacb')
})

test('the copy that follows the pointer is not in the list for a patch', async t => {
  const page = await held(t, ['abc'], 'b')
  const [list] = page.lists
  const copy = page.Sortable.ghost = new El('b')
  list.append(copy)
  page.over(list, 0)
  assert.deepEqual(page.draws('abc'), ['abc'])
  assert.equal(names(list), 'bacb')
  assert.equal(list.children.at(-1), copy)
})

test('an order that is heard of during a drag waits for the drop', async t => {
  const page = await held(t, ['abcd'], 'c')
  const [list] = page.lists
  page.over(list, 0)
  page.draws('abcd')
  page.answered(list, 'bacd')
  assert.equal(names(list), 'cabd')
  page.drop()
  assert.equal(names(list), 'cbad')
})

test('one that is heard of as the row is over another list has the row', async t => {
  const page = await held(t, ['abcd', 'x'], 'd')
  const [first, second] = page.lists
  page.over(second, 0)
  page.draws('abcd', 'x')
  page.answered(first, 'badc')
  page.over(first, 3)
  const { oldIndex, newIndex } = page.drop()
  assert.equal(names(first), 'badc')
  assert.deepEqual([oldIndex, newIndex], [2, 2])
})

test('nothing is done without a drag, nor to a drag whose lists were not drawn', async t => {
  const page = await held(t, ['abc'], 'b')
  const [list] = page.lists
  page.over(list, 0)
  assert.deepEqual(page.drop(), { item: page.item, from: list, to: list, oldIndex: NaN, newIndex: NaN })
  assert.equal(names(list), 'bac')
  page.draws('cab')
  assert.equal(names(list), 'cab')
})
