- Typing in an entry field or block stays responsive on pages with many blocks.
  In LiveView tests that call `render_change/2` directly, call `render(view)` afterwards to read the updated entry fields. `Brando.Test.fill_form/4` already does this.
