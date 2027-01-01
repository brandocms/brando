- An entry with many blocks is ready to edit as soon as one with few: it opens complete with its first 12 blocks, and the others come below them while you read, scroll or type.
  A LiveView test that opens such an entry with `live/2` and looks at a later block calls `Brando.Test.draw_blocks(view)` first; `open_form/3` does so itself.

- After a lost connection the page of a long entry is as it was, with the cursor where you left it.
