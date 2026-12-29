- Editors who add, move, remove or fill in rows of the same `has_many` or `has_one` at once all keep their changes, as in rows stored in the entry, and see each other's as they are made: in inline subforms, on a transformer's cards, in multi-selects over a join table and in related entries. The question which version of a list to keep is gone.

- Rows drawn by a transformer are cast by their own changeset, so its validations show in the form before the save.
