#!/usr/bin/env bash
# Reads a change's paths, one per line, and prints "true" when the installer
# and generator tests (test/mix) and the upgrade-replay tests
# (test/brando/migrations) should run for it, "false" when no path is one
# they test or load. The unit suite leaves them out otherwise
# (test/support/gated_suites.ex); a push to main runs them whatever changed.
# Prints "true" for no paths at all, since a failed lookup must not skip them.
#
#   git diff --name-only --no-renames BASE HEAD | bash .github/scripts/gated-suites-needed.sh
#
# Run from anywhere: a removed guide is told by its absence from the checkout
# this script is in.
set -uo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)" || { echo true; exit 0; }

# Whether the suites can notice a change to PATH. Each entry says why. A path
# that is not listed cannot fail them: they still run on main after a merge.
# When in doubt, list it: a needless run costs minutes, a wrong skip lets a
# break merge.
gated_path() {
  case "$1" in
    # The suites themselves, their case templates, fixtures and helper
    # (test/support/igniter*, migration_templates.ex, upgrade_from_villain_case.ex),
    # and the fixtures they read (test/fixtures/upgrade, backend_*, ...).
    test/mix/* | test/brando/migrations/* | test/support/* | test/test_helper.exs | test/fixtures/*) return 0 ;;
    # The Mix tasks under test: installers, generators, upgrades, brando.migrate
    # and the Igniter helpers they share.
    lib/mix/*) return 0 ;;
    # What the generators write and the installer copies, and the upgrade
    # migration templates the upgrade tests replay.
    priv/templates/*) return 0 ;;
    # The test schema's migrations, which the upgrade tests compare a replayed
    # template's tables with, and the seeds; the tenant migrations.
    priv/repo/*) return 0 ;;
    # Generators read and write Blueprints; templates call Brando.Blueprint.
    lib/brando/blueprint.ex | lib/brando/blueprint/*) return 0 ;;
    # Helpers of the migration templates and the legacy content conversion
    # the upgrade tests run: Brando.Migration.*, Brando.Environments.ArchiveUpgrade,
    # Brando.Forms.Migration, Brando.MarkdownSources.Migration, Brando.SoftDelete.Migration.
    lib/brando/migration/* | lib/brando/migration.ex | lib/brando/environments/archive_upgrade.ex | \
      lib/brando/forms/migration.ex | lib/brando/markdown_sources/migration.ex | lib/brando/soft_delete/migration.ex) return 0 ;;
    # A guide a generated skill names: the installer tests check that every
    # guide named ships, so only a removed guide matters.
    guides/*.md) [ ! -e "$root/$1" ] && return 0 || return 1 ;;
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
