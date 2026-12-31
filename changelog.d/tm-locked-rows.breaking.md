- A content proposal by anyone but a superuser no longer translates the text of a locked input (`readonly:` or `disabled:`) in a subform's row, and the assistant is no longer sent it.
  A translation that was prepared with one before the upgrade is refused when it is applied: prepare it again. Undoing one that was applied takes a superuser.

- A transfer bundle imported by anyone but a superuser no longer writes the locked inputs in the rows of an entry's subforms. A row that is there already keeps its values, and a new one takes the inputs' defaults. The review names what a row that goes had in them.

- A row that a content proposal by anyone but a superuser adds to a subform has the defaults and the slugs of its locked inputs, as a new row in the form. Before, they were empty.
