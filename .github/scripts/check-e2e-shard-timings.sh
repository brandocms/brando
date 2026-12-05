#!/usr/bin/env bash
# Fails when e2e/playwright/shard-timings.json has no duration for more than a
# tenth of the E2E spec files, which leaves the CI shards uneven, and names
# the command that refreshes it. Reads no network; scripts/check runs it.
#
#   .github/scripts/check-e2e-shard-timings.sh
exec node "$(dirname "$0")/../../e2e/playwright/scripts/shards.mjs" check
