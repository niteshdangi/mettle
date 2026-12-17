#!/usr/bin/env bash
# Compare native output with the first // expect: directive in each fixture.
set -euo pipefail
suite=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$suite/../../.." && pwd)
compiler=${1:-nylon}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export NYLON_CACHE_DIR="$work/cache"
status=0
for source in "$suite"/*.ny; do
    name=$(basename "$source" .ny)
    expected=$(sed -n 's|^// expect: ||p' "$source" | head -1)
    if ! "$compiler" build "$source" --library-dir "$root/library" -o "$work/$name"; then
        echo "FAIL-BUILD $name" >&2
        status=1
    elif actual=$(timeout 10 "$work/$name" 2>&1 | tr -s '\n' ' ' | sed 's/ $//') && [[ "$actual" == "$expected" ]]; then
        echo "ok $name"
    else
        echo "FAIL-RUN $name: expected $expected, got $actual" >&2
        status=1
    fi
done
exit "$status"
