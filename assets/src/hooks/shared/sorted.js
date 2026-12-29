// A row dropped in another place is a change of its list's order. The form
// takes from an event what it names, so it goes out on the row's sort input
// (`data-sort-input`), which has the name of the list's sort param. A list
// inside the row (`data-sortable-id`) has sort inputs of its own.
export function sorted(row, list) {
  const input = Array.from(row.querySelectorAll('[data-sort-input]')).find(input => input.closest('[data-sortable-id]') === list)
  input?.dispatchEvent(new Event('input', { bubbles: true }))
  return !!input
}
