#!/usr/bin/env bash
# Checks which changed paths make .github/scripts/gated-suites-needed.sh run
# the installer and upgrade-replay suites. Needs bash.
#
#   bash test/scripts/gated_suites_needed_test.sh
set -uo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
failures=0

# expect WANT NAME PATH... — the script's answer for those changed paths.
expect() {
  local want="$1" name="$2" got
  shift 2
  got="$(printf '%s\n' "$@" | bash "$root/.github/scripts/gated-suites-needed.sh")"
  if [ "$got" = "$want" ]; then
    echo "ok   $name"
  else
    failures=$((failures + 1))
    echo "FAIL $name: expected $want, got $got"
  fi
}

expect false "library modules they do not name" lib/brando/rate_limit.ex lib/brando_admin/live/calendar_live.ex
expect false "assets and the E2E app" assets/src/hooks/UploadTrigger/index.js e2e/playwright/tests/blocks/x.spec.js
expect false "other unit tests" test/brando_admin/live/video_picker_upload_test.exs test/brando/videos_test.exs
expect false "an edited guide, docs and changelog" guides/overview.md AGENTS.md changelog.d/x.fixes.md
expect false "other tooling" scripts/queue .github/scripts/e2e-needed.sh .github/workflows/igniter-smoke.yml
expect true "an installer test" lib/brando/rate_limit.ex test/mix/brando/igniter/install_test.exs
expect true "an upgrade-replay test" test/brando/migrations/brando_250_add_ssg_content_changes_test.exs
expect true "their own case template" test/support/igniter.ex
expect true "a shared support module they use" test/support/conn_case.ex
expect true "a removed support file" test/support/no_such_support.ex
expect false "support modules they do not use" test/support/live_case.ex test/support/presence_sandbox.ex
expect true "the test helper" test/test_helper.exs
expect true "the helper that leaves them out" test/support/gated_suites.ex
expect true "a fixture" test/fixtures/upgrade/brando_102_schema.sql
expect true "a Mix task" lib/mix/tasks/brando.install.ex
expect true "a generator template" priv/templates/brando.gen.blueprint/blueprint.ex
expect true "an upgrade migration template" priv/templates/brando.upgrade/migrations/brando_250_add_ssg_content_changes.exs
expect true "the test schema" priv/repo/migrations/20160219000000_test_migrations.exs
expect true "the Blueprint DSL" lib/brando/blueprint/forms.ex
expect true "… and its root module" lib/brando/blueprint.ex
expect true "a migration helper" lib/brando/migration/legacy_conversion.ex
expect true "a template's helper outside lib/brando/migration" lib/brando/environments/archive_upgrade.ex
expect true "the upgrade database and snapshot code" lib/brando/upgrade/database.ex
expect true "… and the snapshot diff" lib/brando/upgrade/snapshot/diff.ex
expect true "the usage rules" usage-rules.md
expect true "a site skill brando.install copies" usage-rules/skills/brando-blueprints/SKILL.md
expect true "the E2E admin's EuropaCSS config" e2e/assets/backend/europa.json5
expect true "the E2E admin's stylesheet" e2e/assets/backend/css/app.css
expect false "other E2E admin assets" e2e/assets/backend/package.json e2e/assets/frontend/css/app.css
expect true "Brando's toolchain pins" .mise.toml
expect true "a Doctor check" lib/brando/doctor/checks/versions.ex
expect false "library modules they only call" lib/brando/videos.ex lib/brando/content/blocks.ex
expect true "a removed guide" guides/no_such_guide.md
expect true "dependencies" mix.lock
expect true "the project file" mix.exs
expect true "test configuration" config/test.exs
expect true "the partition script" scripts/test-partitions
expect true "the timings formatter" scripts/test_timings.exs
expect true "the workflow that runs them" .github/workflows/ci.yml
expect true "this script" .github/scripts/gated-suites-needed.sh
expect true "its test" test/scripts/gated_suites_needed_test.sh
expect true "no paths (a failed lookup)"

if [ "$failures" -gt 0 ]; then
  echo "$failures case(s) failed"
  exit 1
fi
echo "all cases passed"
