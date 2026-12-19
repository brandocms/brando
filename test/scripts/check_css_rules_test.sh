#!/usr/bin/env bash
# Checks what .github/scripts/check_css_colors.sh and
# .github/scripts/check_css_font_weights.sh reject. Needs bash.
#
#   bash test/scripts/check_css_rules_test.sh
set -uo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0

# expect GATE WANT NAME CSS [FILE] — GATE is colors or font_weights, WANT
# "rejected" or "accepted"; FILE is the stylesheet's path under the scratch
# folder (default t.css).
expect() {
  local gate="$1" want="$2" name="$3" file="$work/${5:-t.css}" got
  mkdir -p "$(dirname "$file")"
  printf '%s\n' "$4" > "$file"
  if bash "$root/.github/scripts/check_css_$gate.sh" "$file" > /dev/null 2>&1; then got=accepted; else got=rejected; fi
  if [ "$got" = "$want" ]; then
    echo "ok   $gate: $name"
  else
    failures=$((failures + 1))
    echo "FAIL $gate: $name: expected $want, got $got"
  fi
  rm -f "$file"
}

# Hex and colour functions
expect colors rejected "a hex colour" '.a { color: #fff; }'
expect colors rejected "a colour function in any case" '.a { color: RGB(0 0 0); }'
expect colors rejected "URL-encoded hex in a data URI" ".a { background: url(\"data:image/svg+xml,%3Csvg%3E%3Cpath stroke='%23626b66'/%3E%3C/svg%3E\"); }"
expect colors rejected "doubly encoded hex in a data URI" ".a { background: url(\"data:image/svg+xml,%3Cpath fill='%2523000'/%3E\"); }"
expect colors rejected "an encoded colour function in a data URI" ".a { background: url(\"data:image/svg+xml,%3Cpath fill='rgb%280,0,0%29'/%3E\"); }"
expect colors accepted "an ID selector" '#brando-main .a { color: var(--brando-ink); }'
expect colors accepted "an SVG fragment in a data URI" ".a { mask: url(\"data:image/svg+xml,%3Cuse href='%23icon'/%3E\"); }"

# Named colours
expect colors rejected "white" '.a { background: white; }'
expect colors rejected "white in color-mix()" '.a { color: color-mix(in srgb, var(--brando-ink) 60%, white); }'
expect colors rejected "a named colour in a custom property" ':root { --x: aliceblue; }'
expect colors rejected "a named colour in a shadow" '.a { box-shadow: 0 0 0 2px Gold; }'
expect colors rejected "a named colour in a declaration over two lines" '.a {
  border: 1px
    solid coral;
}'
expect colors rejected "black in a gradient mask" '.a { mask-image: linear-gradient(black, transparent); }'
expect colors rejected "fill in a mask SVG" ".a { mask: url(\"data:image/svg+xml;charset=utf-8,%3Cpath fill='black' d='M0 0'/%3E\") no-repeat; }"
expect colors rejected "a named colour after a data URI's semicolon" ".a { background: url(\"data:image/svg+xml;charset=utf-8,%3Csvg/%3E\") white; }"
expect colors accepted "transparent, currentColor and the CSS-wide keywords" '.a { color: currentColor; background: transparent; border-color: inherit; outline-color: unset; fill: initial; }'
expect colors accepted "a custom property named after a colour" '.a { color: var(--brando-color-white); --tint-white: var(--brando-surface); }'
expect colors accepted "a theme() path" ':root { --brando-surface: theme(colors.white); }'
expect colors accepted "white-space" '.a { white-space: nowrap; }'
expect colors accepted "a colour-free mask SVG" ".a { mask: url(\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg'%3E%3Cpath d='m4 6 4 4 4-4' fill='none' stroke='currentColor'/%3E%3C/svg%3E\"); }"
expect colors accepted "font-family and content" '.a { font-family: var(--brando-font-sans); content: "White"; }'
expect colors accepted "a selector with a colour name" '.badge-white, .red > .b { color: var(--brando-ink); }'
expect colors accepted "in a comment" '/* background: white; */ .a { color: var(--brando-ink); }'

expect colors rejected "a named colour after an escaped quote" '.a::before { content: "\""; } .b { color: white; }'

# accent-color
expect colors rejected "accent-color in a component" '.a input { accent-color: var(--brando-accent); }'
expect colors accepted "accent-color in base.css" ':root { accent-color: var(--brando-accent); }' assets/css/base.css
expect colors rejected "accent-color in another base.css" ':root { accent-color: var(--brando-accent); }' assets/css/components/base.css

# Font weights
expect font_weights accepted "400, 500 and 600" '.a { font-weight: 400; } .b { font-weight: 500; } .c { font-weight: 600 !important; }'
expect font_weights accepted "normal and inherit" '.a { font-weight: normal; } .b { font-weight: inherit; }'
expect font_weights accepted "a shorthand with 600" '.a { font: 600 var(--brando-text-xs)/1 var(--brando-font-mono); }'
expect font_weights accepted "a shorthand with a unitless line height" '.a { font: var(--brando-text-lg)/1.5 var(--brando-font-sans); }'
expect font_weights accepted "a zero size in a shorthand" '.a { font: 0/0 a; }'
expect font_weights accepted "a weight range in @font-face" '@font-face { font-family: "X"; font-weight: 100 800; }'
expect font_weights accepted "in a comment" '/* font-weight: bold; */ .a { font-weight: 500; }'
expect font_weights rejected "bold" '.a { font-weight: bold; }'
expect font_weights rejected "700" '.a { strong { font-weight: 700; } }'
expect font_weights rejected "an in-between weight" '.a { font-weight: 450; }'
expect font_weights rejected "the last declaration before }" '.a { color: var(--brando-ink); font-weight: 650 }'
expect font_weights rejected "bolder" '.a { font-weight: bolder; }'
expect font_weights rejected "a shorthand with 700" '.a { font: 700 var(--brando-text-sm)/18px var(--brando-font-sans); }'
expect font_weights rejected "a shorthand with bold" '.a { font: bold 12px sans-serif; }'
expect font_weights rejected "a fractional weight in a shorthand" '.a { font: 650.5 12px sans-serif; }'
expect font_weights rejected "a weight after an escaped quote" ".a::before { content: '\\''; } .b { font-weight: 700; }"

for gate in colors font_weights; do
  if bash "$root/.github/scripts/check_css_$gate.sh" > /dev/null 2>&1; then
    echo "ok   $gate: assets/css passes"
  else
    failures=$((failures + 1))
    echo "FAIL $gate: assets/css fails"
  fi
done

[ "$failures" -eq 0 ] || { echo "$failures failure(s)"; exit 1; }
