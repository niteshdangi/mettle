import re
from pathlib import Path

def run_unicode(evidence, seed, ucd_dir, run, digest):
    native = str(Path(seed).resolve())
    evidence["scope"] = "Unicode 16.0 NFC conformance, exhaustive XID scalar comparison and token/parser identity integration"
    evidence["seed_sha256"] = digest(native)
    data = Path(ucd_dir).resolve()
    inputs = {"NormalizationTest.txt": "d811971453e7075e1ad56fb1b301eece5aa80757b81f6156e74a1bfb3ae5ceb1",
              "DerivedCoreProperties.txt": "39d35161f2954497f69e08bdb9e701493f476a3d30222de20028feda36c1dabd"}
    for name, expected in inputs.items():
        assert digest(data / name) == expected, name + ": not the pinned Unicode 16.0 input"
    actual = run([native, str(data / "NormalizationTest.txt"), str(data / "DerivedCoreProperties.txt")])
    match = re.fullmatch(r"normalization (\d+)\nxid 1114112\nnfc-singletons 1112064\nintegration passed\n", actual.stdout)
    assert match and int(match[1]) == 19965, actual.stdout
    assert not actual.stderr, actual.stderr
    evidence["cases"].append({"name": "unicode-conformance", "normalization_rows": int(match[1]),
                              "xid_codepoints": 1114112, "nfc_scalar_coverage": 1112064, "inputs": inputs})
