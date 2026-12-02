- A datasource meta field of type `:datetime` gets the date and time picker in the block editor, which stores an ISO 8601 date and time in UTC; a value stored as a date alone shows as that day and stays as it is until the editor picks another.

- Editing one meta value of a selection datasource block no longer clears the block's other meta values when the entry is saved.

- A selection datasource block saves again after an entry is taken out of its selection and another of its fields is edited; the save failed on the meta values of the entry taken out.
