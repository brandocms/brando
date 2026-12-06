#!/usr/bin/env bash
# Every image under docs/admin-ui is in the reference catalogue (so a script
# retakes it), exists, and is linked from Markdown. See
# e2e/playwright/scripts/admin-ui-references.mjs.
#
#   .github/scripts/check-admin-ui-references.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
exec node e2e/playwright/scripts/admin-ui-references.mjs --check
