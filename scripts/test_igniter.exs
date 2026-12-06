# Tests that plan source changes and need neither the started application nor
# a PostgreSQL database, run without starting Brando:
# MIX_ENV=test mix run --no-start scripts/test_igniter.exs
# Test files that render, record telemetry or read the database need the
# started application: they stay out of this list and run in `mix test`.
ExUnit.start()
Mix.shell(Mix.Shell.Process)

needs_application = [
  "test/mix/brando/igniter/resource_render_multi_site_test.exs",
  "test/mix/brando/igniter/resource_render_test.exs",
  "test/mix/brando/igniter/site_frontend_render_test.exs",
  "test/mix/brando/igniter/site_render_test.exs",
  "test/mix/brando/igniter/telemetry_test.exs"
]

default_tests =
  (Path.wildcard("test/mix/brando/{igniter,install}/**/*_test.exs") -- needs_application) ++
    [
      "test/mix/tasks/brando/brando.install_test.exs",
      "test/mix/tasks/brando/brando.gen.blueprint_test.exs",
      "test/mix/tasks/brando/brando.gen_test.exs",
      "test/mix/tasks/brando/brando.gen.mail_test.exs",
      "test/mix/tasks/brando_migrate54_test.exs",
      "test/mix/tasks/brando_migrate55_test.exs",
      "test/mix/tasks/brando_migrate55_renames_test.exs",
      "test/mix/tasks/brando_setup_tenancy_test.exs",
      "test/brando/blueprints/migrations_test.exs",
      "test/brando/blueprints/migration_plan_test.exs"
    ]

tests = if System.argv() == [], do: default_tests, else: System.argv()
Enum.each(tests, &Code.require_file/1)
