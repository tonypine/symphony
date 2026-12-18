#!/bin/sh
# The greeting's tests: each line is one case, and the first failure ends the run.
set -eu
here=$(dirname "$0")/..
[ "$(sh "$here/greet.sh")" = "Hello, world!" ] || { echo "greet with no name"; exit 1; }
[ "$(sh "$here/greet.sh" Ada)" = "Hello, Ada!" ] || { echo "greet Ada"; exit 1; }
# python3, which the manifest does not declare and the run image lacks: Symphony installs it for
# run_tests, at the version .python-version pins, when the shell says it is not found.
python3 -c 'import sys; sys.exit(sys.argv[1] != "Hello, Grace!")' "$(sh "$here/greet.sh" Grace)" || { echo "greet Grace"; exit 1; }
echo "greet: 3 tests passed"
