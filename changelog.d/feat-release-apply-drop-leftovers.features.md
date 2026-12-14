- The Release changes dialog can drop values for removed refs and vars in up to 1,000 entries and 3,000 blocks, and Revert restores the dropped values and reports any it could not restore.
  Run `mix brando.gen.migrations` for `brando_253`, then `mix brando.migrate` and `mix brando.migrate --tenants` before the new release starts.
  In a release, run `bin/my_app eval "MyApp.ReleaseTasks.migrate()"` and `bin/my_app eval "MyApp.ReleaseTasks.migrate_tenants()"` from the new release.
