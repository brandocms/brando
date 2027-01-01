- A transfer bundle of whole entries no longer has the values of attributes with `redact: true`, in the rows of subforms too. An import keeps what the entry has in them, and doesn't write one that an older bundle has.
  Fill them in by hand in an entry that an import creates. One that needs such a value is refused: create it in the admin, then import into it.
