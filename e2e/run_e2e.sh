#!/bin/zsh
set -e
source .envrc

echo "E2E instance: $BRANDO_E2E_INSTANCE"
echo "E2E database: $BRANDO_E2E_DATABASE"
echo "E2E server: $BRANDO_E2E_BASE_URL"

# Create and migrate the isolated database; reset it explicitly, otherwise
# seed only when it is fresh.
reset=()
if [ "$1" = "--reset" ] || [ "$2" = "--reset" ]; then
  reset=(--reset)
fi
BRANDO_SEEDING=true MIX_ENV=test mix run --no-start priv/repo/prepare_e2e.exs $reset

# Build static assets. Each build runs in a subshell so a failure aborts the
# script (set -e) instead of leaving us in the asset directory — previously a
# failed `cd X && ... && cd ../../` chain skipped the final cd, and the server
# then started from assets/frontend and died with "no mix.exs was found".
# The two asset projects below both import from Brando's own assets/src, so they
# resolve @tiptap/* and friends out of the root assets/node_modules. Nothing else
# installs that tree, so it silently drifts from assets/package.json — a stale
# Tiptap 2 tree failed the backend build on a missing v3 `TextStyleKit` export.
# CI installs it as its own step; do the same here.
echo "Installing Brando asset dependencies"
(cd ../assets && pnpm install)

echo "Building static assets [backend]"
(cd assets/backend && pnpm install && pnpm build)
echo "Building static assets [frontend]"
(cd assets/frontend && pnpm install && pnpm build)

echo "Starting E2E project server"
MIX_ENV=test PORT="$BRANDO_E2E_PORT" iex -S mix phx.server
