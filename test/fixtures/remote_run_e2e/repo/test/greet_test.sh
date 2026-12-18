#!/bin/sh
# The greeting's tests: each line is one case, and the first failure ends the run.
set -eu
here=$(dirname "$0")/..
[ "$(sh "$here/greet.sh")" = "Hello, world!" ] || { echo "greet with no name"; exit 1; }
[ "$(sh "$here/greet.sh" Ada)" = "Hello, Ada!" ] || { echo "greet Ada"; exit 1; }
# deno, which the manifest does not declare and the run image lacks (it has python3 and node):
# Symphony installs it for run_tests, at its latest version, when the shell says it is not found.
GREETING="$(sh "$here/greet.sh" Grace)" DENO_NO_UPDATE_CHECK=1 \
  deno eval 'Deno.exit(Deno.env.get("GREETING") === "Hello, Grace!" ? 0 : 1)' || { echo "greet Grace"; exit 1; }
echo "greet: 3 tests passed"
