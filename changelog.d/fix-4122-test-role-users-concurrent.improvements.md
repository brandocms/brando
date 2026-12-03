- In groups mode, tests that make a role user with `insert_user/1`, `log_in_as/2` or `insert_entry/3` run concurrently once `test/test_helper.exs` commits the preset groups with `Brando.Test.seed_preset_groups()`.
  In an application with `authorization_mode: :groups`, add `Brando.Test.seed_preset_groups()` to `test/test_helper.exs`, after `ExUnit.start()`.
