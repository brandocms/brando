// Before LiveView goes through the children of a list, they are put in the order
// they are going to have, and the one with the focus is never moved: the others
// move around it. Left to itself, LiveView's morphdom takes every child after a new
// one out of the page and puts it in again, and some after a move or a removal too.
// What is taken out loses the focus, with the caret and what is being composed, and
// an embed in it loads again. `moveBefore` keeps the focus and the embed, and not the
// caret in a rich text.
//
// Morphdom can add a child at the end alone without that. So a new one is added
// there, as LiveView adds any other, with a comment in its place on both sides, and
// `placeAdded` puts it in that place before its hooks mount.
import { visits } from './hooks/Form/visitBlock'

const added = []

// What LiveView tells a child by: its id, or the one it gives the root of a component
// itself. Those are others when it has joined again, and it goes by the first alone then.
const keyOf = (node, joins) => node.id || (!joins && node.getAttribute?.('data-phx-id')) || ''

// Where the browser can move a child that stays in the page, an embed in it goes on
export const move = (list, child, before) =>
  list.moveBefore && child.isConnected ? list.moveBefore(child, before) : list.insertBefore(child, before)

export function keepPlaces(list, to) {
  const active = document.activeElement
  if (!list.hasAttribute('data-sortable-id') && (list === active || !list.contains(active))) return
  if (list.hasAttribute('phx-update')) return

  const joins = !!list.closest('.phx-loading')
  const same = (a, b) => a.nodeName === b.nodeName && keyOf(a, joins) === keyOf(b, joins)
  let [is, will] = [list.firstChild, to.firstChild]
  while (is && will && same(is, will)) [is, will] = [is.nextSibling, will.nextSibling]
  const left = [...list.children]
  if (!is || !will || !left.some(el => keyOf(el, joins))) return

  const nodes = [...to.childNodes].map(node => {
    if (node.nodeType !== Node.ELEMENT_NODE) return node
    const index = left.findIndex(el => same(el, node))
    if (index >= 0) return left.splice(index, 1)[0]
    const marks = [document.createComment(''), document.createComment('')]
    node.replaceWith(marks[1])
    to.append(node)
    added.push({ list, node, marks })
    return marks[0]
  })
  // What goes away waits at the end, where it isn't between two that stay. The one with
  // the focus is LiveView's to take out.
  left.forEach(el => el.contains(active) || move(list, el, null))
  arrange(list, nodes)
}

// Puts `nodes` in this order, first in `list`
function arrange(list, nodes) {
  const stay = staying(list, nodes)
  let last = null
  for (let node of nodes) {
    const next = last ? last.nextSibling : list.firstChild
    // Text and comments of another list: what is there will do, or a copy
    if (node.parentNode && node.parentNode !== list) node = next?.nodeName === node.nodeName ? next : node.cloneNode()
    if (node !== next && !stay.has(node)) move(list, node, next)
    last = node
  }
}

// Puts these children of `list` in this order, in the places they have between them
export function putInOrder(list, children) {
  const wanted = children.filter(el => el.parentNode === list)
  let placed = 0
  arrange(list, [...list.childNodes].map(node => (wanted.includes(node) ? wanted[placed++] : node)))
}

const longest = runs => runs.reduce((most, run) => (run.length > most.length ? run : most), [])

// The most children that are in their new order already, with the focused one
function staying(list, nodes) {
  const places = new Map([...list.children].map((el, place) => [el, place]))
  const children = nodes.filter(node => places.has(node))
  const held = children.findIndex(el => el.contains(document.activeElement))
  const runs = []
  children.forEach((el, i) => {
    const place = places.get(el)
    if (held >= 0 && Math.sign(i - held) !== Math.sign(place - places.get(children[held]))) return
    runs.push([...longest(runs.filter(run => places.get(run.at(-1)) < place)), el])
  })
  return new Set(longest(runs))
}

export function placeAdded() {
  for (const { list, node, marks } of added.splice(0)) {
    const mark = marks.find(mark => mark.parentNode === list)
    // One that was in another list is that element, and not the new one
    const child = node.parentNode === list ? node : [...list.children].find(el => el.id && el.id === node.id)
    if (mark && child) move(list, child, mark)
    marks.forEach(mark => mark.remove())
  }
}

// What one writes in stays where it is on the screen, when something comes in above it
// or goes away. The browser does that by itself for a rich text (scroll anchoring), but
// not for an input: it holds what is first in view, and the input goes down by what comes
// in between. And it holds nothing while the page is at its very top. Called before a
// patch, or another change, and does its part once all that the server sent is in, before
// a visit to a block begins. An editor in what came in is drawn a moment later, and
// LiveView's own commands work on the next frame, so it looks again then, unless the page
// is on its way elsewhere.
const writesIn = el => !!el?.matches('input, textarea, select, [contenteditable="true"]')
const shows = el => el.getClientRects().length > 0

let holding = false
export function holdPlace() {
  const active = document.activeElement
  if (holding || !writesIn(active)) return
  // A code field scrolls in itself
  const field = active.closest('.cm-editor') || active
  const { top, bottom } = field.getBoundingClientRect()
  if (!shows(field) || bottom < 0 || top > window.innerHeight) return
  const around = []
  for (let at = field.parentElement; at; at = at.parentElement) around.push(at)
  const places = () => around.map(at => at.scrollTop).join()
  const hold = () => active === document.activeElement && shows(field) && scrollBack(field, top, around)
  const visited = visits
  holding = true
  queueMicrotask(() => {
    holding = false
    hold()
    const before = places()
    requestAnimationFrame(() => visits === visited && places() === before && hold())
  })
}

// Each scroller around it, from the inside out, takes what it can, in whole pixels. What
// is in a drawer doesn't go with the page.
function scrollBack(field, top, around) {
  for (const at of around) {
    const moved = Math.round(field.getBoundingClientRect().top - top)
    if (!moved) return
    const { overflowY, position } = getComputedStyle(at)
    if (at === document.scrollingElement || /auto|scroll/.test(overflowY)) at.scrollBy({ top: moved, behavior: 'instant' })
    if (position === 'fixed') return
  }
}

// What comes in above it is there at once, at its full height (`rowMotion.js`)
export const isAboveWriting = el =>
  writesIn(document.activeElement) && !!(el.compareDocumentPosition(document.activeElement) & Node.DOCUMENT_POSITION_FOLLOWING)
