#!/usr/bin/env bash
# Checks which selectors .github/scripts/check_css_has.sh rejects. Needs bash.
#
#   bash test/scripts/check_css_has_test.sh
set -uo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0

# expect WANT NAME CSS — WANT is "rejected" or "accepted".
expect() {
  local want="$1" name="$2" got
  printf '%s\n' "$3" > "$work/t.css"
  if bash "$root/.github/scripts/check_css_has.sh" "$work/t.css" > /dev/null; then got=accepted; else got=rejected; fi
  if [ "$got" = "$want" ]; then
    echo "ok   $name"
  else
    failures=$((failures + 1))
    echo "FAIL $name: expected $want, got $got"
  fi
}

expect rejected "body:has()" 'body:has(.modal-open) { color: red; }'
expect rejected "html:has() in a media query" '@media (min-width: 1px) { html:has(dialog[open]) {} }'
expect rejected "#brando-main with a class" '#brando-main.wide:has(.x), .ok {}'
expect rejected "the layout .content" '.content:has(> .sidebar) {}'
expect rejected "&:has() nested in body" 'body { &:has(.z) {} }'
expect rejected "&.class:has() nested in .content" '.content { &.wide:has(.a) {} }'
expect rejected "one part of a selector list" '.card, body { &:has(.z) {} }'
expect rejected "the regression selector, in :is() and :where()" ':is(.admin-workspace, :where(#brando-main > .content):has(> .content-list-wrapper)) {}'
expect rejected ":where(body):has()" ':where(body):has(.x) {}'
expect rejected "body:is(.x):has()" 'body:is(.x):has(.y) {}'
expect rejected "the layout .content under #brando-main" '#brando-main > .content:has(.x) {}'
expect rejected "&:has() nested in the layout .content" '#brando-main .content { &:has(.x) {} }'
expect accepted "an alert's .content" '.alert .content:has(svg) {}'
expect accepted "a row's .content, nested" '.content-list .row { .content { &:has(.badge) {} } }'
expect accepted "a card" '.card:has(.b) {}'
expect accepted "a class that starts like .content" '.content-list:has(> .x) {}'
expect accepted "a row nested in body" 'body { .row:has(.q) {} }'
expect accepted "in a comment" '/* body:has(.x) {} */ .a {}'
expect accepted "@supports selector(:has())" '@supports selector(:has(a)) { .card:has(.b) {} }'
expect accepted "an empty file" ''

if bash "$root/.github/scripts/check_css_has.sh" > /dev/null; then echo "ok   assets/css passes"; else failures=$((failures + 1)); echo "FAIL assets/css has a rejected :has()"; fi

[ "$failures" -eq 0 ] || { echo "$failures failure(s)"; exit 1; }
