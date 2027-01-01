import Sortable from 'sortablejs'
import { putInOrder } from '../../keepPlaces'

// The row that an editor holds, in whichever list.
//
// LiveView draws a list as the server has it when something in it changes: the answer to a
// save, or what a colleague does. Under a drag that would put the row back where it was,
// give the others another order under the pointer, and take the copy that follows the
// pointer, which has the row's id, for the row. So while one is held, each patch gets the
// lists as the one before it drew them (`beforePatch`), and the editor has the order they
// saw again right after it (`afterPatch`). The drop is done to the order the server has
// (`rowDropped`): the row goes beside the one it was dropped by.
let held = null

// What can be dragged in a list. It can have a row's hidden inputs beside it, which go by
// its place and not by the row.
const rows = list => {
  const draggable = Sortable.get(list)?.option('draggable') ?? '>*'
  return [...list.children].filter(el => el !== Sortable.ghost && (draggable.startsWith('>') || el.matches(draggable)))
}
const common = (some, others) => some.filter(el => others.includes(el))
const same = (some, others) => some.length === others.length && some.every((el, i) => el === others[i])

// Sortable's `start`
export function rowHeld({ item, from }) {
  if (item && from) held = { item, from, first: rows(from), drawn: new Map([[from, rows(from)]]) }
}

export function beforePatch(container) {
  if (!held) return
  const { item, from, drawn, home } = held
  // Its list was taken down (`destroySortable`)
  if (Sortable.dragged !== item) {
    held = null
    return
  }

  const at = item.parentElement
  const lists = [...new Set([from, at])].filter(list => list?.isConnected)
  if (!lists.some(list => container.contains(list))) return

  const copy = Sortable.ghost?.parentElement === from ? Sortable.ghost : null
  copy?.remove()
  held.patch = { at, copy, seen: new Map(lists.map(list => [list, rows(list)])) }
  for (const list of lists) if (!drawn.has(list)) drawn.set(list, rows(list).filter(el => el !== item))
  asDrawn(held, home === undefined ? from : home)
}

export function afterPatch() {
  if (!held?.patch) return
  const { item, from, drawn, patch: { at, copy, seen } } = held
  // The list is another one with each patch (`VarLayout`), or somebody has taken the row
  // out: it is held no more, and the page is as it was drawn. Sortable ends a drag when the
  // browser takes the pointer away.
  if (Sortable.dragged !== item || !item.isConnected) {
    held = null
    if (Sortable.dragged === item) document.dispatchEvent(new Event('pointercancel'))
    return
  }

  held.patch = null
  held.redrawn = true
  // Another list when somebody has moved it there
  held.home = item.parentElement
  for (const list of new Set([...seen.keys(), held.home])) drawn.set(list, rows(list))

  if (held.home === from) {
    if (at !== from && at.isConnected) at.append(item)
    putBeside(item, item.parentElement, seen.get(item.parentElement))
  }
  for (const [list, order] of seen) putInOrder(list, order)
  if (copy) from.append(copy)
}

// Sortable's `end`, before its list hears of it: that reads the order from the page, and
// where the row was and is from the event.
export function rowDropped(event) {
  if (!held || event.item !== held.item) return
  const { item, from, first, home, redrawn } = held
  const to = item.parentElement
  const drag = held
  held = null
  if (!redrawn || !to) return

  const seen = rows(to)
  const stood = to === from && same(common(seen, first), common(first, seen))
  asDrawn(drag, home)
  // One that somebody has taken elsewhere is theirs
  const list = home === from ? to : home
  const index = () => [...list.children].indexOf(item)
  event.from = home === from ? from : list
  event.to = list
  event.oldIndex = home === from ? [...from.children].indexOf(item) : index()
  if (home === from && !stood) putBeside(item, to, seen)
  event.newIndex = index()
}

// The order a list has on the server, which LiveView hasn't drawn: under a drag that is for
// its drop to take
export function drawnAs(list, order) {
  if (held?.drawn.has(list)) held.drawn.set(list, order)
  else putInOrder(list, order)
}

// The lists as they were drawn last, with the row in `home`
function asDrawn({ item, drawn }, home) {
  if (item.parentElement !== home) home.append(item)
  const order = drawn.get(home)
  if (order) putBeside(item, home, order)
  for (const [list, order] of drawn) putInOrder(list, order)
}

// Puts `row` in `list` after the one before it in `order`, the nearest that is there
function putBeside(row, list, order) {
  const before = order.slice(0, order.indexOf(row)).reverse().find(el => el.parentElement === list)
  if (row.parentElement === list && row.previousElementSibling === (before ?? null)) return
  before ? before.after(row) : list.prepend(row)
}
