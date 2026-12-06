#!/usr/bin/env bash
# Keeps rules from the subsystem skills that a grep can hold. Each rule names
# the only files allowed to do a thing; a new file has to be added here, in
# review, with its reason.
#
#   .github/scripts/check-code-boundaries.sh
#
# 1. Block ref data reaches the block component only through
#    Form.Block.commit_ref_data/2 (brando-blocks, brando-uploads): a
#    send_update with event: "update_ref_data" anywhere else skips the
#    block's change tracking and save collection.
# 2. No :xmerl in lib/: it makes a permanent atom of every element and
#    attribute name, so an uploaded file could fill the atom table
#    (Brando.Images.SvgRoot reads SVGs without an XML parser for this).
# 3. The AI violet (--brando-ai, --brando-suggestion) marks AI calls and
#    suggestions only (brando-admin-ui, ai-actions): the stylesheets that
#    style those.
# 4. An asset config target string ("image:Schema:field") is built by
#    Brando.Assets.ConfigTarget.serialize/1, so its format has one owner.
set -uo pipefail

cd "$(dirname "$0")/../.."

failed=0

# only_in RULE PATTERN SEARCH_PATH ALLOWED_FILE… — every file matching
# PATTERN (extended regex) under SEARCH_PATH is one of ALLOWED_FILE.
only_in() {
  local rule="$1" pattern="$2" where="$3" file allowed ok
  shift 3
  while IFS= read -r file; do
    ok=false
    for allowed in "$@"; do [ "$file" = "$allowed" ] && ok=true; done
    if [ "$ok" = false ]; then
      grep -nE -- "$pattern" "$file" | sed "s|^|$file:|"
      echo "  ^ $rule"
      failed=1
    fi
  done < <(grep -rlE -- "$pattern" "$where" | sort)
}

only_in "send update_ref_data through Form.Block.commit_ref_data/2" \
  'event: "update_ref_data"' lib \
  lib/brando_admin/components/form/block.ex

only_in "parse XML without :xmerl (atoms from untrusted input)" \
  '^[^#]*(:xmerl|xmerl_)' lib

only_in "the AI violet is for AI calls and suggestions; add the stylesheet here if it styles one" \
  '--brando-(ai|suggestion)' assets/css \
  assets/css/tokens.css assets/css/global.css assets/css/components/AI.css assets/css/components/Btn.css \
  assets/css/components/Menu.css assets/css/components/SuggestionReview.css assets/css/components/Content/List.css \
  assets/css/components/Form/Translation.css assets/css/components/Form/Input/TipTap.css assets/css/views/Assistant.css

# alt_text.ex builds the same format by hand today; switch it to
# ConfigTarget.serialize({:image, blueprint, name}) and drop it from the list.
only_in "build config target strings with Brando.Assets.ConfigTarget.serialize/1" \
  '"(image|video|file|gallery):#\{' lib \
  lib/brando/assets/config_target.ex lib/brando/images/alt_text.ex

exit "$failed"
