// What this editor has typed that the server has not said is stored.
//
// An input is held from its first keystroke, by where it is in the entry (the
// entry's form or a block, the rows around it and its name) and never by its
// element: LiveView can take a block out of the page, or draw the form again
// after a reconnect, with the typing in it still on its way.
//
// What is in the entry is told by the name, which starts with the entry's or
// the block's. Any other input in those forms, a picker's search, isn't held.
//
// Every push gets a number (`number`). An input is carried by the push that
// sent it, and leaves when the server says that number is stored. Without
// that word it is sent again when the page is back, whatever is on it then.
//
// Passwords and files are never held.
//
// It runs in Node too (`test/javascript/unstored.test.mjs`).

import { agree, cardOf, drawn, named, valueOf } from './drawn.js'

// What names a list item in a block, as the server has it
const NAMES = ['id', 'uid', 'key', 'sync_uid']

const segments = name => name.match(/[^[\]]+/g) || []

// An input of a block stays in its row, which gets more names when it is saved. A row that
// has only a key, as a parameter of an HTML block, is drawn by its place: its element can be
// another's.
const sameRows = (a, b) => a.length === b.length &&
  a.every((item, i) => item.id || item.uid || item.sync_uid || item.key === b[i].key)

const withoutPlaces = name => name.replace(/\[\d+\]/g, '[]')

// Whether two elements are of the same input in a block: of two, only the names of their
// rows can tell. A block that has moved has no ids, and a row that is saved has more. A
// variable can have no name in both: nobody moves those, and their places tell.
const LASTING = ['id', 'uid', 'sync_uid']
const sameItem = (a, b) => LASTING.every(name => !a[name] || !b[name] || a[name] === b[name]) &&
  NAMES.some(name => a[name] && a[name] === b[name])
const listsOf = name => name.match(/[^[\]]+\]\[\d+/g) || []
const sameVariable = (a, b, at, other) => at === other && at.startsWith('vars]') && !NAMES.some(name => a[name] && b[name])
const sameInBlock = (a, b) => !!a.items && a.items.length === b.items?.length &&
  withoutPlaces(a.name) === withoutPlaces(b.name) && a.items.every((item, i) =>
    sameItem(item, b.items[i]) || sameVariable(item, b.items[i], listsOf(a.name)[i], listsOf(b.name)[i]))

// Two places as `where` gives them
export const samePlace = (a, b) => !!a && !!b && a.form === b.form && (a.key === b.key || sameInBlock(a, b))

// The keys of the rows an input is in, from the outside in, but for the `own`
// innermost ones. Null when one of them has no key (`data-row-key`).
export function rowKeys(input, key = row => row.dataset.rowKey, own = 0) {
  const keys = []
  for (let row = input.closest('[data-row-key]'); row; row = row.parentElement?.closest('[data-row-key]')) {
    keys.unshift(key(row))
  }
  if (own) keys.splice(-own)
  return keys.length === (input.name.match(/\[\d+\]/g)?.length || 0) ? keys : null
}

// An option of a form builder's field is told by the value it has (`data-option`),
// as the innermost row. `data-option-name` stays as it is while that is edited.
function entryRows(input, key, optionKey) {
  const option = input.closest('[data-option]')
  if (!option) return rowKeys(input, key)
  const name = input.name.replace(/\[\d+\](?=[^\d]*$)/, '[]')
  const keys = rowKeys({ name, closest: selector => input.closest(selector) }, key)
  return keys && [...keys, option.dataset[optionKey]]
}

const control = (form, name) => {
  const found = form.elements.namedItem(name)
  return found && found.name === undefined && found.length ? found[0] : found
}

// The list items a block's input is in, each by every name it has
export function blockItems(input, form = input.form) {
  const items = []
  const [root, ...path] = segments(input.name)
  let name = root
  for (const step of path) {
    name += `[${step}]`
    if (!/^\d+$/.test(step)) continue
    const item = {}
    for (const key of NAMES) {
      const value = control(form, `${name}[${key}]`)?.value
      if (value) item[key] = value
    }
    items.push(item)
  }
  return items
}

// A drag, and a row taken out: an input of the row, whose value is the row's
// index. In an entry's list the rows are named, so that the server needs no index:
// the ones that were moved and the order they have in the page now, or the one
// that is taken out. In a block's list (a table, a gallery, a selection) the indexes
// are the places the rows were drawn in, and which rows those are goes along.
const LIST_CHANGE = /^(.+)\[(sort|drop)_[^\]]+\]\[\]$/

// `rows`: the elements of the rows, in the entry's form or in a block
function listChange(input, rows = ROWS) {
  const [, prefix, change] = input.name.match(LIST_CHANGE) || []
  const row = prefix && input.closest(rows)
  if (!row) return null
  const drawn = []
  const order = new Set()
  let list = null
  for (const el of input.form.elements) {
    if (!el.name?.startsWith(`${prefix}[`)) continue
    const [, field, index] = el.name.slice(prefix.length).match(/^\[([^\]]+)\]\[(\d+)\]\[[^\]]+\]$/) || []
    const its = field && el.closest(rows)
    if (its?.parentElement !== row.parentElement) continue
    list = field
    drawn[Number(index)] = keyOf(its)
    order.add(keyOf(its))
  }
  // The order the page had drawn the list in when it was dragged in
  // (`rememberOrder` in hooks/shared/sorted.js)
  const before = row.parentElement.querySelector?.(':scope > [data-drawn-order]')
  return list && { list, change, drawn, order: [...order], before: before && JSON.parse(before.value).order, row: keyOf(row) }
}

const after = (order, row) => order[order.indexOf(row) - 1]

// The change as it is sent. `earlier` is one of the same list that isn't stored.
// What it moved is moved again, but for a row that the page has been drawn with in
// its new place since: the server has that, and a colleague can have moved others.
function told({ change, order, before, row }, earlier, takesOut) {
  if (change === 'drop') return { taken: takesOut ? row : null }
  const moved = (earlier?.moved || []).filter(row => !before || after(before, row) !== after(earlier.order, row))
  return { order, moved: [...new Set([...moved, row])] }
}

// The row of a transformer's card is in the list `data-list`: named here as an inline
// subform would.
function inCard(input, card, entry) {
  const [, field] = input.name.match(/^transformer_item(\[.+)$/) || []
  const { list, card: row } = card.dataset
  if (!field) return null
  const name = `${entry}[${list}][0]${field}`
  return { form: 'main', name, rows: [row], key: ['main', [row], name.replace(/\[\d+\]/g, '[]')] }
}

const ROWS = '[data-row-key]'
const BLOCK_ROWS = '[data-table-row-key], [data-list-row-key]'
const keyOf = ({ dataset }) => dataset.rowKey ?? dataset.tableRowKey ?? dataset.listRowKey

// The block a form is of. (`data-block-uid` around an input can be its ref's.)
const blockOf = form => form.getAttribute('phx-change') === 'validate_block'
  ? form.getAttribute('id').match(/_block_form-(.+)$/)?.[1] : null

function place(input, main, form = input.form) {
  const { name, type } = input
  if (!form || !name || type === 'file' || type === 'password' || /password/i.test(name)) return null
  // LiveView's and the form's own inputs, and one with an event of its own
  if (/(^|\[)_/.test(name) || input.hasAttribute('phx-change')) return null

  if (form === main) {
    const { entry } = main.dataset
    const card = cardOf(input)
    if (card) return inCard(input, card, entry)
    if (!name.startsWith(`${entry}[`)) return null
    if (LIST_CHANGE.test(name)) {
      // Positions among rows without names say nothing once they are drawn again
      const change = listChange(input)
      const rows = change && rowKeys(input, undefined, 1)
      const taken = change?.change === 'drop' && change.row
      return rows && { form: 'main', ...change, rows, key: ['main', rows, name.replace(/\[\d+\]/g, '[]'), taken] }
    }
    const names = entryRows(input, row => row.dataset.rowName ?? row.dataset.rowKey, 'optionName')
    // In a row without a name it is held by its index, and never put back by it
    return { form: 'main', rows: entryRows(input, undefined, 'option'), key: ['main', names, names ? name.replace(/\[\d+\]/g, '[]') : name] }
  }

  const uid = blockOf(form)
  if (!uid || !/^(entry|child)_block\[/.test(name)) return null
  const field = input.closest('[data-block-field]')?.dataset.blockField?.match(/[^[\]]+/g)?.at(-1)
  const change = listChange(input, BLOCK_ROWS)
  // Rows without names, as above
  if (!change && LIST_CHANGE.test(name)) return null
  const rows = blockItems(input, form)
  // Two variables of a block can have one key
  const at = name.match(/\[\d+\]/g) || []
  const names = rows.map((item, i) => item.uid ?? item.sync_uid ?? item.id ?? `${item.key} ${at[i]}`)
  const taken = change?.change === 'drop' && change.row
  return { form: uid, field, ...change, rows, items: rows, key: [uid, names, name.replace(/\[\d+\]/g, '[]'), taken] }
}

// What an input showed before the typing in it, as the server can tell it again:
// a long text by its size and a checksum of its bytes (FNV-1a)
const SHORT = 1000
// Every keystroke says it, so there it is shorter
const SHORTER = 100
// An input says of so many of its pushes that had no answer what was in them
const PUSHED = 50

export function print(value, short = SHORT) {
  if (typeof value !== 'string' || value.length <= short) return value
  const bytes = new TextEncoder().encode(value)
  let sum = 0x811c9dc5
  for (const byte of bytes) sum = Math.imul(sum ^ byte, 0x01000193) >>> 0
  return { size: bytes.length, sum }
}

const same = (a, b) => JSON.stringify(a) === JSON.stringify(b)

const counter = () => {
  let numbers = 0
  return () => ++numbers
}

export default function unstored(main, number = counter()) {
  const entries = new Map()
  // Where each input was when it was last asked for
  const places = new WeakMap()
  // The last push the server said is stored
  let last = 0
  // From a lost connection until everything held is sent again
  let away = false
  // Who waits for an answer: LiveView can have drawn an input anew since it was typed in
  const asked = new Set()

  // What every input of the row that `input` takes out had shown: a colleague can have
  // typed in one since. A hidden one that isn't held has what the server drew, and one
  // before a checkbox says nothing of its own.
  const rowOf = input => {
    const row = input.closest(input.form === main() ? ROWS : BLOCK_ROWS)
    const inputs = new Map()
    for (const el of input.form.elements) {
      if (!el.name || !row.contains(el) || LIST_CHANGE.test(el.name)) continue
      if (inputs.has(el.name) && el.type !== 'checkbox') continue
      const at = placeOf(el)
      if (!at || at.list) continue
      const held = entries.get(at.key)
      const shown = drawn(el) ?? (el.type === 'hidden' ? valueOf(el) : undefined)
      const was = held ? showed(el, held) : print(shown)
      inputs.set(el.name, { name: at.name, rows: at.rows, was, ...sentOf(sentSince(held, was)) })
    }
    return [...inputs.values()]
  }

  // What the page has sent of an input and has had no answer about, with the stamp of
  // each. The server knows which of it was taken: that is no colleague's.
  const sentOf = held => held?.pushed.length ? { pushed: [...held.pushed] } : {}

  // What was sent before the server drew something else is no longer what it showed
  const sentSince = (held, was) => held && same(held.was, was) ? held : null

  // The server can draw it back, before it says that it's stored
  const goes = (entry, push) => {
    const { pushed, stamp, value } = entry
    entry.sent = push
    if (pushed.length && pushed.at(-1)[0] === stamp) return
    pushed.push([stamp, print(value)])
    if (pushed.length > PUSHED) pushed.shift()
  }

  const placeOf = input => {
    const found = input.name ? place(input, main()) : null
    if (!found) return null
    const known = places.get(input)
    const stays = known?.items && found.items && sameRows(known.items, found.items)
    const at = { name: input.name, ...found, key: stays ? known.key : JSON.stringify(found.key) }
    places.set(input, at)
    return at
  }

  // What is typed at a place is held by it, and a block that has moved can have other names.
  // `gone`: its own element has to be. Two variables can have the same names too.
  const keyAt = (at, gone) => entries.has(at.key) ? at.key : [...entries].find(([, { input, form, list, name, rows }]) =>
    !list && !(gone && input?.isConnected !== false) && samePlace({ form, name, items: rows }, at))?.[0]

  const heldOf = input => {
    const at = entries.size && input.form ? placeOf(input) : null
    return at && entries.get(keyAt(at))
  }

  const waits = () => {
    for (const { unheard } of entries.values()) if (unheard) return true
    return false
  }

  const drop = condition => {
    for (const [key, entry] of entries) if (condition(entry, key)) entries.delete(key)
  }

  // What an input showed before the typing in it that is held: from the first of it,
  // unless it has shown something else since, which isn't theirs. What it was drawn with
  // and its editor hasn't seen (`drew`) says nothing of that.
  const showed = (input, held) => {
    const now = print(drawn(input))
    return held && (knows(held, now) || now === undefined || same(now, print(held.drew))) ? held.was : now
  }

  // It is that, or what has been sent of it since
  const knows = (held, value) => [held.was, ...held.pushed.map(([, value]) => value)].some(its => same(its, value))

  // What is there where the page still shows what it sent. In a page that is back LiveView
  // has drawn that: last over what it holds (`drew`), or in an input that was new then.
  const showInstead = (key, { input, value, unheard, drew }, show, shows) => {
    if (!input?.form || placeOf(input)?.key !== key || !same(valueOf(input), value)) return
    const there = unheard ? drew ?? shows ?? drawn(input) : shows
    if (there != null) show(input, there, !!unheard)
  }

  // The answer has come about the input that was sent as `stamp`
  const heard = (entry, stamp) => { if (entry.unheard?.stamp === stamp) entry.unheard = false }

  // `held` in a push of its own
  const carry = held => {
    const push = number()
    const inputs = held.map(([key, entry]) => {
      const { input, sent, refused, inForm, saving, pushed, unheard, drew, ...typed } = entry
      const its = { key, ...typed, ...sentOf(entry) }
      if (unheard) entry.unheard = { stamp: entry.stamp, push }
      goes(entry, push)
      return its
    })
    return { number: push, inputs }
  }

  return {
    get waiting() { return entries.size > 0 },

    // The server could not keep some of it
    get refused() { return [...entries.values()].some(({ refused }) => refused) },
    // What is held though the push that had it is stored is a secret, or markup that is refused
    get refuses() { return [...entries.values()].some(({ refused, sent }) => refused || (sent !== null && sent <= last)) },

    // `stamp`: which input of this page it is (`stream:sequence`), so that one
    // that did arrive is not taken twice. `draft`: what the form names its draft,
    // which says what the page shows. Until a form has the input it is of what it
    // was typed in first, whatever is drawn around it since.
    typed(input, stamp, draft) {
      const at = placeOf(input)
      if (!at) return
      const { form, field, rows, key, name, list, change } = at
      // A row is taken out by a button or a checkbox of its own
      const takesOut = input.type !== 'checkbox' || input.checked
      const value = change !== 'drop' ? valueOf(input) : takesOut ? [input.value] : []
      const before = keyAt(at, true)
      const was = entries.get(before)
      // Put in the element that has come in the place of its own (`pendingInputs.js`)
      if (was && was.input !== input) was.drew = same(value, was.value) ? drawn(input) : undefined
      const rowsOfList = change && (form === 'main' ? told(at, was, takesOut) : { drawn: at.drawn })
      if (was && !was.inForm) draft = was.draft
      const over = list ? undefined : showed(input, was)
      entries.delete(before)
      const rest = {
        ...(draft !== undefined && { draft }),
        ...(list ? { list, ...rowsOfList } : over !== undefined && { was: over }),
        ...(change === 'drop' && takesOut && { holds: was?.holds ?? rowOf(input) }),
      }
      const pushed = (list ? was : sentSince(was, over))?.pushed ?? []
      // Until the answer about what was sent before this, if it hasn't come
      const unheard = away || was?.unheard || false
      entries.set(key, { input, form, field, rows, name, value, stamp, ...rest, sent: null, pushed, unheard, drew: was?.drew })
    },

    // The page made the value of `name`, a slug beside it, from `input`
    follows(input, name, value) {
      const entry = entries.get(placeOf(input)?.key)
      if (entry) entry.follows = { ...entry.follows, [name]: value }
    },

    // The number of a push that is going out
    number,

    // What a push of `input` says of it, before it goes (`sent`): all but what it has,
    // which the push has itself. The server sees from it what its editor had before them.
    says(input) {
      const held = heldOf(input)
      if (!held || held.list || held.was === undefined) return null
      const { form, field, rows, name } = placeOf(input)
      const { stamp, follows } = held
      const pushed = held.pushed.slice(-1).map(([stamp, value]) => [stamp, print(value, SHORTER)])
      return { key: keyAt(placeOf(input)), form, field, rows, name, stamp, follows, was: print(held.was, SHORTER), pushed }
    },

    // Whether `value` is from before what is held of `input`, or what the server has of that
    had(input, value) {
      const held = heldOf(input)
      return !!held && knows(held, print(value))
    },

    // Whether the server has all that was typed in `input`, one of the entry's or a block's
    settled: input => !!placeOf(input) && !heldOf(input),

    // `push` carries `input`, or everything typed in `form`
    sent(push, { input, form }) {
      const uid = form === main() ? 'main' : form && blockOf(form)
      const inPush = input ? [entries.get(placeOf(input)?.key)] : [...entries.values()].filter(entry => entry.form === uid)
      for (const entry of inPush) if (entry) goes(entry, push)
    },

    // What was typed in `input` was taken out again before any push had it
    takenBack(input) {
      const at = placeOf(input)
      if (entries.get(at?.key)?.sent === null) entries.delete(at.key)
    },

    // What was sent up to `push` is stored, but for the inputs in `keep`,
    // whose value the server stores nowhere: a secret, or markup it refuses.
    // Without a number the entry has been saved, and none is kept. The form has those
    // it keeps, so they aren't refused any more.
    stored(push, keep = []) {
      last = push ?? last
      const kept = entry => entry.form === 'main' && keep.some(({ name, rows }) =>
        name === entry.name.replace(/\[\d+\]/g, '[]') && String(rows) === String(entry.rows ?? []))
      const had = entry => entry.sent !== null && entry.sent <= last
      drop((entry, key) => {
        if (!had(entry) || kept(entry)) return false
        const { input, list, value } = entry
        // Unless a colleague's has been drawn there since
        if (input?.form && !list && placeOf(input)?.key === key && same(valueOf(input), value)) agree(input, value)
        return true
      })
      for (const entry of entries.values()) {
        if (had(entry)) Object.assign(entry, { refused: false, inForm: true })
        // Also from a server that gives no answers
        if (entry.unheard?.push <= last) entry.unheard = false
      }
    },

    // Everything typed, for a page that is back: the numbers so far were a
    // process's that is gone
    again() {
      last = 0
      away = false
      return carry([...entries])
    },

    // What `push` carried of `input`, by itself and as typing. Null when a later one has
    // it, or it is stored.
    sentBack(input, push) {
      const held = [...entries].filter(([, entry]) => entry.input === input && entry.sent === push)
      return held.length ? { ...carry(held), part: true } : null
    },

    // What no push will carry any more: its input was taken out of the page, or
    // is another row's, before its own went, or was another tab's. Or `everything` that no push has
    // carried, from a page whose changes aren't taken. Null when there is none.
    left(everything = false) {
      const gone = ([key, { input, sent, refused }]) =>
        sent === null && !refused && (everything || !input || input.isConnected === false || placeOf(input)?.key !== key)
      const held = [...entries].filter(gone)
      return held.length ? { ...carry(held), part: true } : null
    },

    // What the server could not keep, once more
    refusedAgain() {
      return { ...carry([...entries].filter(([, { refused }]) => refused)), part: true }
    },

    // Without a connection nothing is on its way, and a server that is back has heard
    // of none of it
    lost() {
      away = true
      for (const entry of entries.values()) Object.assign(entry, { sent: null, unheard: true, drew: undefined })
    },

    // The server has taken what the page sent when it was back, and says of each, by its stamp,
    // whether it has gone in. Where it hasn't, `show(input, value)` shows what LiveView has
    // drawn there. What is typed by then stays, and goes as it does in any page. Of what
    // goes to a draft nothing is said here (`release`).
    answered(answers, show = () => {}) {
      for (const [key, stamp, wentIn] of answers) {
        const entry = entries.get(key)
        if (entry?.unheard?.stamp !== stamp) continue
        if (!wentIn && entry.stamp === stamp) {
          showInstead(key, entry, show)
          entry.drew = undefined
        }
        heard(entry, stamp)
      }
    },

    // The server hasn't answered about what is held of `input` since the connection was
    // lost. With `to`, LiveView is about to draw that in it, made without what was typed:
    // not when it is another row's, or the input has something else by now.
    // Asked of every input in every patch, so it costs nothing in a page that waits for none.
    unheard(input, to) {
      if (!waits()) return false
      const held = heldOf(input)
      if (!held?.unheard || held.list) return false
      if (!to) {
        asked.add(input)
        return true
      }
      if (!same(valueOf(input), held.value)) return false
      // A component that LiveView draws by itself is in no form there
      const form = to.form ?? input.form
      const next = place(to, form.id === main()?.id ? form : main(), form)
      if (!next || !samePlace({ ...next, name: to.name, key: JSON.stringify(next.key) }, placeOf(input))) return false
      // What has the mark is a copy with what was typed (`pendingInputs.js`), and one radio of
      // a group has it before the next
      const group = input.type === held.input?.type ? named(to).filter(({ type }) => type === to.type) : []
      if (group.length && !group.some(({ dataset }) => 'ownText' in dataset)) held.drew = valueOf(to)
      return true
    },

    // What is held of the texts in block `uid`, for an element that comes in the place of its
    // own. What has gone to the server doesn't go on over what that has there since.
    heldIn: uid => [...entries]
      .filter(([, { input, form, value, list, entry }]) => input && form === uid && typeof value === 'string' && !list && !entry)
      .map(([key, entry]) => ({
        place: { form: uid, key, name: entry.name, items: entry.rows }, value: entry.value,
        goesOn: shown => entry.sent === null || entry.unheard || knows(entry, print(shown)),
      })),

    // Whether something was typed in `input` itself that isn't stored. What is drawn there can
    // be from before it, so a widget goes on showing it until then (`brando:heard`).
    keeps(input) {
      const held = [...entries.values()].find(entry => entry.input === input)
      if (held && input.form && !same(valueOf(input), held.value)) held.drew = valueOf(input)
      return !!held
    },
    get inputs() { return [...entries.values()].flatMap(({ input }) => input ?? []) },

    // The form, the rows and the name an input is by, for `samePlace`
    where: input => input.form ? placeOf(input) : null,

    get unheardInputs() {
      for (const { input, unheard } of entries.values()) if (input && unheard) asked.add(input)
      for (const input of asked) if (!this.unheard(input)) asked.delete(input)
      return [...asked]
    },

    // These could go nowhere, this page's or what another tab handed over. The
    // server stores none of it: it is sent again after a while, and when the page
    // is back.
    hold(inputs) {
      for (const sent of inputs) {
        const held = entries.get(sent.key)
        if (!held || held.stamp === sent.stamp) {
          entries.set(sent.key, { pushed: [], ...sent, ...held, sent: null, refused: true })
        } else heard(held, sent.stamp)
      }
    },

    // The server has these in another place, where the editor is offered them.
    // `stamps` says what each was then: what is typed in it since stays. `shows`, what
    // a colleague has there instead, for `show(input, value, back)` to put in it: LiveView
    // leaves the one with the focus as it is. `back`: a page that is back has sent it.
    release(keys, stamps = [], shows = [], show = () => {}) {
      const kept = new Map(keys.map((key, i) => [key, { stamp: stamps[i], shows: shows[i] }]))
      drop((entry, key) => {
        const its = kept.get(key)
        if (!its) return false
        if ((its.stamp ?? entry.stamp) !== entry.stamp) {
          heard(entry, its.stamp)
          return false
        }
        showInstead(key, entry, show, its.shows)
        return true
      })
    },

    // The form shows another entry from here on. What is held is of `entry`, and
    // goes to the server with it, whichever push it was in.
    leave(entry) {
      for (const [key, held] of [...entries]) {
        if (held.entry) continue
        entries.delete(key)
        entries.set(`${entry} ${key}`, { ...held, entry, sent: null })
      }
    },

    // A save takes all that is held then, whatever push it was in. What is typed after it is
    // held anew, and left when that save has gone through.
    saves() { for (const entry of entries.values()) entry.saving = true },
    saved() { drop(entry => entry.saving) },

    clear() { entries.clear() },
  }
}

// A form that LiveView draws from the start after a reconnect has a new hook,
// which goes on with what the one before it held. The server has a page's
// highest number, whichever form it had: they go on too.
const pages = new Map()
const nextNumber = counter()

export function unstoredOn(page, main) {
  const held = pages.get(page)
  if (held) {
    held.main = main
    return held.buffer
  }
  const entry = { main }
  entry.buffer = unstored(() => entry.main(), nextNumber)
  pages.set(page, entry)
  return entry.buffer
}

// An address names one document: the entry, or with `copy` a working copy of one of
// its revisions. A page is that and its form: `document#form`.
export const documentAt = href => {
  const { pathname, searchParams } = new URL(href, window.location.href)
  return [pathname, searchParams.get('copy')].filter(Boolean).join('?')
}

const some = asks => [...pages].some(([page, { buffer }]) => asks(buffer, page))
// Whether any form on the page does
export const holdsAny = () => some(buffer => buffer.waiting)
// Whether that is left behind on the way to `to`. It goes along where the server leads it
// (`leadsTo`), and in the same document when the page `stays`.
export const leavesBehind = (to, stays) => {
  const next = to && documentAt(to)
  return some((buffer, page) => buffer.waiting && !(next && (buffer.leadsTo === next || (stays && page.startsWith(`${next}#`)))))
}
// Whether some of it can't be stored, so that nobody need wait for it
export const refuses = () => some(buffer => buffer.refuses)
export const letGo = () => pages.forEach(({ buffer }) => buffer.clear())
export const heldIn = uid => [...pages.values()].flatMap(({ buffer }) => buffer.heldIn(uid))
export const unheard = (input, to) => some(buffer => buffer.unheard(input, to))
export const keeps = input => some(buffer => buffer.keeps(input))
export const where = input => {
  for (const { buffer } of pages.values()) {
    const at = buffer.where(input)
    if (at) return at
  }
  return null
}

// The same form is at another address from here on
export function moved(from, to) {
  if (from === to || !pages.has(from)) return
  pages.set(to, pages.get(from))
  pages.delete(from)
}

export function forget(page) { pages.delete(page) }
