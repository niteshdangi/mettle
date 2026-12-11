#!/bin/bash
# Group "does not support this construct" failures by the compiler line that gave up.
# Builds a throwaway copy of the compiler in which every frontend unsupported(span) call also
# passes its own file:line, reruns the failing cases from the last tests.sh run with it, and
# prints the sites with the most cases. Usage (in WSL): tools/native/sites.sh [REGEX]
source "$(dirname "$0")/env.sh"
S=$W/sites; rm -rf "$S"; mkdir -p "$S"
rsync -a --exclude /build --exclude /.git --exclude /dev --exclude /bin --exclude /results --exclude /sites --exclude /verify "$SRC/" "$S/src/"
ln -sfn "$HOME/mettle-wsl/.tools" "$S/src/.tools"
python3 - "$S/src/compiler/frontend/src" <<'PY'
import re, sys, pathlib
root = pathlib.Path(sys.argv[1])
for path in root.rglob("*.mt"):
    lines = path.read_text().split("\n")
    rel = path.relative_to(root.parent.parent.parent)
    for i, line in enumerate(lines):
        if "fn unsupported(span: Span): CheckError" in line:
            lines[i] = line.replace("fn unsupported(span: Span)", "fn unsupported(read site: Text, span: Span)")
            lines[i] += '\n    if std.env.var_os(std.ffi.os_str_from_text("METTLE_UNSUPPORTED_SITE")).is_present() { std.io.eprint(f"unsupported-site: {site}\\n") }'
            continue
        lines[i] = re.sub(r"(?<![\w.])unsupported\(", f'unsupported("{rel}:{i + 1}", ', line)
    path.write_text("\n".join(lines))
PY
cd "$S/src"
"$REF" check compiler/driver --library-dir library > /dev/null 2>&1
timeout 900 "$REF" build compiler/driver --frozen --standalone --target x86_64-unknown-linux-gnu --profile debug \
    --library-dir library --cc "$TOOLS/llvm/bin/clang++" -o "$S/mettle" 2>&1 | grep -v libxml | tail -5
[ -x "$S/mettle" ] || { echo "sites: build failed"; exit 1; }
cut -f2 "$W/results/triage.tsv" | grep -E "${1:-.}" > "$S/cases"
export S W METTLE_UNSUPPORTED_SITE=1
one() {
    out=$("$S/mettle" check "$W/tests/$1" --library-dir "$W/library" 2>&1 | grep -v libxml)
    echo "$out" | grep -q "does not support this construct" || return 0
    site=$(echo "$out" | grep '^unsupported-site:' | tail -1 | cut -d' ' -f2)
    printf '%s\t%s\n' "${site:-unknown}" "$1"
}
export -f one
xargs -P 6 -I{} bash -c 'one "$1"' _ {} < "$S/cases" > "$S/sites.tsv"
echo "$(wc -l < "$S/sites.tsv") unsupported cases"
cut -f1 "$S/sites.tsv" | sort | uniq -c | sort -rn | head -${TOP:-40}
