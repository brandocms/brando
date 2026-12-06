#!/usr/bin/env bash
# Rejects E2E specs that bypass the suite's sandbox-bound login and readiness
# (the brando-e2e skill's rules that a grep can hold):
#
# - every spec takes `test` from test-support/setupAuth, which binds the
#   page to the test's database sandbox and logs in; `test` from
#   @playwright/test runs outside the sandbox. A spec that needs no server
#   goes in the allowlist below, with its reason.
# - no `storageState`: a saved login outlives the sandbox it was made in.
# - no `force: true`: it clicks through the overlay or disabled state the
#   test should wait out.
# - no per-spec retries (`test.describe.configure({ retries })`,
#   `test.info().retries`): a flaky spec is fixed, not retried.
#
#   .github/scripts/check-e2e-spec-hygiene.sh
set -euo pipefail

cd "$(dirname "$0")/../.."

tests=e2e/playwright/tests
# Specs that need no Brando server, so no sandbox-bound login
allowed_plain_test=(
  "$tests/blocks/live-preview-iframe-script.spec.js" # runs the preview iframe script in a bare page
)

failed=0
while IFS= read -r spec; do
  # The import may span lines
  if perl -0ne 'exit(/import\s*\{[^}]*\btest\b[^}]*\}\s*from\s*["\x27]\@playwright\/test["\x27]/ ? 0 : 1)' "$spec"; then
    allowed=false
    for a in "${allowed_plain_test[@]}"; do [ "$spec" = "$a" ] && allowed=true; done
    if [ "$allowed" = false ]; then
      echo "$spec: takes test from @playwright/test; import { test, expect } from test-support/setupAuth"
      failed=1
    fi
  fi
done < <(find "$tests" -name '*.spec.js' | sort)

if grep -rnE 'storageState|force:[[:space:]]*true|describe\.configure\([^)]*retries|test\.info\(\)\.retries' "$tests"; then
  echo "E2E specs above use storageState, force: true or per-spec retries (see the brando-e2e skill)."
  failed=1
fi

for a in "${allowed_plain_test[@]}"; do
  if [ ! -f "$a" ] || ! grep -q "@playwright/test" "$a"; then
    echo "$a is in the allowlist but no longer takes test from @playwright/test: remove it from the list"
    failed=1
  fi
done

exit "$failed"
