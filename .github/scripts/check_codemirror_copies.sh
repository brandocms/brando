#!/usr/bin/env bash
# Rejects a pnpm lockfile in the repository that resolves more than one
# version of a CodeMirror package the editor needs once. Two copies of
# @codemirror/language give the code editor a language whose syntax tree
# basicSetup's highlighter cannot read, so the code shows unhighlighted; two
# of @codemirror/state make CodeMirror throw "Unrecognized extension value".
#
#   .github/scripts/check_codemirror_copies.sh
#
# The dependents' ranges are caret ranges that one version meets, so a second
# copy is a stale lockfile entry: `pnpm dedupe` in the lockfile's folder fixes
# it.
set -euo pipefail

cd "$(dirname "$0")/../.."

single="@codemirror/language @codemirror/state @codemirror/view @lezer/common @lezer/highlight"
failed=0

for lockfile in $(git ls-files '*pnpm-lock.yaml'); do
  for package in $single; do
    # Package keys, `  '@codemirror/language@6.12.2':`, also with a peer suffix
    versions="$({ grep -oE "^  '$package@[^':(]+" "$lockfile" || true; } | sed "s#^  '$package@##" | sort -u | paste -sd ' ' -)"
    if [ "$(wc -w <<<"$versions")" -gt 1 ]; then
      echo "$lockfile: $package $versions; run pnpm dedupe in $(dirname "$lockfile")" >&2
      failed=1
    fi
  done
done

exit "$failed"
