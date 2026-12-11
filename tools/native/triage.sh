#!/bin/bash
# Group the failures in $W/results/*.log by the construct each one stops at.
# Writes $W/results/triage.tsv (suite, case, error, source line) and prints the largest groups.
source "$(dirname "$0")/env.sh"
python3 - "$W/results" <<'PY'
import re, sys, pathlib, collections
out = pathlib.Path(sys.argv[1])
rows = []
for log in sorted(out.glob("*.log")):
    text = log.read_text(errors="replace").splitlines()
    for i, line in enumerate(text):
        m = re.search(r"/tests/(\S+?\.mt):\d+:\d+: (error\[\w+\]: [^\n]*)", line)
        if not m: continue
        code = text[i + 1].strip() if i + 1 < len(text) else ""
        rows.append((log.stem, m.group(1), m.group(2)[:90], code[:100]))
seen = set(); unique = []
for r in rows:
    if r[1] in seen: continue
    seen.add(r[1]); unique.append(r)
(out / "triage.tsv").write_text("".join("\t".join(r) + "\n" for r in unique))
groups = collections.Counter((r[2], " ".join(r[3].split()[:2])) for r in unique)
print(f"{len(unique)} failing cases")
for (err, code), n in groups.most_common(60): print(f"{n:5} {err[:60]:60} | {code}")
PY
