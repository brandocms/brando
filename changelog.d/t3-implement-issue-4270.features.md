- Liquid modules can declare reusable translations and interpolate named values in the entry's language.
  Run `mix brando.gen.migrations` for `brando_258`, then `mix brando.migrate` before the new release starts.
  In a release, run `bin/my_app eval "MyApp.ReleaseTasks.migrate()"` from the new release.
