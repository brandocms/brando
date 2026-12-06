#!/usr/bin/env bash
# Rejects a :has() on a page-level ancestor of the block editor in the admin
# stylesheets: html, body, :root, main, #brando-main and the layout's
# .content, written directly (`body:has(.x)`, `#brando-main.y:has(.x)`) or
# through nesting (`body { &:has(.x) { … } }`).
#
# The browser re-checks such a :has() for every node LiveView inserts below
# it, and one on the layout took a heavy entry from 8 s to 61 s. Scope :has()
# to a row, card or modal, whose subject cannot contain the block editor;
# page-level state comes from the server as a class, and open widgets style
# from their trigger's aria-expanded (CODING_STANDARDS.md).
#
#   .github/scripts/check_css_has.sh [file…]   default: assets/css/**/*.css
#
# Comments are ignored. A :has() on any other element is not checked here.
set -euo pipefail

cd "$(dirname "$0")/../.."

if [ $# -gt 0 ]; then
  files=("$@")
else
  mapfile -t files < <(find assets/css -name '*.css' -type f | sort)
fi

awk '
  function trim(s) { gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s); return s }

  # A compound that starts with a page-level ancestor and carries :has():
  # body:has(, body.x:has(, #brando-main[data-y]:has(, .content:not(.z):has(
  function ancestor_has(sel) {
    return sel ~ /(^|[ \t>+~,(])(html|body|:root|main|#brando-main|\.content)((\.|#)[A-Za-z_][-A-Za-z0-9_]*|\[[^]]*\]|:not\([^)]*\))*:has\(/
  }

  # The last compound of each comma-separated part of a selector list is a
  # page-level ancestor
  function parent_is_ancestor(sel,   n, parts, i, p, m, words) {
    n = split(sel, parts, ",")
    for (i = 1; i <= n; i++) {
      p = trim(parts[i])
      m = split(p, words, /[ \t>+~]+/)
      if (words[m] ~ /^(html|body|:root|main|#brando-main|\.content)((\.|#)[A-Za-z_][-A-Za-z0-9_]*|\[[^]]*\])*$/) return 1
    }
    return 0
  }

  FNR == 1 { depth = 0; buf = ""; incomment = 0 }

  {
    line = $0
    out = ""
    # Strip comments, which may span lines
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
      if (ch == "{") {
        header = trim(buf); buf = ""
        depth++
        stack[depth] = header
        if (header !~ /^@/ && index(header, ":has(") > 0) {
          parent = ""
          for (d = depth - 1; d >= 1; d--) if (stack[d] !~ /^@/) { parent = stack[d]; break }
          if (ancestor_has(header) || (header ~ /&((\.|#)[A-Za-z_][-A-Za-z0-9_]*|\[[^]]*\])*:has\(/ && parent != "" && parent_is_ancestor(parent))) {
            printf "%s:%d: :has() on a page-level ancestor of the block editor: %s\n", FILENAME, FNR, header
            bad++
          }
        }
      } else if (ch == "}") {
        if (depth > 0) depth--
        buf = ""
      } else if (ch == ";") {
        buf = ""
      } else {
        buf = buf ch
      }
    }
    buf = buf " "
  }

  END {
    if (bad > 0) {
      printf "%d :has() selector(s) on html, body, :root, main, #brando-main or .content. Scope :has() to a row, card or modal (CODING_STANDARDS.md).\n", bad
      exit 1
    }
  }
' "${files[@]}"
