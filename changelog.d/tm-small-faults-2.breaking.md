- A form no longer opens when it draws rows that have no `id`: those of a `has_many`, `has_one` or `many_to_many` whose schema has `primary_key false`, as a subform or a `:multi_select`.
  The Blueprint reports it as it compiles, and `mix brando.doctor` lists it under Rows without an id in forms.
  Take `primary_key false` out of the rows' Blueprint, and `primary_key: true` off its relations.
  Add the column in a migration, `add :id, :bigserial, primary_key: true`, after dropping the primary key the table has. "Rows without an `id`" in `guides/migrating_from_053.md` has one that keeps the pairs unique.
  Run it with `mix brando.migrate` (`--tenants` for a table in named environments), then `mix brando.gen.blueprint_migration MyApp.Domain.Schema --rebaseline`.
