import Sortable from 'sortablejs'

// Whether `target` is in another list that is inside `list`. A row there can have a
// handle like those of the list around it. Sortable takes no row while it moves into
// its place (`animation`), or that is filtered, and then leaves the press to the lists
// around it, which would drag the block the row is in.
export function inInnerList(list, target) {
  for (let el = target; el && el !== list; el = el.parentElement) if (Sortable.get(el)) return true
  return false
}
