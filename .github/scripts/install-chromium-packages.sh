#!/usr/bin/env bash
# Installs the system packages Playwright's Chromium needs on a GitHub runner.
# Never fails: without them a job carries on with the runner image's
# packages, and Playwright names any library missing when it launches.
#
#   .github/scripts/install-chromium-packages.sh PLAYWRIGHT_DIR DEBS
#
# The image already has Chromium's libraries; `playwright install-deps` adds
# fonts and newer Mesa (about 35 MB). It is `apt-get update && apt-get
# install` against the Ubuntu mirrors: 10-20 s normally, over a minute in one
# E2E job in six, and on 7 and 22 October 2026 a silent mirror held jobs
# until their time limit. So the packages come from DEBS, which the workflow
# restores from a cache keyed on the runner image and Playwright version,
# and only without it from apt, in one attempt of at most a minute that
# leaves what it downloaded in DEBS for the workflow to cache. Writes
# downloaded=true to GITHUB_OUTPUT when it did.
#
# Its timeouts add up to 2m10s, inside the workflow step's 3 minutes, so the
# step never times out (installing the cached packages takes a few seconds).
set -uo pipefail

dir="${1:?usage: install-chromium-packages.sh PLAYWRIGHT_DIR DEBS}"
debs="${2:?usage: install-chromium-packages.sh PLAYWRIGHT_DIR DEBS}"

if compgen -G "$debs/*.deb" > /dev/null; then
  # The newer libasound2-data breaks the image's libasound2t64 until the
  # newer libasound2t64 beside it is in: dpkg may deconfigure it meanwhile.
  if output="$(sudo timeout 30s dpkg -i --auto-deconfigure "$debs"/*.deb 2>&1)"; then
    echo "Installed $(find "$debs" -name '*.deb' | wc -l) cached packages"
    exit 0
  fi
  echo "$output"
  # main saves the cache only when its key misses, so a cache that stopped
  # installing stays until the key changes: bump the v1 in chromium-debs-v1
  # in ci.yml (e2e_assets, e2e) and igniter-smoke.yml.
  echo "::warning::Installing the cached Chromium packages failed; trying apt. Bump the chromium-debs-v1 cache key in ci.yml and igniter-smoke.yml to replace the cache"
  sudo timeout 15s dpkg --configure -a || true
  sudo rm -rf "$debs"
fi

sudo mkdir -p "$debs/partial"
printf '%s\n' 'Acquire::Retries "1";' 'Acquire::http::Timeout "20";' 'Acquire::https::Timeout "20";' \
  "Dir::Cache::Archives \"$debs/\";" 'APT::Keep-Downloaded-Packages "true";' |
  sudo tee /etc/apt/apt.conf.d/80-brando-ci > /dev/null
# As root, Playwright runs apt itself rather than through sudo, so `timeout`
# can stop the whole apt process group.
if sudo env "PATH=$PATH" timeout --kill-after=10s 1m pnpm --dir "$dir" exec playwright install-deps chromium; then
  sudo rm -rf "$debs/partial" "$debs/lock"
  sudo chown -R "$(id -u):$(id -g)" "$debs"
  echo "downloaded=true" >> "${GITHUB_OUTPUT:-/dev/null}"
  exit 0
fi
echo "::warning::Installing Chromium's system packages failed; continuing with the runner image's packages"
sudo timeout 15s dpkg --configure -a || true
