// A change names one input. Of the rows in an entry's lists the form takes
// that input alone (`Form.Rows.Changes`), and knows the others itself. So the
// rows the input isn't in stay out of the event: with them, each keystroke
// in a long list would send all of it.
//
// LiveView reads the form with FormData, and so do a save, a recovery copy
// and the recovery after a reconnect, which need every row. `ONE_INPUT` says
// that the next reading is for the input it is dispatched on. The form's
// `phx-change` does that right before the push (`Form.Rows.on_change/0`), and
// a rich text before its own.

export const ONE_INPUT = 'brando:one-input'

const ROW = '[data-row-key]'
const SORT = '[data-sort-input]'

// Whether what is posted of the rows around `input` tells the form which one
// it is about. A row without a key goes by its place among the others, and a
// control beside the rows can take one out by its place.
const tellsItsRow = input => {
  let rows = 0
  for (let row = input.closest(ROW); row; row = row.parentElement?.closest(ROW)) rows++
  if (rows === 0 && input.name.endsWith('[]')) return false
  return rows >= (input.name.match(/\[\d+\]/g)?.length ?? 0)
}

// What says which row this is: hidden inputs beside its fields
const identifies = (input, row) => input.type === 'hidden' && input.parentElement === row

// Takes the values of the rows that `input` isn't in out of `formData`
export function dropOtherRows(form, input, formData) {
  // This one asks the form to look at everything
  if (input.name.endsWith('[__force_change]')) return
  // A list's order is told by all of its rows
  const sorts = input.matches(SORT)
  if (!sorts && !tellsItsRow(input)) return

  const kept = new Set()
  const dropped = new Set()
  for (const other of form.elements) {
    if (!other.name) continue
    const row = other.closest(ROW)
    const elsewhere = row && !row.contains(input)
    const drop = sorts ? elsewhere && !identifies(other, row) : elsewhere || (row && other.matches(SORT))
    ;(drop ? dropped : kept).add(other.name)
  }
  for (const name of dropped) if (!kept.has(name)) formData.delete(name)
}

// Follows `form`. Returns what stops it.
export default function readForOneInput(form) {
  let input = null

  const next = ({ target }) => {
    if (target.form !== form || !target.name) return
    input = target
    // The reading comes at once, or not at all: the connection was lost
    queueMicrotask(() => { input = null })
  }

  const read = ({ target, formData }) => {
    if (target !== form || !input) return
    dropOtherRows(form, input, formData)
    input = null
  }

  form.addEventListener(ONE_INPUT, next)
  form.addEventListener('formdata', read)
  return () => {
    form.removeEventListener(ONE_INPUT, next)
    form.removeEventListener('formdata', read)
  }
}
