"""Run both generated catalog implementations independently of compiler self-hosting."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools/generators"))
from diagnostic_codes import CATALOG, registry, tables


def native_probe(messages, reasons):
    # Use the actual enum definition. Importing the pipeline would require
    # compiling the entire compiler to run this leaf-module test.
    frontend = (ROOT / "compiler/frontend/src/lib.ny").read_text()
    enum = frontend.split("pub copy enum CheckReason {", 1)[1].split("}", 1)[0]
    source = (ROOT / "compiler/driver/src/diagnostic_codes.ny").read_text()
    source = source.replace("import nylon_pipeline.CheckReason", "import std.io\ncopy enum CheckReason {" + enum + "}")
    yield source.replace("pub parent fn", "fn")
    yield f'static SAMPLES: [read Text from static; {len(messages)}] = ['
    yield ',\n'.join(json.dumps(m, ensure_ascii=False) for m in messages)
    yield ''']
fn sample(i: usize): read Text from static {
    unsafe { read *core.ptr.from_ref(SAMPLES[i]) }
}
fn main(): i32 {
    for i in 0usize..CODES.len() {
        let key = at(i)
        if canonical(key).as_bytes() != key.as_bytes() { return 1 }
        io.print(explanation(key))
        io.print("\\n")
    }
    for i in 0usize..SAMPLES.len() {
        io.print(lookup("type", sample(i)))
        io.print("\\n")
    }
'''
    for name, _, message in reasons:
        yield f'    io.print(code(CheckReason.{name}, "feature", "{message}"))'
        yield '    io.print("\\n")'
    yield '    0\n}'


CPP = r'''
#include "diagnostics/codes.h"
#include <iostream>
#include <string>
int main() {
  std::string key;
  while (std::getline(std::cin, key) && !key.empty())
    std::cout << nylon::catalogExplanation(key) << '\n';
  while (std::getline(std::cin, key))
    std::cout << nylon::catalogCode("type", key) << '\n';
}
'''


def verify(label, actual, expected):
    lines = actual.splitlines()
    if len(lines) != len(expected):
        raise SystemExit(f"{label} returned {len(lines)} results, expected {len(expected)}")
    for (key, value), result in zip(expected, lines):
        if value != result:
            raise SystemExit(f"{label} disagrees for {key!r}. Expected {value!r}, received {result!r}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compiler", default="nylon")
    parser.add_argument("--cxx", default=os.environ.get("CXX", "c++"))
    args = parser.parse_args()
    rows = registry(True)
    exact, patterns, _, descriptions = tables(rows)
    samples = exact + [(key.replace('*', 'sample42'), code) for key, code in patterns]
    messages = [key for key, _ in samples]
    explanations = [(code, desc) for (code, _, _), desc in zip(rows, descriptions)]
    reasons = [(name, code, "") for code, name, _ in CATALOG]
    reasons.extend((key[1:], code, "native semantic checking does not support this construct yet")
                   for code, _, key in rows if key.startswith('#'))
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        cpp = root / "probe.cpp"
        cpp.write_text(CPP)
        binary = root / "probe"
        subprocess.run([args.cxx, "-std=c++20", "-I", ROOT / "bootstrap", cpp,
                        ROOT / "bootstrap/source/catalog.cpp", "-o", binary], check=True)
        packet = "\n".join([code for code, _ in explanations] + [""] + messages) + "\n"
        verify("bootstrap", subprocess.check_output([binary], input=packet, text=True),
               explanations + samples)
        native = root / "probe.ny"
        native.write_text("\n".join(native_probe(messages, reasons)))
        verify("native", subprocess.check_output([args.compiler, "run", native], text=True),
               explanations + samples + [(name, code) for name, code, _ in reasons])
    print(f"Verified {len(rows)} explanations, {len(exact)} exact messages, "
          f"{len(patterns)} templates and {len(reasons)} typed reasons")


if __name__ == "__main__":
    main()
