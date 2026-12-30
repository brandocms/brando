- What is typed in the rows of a subform component of your own while the connection is down goes back into them only when the component says which row is which.
  In each component named in an `inputs_for`'s `component`, put `{SubformHelpers.row_attrs(row, @field)}` on the element around a row's inputs, the row's input for the sort param included, for `<.inputs_for :let={row} field={@field}>`, with `alias BrandoAdmin.Components.Form.Input.SubformHelpers`.
  Without it the text is offered as a recovery copy, and a row moved or removed while offline is back where it was.
