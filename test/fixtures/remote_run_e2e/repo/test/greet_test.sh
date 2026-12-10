#!/bin/sh
# The greeting's tests: each line is one case, and the first failure ends the run.
set -eu
here=$(dirname "$0")/..
[ "$(sh "$here/greet.sh")" = "Hello, world!" ] || { echo "greet with no name"; exit 1; }
[ "$(sh "$here/greet.sh" Ada)" = "Hello, Ada!" ] || { echo "greet Ada"; exit 1; }
echo "greet: 2 tests passed"
