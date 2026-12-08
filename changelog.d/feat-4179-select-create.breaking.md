- The `changeset_fun:` option of `:select` and `:multi_select` is gone, and with it the select's old inline "Create entry" form, which crashed on the first keystroke. `form: {Module, :form_name}` alone gives either input its Create button.
  Remove `changeset_fun:` from these inputs.
