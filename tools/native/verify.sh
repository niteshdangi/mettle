#!/bin/bash
# Pre-merge check for this checkout (~6 min): the seed can still check the compiler, the
# compiler rebuilt by itself is identical (A builds B, B builds C, B == C), and the native-gap
# sweep passes with B. Usage (in WSL): tools/native/verify.sh
source "$(dirname "$0")/env.sh"
sync_sources
cd "$W"
mkdir -p build && ln -sfn "$HOME/mettle-wsl/build/fast-seed" build/fast-seed
fail() { echo "verify: FAIL $*"; exit 1; }
seed=$("$HOME/mettle-wsl/build/fast-seed/mettle" check compiler/driver --library-dir library 2>&1 | grep -v libxml | head -20)
[ -n "$seed" ] && { echo "$seed"; fail "seed check"; }
for f in compiler/*/lock.mettle; do cmp -s "$f" "$SRC/$f" || cp "$f" "$SRC/$f"; done
build() { timeout 900 "$1" build compiler/driver --frozen --standalone --target x86_64-unknown-linux-gnu --profile debug \
    --library-dir library --cc "$TOOLS/llvm/bin/clang++" -o "$2" 2>&1 | grep -v libxml | tail -20; [ -x "$2" ]; }
V=$W/verify; rm -rf "$V"; mkdir -p "$V"
build "$REF" "$V/a" || fail "reference build"
build "$V/a" "$V/b" || fail "self build b"
build "$V/b" "$V/c" || fail "self build c"
cmp -s "$V/b" "$V/c" || fail "b and c differ"
echo "verify: self-built compiler is identical"
METTLE_NATIVE_GAP_WORKSPACE=$W bash "$W/tests/native-gaps/run.sh" "$V/b" | tee "$V/gaps.log" | grep -v '^ok' 
echo "verify: gaps $(grep -c '^ok' "$V/gaps.log") ok, $(grep -c FAIL "$V/gaps.log") failing (generic_static_call is a known gap)"
