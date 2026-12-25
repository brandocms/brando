- Site administrators can turn visitor password protection on or off in Configuration → Utilities for all environments of a dynamic site.
  Run `mix brando.gen.migrations` for `brando_259`, then `mix brando.migrate` before the new release starts.
  In a release, run `bin/my_app eval "MyApp.ReleaseTasks.migrate()"` from the new release.
  Configure `:lockdown_password` and keep `lockdown: true` until the intended sites have been locked in the admin.
