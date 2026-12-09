#!/usr/bin/env bash
# Reads a change's paths, one per line, and prints "true" when the installer
# and generator tests (test/mix) and the upgrade-replay tests
# (test/brando/migrations) should run for it, "false" when no path is one
# they are written to test or load from test/. The unit suite leaves them out otherwise
# (test/support/gated_suites.ex); a push to main runs them whatever changed.
# Prints "true" for no paths at all, since a failed lookup must not skip them.
#
#   git diff --name-only --no-renames BASE HEAD | bash .github/scripts/gated-suites-needed.sh
#
# Reads the checkout it is in (any working directory): which modules a
# changed support file defines, where the suites name them, and whether a
# changed guide is still there.
set -uo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)" || { echo true; exit 0; }

# The suites and the support files only they use: where they name the
# shared support modules they load.
references=(
  test/mix test/brando/migrations test/support/igniter test/support/igniter.ex
  test/support/migration_templates.ex test/support/upgrade_from_villain_case.ex
  test/support/migrate55_project.ex test/support/mix_helper.exs
)

# Whether a module the file PATH defines is named in the suites or their own
# support files (Brando.ConnCase, Brando.Factory, Brando.SiteAssetsFixtures,
# the test Blueprints, ...). A name also matches the start of a longer one.
# This keeps up with the suites by itself: a test that starts to use a
# support module brings it in. A file gone from the checkout counts: a
# module removed or moved may be one they use.
named_in_suites() {
  local file="$root/$1" name
  [ -f "$file" ] || return 0
  for name in $(sed -nE 's/^[[:space:]]*defmodule ([A-Z][A-Za-z0-9_.]*) do.*/\1/p' "$file"); do
    (cd "$root" && grep -rqwF -e "$name" -- "${references[@]}") && return 0
  done
  return 1
}

# Whether the suites can notice a change to PATH. Each entry says why.
#
# The list is what the suites are written to test, not everything they run:
# the upgrade tests replay migrations through the content, translation and
# site code, and a rule for every library module they or the templates name
# would have run them for 63 to 74% of the pull requests merged in the 30
# days to 8 December 2026, against 44% for this list. That code has unit
# tests of its own, and a push to main runs these suites whatever changed.
# Beyond that, when in doubt, list a path: a needless run costs minutes, a
# wrong skip lets a break merge.
gated_path() {
  case "$1" in
    # The suites themselves, the test helper, and the fixtures they read
    # (test/fixtures/upgrade, backend_054, phx_new, gallery_loops, ...).
    test/mix/* | test/brando/migrations/* | test/test_helper.exs | test/fixtures/*) return 0 ;;
    # The helper that leaves them out of other runs: a break there can make
    # a gated run exclude the very tests it names.
    test/support/gated_suites.ex) return 0 ;;
    # The support modules they load: their case templates and helpers
    # (test/support/igniter*, migration_templates.ex, ...) and shared ones.
    test/support/*) named_in_suites "$1" ;;
    # The Mix tasks under test: installers, generators, upgrades, brando.migrate,
    # brando.doctor and the Igniter helpers they share.
    lib/mix/*) return 0 ;;
    # What the generators write and the installer copies, and the upgrade
    # migration templates the upgrade tests replay.
    priv/templates/*) return 0 ;;
    # The test schema's migrations, which the upgrade tests compare a replayed
    # template's tables with, the seeds and the tenant migrations.
    priv/repo/*) return 0 ;;
    # Generators read and write Blueprints through the whole DSL.
    lib/brando/blueprint.ex | lib/brando/blueprint/*) return 0 ;;
    # The helpers that exist for the upgrade templates: introspection, the
    # legacy content conversion and media repair, and each context's own.
    lib/brando/migration/* | lib/brando/environments/archive_upgrade.ex | lib/brando/forms/migration.ex | \
      lib/brando/markdown_sources/migration.ex | lib/brando/soft_delete/migration.ex) return 0 ;;
    # The upgrade database and snapshot code (Brando.Upgrade.Database,
    # Brando.Upgrade.Snapshot), tested only by brando_upgrade_database_test.exs
    # and brando_upgrade_snapshot_test.exs.
    lib/brando/upgrade/*) return 0 ;;
    # `mix brando.doctor`, which the installer tests run, runs every check.
    lib/brando/doctor.ex | lib/brando/doctor/*) return 0 ;;
    # A guide a generated skill names: the installer tests check that every
    # guide named ships, so only a removed guide matters.
    guides/*.md) [ ! -e "$root/$1" ] ;;
    # The usage rules and site skills brando.install copies into the
    # application (agent_files_test.exs checks their frontmatter and links).
    usage-rules.md | usage-rules/*) return 0 ;;
    # Repository files the installer tests compare with the templates: the
    # E2E admin's EuropaCSS config and stylesheet (assets_test.exs) and
    # Brando's toolchain pins (install_deploy_toolchain_test.exs).
    e2e/assets/backend/europa.json5 | e2e/assets/backend/css/app.css | .mise.toml) return 0 ;;
    # Dependencies (Igniter, Ecto) and the configuration of the test runs.
    mix.exs | mix.lock | config/* | .formatter.exs) return 0 ;;
    # How CI and scripts/test-partitions choose and run them, and this script.
    scripts/test-partitions | scripts/test_timings.exs | .github/workflows/ci.yml) return 0 ;;
    .github/scripts/gated-suites-needed.sh | test/scripts/gated_suites_needed_test.sh) return 0 ;;
    *) return 1 ;;
  esac
}

seen=false
while IFS= read -r path; do
  [ -n "$path" ] || continue
  seen=true
  if gated_path "$path"; then
    echo true
    exit 0
  fi
done

if [ "$seen" = true ]; then echo false; else echo true; fi
