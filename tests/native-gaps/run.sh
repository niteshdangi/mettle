#!/bin/bash
set -o pipefail
# Native-gap sweep: build each fixture with one compiler, compare to its "// expect:" line.
# Usage: run.sh [COMPILER] — default the WSL stage1. Failures leave IR in /tmp/ng/NAME.ir.
W=${METTLE_NATIVE_GAP_WORKSPACE:-/root/mettle-wsl}
C=${1:-$W/build/wave3-verify/stage1/mettle}
D=$(cd "$(dirname "$0")" && pwd)
mkdir -p /tmp/ng /tmp/cc
if [ ! -e /usr/lib/x86_64-linux-gnu/libxml2.so.2 ] && [ -e /usr/lib/x86_64-linux-gnu/libxml2.so.16 ]; then
  mkdir -p /tmp/mettle-libshim
  ln -sf /usr/lib/x86_64-linux-gnu/libxml2.so.16 /tmp/mettle-libshim/libxml2.so.2
  export LD_LIBRARY_PATH="/tmp/mettle-libshim${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi
printf "%s\n" "#!/bin/sh" "exec $W/.tools/linux-x86_64/llvm/bin/clang++ -fuse-ld=lld \"\$@\"" > /tmp/cc/cxx; chmod +x /tmp/cc/cxx
ln -sf "$W/.tools/linux-x86_64/llvm/bin/ld.lld" /tmp/cc/ld.lld
export PATH="$W/.tools/linux-x86_64/llvm/bin:$PATH" METTLE_RUNTIME="${METTLE_RUNTIME:-$W/build/fast-seed/libmettle_runtime.a}" C W
one() {
  f=$1; n=$(basename $f .mt); cd $W
  want=$(sed -n 's|^// expect: ||p' $f | head -1)
  rm -f "/tmp/ng/$n"; METTLE_CACHE_DIR=/tmp/ng/cache-$n $C build $f --library-dir library --cc /tmp/cc/cxx -o /tmp/ng/$n > /tmp/ng/$n.log 2>&1
  if [ ! -x /tmp/ng/$n ]; then
    METTLE_SKIP_VERIFY=1 $C build $f --library-dir library --emit ir -o /tmp/ng/$n.ir >/dev/null 2>&1
    echo "FAIL-BUILD $n: $(grep -v libxml /tmp/ng/$n.log | grep -m1 'error')"; return 1
  fi
  got=$(timeout 10 /tmp/ng/$n 2>&1 | tr -s '\n' ' ' | sed 's/ $//')
  [ "$got" = "$want" ] && echo "ok $n" || { echo "FAIL-RUN $n: got [$got] want [$want]"; return 1; }
}
export -f one
rm -f /tmp/ng/*.log
printf '%s\0' "$D"/*.mt | xargs -0 -P 8 -I{} bash -c 'one "$1"' _ {} | sort
