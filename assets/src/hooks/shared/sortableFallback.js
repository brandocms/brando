import Sortable from 'sortablejs'

// With `forceFallback`, what follows the pointer is Sortable's copy of the
// dragged row (`Sortable.ghost`), added to the list and so to the form. A
// checked radio in the copy takes the check from the row's own radio of the
// same name, and Sortable gives it back only after `onEnd`, once the change
// sent from there has read the form without it. Any change sent during the
// drag would also post the copy's inputs as a row of their own.
//
// Called from `onStart`, just after the copy is added: without names, its
// inputs belong to no radio group and post nothing, and the row's radios get
// back the checks the copy took.
export function detachFallback(row) {
  const copy = Sortable.ghost
  if (!copy) return

  const rowRadios = row.querySelectorAll('input[type="radio"]')
  copy.querySelectorAll('input[type="radio"]').forEach((radio, i) => {
    if (radio.checked) {
      radio.removeAttribute('name')
      rowRadios[i].checked = true
    }
  })
  copy.querySelectorAll('[name]').forEach(input => input.removeAttribute('name'))
}
