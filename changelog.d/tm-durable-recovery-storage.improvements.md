- Recovery copies with unsaved work no longer expire: they stay until they are saved or discarded, or deleted for good with their entry, account, environment or site.
  Run `mix brando.gen.migrations` for `brando_260`, then `mix brando.migrate` before the new release starts.
  In a release, run `bin/my_app eval "MyApp.ReleaseTasks.migrate()"` from the new release.

- `mix brando.migrate_to_tenant` gives the editors' recovery copies to the new site.
