- A component of your own that draws `has_many` or `has_one` rows changes the input its event names, as in embedded rows, and no longer every input in the form.
  Dispatch an `input` event on each input a script writes. After moving a row, dispatch it on the row's input for the relation's `sort_param`.
