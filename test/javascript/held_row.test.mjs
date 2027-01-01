import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

const read = name => readFile(new URL(`../../assets/src/hooks/shared/${name}.js`, import.meta.url), 'utf8')
const url = source => `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
// `keepPlaces` does so to a page (`test/javascript/tiptap/keep_places.spec.js`)
const putInOrder = url(`export function putInOrder(list, order) {
  const places = list.children.filter(el => order.includes(el))
  const wanted = order.filter(el => places.includes(el))
  const marks = places.map(el => { const mark = document.createComment(''); el.replaceWith(mark); return mark })
  marks.forEach((mark, i) => mark.replaceWith(wanted[i]))
}`)
const source = (await read('heldRow'))
  .replace("import Sortable from 'sortablejs'", 'const Sortable = globalThis.Sortable')
  .replace("'../../keepPlaces'", `'${putInOrder}'`)

// As much of the DOM as a list is
class El {
  constructor(name, children = []) {
    this.name = name
    this.parentElement = null
    this.children = []
    this.append(...children)
  }

  get isConnected() { return this.page === true || !!this.parentElement?.isConnected }
  get previousElementSibling() { return this.parentElement?.children[this.place - 1] ?? null }
  get place() { return this.parentElement.children.indexOf(this) }
  matches() { return this.name !== 'input' }
  contains(el) { return !!el && (el === this || this.contains(el.parentElement)) }

  remove() {
    if (!this.parentElement) return
    this.parentElement.children.splice(this.place, 1)
    this.parentElement = null
  }

  #put(el, place) {
    this.children.splice(place, 0, el)
    el.parentElement = this
  }

  append(...els) { for (const el of els) { el.remove(); this.#put(el, this.children.length) } }
  prepend(el) { el.remove(); this.#put(el, 0) }
  after(el) { el.remove(); this.parentElement.#put(el, this.place + 1) }

  replaceWith(el) {
    const { parentElement: parent, place } = this
    el.remove()
    this.remove()
    parent.#put(el, Math.min(place, parent.children.length))
  }
}

globalThis.document = { createComment: () => new El('mark') }
const names = list => list.children.map(el => el.name).join('').replaceAll('input', '-')

// A page whose lists have these rows, one letter each, with `row` picked up in the first
async function held(t, letters, row) {
  const Sortable = globalThis.Sortable = { get: () => ({ option: () => '.row' }) }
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
        for (const name of now[n]) if (!all.has(name)) all.set(name, new El(name))
        list.append(...[...now[n]].map(name => all.get(name)))
      })
      afterPatch(page)
      return seen
    },
    answered: (list, order) => drawnAs(list, [...order].map(name => all.get(name))),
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

test('a row that a colleague has taken out stays out, and nothing is said of it', async t => {
  const page = await held(t, ['abc'], 'b')
  const [list] = page.lists
  page.over(list, 0)
  page.draws('ac')
  // Under the pointer still
  page.over(list, 2)
  const { oldIndex, newIndex } = page.drop()
  assert.equal(names(list), 'ac')
  assert.equal(oldIndex, newIndex)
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

test('nothing is done without a drag, nor to a drag whose lists were not drawn', async t => {
  const page = await held(t, ['abc'], 'b')
  const [list] = page.lists
  page.over(list, 0)
  assert.deepEqual(page.drop(), { item: page.item, from: list, to: list, oldIndex: NaN, newIndex: NaN })
  assert.equal(names(list), 'bac')
  page.draws('cab')
  assert.equal(names(list), 'cab')
})
