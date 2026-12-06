#!/usr/bin/env bash
# Rejects colour literals in the admin stylesheets, tokens.css included: hex
# colours, the colour functions rgb(), rgba(), hsl(), hsla(), hwb(), lab(),
# lch(), oklab(), oklch() and color(), in any case, and named colours (white,
# black, aliceblue …), also inside data URIs, where they are URL-encoded
# (%23626b66, %2523626b66). It also rejects `accent-color` outside
# assets/css/base.css, whose one declaration on :root covers every native
# checkbox, radio, range and progress bar.
#
# Every admin colour is a value in the admin's theme (`theme.colors` in
# assets/europa.json5). assets/css/tokens.css sets the role custom properties
# from it with `theme(colors.*)`, and every other stylesheet uses those roles
# (`var(--brando-ink)` and friends), so an application's europa.json5 changes
# any colour.
#
#   .github/scripts/check_css_colors.sh [file…]   default: assets/css/**/*.css
#
# Comments are ignored. A hex literal is #rgb, #rgba, #rrggbb or #rrggbbaa
# not followed by a name character, so ID selectors such as #brando-main are
# not counted. A named colour counts in a declaration's value, not in its
# property or in a custom property's name; transparent, currentColor and the
# CSS-wide keywords pass, and so do the values of font, font-family and
# content. A translucent colour mixes a role with transparent instead:
# color-mix(in srgb, var(--brando-ink) 8%, transparent). An SVG icon in a
# data URI is drawn as a mask (`mask: url(…) …; background-color:
# var(--brando-muted)`), whose SVG needs no colour: fill is black by default,
# and a stroke takes currentColor.
set -euo pipefail

cd "$(dirname "$0")/../.."

if [ $# -gt 0 ]; then
  files=("$@")
else
  mapfile -t files < <(find assets/css -name '*.css' -type f | LC_ALL=C sort)
fi

names='aliceblue antiquewhite aqua aquamarine azure beige bisque black blanchedalmond blue blueviolet brown burlywood cadetblue chartreuse chocolate coral cornflowerblue cornsilk crimson cyan darkblue darkcyan darkgoldenrod darkgray darkgreen darkgrey darkkhaki darkmagenta darkolivegreen darkorange darkorchid darkred darksalmon darkseagreen darkslateblue darkslategray darkslategrey darkturquoise darkviolet deeppink deepskyblue dimgray dimgrey dodgerblue firebrick floralwhite forestgreen fuchsia gainsboro ghostwhite gold goldenrod gray green greenyellow grey honeydew hotpink indianred indigo ivory khaki lavender lavenderblush lawngreen lemonchiffon lightblue lightcoral lightcyan lightgoldenrodyellow lightgray lightgreen lightgrey lightpink lightsalmon lightseagreen lightskyblue lightslategray lightslategrey lightsteelblue lightyellow lime limegreen linen magenta maroon mediumaquamarine mediumblue mediumorchid mediumpurple mediumseagreen mediumslateblue mediumspringgreen mediumturquoise mediumvioletred midnightblue mintcream mistyrose moccasin navajowhite navy oldlace olive olivedrab orange orangered orchid palegoldenrod palegreen paleturquoise palevioletred papayawhip peachpuff peru pink plum powderblue purple rebeccapurple red rosybrown royalblue saddlebrown salmon sandybrown seagreen seashell sienna silver skyblue slateblue slategray slategrey snow springgreen steelblue tan teal thistle tomato turquoise violet wheat white whitesmoke yellow yellowgreen'

awk -v names="$names" '
  function trim(s) { gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s); gsub(/[ \t\r\n]+/, " ", s); return s }

  # URL-encoded characters in a data URI, decoded: # (%2523 is %23 encoded
  # once more) and the parentheses of a colour function; every other escape
  # becomes a space.
  function decode(v) {
    gsub(/%2523/, "#", v)
    gsub(/%23/, "#", v)
    gsub(/%28/, "(", v)
    gsub(/%29/, ")", v)
    gsub(/%[0-9a-fA-F][0-9a-fA-F]/, " ", v)
    return v
  }

  function report(line, what, text) {
    printf "%s:%d: %s: %s\n", FILENAME, line, what, substr(trim(text), 1, 120) > "/dev/stderr"
    bad++
  }

  # Hex literals and colour functions, anywhere outside comments.
  function check_literals(text, line,   rest, digits) {
    rest = decode(text) " "
    while (match(rest, /#[0-9a-fA-F]+[^0-9a-zA-Z_-]/)) {
      digits = RLENGTH - 2
      if (digits == 3 || digits == 4 || digits == 6 || digits == 8) report(line, "hex colour", text)
      rest = substr(rest, RSTART + RLENGTH - 1)
    }
    rest = tolower(decode(text))
    while (match(rest, /(^|[^a-z0-9_-])(rgb|rgba|hsl|hsla|hwb|lab|lch|oklab|oklch|color)\(/)) {
      report(line, "colour function", text)
      rest = substr(rest, RSTART + RLENGTH)
    }
  }

  # A declaration: named colours in its value, and accent-color itself.
  function check_declaration(decl, line,   colon, prop, value, rest, word, before) {
    colon = index(decl, ":")
    if (colon == 0) return
    prop = tolower(trim(substr(decl, 1, colon - 1)))
    if (prop !~ /^-?-?[a-z][a-z0-9-]*$/) return
    value = substr(decl, colon + 1)
    if (prop == "accent-color" && FILENAME !~ /(^|\/)assets\/css\/base\.css$/) report(line, "accent-color outside base.css", decl)
    if (prop == "font" || prop == "font-family" || prop == "content") return
    rest = tolower(decode(value))
    while (match(rest, /[a-z][a-z0-9_-]*/)) {
      word = substr(rest, RSTART, RLENGTH)
      before = RSTART > 1 ? substr(rest, RSTART - 1, 1) : " "
      rest = substr(rest, RSTART + RLENGTH)
      if (before ~ /[-.#$@_]/) continue
      if (word in named) report(line, "named colour " word, prop ": " value)
    }
  }

  BEGIN {
    n = split(names, list, " ")
    for (i = 1; i <= n; i++) named[list[i]] = 1
  }

  FNR == 1 { buf = ""; incomment = 0; inquote = "" }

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

    check_literals(out, FNR)

    # Declarations end at ; or }, outside quotes (a data URI holds a ;).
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
      if (ch == "{") buf = ""
      else if (ch == ";" || ch == "}") { check_declaration(buf, FNR); buf = "" }
      else buf = buf ch
    }
    buf = buf " "
  }

  END {
    if (bad > 0) {
      printf "%d colour literal(s) or accent-color outside base.css. Use a role from assets/css/tokens.css (var(--brando-ink) and friends); a new colour gets an entry in theme.colors in assets/europa.json5 and a role in tokens.css. An icon in a data URI is a mask with a role as its background-color.\n", bad > "/dev/stderr"
      exit 1
    }
    printf "CSS colour check passed: no colour literals in %d stylesheets, and accent-color only in base.css.\n", ARGC - 1
  }
' "${files[@]}"
