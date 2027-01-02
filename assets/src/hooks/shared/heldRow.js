import Sortable from 'sortablejs'
import { move, putInOrder } from '../../keepPlaces'

// The row that an editor holds, in whichever list.
//
// LiveView draws a list as the server has it when something in it changes: the answer to a
// save, or what a colleague does. Under a drag that would put the row back where it was,
// give the others another order under the pointer, and take the copy that follows the
// pointer, which has the row's id, for the row. So while one is held, each patch gets the
// lists as the one before it drew them (`beforePatch`), and the editor has the order they
// saw again right after it (`afterPatch`).
//
// What the server has is what LiveView drew last, in every list the row has been in
// (`drawn`). The drop is told against that (`rowDropped`): the row goes beside the one it
// was dropped by.
let held = null

// What can be dragged in a list. It can have a row's hidden inputs beside it, which go by
// its place and not by the row.
const rows = list => {
  const draggable = Sortable.get(list)?.option('draggable') ?? '>*'
  return [...list.children].filter(el => el !== Sortable.ghost && (draggable.startsWith('>') || el.matches(draggable)))
}

// Sortable's `start`
export function rowHeld({ item, from }) {
  if (item && from) held = { item, from, home: from, first: rows(from), drawn: new Map([[from, rows(from)]]) }
}

export function beforePatch(container) {
  if (!held) return
  const { item, from, drawn } = held
  // Its list was taken down (`destroySortable`)
  if (Sortable.dragged !== item) {
    held = null
    return
  }

  const at = item.parentElement
  if (!drawn.has(at)) drawn.set(at, rows(at).filter(el => el !== item))
  const lists = [...drawn.keys()]
  if (!lists.some(list => container.contains(list))) return

  const copy = Sortable.ghost?.parentElement === from ? Sortable.ghost : null
  copy?.remove()
  held.patch = { at, copy, seen: new Map(lists.map(list => [list, rows(list)])) }
  asDrawn(held)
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
  for (const list of new Set([...drawn.keys(), held.home])) {
    if (list.isConnected) drawn.set(list, rows(list))
    else drawn.delete(list)
  }

  if (held.home === from && at.isConnected) putBeside(item, at, seen.get(at))
  for (const [list, order] of seen) putInOrder(list, order)
  if (copy) from.append(copy)
}

// Sortable's `end`, before its list hears of it: that reads the order from the page, and
// where the row was and is from the event.
export function rowDropped(event) {
  if (!held || event.item !== held.item) return
  const drag = held
  held = null
  const { item, from, home } = drag
  const to = item.parentElement
  if (!drag.redrawn || !to) return

  const seen = rows(to)
  const stays = to === from && stood(drag, seen)
  asDrawn(drag)
  const index = () => [...item.parentElement.children].indexOf(item)
  event.oldIndex = index()
  // One that somebody has taken elsewhere is theirs
  if (home === from && !stays) putBeside(item, to, seen)
  event.newIndex = index()
  event.from = home
  event.to = item.parentElement
}

// Whether the row was put down where it was: each of the others is on the side of it that
// it was on when the row was picked up, or that it was drawn on when it came in since
function stood({ item, home, first, drawn }, seen) {
  const above = (order, row) => order.indexOf(row) < order.indexOf(item)
  return seen.every(row => above(seen, row) === above(first.includes(row) ? first : drawn.get(home), row))
}

// The order a list has on the server, by the ids of its rows, which LiveView hasn't drawn:
// under a drag that is for its drop to take
export function drawnAs(list, ids) {
  const its = held?.drawn.get(list)
  const order = ids.map(id => (its ?? [...list.children]).find(el => el.id === id)).filter(Boolean)
  its ? held.drawn.set(list, order) : putInOrder(list, order)
}

// The lists as they were drawn last, with the row in the one that it was drawn in
function asDrawn({ item, home, drawn }) {
  putBeside(item, home, drawn.get(home))
  for (const [list, order] of drawn) putInOrder(list, order)
}

// Puts `row` in `list` after the one before it in `order`, the nearest that is there
function putBeside(row, list, order) {
  const before = order.slice(0, order.indexOf(row)).reverse().find(el => el.parentElement === list)
  if (row.parentElement === list && row.previousElementSibling === (before ?? null)) return
  move(list, row, before ? before.nextSibling : list.firstChild)
}
