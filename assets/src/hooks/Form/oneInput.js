// A change names one input. Of the rows in an entry's lists the form takes
// that input alone (`Form.Rows.Changes`), and knows the others itself. So the
// rows the input isn't in stay out of the event: with them, each keystroke
// in a long list would send all of it.
//
// A save, a recovery copy and LiveView's recovery after a reconnect need every
// row. So a reading of the form has them all, but for two:
//
// * LiveView's push of a change. Right before it goes, `phx:push` tells which
//   input it is for and has what it carries. The form's `phx-change` is no
//   place to say this: LiveView recovers a form only when that is the same
//   after a reconnect as before, so a page from before an upgrade would lose
//   what was typed in it.
// * The next one after `ONE_INPUT`, for the input that is dispatched on: a rich
//   text's before its own push.

export const ONE_INPUT = 'brando:one-input'

const ROW = '[data-row-key]'
const SORT = '[data-sort-input]'
// What the page says of a list that was dragged in (`rememberOrder`)
const ORDER = '[data-drawn-order]'

// Whether what is posted of the rows around `input` tells the form which one
// it is about. A row without a key goes by its place among the others, and a
// control beside the rows can take one out by its place.
const tellsItsRow = input => {
  let rows = 0
  for (let row = input.closest(ROW); row; row = row.parentElement?.closest(ROW)) rows++
  if (rows === 0 && input.name.endsWith('[]')) return false
  return rows >= (input.name.match(/\[\d+\]/g)?.length ?? 0)
}

// What says which row this is (`Subform.row_inputs/1`), wherever in the row it is
const identifies = input => input.type === 'hidden' && /\[(id|_key|_persistent_id)\]$/.test(input.name)

// The names of the inputs in the rows that `input` isn't in
function otherRows(form, input) {
  // This one asks the form to look at everything
  if (input.name.endsWith('[__force_change]')) return new Set()
  // A list's order is told by all of its rows
  const sorts = input.matches(SORT)
  if (!sorts && !tellsItsRow(input)) return new Set()

  const kept = new Set()
  const dropped = new Set()
  for (const other of form.elements) {
    if (!other.name) continue
    const row = other.closest(ROW)
    const elsewhere = row && !row.contains(input)
    const drop = sorts
      ? elsewhere && !identifies(other)
      : elsewhere || (row && other.matches(SORT)) || other.matches(ORDER)
    ;(drop ? dropped : kept).add(other.name)
  }
  for (const name of kept) dropped.delete(name)
  return dropped
}

// LiveView says of an input nobody has been in that it is unused, under its
// name with this before the last part
const UNUSED = /_unused_(?=[^[\]]+\]?(\[\])?$)/

// `encoded`, the form as LiveView sends it, without the names in `dropped`
function without(dropped, encoded) {
  if (dropped.size === 0) return encoded
  const kept = new URLSearchParams()
  for (const [name, value] of new URLSearchParams(encoded)) {
    if (!dropped.has(name.replace(UNUSED, ''))) kept.append(name, value)
  }
  return kept.toString()
}

// Follows the inputs of `form` in `root`, some of which can be outside the form
// element. Returns what stops it.
export default function sendOneInput(root, form) {
  let input = null

  const push = ({ target, detail: { event, eventType, payload } }) => {
    if (eventType !== 'change' || event !== 'validate' || target.form !== form || !payload) return
    payload.value = without(otherRows(form, target), payload.value)
  }

  const next = ({ target }) => {
    if (target.form !== form || !target.name) return
    input = target
    // The reading comes at once, or not at all
    queueMicrotask(() => { input = null })
  }

  const read = ({ target, formData }) => {
    if (target !== form || !input) return
    for (const name of otherRows(form, input)) formData.delete(name)
    input = null
  }

  root.addEventListener('phx:push', push)
  root.addEventListener(ONE_INPUT, next)
  root.addEventListener('formdata', read)
  return () => {
    root.removeEventListener('phx:push', push)
    root.removeEventListener(ONE_INPUT, next)
    root.removeEventListener('formdata', read)
  }
}
