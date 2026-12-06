#!/usr/bin/env bash
# Rejects font weights other than 400, 500 and 600 in the admin stylesheets:
# `font-weight: 700`, `bold`, `bolder`, `lighter`, an in-between weight such
# as 450, and the same in a `font` shorthand (`font: 700 var(--brando-text-sm)/18px
# …`). 400 is text, 500 emphasis and headings, 600 strong emphasis (bold in
# rich text, headings of a notice or dialog, initials). `normal`, `inherit`
# and the other CSS-wide keywords pass, and so do the weight ranges of
# @font-face rules.
#
#   .github/scripts/check_css_font_weights.sh [file…]   default: assets/css/**/*.css
#
# Comments are ignored.
set -euo pipefail

cd "$(dirname "$0")/../.."

if [ $# -gt 0 ]; then
  files=("$@")
else
  mapfile -t files < <(find assets/css -name '*.css' -type f | LC_ALL=C sort)
fi

awk '
  function trim(s) { gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s); gsub(/[ \t\r\n]+/, " ", s); return s }

  function in_font_face(   k) {
    for (k = 1; k <= depth; k++) if (stack[k] ~ /^@font-face/) return 1
    return 0
  }

  function bad_weight(v) {
    v = tolower(trim(v))
    sub(/[ \t]*!important$/, "", v)
    if (v ~ /^(400|500|600|normal|inherit|initial|unset|revert|revert-layer)$/) return 0
    return 1
  }

  # The weight in a font shorthand comes before the size: a bare number or
  # a keyword in the part before the slash (the line height follows it).
  function bad_shorthand(v,   n, words, i, w) {
    v = tolower(v)
    i = index(v, "/")
    if (i > 0) v = substr(v, 1, i - 1)
    n = split(v, words, /[ \t\r\n]+/)
    for (i = 1; i <= n; i++) {
      w = words[i]
      if (w ~ /^(bold|bolder|lighter)$/) return 1
      # 0 is a size (`font: 0/0 a`); a weight runs from 1 to 1000.
      if (w ~ /^[0-9]*\.?[0-9]+$/ && w !~ /^(0|400|500|600)$/) return 1
    }
    return 0
  }

  function check(decl, line,   colon, prop, value) {
    colon = index(decl, ":")
    if (colon == 0) return
    prop = tolower(trim(substr(decl, 1, colon - 1)))
    value = substr(decl, colon + 1)
    if (prop != "font-weight" && prop != "font") return
    if (in_font_face()) return
    if (prop == "font-weight" && !bad_weight(value)) return
    if (prop == "font" && !bad_shorthand(value)) return
    printf "%s:%d: %s: %s\n", FILENAME, line, prop, trim(value)
    bad++
  }

  FNR == 1 { depth = 0; buf = ""; incomment = 0; inquote = "" }

  {
    line = $0
    out = ""
    while (length(line) > 0) {
      if (incomment) {
        i = index(line, "*/")
        if (i == 0) { line = ""; break }
        line = substr(line, i + 2); incomment = 0
      } else {
        i = index(line, "/*")
        if (i == 0) { out = out line; line = "" }
        else { out = out substr(line, 1, i - 1); line = substr(line, i + 2); incomment = 1 }
      }
    }

    for (c = 1; c <= length(out); c++) {
      ch = substr(out, c, 1)
      if (inquote != "") {
        buf = buf ch
        # A backslash escapes the next character, a quote included.
        if (ch == "\\") { c++; buf = buf substr(out, c, 1) }
        else if (ch == inquote) inquote = ""
        continue
      }
      if (ch == "\"" || ch == "\047") { inquote = ch; buf = buf ch; continue }
      if (ch == "{") {
        depth++
        stack[depth] = trim(buf)
        buf = ""
      } else if (ch == "}") {
        check(buf, FNR)
        if (depth > 0) depth--
        buf = ""
      } else if (ch == ";") {
        check(buf, FNR)
        buf = ""
      } else {
        buf = buf ch
      }
    }
    buf = buf " "
  }

  END {
    if (bad > 0) {
      printf "%d font weight(s) other than 400, 500 and 600. Use 400 for text, 500 for emphasis and headings, 600 for strong emphasis.\n", bad
      exit 1
    }
    print "CSS font weight check passed: only 400, 500 and 600."
  }
' "${files[@]}"
