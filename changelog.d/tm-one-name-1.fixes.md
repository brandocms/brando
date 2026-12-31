- Two editors who pick entries in the same block's selection at the same moment both keep their picks. One of them used to be lost. The same goes for two who pick the same image for a gallery in a block: it is there twice.
  Run `mix brando.gen.migrations` for `brando_262`, then `mix brando.migrate` before the new release starts.
  In a release, run `bin/my_app eval "MyApp.ReleaseTasks.migrate()"` from the new release.
- Saving a revision's working copy no longer brings back a table row or variable the copy has replaced, when a colleague has added another beside it.
