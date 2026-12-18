# Editor support and debugging

`nylon lsp` starts a language server over standard input and output. Messages use JSON-RPC with LSP `Content-Length` framing. Source positions use UTF-16 code units. A character above U+FFFF occupies two such units even when it appears as one symbol.

## Analysis context

```sh
nylon lsp --target x86_64-unknown-linux-gnu
```

`--library-dir DIR` selects a library location. `--target TRIPLE` sets the target context. `--freestanding` selects a freestanding environment. Use the same target and library as the command-line build when comparing diagnostics.

Open documents support full and ranged text changes. Published diagnostics reflect the in-memory text. A command-line invocation reads the saved file. On incomplete input, navigation can use a token index even when the source cannot be compiled. Check the proposed edits before applying a rename that crosses module boundaries.

Parameter rename includes named arguments when their callee resolves to the declaration. If a named-argument call could refer to multiple declarations, rename is rejected instead of editing a possibly unrelated call. The error identifies the call and up to eight declaration locations with one-based UTF-16 positions, along with the total number of declarations; disambiguate the call before retrying.

## Debug information

```sh
nylon build main.ny --profile debug -g -o app
```

The profile and debug information are separate choices. `-g` requests metadata for source-level debugging. The debug profile alone does not imply it. Debug formats and debugger support depend on the selected [platform](platforms.md). Optimized code may combine source operations or eliminate local storage.

To reproduce a location reported by a debugger, use the executable, debug data and source revision from the same build. Rebuilding only the source file while inspecting a previous executable can leave line mappings stale.

## Related material

[`compiler/editor`](../../compiler/editor)

[Language reference](README.md)
