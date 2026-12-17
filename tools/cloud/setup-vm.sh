#!/usr/bin/env bash
# One-off setup for an Ubuntu 22.04/24.04 build VM. Run ON the VM: bash setup-vm.sh
# Installs packages, clones the repo, bootstraps the pinned toolchain, builds the C++ seed
# compiler and writes env.sh. Stores no credentials and touches nothing outside $HOME
# except the apt packages. It does NOT build the native compiler (about 50 min; run it after).
set -euo pipefail
BRANCH=${BRANCH:-claude/gifted-pascal-delrai}
REPO=${REPO:-https://github.com/niteshdangi/mettle.git}
DIR=${DIR:-$HOME/mettle}

sudo apt-get update
sudo apt-get install -y build-essential git curl tar python3 zlib1g-dev libzstd-dev libxml2-dev nodejs npm

[ -d "$DIR/.git" ] || git clone "$REPO" "$DIR"   # a private repo needs `gh auth login` first
cd "$DIR"
git fetch origin "$BRANCH"
git checkout "$BRANCH"

python3 tools/bootstrap.py                        # pinned cmake/ninja/llvm into .tools/
P=$DIR/.tools/linux-x86_64

# The pinned linker wants libxml2.so.2; newer distros ship another soname.
SHIM=$HOME/mettle-libshim
if [ ! -e /usr/lib/x86_64-linux-gnu/libxml2.so.2 ]; then
    mkdir -p "$SHIM"
    ln -sf "$(ls /usr/lib/x86_64-linux-gnu/libxml2.so.* | head -1)" "$SHIM/libxml2.so.2"
fi

# clang++ wrapper that links with lld
mkdir -p "$HOME/cc"
printf '#!/bin/sh\nexec %s/llvm/bin/clang++ -fuse-ld=lld "$@"\n' "$P" > "$HOME/cc/cxx"
chmod +x "$HOME/cc/cxx"

cat > "$DIR/env.sh" <<EOF
# source this before building or testing
export LD_LIBRARY_PATH=$SHIM\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}
export METTLE_RUNTIME=$DIR/build/seed2/libmettle_runtime.a
export PATH=$P/llvm/bin:$HOME/cc:\$PATH
EOF

# Seed compiler: Release, not sanitized.
"$P/cmake/bin/cmake" -S . -B build/seed2 -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$P/llvm/bin/clang" -DCMAKE_CXX_COMPILER="$P/llvm/bin/clang++" \
    -DCMAKE_MAKE_PROGRAM="$P/ninja/ninja" -DLLVM_DIR="$P/llvm/lib/cmake/llvm" \
    -DCMAKE_EXE_LINKER_FLAGS=-fuse-ld=lld -DCMAKE_SHARED_LINKER_FLAGS=-fuse-ld=lld
"$P/cmake/bin/cmake" --build build/seed2 --target mettle mettle_runtime -j "$(nproc)"

cat <<EOF

Seed built: $DIR/build/seed2/mettle
Next:
  1. cd $DIR && source env.sh
  2. Install Claude Code (see claude.ai/code docs) and start Remote Control in $DIR.
  3. Approve the folder in the Claude desktop app, then tell Claude to attach.
Native compiler build (about 50 min, run after attaching):
  build/seed2/mettle build compiler/driver --standalone --target x86_64-unknown-linux-gnu \\
    --profile debug --library-dir library --cc $P/llvm/bin/clang++ -o dev/mettle
EOF
