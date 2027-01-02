// A row dropped in another place is a change of its list's order. The form
// takes from an event what it names, so it goes out on the row's sort input
// (`data-sort-input`), which has the name of the list's sort param. A list
// inside the row (`data-sortable-id`) has sort inputs of its own.
const sortInputs = (within, list) =>
  Array.from(within.querySelectorAll('[data-sort-input]')).filter(input => input.closest('[data-sortable-id]') === list)

export function sorted(row, list) {
  const [input] = sortInputs(row, list)
  if (input) rememberMoved(input, list)
  input?.dispatchEvent(new Event('input', { bubbles: true }))
  return !!input
}

// Which rows have been dragged since the list was drawn, next to its order then: a row
// that is dragged back before the first answer is in that order again, and was moved.
function rememberMoved(input, list) {
  const remembered = list.querySelector(':scope > [data-drawn-order]')
  const row = input.closest('[data-row-key]')?.dataset.rowKey
  if (!remembered || !row) return
  const { order, moved } = JSON.parse(remembered.value)
  remembered.value = JSON.stringify({ order, moved: [...moved.filter(key => key !== row), row] })
}

// The order the page drew the list in, by the rows' keys, for the form to tell
// the row that was moved here from those another editor moves meanwhile: the
// change can go out after a reconnect. Called as a drag starts. It is in the
// form until LiveView draws the list again, which takes out what it didn't draw,
// so another drag before that still starts from what was drawn.
export function rememberOrder(list) {
  // The copy that follows the pointer has no names (`detachFallback`)
  const inputs = sortInputs(list, list).filter(input => input.name)
  const keys = inputs.map(input => input.closest('[data-row-key]')?.dataset.rowKey)
  if (!keys.length || !keys.every(Boolean) || list.querySelector(':scope > [data-drawn-order]')) return

  const order = document.createElement('input')
  order.type = 'hidden'
  order.name = inputs[0].name.replace(/([^[\]]+)\]\[\]$/, '_drawn_$1]')
  order.value = JSON.stringify({ order: keys, moved: [] })
  order.setAttribute('data-drawn-order', '')
  list.append(order)
}
