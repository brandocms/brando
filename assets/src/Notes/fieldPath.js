// What a note calls the field it is on: the name of its input, in parts.
//
//   page[meta][description]   meta.description
//   page[items][3][title]     items.id-12.title
//
// The 3 is the row's number, which is this page's own
// (`SubformHelpers.row_forms/1`). The note has the row's key in its place
// (`data-row-key`), which every editor has: `id-…`, or `new-…` until the row is
// stored, when the note is given the other (`Brando.Notes.rows_stored/3`). A
// row without a key goes by its place, `items.0.title`, as in the notes from
// before Brando 0.55.

const INDEX = /^\d+$/
const parts = name => name.match(/[^[\]]+/g) || []

// The rows of the entry's list `field`, in the order they are on the page: the
// index in the names of a row's inputs, and what the row is called
function rowsOf(form, root, field) {
  const rows = []
  for (const input of form.querySelectorAll('input[name$="[_persistent_id]"]')) {
    const [owner, list, index, ...rest] = parts(input.name)
    if (owner !== root || list !== field || !INDEX.test(index) || rest.length !== 1) continue
    const { rowKey, rowName } = input.closest('[data-row-key]')?.dataset || {}
    rows.push({ index, key: rowKey, names: [rowKey, rowName] })
  }
  return rows
}

// The path of the input `name`
export function fieldPath(form, name) {
  const [root, field, index, ...rest] = parts(name)
  if (!INDEX.test(index)) return parts(name).slice(1).join('.') || null
  const rows = rowsOf(form, root, field)
  const place = rows.findIndex(row => row.index === index)
  return [field, rows[place]?.key ?? (place < 0 ? index : place), ...rest].join('.')
}

// The name of the input `path` is for now. Null when its row isn't there.
export function fieldName(form, root, path) {
  const [field, row, ...rest] = path.split('.')
  const placed = INDEX.test(row)
  const rows = placed || /^(id|new)-/.test(row) ? rowsOf(form, root, field) : []
  const { index } = (placed ? rows[row] : rows.find(({ names }) => names.includes(row))) || {}
  if (rows.length && index === undefined) return null
  return root + [field, index ?? row, ...rest].filter(part => part !== undefined).map(part => `[${part}]`).join('')
}
