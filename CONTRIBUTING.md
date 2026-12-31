# Contributing to Brando

This is for changes to Brando itself. Testing an application built on Brando
is in [guides/testing.md](guides/testing.md).

## Set up

In a fresh clone or worktree, run `scripts/worktree-setup`. It installs the
dependencies, creates a private test database, and prints the environment to
use (`BRANDO_TEST_DATABASE_URL`, and whether to prefix commands with
`mise exec --`).

## Before you push

1. **Unit tests.** `scripts/test-partitions` runs the suite in partitions
   at once, each in its own BEAM and database; `mix test` runs it in one.
   Both leave out the two gated suites below and the tests tagged
   `every_combination` ("Writing tests"), and say what they left out. To
   run a file or directory, name it: `mix test test/brando/pages_test.exs`.

   The script runs one partition per core it may use (`nproc`, which
   `taskset` limits), at most eight, and no more than PostgreSQL's free
   connections hold: a partition opens its repo's pool twice over, and four
   connections besides (24 with the default pool of 10), nor more than the
   test files it runs. It says on stderr which number it chose and why. A number chooses another:
   `scripts/test-partitions 2`.

   Partitions share one PostgreSQL server, and its lock table. A test that
   drops tenant schemas takes some 2,600 locks per schema, and a sandbox
   transaction holds its locks until the test ends, so two partitions doing
   that at once can fail with `out of shared memory` and the hint to
   increase `max_locks_per_transaction`. CI runs with 256 (the default is
   64). On your own server, set `max_locks_per_transaction = 256` in
   `postgresql.conf` (or `ALTER SYSTEM SET max_locks_per_transaction = 256`)
   and restart it, or run fewer partitions.
2. **The gated suites, when your change needs them.** The installer and
   generator tests (`test/mix`) and the upgrade-replay tests
   (`test/brando/migrations`) take about two fifths of the suite's time and
   test code most changes do not touch. Run them when you change:

   - `lib/mix/**` (installers, generators, upgrade tasks, `brando.doctor`),
     `priv/templates/**` (what generators write, the upgrade migration
     templates) or `priv/repo/**` (the test schema and seeds),
   - the Blueprint DSL (`lib/brando/blueprint.ex`, `lib/brando/blueprint/**`),
     the Doctor checks (`lib/brando/doctor/**`), or the migration helpers the
     upgrade templates call (`lib/brando/migration/**` and the others the
     script lists),
   - the upgrade database and snapshot code (`lib/brando/upgrade/**`),
   - the suites themselves, `test/test_helper.exs`, `test/fixtures/**`,
     `test/support/gated_suites.ex`, or a file in `test/support` that defines
     a module they use,
   - the files they read from the repository: `usage-rules.md` and
     `usage-rules/**` (copied into applications), the E2E admin's
     `europa.json5` and `css/app.css`, and `.mise.toml`,
   - `mix.exs`, `mix.lock`, `config/**`, or remove a guide.

   The list is what they are written to test. They also run much of the
   content and site code through the upgrades; a change there is covered by
   its own tests, and by these suites on `main` after the merge. Run them
   anyway when you change how a replayed migration's code behaves.

   `.github/scripts/gated-suites-needed.sh` is the full list, with the
   reason for each entry; CI decides with it. Run them with
   `scripts/test-partitions --gated`, or by naming their paths:
   `mix test test/mix/brando/igniter/agent_files_test.exs`. A file or directory
   inside either suite runs without extra flags. Only a path inside a suite
   names it: a parent directory does not, so `mix test test/brando` still
   leaves out `test/brando/migrations`.

   `mix test --failed` and `mix test --stale` leave nothing out: they rerun
   the failed or stale tests of the gated suites as well.

   Everything at once: `scripts/test-partitions --all`, or
   `mix test --include gated --include every_combination`.
3. **`mix check`.** CI's fast gates: formatting, compile warnings, strict
   Credo on the whole tree, the Gettext catalogues, compile cycles, a reason
   on every synchronous test module, the changelog fragments, the
   repository's shell tooling tests and `mix docs`. It does not run the
   unit or E2E suites. The pre-push hook runs `mix check --fast`, which
   skips `mix docs`.
4. **E2E, when you change the admin's behaviour.** A change to JavaScript,
   CSS, a HEEx template, a hook or a LiveView: run the Playwright specs that
   cover it (`AGENTS.md` has the commands). CI runs the whole E2E suite on
   every pull request that can affect it.

## Writing tests

A test module is `async: true` unless it shares something with the tests
running beside it: application environment other than the per-test keys of
`put_test_env/2` (`Brando.Test.ScopedEnv.keys/0`), a cache or
PubSub topic of the whole node, a tenant schema, rows it commits, a table it
locks (DDL in the sandbox does), the node's log or atom table, or
`Mix.shell/1`. The case templates (`Brando.ConnCase`, `Brando.LiveCase`) are
synchronous unless given `async: true`, and synchronous modules run one at a
time after the async ones, so a module that stays synchronous says what it
shares in a comment directly above its `use` line
(`# Not async: sets Mix.shell/1`); `mix check` and CI reject one that does
not (`.github/scripts/check_sync_test_reasons.exs`).

A test that runs with several settings (shared text on or off, a block at the
root or in another, who is first) need not run with every combination of them
each time. Where the combinations differ in what they start from and not in the
code they run, `combinations/1` of `Brando.Test.Combinations` deals the values
out so that a run has each of them once, and gives the others the tag
`every_combination: true`:

```elixir
for {[level, first], more?} <- combinations([[:root, :child], [:editor, :colleague]]) do
  @tag level: level, first: first, every_combination: more?
  test "a copy of a #{level} holds what the #{first} typed first", c do
```

`mix test --include every_combination` runs those too, with the files you
name, and `mix test <file>:<line>` runs every combination of the test on that
line. Do so when you write or change one. All of them run once a week
(`.github/workflows/every-combination.yml`).

An entry's rows and pictures and those in its blocks are kept by different code
(`Form.Rows` and `BlockField.Ops`), and most of what goes wrong in one can go
wrong in the other. `test/brando_admin/live/entry_places_test.exs` has two editors
do the same in every place an entry has (`Brando.Test.EntryPlaces`): test a fault
in what several editors do there, where its other places are tested too.

A form's page in the tests is without the views nested in every page of the
admin (`Brando.LiveCase`), which take most of a test's time. A test about one
of them, or one that finds a view by them, has the tag `admin_views: true`.

## What CI runs

Every pull request runs the unit suite in shards, the gated suites when the
script above says the change needs them, the compile on the oldest supported
Elixir, the gates `mix check` runs, and the E2E suite when the change can
affect it. Every push to `main` runs the gated suites whatever changed. The
release pull request changes `mix.exs`, so it runs them too. The tests tagged
`every_combination` run on Mondays, on `main`, and on a pull request that
changes their workflow; the run's summary names those that failed.

Changelog fragments, translations and the admin UI's rules are in
[changelog.d/README.md](changelog.d/README.md), [TRANSLATIONS.md](TRANSLATIONS.md)
and [CODING_STANDARDS.md](CODING_STANDARDS.md).
