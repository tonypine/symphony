#!/usr/bin/env bash
# The Elixir tests one CI machine runs, with their coverage: two parts of the suite side by side.
#
#   scripts/ci/coverage-parts.sh <machine> <machines> <log> [<option of mix test> ...]
#
# Most test files run one test at a time, so one `mix test` leaves most of a machine's cores idle. The suite is cut in
# twice as many parts as there are machines, and each machine runs two of them, each a `mix test --cover --partitions`
# that writes its own cover/<part>.coverdata. Both parts' output goes to <log>, one after the other, once both ended.
# Fails when either part fails.
set -u

machine="$1" machines="$2" log="$3"
shift 3
parts=$((machines * 2))
second=$((machine * 2))
first=$((second - 1))

# `mix test` sets this only when it is unset; two of them must not compile at once.
export MIX_ENV=test
mix compile || exit 1

for part in "$first" "$second"; do
  MIX_TEST_PARTITION="$part" mix test --cover --partitions "$parts" "$@" >"$log.$part" 2>&1 &
  eval "pid_$part=$!"
done

failed=0
: >"$log"
for part in "$first" "$second"; do
  eval "wait \"\$pid_$part\"" || { failed=1; echo "part $part of $parts failed"; }
  cat "$log.$part" >>"$log"
done
cat "$log"
exit "$failed"
