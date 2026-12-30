- Revisions, pending translations and what an applied proposal replaced can be stored as documents, without copies of the modules, images and entries they refer to: about half the size, with a checksum and a format version.
  Deploy this release to every node, job worker and importing installation first.
  Then set `config :brando, store_entry_documents: true` in a later deploy. "The stored format" in `guides/revisions.md` says what a rollback costs from then on.
