#!/bin/bash
# Run repository suites matching REGEX with the dev compiler (or COMPILER=path), debug profile only.
# Usage (in WSL): tools/native/tests.sh [REGEX]      Failures: $W/results/*.log; summary printed.
source "$(dirname "$0")/env.sh"
sync_sources
C=${COMPILER:-$W/dev/mettle}
wrap "$C" "$W/dev/compiler-lib"; C=$W/dev/compiler-lib
F=${1:-.}
O=$W/results; rm -rf "$O"; mkdir -p "$O"
cd "$W"
one() { n=$1; shift; timeout 3000 python3 "$@" > "$O/$n.log" 2>&1; echo "$n exit=$? $(tail -1 "$O/$n.log" | cut -c1-100)"; }
one source-run tests/source.py run "$C" "$O/ev-run" -j 8 --filter "$F" &
one source-fail tests/source.py fail "$C" "$O/ev-fail" -j 4 --filter "$F" &
one std tests/std.py "$C" "$O/ev-std" tests/std debug -j 4 --filter "$F" &
one alloc tests/alloc.py "$C" "$O/ev-alloc" tests/alloc debug -j 2 --filter "$F" &
wait
