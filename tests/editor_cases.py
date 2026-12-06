import json
import os
import re
import select
import shutil
import subprocess
import sys
import time
from pathlib import Path
import package_support as support
import processes
from package_support import edit, exit_code, invoke, packages

class LanguageClient:
    """Drives `mettle lsp` with Content-Length framed JSON-RPC."""

    def __init__(self):
        self.process = subprocess.Popen(
            [str(support.mettle), "lsp"], stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0,
            start_new_session=os.name == "posix")
        os.set_blocking(self.process.stdin.fileno(), False)
        self.buffer = bytearray()
        self.next_id = 0

    def __enter__(self):
        try:
            reply = self.request("initialize", {
                "processId": None, "rootUri": None, "capabilities": {}})
            assert "result" in reply, reply
            self.notify("initialized", {})
            return self
        except BaseException:
            processes.kill(self.process)
            self.process.communicate()
            raise

    def __exit__(self, kind, value, traceback):
        try:
            if kind is None:
                assert "result" in self.request("shutdown", None)
                self.notify("exit", None)
                assert self.process.wait() == 0
        finally:
            processes.kill(self.process)
            self.process.communicate()

    def checked(self, path, text=None):
        uri = path.as_uri()
        contents = path.read_text() if text is None else text
        self.open(uri, contents)
        published = self.wait(
            lambda m: m.get("method") == "textDocument/publishDiagnostics"
            and m["params"]["uri"] == uri)["params"]["diagnostics"]
        assert published == [], f"{path}: {published}\n{contents}"
        return {"uri": uri}

    def close(self, document):
        self.notify("textDocument/didClose", {"textDocument": document})
        published = self.wait(
            lambda m: m.get("method") == "textDocument/publishDiagnostics"
            and m["params"]["uri"] == document["uri"])["params"]["diagnostics"]
        assert published == [], (document, published)

    def ready(self, stream, writing=False):
        select.select([] if writing else [stream], [stream] if writing else [], [])

    def send(self, message):
        body = json.dumps({"jsonrpc": "2.0", **message}).encode()
        pending = memoryview(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        while pending:
            self.ready(self.process.stdin, writing=True)
            try:
                written = os.write(self.process.stdin.fileno(), pending)
            except BlockingIOError:
                continue
            pending = pending[written:]

    def read(self, count):
        while len(self.buffer) < count:
            self.ready(self.process.stdout)
            data = os.read(self.process.stdout.fileno(), 65536)
            if not data:
                raise AssertionError("language server closed its output")
            self.buffer.extend(data)
        result = bytes(self.buffer[:count])
        del self.buffer[:count]
        return result

    def receive(self):
        length = None
        while True:
            line = bytearray()
            while not line.endswith(b"\n"):
                line.extend(self.read(1))
            line = line.strip()
            if not line:
                break
            name, _, value = line.decode().partition(":")
            if name.lower() == "content-length":
                if length is not None:
                    raise AssertionError("duplicate language-server Content-Length")
                length = int(value)
        if length is None or length < 0:
            raise AssertionError("invalid language-server Content-Length")
        return json.loads(self.read(length))

    def notify(self, method, params):
        self.send({"method": method, "params": params})

    def request(self, method, params):
        self.next_id += 1
        self.send({"id": self.next_id, "method": method, "params": params})
        return self.wait(lambda m: m.get("id") == self.next_id)

    def wait(self, accept):
        for _ in range(100):
            message = self.receive()
            if accept(message):
                return message
        raise AssertionError("expected message never arrived")

    def open(self, uri, text):
        self.notify("textDocument/didOpen", {"textDocument": {
            "uri": uri, "languageId": "mettle", "version": 1, "text": text}})


def language_server_imported_diagnostics():
    directory = support.evidence / "language-server-imported-diagnostics"
    directory.mkdir()
    dependency = directory / "dependency.mt"
    source = directory / "main.mt"
    source.write_text("module dependency;\nfn main(): i32 { dependency.first() + dependency.second() }\n")
    uri = source.as_uri()
    with LanguageClient() as client:
        for version, padding in enumerate(("", "\n\n\n"), 1):
            dependency.write_text(padding +
                                  "pub fn first(): i32 {\n    missing_first\n}\n"
                                  "pub fn second(): i32 {\n    missing_second\n}\n")
            if version == 1:
                client.open(uri, source.read_text())
            else:
                client.notify("textDocument/didChange", {
                    "textDocument": {"uri": uri, "version": version},
                    "contentChanges": [{"text": source.read_text() + "\n"}]})
            published = client.wait(
                lambda m: m.get("method") == "textDocument/publishDiagnostics"
                and m["params"]["uri"] == uri)["params"]["diagnostics"]
            for name, line in (("missing_first", 2), ("missing_second", 5)):
                expected = f"{dependency}:{line + padding.count(chr(10))}:5:"
                assert any(expected in item["message"] and name in item["message"]
                           for item in published), published


def language_server():
    broken = "file:///workspace/broken.mt"
    clean = "file:///workspace/clean.mt"
    client = LanguageClient()
    try:
        reply = client.request("initialize", {"processId": None,
                                              "rootUri": None,
                                              "capabilities": {}})
        capabilities = reply["result"]["capabilities"]
        assert capabilities["definitionProvider"], capabilities
        assert capabilities["referencesProvider"], capabilities
        assert capabilities["completionProvider"], capabilities
        assert capabilities["signatureHelpProvider"], capabilities
        assert capabilities["renameProvider"], capabilities
        client.notify("initialized", {})

        # An unknown name on the second line is reported at that identifier.
        client.open(broken, "fn main(): i32 {\n    missing_name\n}\n")
        published = client.wait(
            lambda m: m.get("method") == "textDocument/publishDiagnostics"
            and m["params"]["uri"] == broken)["params"]["diagnostics"]
        assert published, "expected a diagnostic"
        diagnostic = published[0]
        assert diagnostic["severity"] == 1, diagnostic
        assert diagnostic["range"]["start"] == {"line": 1, "character": 4}, \
            diagnostic
        assert diagnostic["range"]["end"] == {"line": 1, "character": 16}, \
            diagnostic

        with_help = "file:///workspace/let-mut.mt"
        client.open(with_help, "fn main() { let mut value = 1 }\n")
        published = client.wait(
            lambda m: m.get("method") == "textDocument/publishDiagnostics"
            and m["params"]["uri"] == with_help)["params"]["diagnostics"]
        assert any("help: use `var` for a mutable local binding"
                   in item["message"] for item in published), published

        readable = "file:///workspace/readable-types.mt"
        client.open(readable,
                    "type Record<T> { value: T }\n"
                    "fn accepts(value: Record<i32>) {}\n"
                    "fn main() {\n"
                    "    let value: Record<bool> = Record(true)\n"
                    "    accepts(value)\n"
                    "}\n")
        published = client.wait(
            lambda m: m.get("method") == "textDocument/publishDiagnostics"
            and m["params"]["uri"] == readable)["params"]["diagnostics"]
        assert any("expected Record<i32>, found Record<bool>" in item["message"]
                   for item in published), published

        # Incomplete source still produces diagnostics and keeps serving.
        client.notify("textDocument/didChange", {
            "textDocument": {"uri": broken, "version": 2},
            "contentChanges": [{"text": "fn main(): i32 {\n    let x =\n"}]})
        client.wait(
            lambda m: m.get("method") == "textDocument/publishDiagnostics"
            and m["params"]["uri"] == broken and m["params"]["diagnostics"])

        client.open(clean, "fn double(x: i32): i32 { x + x }\n"
                           "fn main(): i32 {\n"
                           "    let total = double(21)\n"
                           "    total - 42\n"
                           "}\n")
        published = client.wait(
            lambda m: m.get("method") == "textDocument/publishDiagnostics"
            and m["params"]["uri"] == clean)["params"]["diagnostics"]
        assert published == [], published

        floating = "file:///workspace/floating-constants.mt"
        client.open(floating,
                    "const BITS: u64 = f64.from_bits(0xfff0123456789abcu64).to_bits()\n"
                    "fn main(): i32 { if BITS == 0xfff0123456789abcu64 { 0 } else { 1 } }\n")
        published = client.wait(
            lambda m: m.get("method") == "textDocument/publishDiagnostics"
            and m["params"]["uri"] == floating)["params"]["diagnostics"]
        assert published == [], published
        client.notify("textDocument/didChange", {
            "textDocument": {"uri": floating, "version": 2},
            "contentChanges": [{"text":
                "const VALUE: f32 = f32.from_bits(1u64)\nfn main(): i32 { 0 }\n"}]})
        published = client.wait(
            lambda m: m.get("method") == "textDocument/publishDiagnostics"
            and m["params"]["uri"] == floating)["params"]["diagnostics"]
        assert any("expected u32, found u64" in item["message"]
                   for item in published), published

        document = {"uri": clean}
        found = client.request("textDocument/definition", {
            "textDocument": document,
            "position": {"line": 2, "character": 17}})["result"]
        assert found == [{"uri": clean, "range": {
            "start": {"line": 0, "character": 3},
            "end": {"line": 0, "character": 9}}}], found

        changes = client.request("textDocument/rename", {
            "textDocument": document,
            "position": {"line": 3, "character": 5},
            "newName": "sum"})["result"]["changes"]
        assert [(e["range"]["start"], e["range"]["end"], e["newText"])
                for e in changes[clean]] == [
            ({"line": 2, "character": 8}, {"line": 2, "character": 13}, "sum"),
            ({"line": 3, "character": 4}, {"line": 3, "character": 9}, "sum"),
        ], changes

        references = client.request("textDocument/references", {
            "textDocument": document,
            "position": {"line": 3, "character": 5},
            "context": {"includeDeclaration": True}})["result"]
        assert [ref["range"]["start"] for ref in references] == [
            {"line": 2, "character": 8},
            {"line": 3, "character": 4},
        ], references

        completions = client.request("textDocument/completion", {
            "textDocument": document,
            "position": {"line": 2, "character": 19}})["result"]
        assert any(item["label"] == "double" for item in completions), \
            completions

        refused = client.request("textDocument/rename", {
            "textDocument": document,
            "position": {"line": 3, "character": 5},
            "newName": "fn"})
        assert "error" in refused, refused

        symbols = client.request("textDocument/documentSymbol",
                                 {"textDocument": document})["result"]
        assert [s["name"] for s in symbols] == ["double", "main"], symbols

        inferred = "file:///workspace/inferred.mt"
        client.open(inferred, "fn inferred(value: i32) { value }\n"
                             "fn main(): i32 { inferred(1) }\n")
        client.wait(
            lambda m: m.get("method") == "textDocument/publishDiagnostics"
            and m["params"]["uri"] == inferred)
        inferred_hover = client.request("textDocument/hover", {
            "textDocument": {"uri": inferred},
            "position": {"line": 0, "character": 5}})["result"]
        assert ": i32" in inferred_hover["contents"]["value"], inferred_hover

        signature = "file:///workspace/signature.mt"
        client.open(signature,
                    "fn add(left: i32, right: i32): i32 { left + right }\n"
                    "fn main(): i32 { add(1, ) }\n")
        client.wait(
            lambda m: m.get("method") == "textDocument/publishDiagnostics"
            and m["params"]["uri"] == signature)
        help_result = client.request("textDocument/signatureHelp", {
            "textDocument": {"uri": signature},
            "position": {"line": 1, "character": 24}})["result"]
        assert help_result["activeParameter"] == 1, help_result

        pattern = "file:///workspace/pattern.mt"
        client.open(pattern, "fn main(): i32 { match 1 { value => value } }\n")
        client.wait(
            lambda m: m.get("method") == "textDocument/publishDiagnostics"
            and m["params"]["uri"] == pattern)
        pattern_references = client.request("textDocument/references", {
            "textDocument": {"uri": pattern},
            "position": {"line": 0, "character": 30},
            "context": {"includeDeclaration": True}})["result"]
        assert len(pattern_references) == 2, pattern_references

        assert "result" in client.request("shutdown", None)
        client.notify("exit", None)
        assert client.process.wait() == 0
    finally:
        processes.kill(client.process)
        client.process.communicate()


def lsp_position(text, offset):
    return {"line": text.count("\n", 0, offset),
            "character": offset - text.rfind("\n", 0, offset) - 1}


def lsp_word_ranges(text, word):
    return [{"start": lsp_position(text, match.start()),
             "end": lsp_position(text, match.end())}
            for match in re.finditer(r"\b" + re.escape(word) + r"\b", text)]


def checked_rename(client, path, text, position, ranges, new_name):
    document = client.checked(path, text)
    reply = client.request("textDocument/rename", {
        "textDocument": document, "position": position, "newName": new_name})
    context = f"{path}: rename at {position} to {new_name!r}\n{text}"
    assert "result" in reply and "error" not in reply, f"{context}\n{reply}"
    changes = reply["result"]["changes"]
    assert set(changes) == {document["uri"]}, changes
    edits = changes[document["uri"]]
    key = lambda item: (item["start"]["line"], item["start"]["character"])
    assert sorted((edit["range"] for edit in edits), key=key) == sorted(ranges, key=key), (
        context, ranges, edits)
    assert all(edit["newText"] == new_name for edit in edits), edits
    lines = text.splitlines(keepends=True)
    for item in sorted(edits, key=lambda e: key(e["range"]), reverse=True):
        start, end = item["range"]["start"], item["range"]["end"]
        first = sum(map(len, lines[:start["line"]])) + start["character"]
        last = sum(map(len, lines[:end["line"]])) + end["character"]
        text = text[:first] + item["newText"] + text[last:]
    renamed = support.evidence / "renamed.mt"
    renamed.write_text(text)
    invoke(["check", renamed])
    client.close(document)
    return text


def driver_rename_preserves_bindings():
    root = packages("driver-contracts")
    with LanguageClient() as client:
        for name, text in (
                ("rename-capture.mt", None),
                ("reverse-capture.mt",
                 "fn y(): i32 { 2 }\nfn choose(x: i32): i32 { x + y() }\n"
                 "fn main(): i32 { choose(1) }\n"),
                ("duplicate-parameter.mt",
                 "fn choose(x: i32, y: i32): i32 { x + y }\n"
                 "fn main(): i32 { choose(1, 2) }\n")):
            path = root / name
            text = path.read_text() if text is None else text
            document = client.checked(path, text)
            reply = client.request("textDocument/rename", {
                "textDocument": document,
                "position": lsp_word_ranges(text, "x")[0]["start"],
                "newName": "y"})
            assert "error" in reply and "result" not in reply, reply
            client.close(document)
        path = root / "rename-safe-shadow.mt"
        text = path.read_text()
        ranges = lsp_word_ranges(text, "x")
        renamed = checked_rename(client, path, text, ranges[0]["start"], ranges, "y")
        assert "{ let y = 2; y }" in renamed, renamed


def driver_conditional_pattern_rename():
    path = packages("driver-contracts/conditional-pattern-rename.mt")
    with LanguageClient() as client:
        for text in (
                path.read_text(),
                "fn main(): i32 { var result = 0; var next: i32? = present(42); "
                "while let present(value) = next { next = none; result = value }; "
                "result }\n",
                "fn main(): i32 { if let present(value) = present(42), "
                "value > 0 { value } else { 0 } }\n"):
            ranges = lsp_word_ranges(text, "value")
            checked_rename(client, path, text, ranges[-1]["start"], ranges, "item")


def driver_qualified_cross_file_rename():
    source = support.evidence / "main.mt"
    provider = support.evidence / "provider.mt"
    source.write_text("module provider;\nfn main(): i32 { provider.answer() - 42 }\n")
    provider.write_text("pub fn answer(): i32 { 42 }\n")
    paths = (source, provider)
    with LanguageClient() as client:
        documents = [client.checked(path) for path in paths]
        ranges = [lsp_word_ranges(path.read_text(), "answer")[0] for path in paths]
        expected = [{"uri": path.as_uri(), "range": span}
                    for path, span in zip(paths, ranges)]
        for document, span in zip(documents, ranges):
            params = {"textDocument": document, "position": span["start"]}
            refs = client.request("textDocument/references", {
                **params, "context": {"includeDeclaration": True}})["result"]
            assert len(refs) == 2 and all(site in refs for site in expected), refs
            reply = client.request("textDocument/rename", {
                **params, "newName": "result"})
            assert "result" in reply and "error" not in reply, reply
            changes = reply["result"]["changes"]
            assert set(changes) == {path.as_uri() for path in paths}, changes
            for path, span in zip(paths, ranges):
                assert changes[path.as_uri()] == [
                    {"range": span, "newText": "result"}], changes
    for path in paths:
        edit(path, "answer", "result")
    invoke(["check", source])


def driver_checked_methods_disambiguate():
    path = packages("driver-contracts/checked-method-identity.mt")
    text = path.read_text() + "fn other(): i32 { B().value() }\n"
    ranges = lsp_word_ranges(text, "value")
    with LanguageClient() as client:
        document = client.checked(path, text)
        for declaration, call in ((ranges[0], ranges[2]), (ranges[1], ranges[3])):
            found = client.request("textDocument/definition", {
                "textDocument": document, "position": call["start"]})["result"]
            assert found == [{"uri": path.as_uri(), "range": declaration}], found
            refs = client.request("textDocument/references", {
                "textDocument": document, "position": declaration["start"],
                "context": {"includeDeclaration": True}})["result"]
            expected = [{"uri": path.as_uri(), "range": r}
                        for r in (declaration, call)]
            assert len(refs) == len(expected) and all(r in refs for r in expected), refs
            hover = client.request("textDocument/hover", {
                "textDocument": document, "position": declaration["start"]})["result"]
            assert ": i32" in hover["contents"]["value"], hover
        other = support.evidence / "overlapping-method-spans.mt"
        other_text = text.replace("A().value()", "B().value()")
        client.checked(other, other_text)
        refs = client.request("textDocument/references", {
            "textDocument": document, "position": ranges[0]["start"],
            "context": {"includeDeclaration": True}})["result"]
        assert all({"uri": path.as_uri(), "range": r} in refs
                   for r in (ranges[0], ranges[2])), refs
        assert all({"uri": uri, "range": r} not in refs
                   for uri, sites in ((path.as_uri(), (ranges[1], ranges[3])),
                                      (other.as_uri(), ranges[2:]))
                   for r in sites), refs


def driver_generic_parameter_labels():
    path = packages("driver-contracts/generic-argument-label.mt")
    original = path.read_text()
    array = original.replace("identity<i32>(value: 42)",
                             "identity<[i32; 2]>(value: [21, 21])[0usize]")
    assert array != original
    with LanguageClient() as client:
        for text in (original, array):
            ranges = lsp_word_ranges(text, "value")
            checked_rename(client, path, text, ranges[0]["start"], ranges, "argument")


def driver_resident_commands():
    if not sys.platform.startswith("linux"):
        return
    directory = support.evidence / "resident"
    directory.mkdir()
    library = directory / "library" / "core"
    library.mkdir(parents=True)
    source = library / "module.mt"
    source.write_text("pub fn value(): i32 { 21 }\n")
    main = directory / "main.mt"
    main.write_text("fn helper(value: i32): i32 { value + 1 }\n"
                    "fn main(): i32 { core.value() - 21 }\n")
    flags = ["--library-dir", library.parent, "--explain"]
    try:
        first = invoke(["check", main, *flags])
        assert "resident compiler queryHits=0" in first, first
        main.write_text(main.read_text().replace("- 21", "- 22"))
        second = invoke(["check", main, *flags])
        assert re.search(r"resident compiler queryHits=[1-9]", second), second
        assert re.search(r"functionQueryHits=[1-9]", second), second
        stamp = source.stat()
        source.write_text(source.read_text().replace("21", "22"))
        os.utime(source, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        output = directory / "program"
        changed = invoke(["build", main, *flags, "-o", output])
        assert "resident compiler queryHits=0" in changed, changed
        assert exit_code(output) == 0
        expected = output.read_bytes()
        accepted = main.read_text()
        main.write_text('extern "C" { unsafe fn missing_resident_native(): i32; }\n'
                        'fn main(): i32 { unsafe { missing_resident_native() } }\n')
        invoke(["build", main, *flags, "-o", output], 1,
               ["error[link]", "undefined symbol: missing_resident_native"])
        assert output.read_bytes() == expected
        main.write_text(accepted.replace("core.value() - 22",
                                         "helper(core.value()) - 23"))
        invoke(["build", main, *flags, "-o", output])
        assert exit_code(output) == 0
        expected = output.read_bytes()
        invoke(["build", main, *flags, "--standalone", "-o", output])
        assert output.read_bytes() == expected
        invoke(["serve", "--stop"])
        restarted = invoke(["check", main, *flags])
        assert "resident compiler queryHits=0" in restarted, restarted
    finally:
        invoke(["serve", "--stop"])


def driver_resident_context():
    if not sys.platform.startswith("linux"):
        return
    directory = support.evidence / "resident-context"
    directory.mkdir()
    source = directory / "main.mt"
    source.write_text('include!(env!("METTLE_RESIDENT_INPUT"));\n')
    included = directory / "included.mt"
    included.write_text("fn main(): i32 { 0 }\n")
    environment = {**os.environ, "METTLE_CACHE_DIR": str(support.evidence / "cache")}
    present = {**environment, "METTLE_RESIDENT_INPUT": str(included)}
    absent = {key: value for key, value in environment.items()
              if key != "METTLE_RESIDENT_INPUT"}
    arguments = [str(support.mettle), "check", str(source)]
    recreated = directory / "recreated"
    try:
        good = processes.run(arguments, text=True, capture_output=True, env=present)
        assert good.returncode == 0, good.stderr
        bad = processes.run(arguments, text=True, capture_output=True, env=absent)
        direct = processes.run([*arguments, "--standalone"], text=True,
                               capture_output=True, env=absent)
        assert bad.returncode == direct.returncode == 1
        assert (bad.stdout, bad.stderr) == (direct.stdout, direct.stderr)
        assert "METTLE_RESIDENT_INPUT" in bad.stderr, bad.stderr
        binary_environment = {**present, "METTLE_RESIDENT_UNUSED": os.fsdecode(b"\xff")}
        repeated = processes.run(arguments, text=True, capture_output=True,
                                 env=binary_environment)
        assert repeated.returncode == 0, repeated.stderr
        import resource

        def cpu_budget():
            resource.setrlimit(resource.RLIMIT_CPU, (10, 10))

        bounded = processes.run([*arguments, "--explain"], text=True,
                                capture_output=True, env=present,
                                preexec_fn=cpu_budget)
        assert bounded.returncode == 0, bounded.stderr
        assert "resident compiler " not in bounded.stderr, bounded.stderr
        processes.run([str(support.mettle), "serve", "--stop"], check=True, env=environment)
        clients = [subprocess.Popen(arguments, stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, env=present)
                   for _ in range(4)]
        for client in clients:
            out, err = client.communicate(timeout=60)
            assert client.returncode == 0, (out, err)
        for _ in range(2):
            shutil.rmtree(recreated, ignore_errors=True)
            recreated.mkdir()
            (recreated / "main.mt").write_text("fn main(): i32 { 0 }\n")
            relative = processes.run([str(support.mettle), "check", "main.mt"], text=True,
                                     capture_output=True, env=environment,
                                     cwd=recreated)
            assert relative.returncode == 0, relative.stderr
    finally:
        processes.run([str(support.mettle), "serve", "--stop"], check=True, env=environment)
        if recreated.is_dir():
            processes.run([str(support.mettle), "serve", "--stop"], check=True, env=environment,
                          cwd=recreated)


def driver_resident_cancellation():
    if not sys.platform.startswith("linux"):
        return
    source = support.evidence / "cancel.mt"
    source.write_text("fn main(): i32 { 0 }\n")
    linker = support.evidence / "waiting-linker"
    marker = support.evidence / "linker-pid"
    linker.write_text(
        f"#!{sys.executable}\n"
        "import os, pathlib, sys, time\n"
        "if '--version' in sys.argv:\n"
        "    print('resident cancellation fixture')\n"
        "else:\n"
        f"    pathlib.Path({str(marker)!r}).write_text(str(os.getpid()))\n"
        "    time.sleep(60)\n")
    linker.chmod(0o700)
    output = support.evidence / "cancel-output"
    output.write_bytes(b"preserved")
    environment = {**os.environ, "METTLE_CACHE_DIR": str(support.evidence / "cache")}
    client = subprocess.Popen(
        [str(support.mettle), "build", str(source), "--cc", str(linker), "-o", str(output)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=environment)
    try:
        deadline = time.monotonic() + 60
        while not marker.exists():
            assert client.poll() is None, client.communicate()
            assert time.monotonic() < deadline, "linker did not start"
            time.sleep(0.01)
        pid = int(marker.read_text())
        client.terminate()
        client.communicate(timeout=10)
        state = Path(f"/proc/{pid}/stat")
        while True:
            try:
                status = state.read_text().split(") ", 1)[1][0]
            except FileNotFoundError:
                break
            if status == "Z":
                break
            assert time.monotonic() < deadline, "cancelled linker is still running"
            time.sleep(0.01)
        assert output.read_bytes() == b"preserved"
        restarted = processes.run(
            [str(support.mettle), "check", str(source)], capture_output=True,
            env=environment)
        assert restarted.returncode == 0, restarted.stderr
    finally:
        if client.poll() is None:
            client.terminate()
            client.communicate(timeout=10)
        processes.run([str(support.mettle), "serve", "--stop"], check=True, env=environment)


def driver_noop_changes_keep_checked_index():
    path = packages("driver-contracts/noop-checked-index.mt")
    text = path.read_text()
    ranges = lsp_word_ranges(text, "value")
    with LanguageClient() as client:
        document = client.checked(path, text)
        params = {"textDocument": document, "position": ranges[-1]["start"]}

        def facts():
            refs = client.request("textDocument/references", {
                **params, "context": {"includeDeclaration": True}})["result"]
            expected = [{"uri": path.as_uri(), "range": r} for r in ranges]
            assert len(refs) == len(expected) and all(r in refs for r in expected), refs
            hover = client.request("textDocument/hover", params)["result"]
            assert "i32" in hover["contents"]["value"], hover
            return expected, hover

        original = facts()
        for version, changes in enumerate((
                [{"text": text}],
                [{"range": ranges[-1], "text": "value"}],
                [{"range": ranges[-1], "text": "other"},
                 {"range": ranges[-1], "text": "value"}]), 2):
            client.notify("textDocument/didChange", {
                "textDocument": {**document, "version": version},
                "contentChanges": changes})
            assert facts() == original
