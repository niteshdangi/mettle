# Shared setup for tools/native scripts; sourced, not run. Run the scripts inside WSL.
# SRC: this checkout (Windows drive path under /mnt). W: its private WSL build copy ~/wt/NAME.
# REF: the reference self-built compiler used to build dev compilers (default ~/ref/mettle).
set -o pipefail
SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
NAME=$(basename "$SRC")
W=$HOME/wt/$NAME
REF=${METTLE_REF:-$HOME/ref/mettle}
TOOLS=$HOME/mettle-wsl/.tools/linux-x86_64
mkdir -p "$W/dev" "$W/bin"
export PATH="$TOOLS/llvm/bin:$PATH" METTLE_RUNTIME=$HOME/ref/libmettle_runtime.a
if [ ! -e /usr/lib/x86_64-linux-gnu/libxml2.so.2 ] && [ -e /usr/lib/x86_64-linux-gnu/libxml2.so.16 ]; then
    mkdir -p /tmp/mettle-libshim
    ln -sf /usr/lib/x86_64-linux-gnu/libxml2.so.16 /tmp/mettle-libshim/libxml2.so.2
    export LD_LIBRARY_PATH="/tmp/mettle-libshim${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi
sync_sources() {
    rsync -a --delete --exclude /build --exclude /.git --exclude /.tools --exclude /SelfHost --exclude /dev --exclude /bin --exclude /results --exclude /verify --exclude /sites "$SRC/" "$W/"
    ln -sfn "$HOME/mettle-wsl/.tools" "$W/.tools"
}
# A compiler wrapper that defaults --library-dir to this checkout's library.
wrap() {
    printf '%s\n' '#!/bin/bash' 'case "$1" in build|check|test|run|doc|lint)' \
        '  for a in "$@"; do [ "$a" = --library-dir ] && exec '"$1"' "$@"; done' \
        '  exec '"$1"' "$@" --library-dir '"$W/library"' ;; esac' 'exec '"$1"' "$@"' > "$2"
    chmod +x "$2"
}
