#!/usr/bin/env bash
# Checks scripts/test-partitions with stubs for mix, elixir and nproc: the
# number of partitions it chooses, the options it refuses with --record, how
# it deals out async and grouped test files, and the timings --timings keeps
# when a partition fails. No BEAM or database runs. Needs bash and jq.
#
#   bash test/scripts/test_partitions_test.sh
set -uo pipefail

# shellcheck source=test/scripts/isolate.sh
. "$(dirname "$0")/isolate.sh"

root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/test-partitions-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# The stub mix answers connection_room with STUB_ROOM ("free each", or
# nothing) when its query leaves out its own session, and its `mix test` notes its arguments in STUB_LOG/test<partition>,
# writes a timings file when asked for one, says STUB_RESULT, and fails in the
# partitions STUB_FAIL lists.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/mix" << 'EOF'
#!/usr/bin/env bash
case "$1" in
  run) case "$*" in *max_connections*'pid <> pg_backend_pid()'*) [ -z "${STUB_ROOM:-}" ] || echo "$STUB_ROOM" ;; esac ;;
  test)
    shift
    echo "$*" > "$STUB_LOG/test$MIX_TEST_PARTITION"
    [ -z "${BRANDO_TEST_TIMINGS:-}" ] || echo '{"modules": []}' > "$BRANDO_TEST_TIMINGS"
    case " ${STUB_FAIL:-} " in
      *" $MIX_TEST_PARTITION "*) echo "Result: 0/1 passed"; exit 2 ;;
    esac
    printf '%s\n' "${STUB_RESULT:-Result: 1 passed}"
    ;;
esac
exit 0
EOF
# `elixir -r scripts/test_timings.exs -S mix test …`
cat > "$tmp/bin/elixir" << 'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ] && [ "$1" != -S ]; do shift; done
shift 2
exec mix "$@"
EOF
printf '#!/bin/sh\necho "${STUB_CORES:-4}"\n' > "$tmp/bin/nproc"
chmod +x "$tmp/bin/mix" "$tmp/bin/elixir" "$tmp/bin/nproc"

failures=0
fail() {
  failures=$((failures + 1))
  echo "FAIL $1"
  [ -z "${2:-}" ] || sed 's/^/     | /' <<< "$2"
}

# checkout NAME — a fresh directory with the script, test/timings.tsv and no
# test files; `file` adds them.
checkout() {
  work="$tmp/$1"
  mkdir -p "$work/scripts" "$work/test" "$work/log"
  cp "$root/scripts/test-partitions" "$work/scripts/"
  : > "$work/test/timings.tsv"
}

# file NAME SECONDS USE_LINES — test/NAME_test.exs, a module whose body is
# USE_LINES, timed at SECONDS
file() {
  printf 'defmodule %sTest do\n%s\nend\n' "$1" "$3" > "$work/test/$1_test.exs"
  printf 'test/%s_test.exs\t%s\n' "$1" "$2" >> "$work/test/timings.tsv"
}

# run ARGS… — the script in the checkout, with the stubs; sets out, err and
# status
run() {
  out="$(cd "$work" && PATH="$tmp/bin:$PATH" STUB_LOG="$work/log" scripts/test-partitions "$@" 2> "$work/err")"
  status=$?
  err="$(cat "$work/err")"
}

# partition_of NAME — the partition whose `mix test` named NAME's file
partition_of() { grep -l "test/$1_test.exs" "$work"/log/test* | sed 's/.*test//'; }

# --- The number of partitions without one given

checkout count
for name in A B C D E F G H I; do file "$name" 1 "  use ExUnit.Case"; done

# expect_count NAME CORES ROOM WANT REASON
expect_count() {
  local name="$1"
  STUB_CORES="$2" STUB_ROOM="$3" run
  if [ "$status" -eq 0 ] && grep -qx "test-partitions: all $4 partitions passed ([0-9]*s)" <<< "$out" &&
    [ "$(grep -c "^test-partitions: $4 partitions (" <<< "$err")" -eq 1 ] && grep -qF "$5" <<< "$err"; then
    echo "ok   $name"
  else
    fail "$name" "$out"$'\n'"$err"
  fi
}

expect_count "one partition per core" 4 "272 24" 4 "(4 cores; PostgreSQL's 272 free connections hold 11 at 24 each)"
expect_count "at most 8" 20 "272 24" 8 "(20 cores, at most 8;"
expect_count "no more than PostgreSQL's free connections hold" 20 "77 24" 3 "77 free connections hold 3 at 24 each"
expect_count "at least one, with no free connections" 4 "10 24" 1 "hold 1 at 24 each"
expect_count "… or fewer than none" 4 "-3 24" 1 "hold 1 at 24 each"
expect_count "the cores alone when PostgreSQL does not answer" 6 "" 6 "(6 cores; PostgreSQL's free connections not read)"

STUB_CORES=20 STUB_ROOM="272 24" run 2
if [ "$status" -eq 0 ] && grep -qx "test-partitions: all 2 partitions passed ([0-9]*s)" <<< "$out" &&
  ! grep -q "partitions (" <<< "$err"; then
  echo "ok   a number given wins, and nothing is said about it"
else
  fail "a number given wins, and nothing is said about it" "$out"$'\n'"$err"
fi

# Named test files: no more partitions than the files they name
rm -f "$work"/log/test*
STUB_CORES=4 STUB_ROOM="272 24" run test/A_test.exs test/B_test.exs:3
started="$(cd "$work/log" && ls test* 2> /dev/null | wc -l | tr -d ' ')"
if [ "$status" -eq 0 ] && [ "$started" -eq 2 ] && grep -qF "(4 cores; PostgreSQL's 272 free connections hold 11 at 24 each; 2 test files)" <<< "$err"; then
  echo "ok   no more partitions than the test files named"
else
  fail "no more partitions than the test files named ($started started)" "$out"$'\n'"$err"
fi
rm -f "$work"/log/test*

# A shard is cut from all N×M partitions: every machine must count the same N
STUB_CORES=4 STUB_ROOM="272 24" run --shard 1/2
if [ "$status" -eq 2 ] && [ "$(wc -l <<< "$err" | tr -d ' ')" -eq 1 ] && grep -qF -- "--shard" <<< "$err" &&
  ! ls "$work"/log/test* > /dev/null 2>&1; then
  echo "ok   --shard needs a number"
else
  fail "--shard needs a number" "$out"$'\n'"$err"
fi

# --- --record refuses an option that runs only some of a file's tests

checkout record
file A 1 "  use ExUnit.Case"
for option in "--only slow" "--only=slow" "--exclude slow" "--exclude=slow" --failed --stale "-n x" \
  "--name-pattern x" "--name-pattern=x" "--partitions 2" "--partitions=2" --dry-run \
  --dry-run=true --failed=true --stale=true "-n=x"; do
  rm -f "$work"/log/test*
  # shellcheck disable=SC2086 # the option and its value
  run 1 --record $option
  if [ "$status" -eq 2 ] && [ "$(wc -l <<< "$err" | tr -d ' ')" -eq 1 ] && grep -qF -- "${option%%[ =]*} runs only some" <<< "$err" &&
    ! ls "$work"/log/test* > /dev/null 2>&1; then
    echo "ok   --record refuses $option"
  else
    fail "--record refuses $option" "$out"$'\n'"$err"
  fi
done
run 1 --record --seed 0 --include slow
if [ "$status" -eq 0 ] && grep -q "wrote test/timings.tsv" <<< "$out"; then
  echo "ok   --record takes the options that run every test"
else
  fail "--record takes the options that run every test" "$out"$'\n'"$err"
fi

# --- --all runs every combination of a test's settings, --record as many as a
# plain run, and neither leaves out anything else

left_out="Result: 3 passed, 2 excluded
Left out 2 further combinations of the settings that tests here ran with."
run 1 --all
if [ "$status" -eq 0 ] && grep -q -- "--include every_combination" "$work/log/test1"; then
  echo "ok   --all runs every combination"
else
  fail "--all runs every combination" "$out"$'\n'"$err"
fi
STUB_RESULT="$left_out" run 1 --record
if [ "$status" -eq 0 ] && ! grep -q "every_combination" "$work/log/test1"; then
  echo "ok   --record leaves out the further combinations"
else
  fail "--record leaves out the further combinations" "$out"$'\n'"$err"
fi
STUB_RESULT="${left_out/2 excluded/3 excluded}" run 1 --record
if [ "$status" -eq 1 ] && grep -qF "ran 3 tests and excluded 1;" <<< "$err"; then
  echo "ok   --record fails when other tests are left out"
else
  fail "--record fails when other tests are left out" "$out"$'\n'"$err"
fi

# --- Async and grouped files, from every `use` line of the test module

# A group turned on in the second `use`: its file is dealt out with the other
# grouped one, to the other partition
checkout group-second-use
file G0 30 "  use ExUnit.Case, async: true, group: :shared_locks"
file G1 30 "  use ExUnit.Case, async: true
  use Brando.ConnCase, async: true, group: :shared_locks"
file P1 25 "  use ExUnit.Case"
run 2
if [ "$status" -eq 0 ] && [ "$(partition_of G0)" != "$(partition_of G1)" ]; then
  echo "ok   a group turned on in a later use line"
else
  fail "a group turned on in a later use line (G0 in $(partition_of G0), G1 in $(partition_of G1))" "$out"$'\n'"$err"
fi

# Options over several lines: the async file counts a third of its time and
# joins the shorter synchronous one
checkout async-several-lines
file M 30 "  use ExUnit.Case,
    async: true"
file S1 20 "  use ExUnit.Case"
file S2 12 "  use ExUnit.Case"
run 2
if [ "$status" -eq 0 ] && [ "$(partition_of M)" = "$(partition_of S2)" ]; then
  echo "ok   async: true on a line after the use"
else
  fail "async: true on a line after the use (M in $(partition_of M), S2 in $(partition_of S2))" "$out"$'\n'"$err"
fi

# A nested module's `use`, indented further, says nothing of the test module
checkout nested-use
file N 30 "  defmodule Helper do
    use GenServer, async: true
  end
  use ExUnit.Case"
file S1 20 "  use ExUnit.Case"
file S2 12 "  use ExUnit.Case"
run 2
if [ "$status" -eq 0 ] && [ "$(partition_of N)" != "$(partition_of S1)" ] && [ "$(partition_of S1)" = "$(partition_of S2)" ]; then
  echo "ok   not a nested module's use"
else
  fail "not a nested module's use" "$out"$'\n'"$err"
fi

# --- --timings keeps every partition's timings when one fails

checkout timings
for name in A B C; do file "$name" 1 "  use ExUnit.Case"; done
STUB_FAIL=2 run 3 --timings "$work/timings"
kept="$(cd "$work/timings" 2> /dev/null && ls | tr '\n' ' ')"
if [ "$status" -eq 1 ] && [ "$kept" = "timings-1.json timings-2.json timings-3.json " ] &&
  grep -qF "1 of 3 partition(s) failed: 2 (" <<< "$err"; then
  echo "ok   --timings keeps them all when a partition fails, and names it"
else
  fail "--timings keeps them all when a partition fails, and names it (kept: ${kept:-none})" "$out"$'\n'"$err"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures case(s) failed"
  exit 1
fi
echo "all cases passed"
