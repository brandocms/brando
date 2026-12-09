#!/usr/bin/env bash
# Checks which test modules .github/scripts/check_sync_test_reasons.exs
# rejects, in a scratch tree with a case template of its own. Needs bash and
# elixir (through mise when it is not on PATH).
#
#   bash test/scripts/check_sync_test_reasons_test.sh
set -uo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0

if command -v elixir >/dev/null 2>&1; then
  elixir_cmd=(elixir)
elif command -v mise >/dev/null 2>&1; then
  elixir_cmd=(mise exec -- elixir)
else
  elixir_cmd=("$HOME/.local/bin/mise" exec -- elixir)
fi

mkdir -p "$work/tree/support"
cat >"$work/tree/support/my_case.ex" <<'EOF'
defmodule My.Case do
  use ExUnit.CaseTemplate

  using do
    quote do
      use ExUnit.Case
      import My.Case
    end
  end
end
EOF

check() { (cd "$root" && "${elixir_cmd[@]}" .github/scripts/check_sync_test_reasons.exs "$@"); }

# expect WANT NAME SOURCE — WANT is "rejected" or "accepted"; SOURCE is the
# whole of a test file.
expect() {
  local want="$1" name="$2" got
  rm -f "$work/tree/"*_test.exs
  printf '%s\n' "$3" >"$work/tree/t_test.exs"
  if check "$work/tree" >"$work/out" 2>&1; then got=accepted; else got=rejected; fi
  if [ "$got" = "$want" ]; then
    echo "ok   $name"
  else
    failures=$((failures + 1))
    echo "FAIL $name: expected $want, got $got"
    sed 's/^/     | /' "$work/out"
  fi
}

expect rejected "a bare use ExUnit.Case" '
defmodule ATest do
  use ExUnit.Case
end'
expect rejected "async: false without a comment" '
defmodule ATest do
  use ExUnit.Case, async: false
end'
expect accepted "async: true" '
defmodule ATest do
  use ExUnit.Case, async: true
end'
expect accepted "a comment directly above the use line" '
defmodule ATest do
  # Not async: sets Mix.shell/1
  use ExUnit.Case, async: false
end'
expect accepted "a module comment that ends right above the use line" '
defmodule ATest do
  # What this covers, and then
  # what it shares.
  use ExUnit.Case
end'
expect rejected "a comment with a blank line before the use line" '
defmodule ATest do
  # Not async: sets Mix.shell/1

  use ExUnit.Case
end'
expect rejected "a comment after the use line" '
defmodule ATest do
  use ExUnit.Case
  # Not async: sets Mix.shell/1
end'
expect rejected "a bare use of a case template" '
defmodule ATest do
  use My.Case
end'
expect accepted "a case template with async: true" '
defmodule ATest do
  use My.Case, async: true
end'
expect accepted "a case template with a comment" '
defmodule ATest do
  # Synchronous: writes the node'"'"'s cache
  use My.Case
end'
expect rejected "a use of another module ending in Case is not a template" '
defmodule ATest do
  use ExUnit.Case
  use Other.Case, async: true
end'
expect accepted "ExUnit.Case async: true, then a bare case template" '
defmodule ATest do
  use ExUnit.Case, async: true
  use My.Case
end'
expect rejected "ExUnit.Case async: true, then a case template with async: false" '
defmodule ATest do
  use ExUnit.Case, async: true
  use My.Case, async: false
end'
expect accepted "a comment above either use line" '
defmodule ATest do
  use ExUnit.Case
  # Not async: sets Mix.shell/1
  use My.Case
end'
expect rejected "an async: that is not the literal true" '
defmodule ATest do
  @async true
  use ExUnit.Case, async: @async
end'
expect rejected "two modules in a file, one without a reason" '
defmodule ATest do
  use ExUnit.Case, async: true
end

defmodule BTest do
  use ExUnit.Case
end'
expect accepted "two modules in a file, both with async or a reason" '
defmodule ATest do
  use ExUnit.Case, async: true
end

defmodule BTest do
  # Not async: sets Mix.shell/1
  use My.Case
end'
expect accepted "a nested module that is not a test" '
defmodule ATest do
  use ExUnit.Case, async: true

  defmodule Host do
    use Phoenix.LiveView
  end
end'
expect rejected "a nested test module without a reason" '
defmodule ATest do
  use ExUnit.Case, async: true

  defmodule Inner do
    use ExUnit.Case
  end
end'
expect accepted "a use inside a quote block" '
defmodule ATest do
  use ExUnit.Case, async: true

  defmacro sync_case do
    quote do
      use ExUnit.Case
    end
  end
end'
expect accepted "a commented-out use" '
defmodule ATest do
  # use ExUnit.Case
  def helper, do: :ok
end'
expect rejected "async: true in a trailing comment" '
defmodule ATest do
  use ExUnit.Case # , async: true
end'
expect rejected "a comment at the end of the line above" '
defmodule ATest do
  alias My.Helper # database helpers
  use ExUnit.Case
end'
expect rejected "a case template named through an alias" '
defmodule ATest do
  alias My.Case
  use Case
end'
expect rejected "a case template named through an alias with as:" '
defmodule ATest do
  alias My.Case, as: Template
  use Template
end'
expect accepted "a case template named through an alias, with a comment" '
defmodule ATest do
  alias My.Case
  # Not async: shares the log
  use Case
end'
expect accepted "a bare Credo.Test.Case, which is async" '
defmodule ATest do
  use Credo.Test.Case
end'
expect rejected "Credo.Test.Case with async: false" '
defmodule ATest do
  use Credo.Test.Case, async: false
end'
expect accepted "an async module that also uses __MODULE__.Helpers" '
defmodule ATest do
  use ExUnit.Case, async: true
  use __MODULE__.Helpers
end'
expect accepted "a file that does not parse is left to the suite" '
defmodule ATest do
  use ExUnit.Case'

# A synchronous module outside a _test.exs file is not a test module
rm -f "$work/tree/"*_test.exs
printf 'defmodule Helper do\n  use ExUnit.Case\nend\n' >"$work/tree/support/helper.ex"
if check "$work/tree" >"$work/out" 2>&1; then
  echo "ok   a module outside a _test.exs file"
else
  failures=$((failures + 1))
  echo "FAIL a module outside a _test.exs file was rejected"
  sed 's/^/     | /' "$work/out"
fi
rm -f "$work/tree/support/helper.ex"

# The message names the file, line and module, and what to do
printf 'defmodule ATest do\n  use ExUnit.Case\nend\n\ndefmodule BTest do\n  use My.Case, async: false\nend\n' >"$work/tree/t_test.exs"
check "$work/tree" >"$work/out" 2>&1
status=$?
if [ "$status" = 1 ] &&
  grep -qxF "$work/tree/t_test.exs:2: ATest is synchronous and does not say why" "$work/out" &&
  grep -qxF "$work/tree/t_test.exs:6: BTest is synchronous and does not say why" "$work/out" &&
  grep -qF "2 synchronous test module(s) without a reason" "$work/out" &&
  grep -qF 'Make the' "$work/out"; then
  echo "ok   the message names each module and what to do"
else
  failures=$((failures + 1))
  echo "FAIL the message (exit $status)"
  sed 's/^/     | /' "$work/out"
fi

if check >"$work/out" 2>&1; then
  echo "ok   test and e2e/test pass"
else
  failures=$((failures + 1))
  echo "FAIL test and e2e/test have synchronous modules without a reason"
  sed 's/^/     | /' "$work/out"
fi

[ "$failures" -eq 0 ] || { echo "$failures failure(s)"; exit 1; }
