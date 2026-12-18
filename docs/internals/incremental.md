# Investigate a stale build

A repeated build can reuse checked declarations, compiled code or a linked artifact. A wrong answer after an edit does not identify which of those results was reused. Keep the old and new inputs small enough that you can predict the answer by hand.

## When reuse is valid

A cache hit requires compatible compiler, host, target, SDK and build policy inputs. Include source dependencies, observed environment values and paths that affect the result. An editor can reuse CLI results only under the same conditions.

Publish complete entries atomically. A materialized output must never allow a caller to modify a shared blob. Recover from corrupt entries by discarding and regenerating them. Apply byte and age limits only to entries outside active build leases and offline pins. Count separate debug files toward the budget. Eviction can change build time, but must preserve overflow behavior, panic strategy, specialization and ABI.

## Separate a stale executable from stale compilation

Use a scratch directory with a file named `revision.ny`.

```nylon
fn revision(): i32 { 1 }

fn main(): i32 {
    let n = revision()
    std.io.print(f"Revision {n}\n")
    0
}
```

Choose a compiler path and keep that binary, the profile and the working directory fixed. These commands use the seed driver’s cache controls.

```sh
compiler=$(command -v nylon)
cache=$(mktemp -d)
"$compiler" build revision.ny --cache-dir "$cache" --explain -o before &&
    ./before
```

Change only the body of `revision` to return 2. Keep the same source path. Use separate output names and execute each binary only if its own build succeeded.

```sh
"$compiler" build revision.ny --cache-dir "$cache" --explain -o after &&
    ./after
"$compiler" build revision.ny --no-cache -o independent &&
    ./independent
```

`before` should still report 1. Both new executables should report 2. Preserve the explanation output and the private cache until the discrepancy is understood. A change in output name can affect publication decisions. If the problem occurs only when overwriting a particular file, repeat the experiment with a fixed output path and record each successful result immediately.

| Observation | What to investigate |
| --- | --- |
| Only the old executable reports 1 | Verify the path used by the original launcher or debugger. |
| The cached build reports 1 and the independent build reports 2 | Identify which cached result still reflects the old input. |
| Both new builds report 1 | Check the selected source, generated inputs and compiler stage before attributing the failure to cache reuse. |
| A build fails but an old executable remains | Keep the failing diagnostic. The previous output is not evidence of a successful rebuild. |

## Follow dependencies across packages

The [path dependency fixture](../../tests/packages/path-dependency) has a three-package chain. A change in the leaf can affect callers in different ways.

- A private function body can change the final executable while leaving its public signature unchanged.
- Changing a public result type can invalidate a caller’s type checking even if the caller’s source bytes stay the same.
- A constant used as an array length affects type identity and layout. A caller can depend on its value as well as its declaration.
- Adding a previously missing name can change a failed lookup into a successful one. Recording only successful lookups misses this dependency.

An unchanged signature can justify reuse of a caller’s checked body while the final program still needs updated code. Compare the semantic result, emitted code and published artifact separately. For a generated module, first establish that the build script observed the edit and produced the expected bytes.

[Incremental compilation contract](../contributing/native-compiler.md#incremental-compilation) · [Build script inputs](../reference/build.md) · [Compiler internals](README.md)
