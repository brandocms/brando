- Site administrators can turn visitor password protection on or off in Configuration → Utilities for all environments of a dynamic site.
  Run `mix brando.gen.migrations` for `brando_259`, then `mix brando.migrate` before the new release starts.
  In a release, run `bin/my_app eval "MyApp.ReleaseTasks.migrate()"` from the new release.
  Configure `:lockdown_password` and update existing visitor controllers to call `Brando.Plug.Lockdown.authorize_session/1` after checking the password. Keep `lockdown: true` until the intended sites have been locked in the admin.
