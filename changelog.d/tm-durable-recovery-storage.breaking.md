- `:draft_retention_days` and `:resolved_draft_retention_days` do nothing: unsaved recovery copies do not expire, and saved or discarded ones are deleted after a week.
  Remove both settings from `config :brando`.
