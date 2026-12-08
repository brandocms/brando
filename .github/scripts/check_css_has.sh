#!/usr/bin/env bash
# Rejects a :has() on a page-level ancestor of the block editor in the admin
# stylesheets: html, body, :root, main, #brando-main and the layout's
# .content (under #brando-main, or alone at the top level), written directly
# (`body:has(.x)`, `#brando-main.y:has(.x)`), inside :is()/:where()
# (`:where(#brando-main > .content):has(.x)`) or through nesting
# (`body { &:has(.x) { … } }`).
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
  # A read loop, not mapfile: macOS ships bash 3.2, which has no mapfile
  files=()
  while IFS= read -r file; do files+=("$file"); done < <(find assets/css -name '*.css' -type f | sort)
fi

awk '
  function trim(s) { gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s); return s }

  # The selector with :is() and :where() unwrapped, so
  # `:where(#brando-main > .content):has(` reads `#brando-main > .content:has(`
  function unwrap(sel,   out, i, ch, d, drop, rest) {
    out = ""; d = 0
    for (i = 1; i <= length(sel); i++) {
      rest = substr(sel, i)
      if (rest ~ /^:is\(/ || rest ~ /^:where\(/) {
        d++; drop[d] = 1
        i += (rest ~ /^:is\(/) ? 3 : 6
        continue
      }
      ch = substr(sel, i, 1)
      if (ch == "(") { d++; drop[d] = 0 }
      if (ch == ")" && d > 0) { if (drop[d]) { d--; continue }; d-- }
      out = out ch
    }
    return out
  }

  # html, body, :root, main and #brando-main are page-level anywhere. `.content`
  # is the layout one only under #brando-main, or alone at the top level: alerts,
  # list rows and block-editor parts have a `.content` of their own, and those
  # are the rows and cards :has() belongs on.
  function ancestor_has(sel, toplevel,   sfx) {
    sfx = "((\\.|#)[A-Za-z_][-A-Za-z0-9_]*|\\[[^]]*\\]|:not\\([^)]*\\))*"
    if (sel ~ ("(^|[ \t>+~,(])(html|body|:root|main|#brando-main)" sfx ":has\\(")) return 1
    if (sel ~ ("#brando-main[ \t]*>?[ \t]*\\.content" sfx ":has\\(")) return 1
    if (toplevel && sel ~ ("(^|,)[ \t]*\\.content" sfx ":has\\(")) return 1
    return 0
  }

  # A part of the selector list ends in a page-level ancestor
  function parent_is_ancestor(sel, toplevel,   n, parts, i, p, m, words, sfx) {
    sfx = "((\\.|#)[A-Za-z_][-A-Za-z0-9_]*|\\[[^]]*\\])*$"
    n = split(sel, parts, ",")
    for (i = 1; i <= n; i++) {
      p = trim(parts[i])
      m = split(p, words, /[ \t>+~]+/)
      if (words[m] ~ ("^(html|body|:root|main|#brando-main)" sfx)) return 1
      if (p ~ ("#brando-main[ \t>]+\\.content" sfx)) return 1
      if (toplevel && p ~ ("^\\.content" sfx)) return 1
    }
    return 0
  }

  # The nearest enclosing rule below depth d that is not an at-rule, or ""
  function rule_below(d,   k) {
    for (k = d - 1; k >= 1; k--) if (stack[k] !~ /^@/) return k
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
          sel = unwrap(header)
          pd = rule_below(depth)
          parent = pd ? unwrap(stack[pd]) : ""
          if (ancestor_has(sel, pd == 0) || (sel ~ /&((\.|#)[A-Za-z_][-A-Za-z0-9_]*|\[[^]]*\])*:has\(/ && pd && parent_is_ancestor(parent, rule_below(pd) == 0))) {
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
