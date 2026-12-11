#!/bin/bash
# Build this checkout's compiler with the reference compiler (~1 min): $W/dev/mettle.
# Usage (in WSL): tools/native/dev.sh        Then: tools/native/tests.sh REGEX
source "$(dirname "$0")/env.sh"
sync_sources
cd "$W"
# Compiler sources changed, so refresh their package checksums first (like the seed check in build/fall.sh).
"$REF" check compiler/driver --library-dir library 2>&1 | grep -v libxml | head -20
for f in compiler/*/lock.mettle; do cmp -s "$f" "$SRC/$f" || cp "$f" "$SRC/$f"; done
start=$(date +%s)
timeout 900 "$REF" build compiler/driver --frozen --standalone --target x86_64-unknown-linux-gnu --profile debug \
    --library-dir library --cc "$TOOLS/llvm/bin/clang++" -o "$W/dev/mettle.new" 2>&1 | grep -v libxml | tail -20
[ -x "$W/dev/mettle.new" ] || { echo "dev: build failed"; exit 1; }
mv "$W/dev/mettle.new" "$W/dev/mettle"
wrap "$W/dev/mettle" "$W/dev/mettle-lib"
echo "dev: built $W/dev/mettle in $(( $(date +%s) - start ))s"
