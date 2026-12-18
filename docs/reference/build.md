# Build scripts and caching

A package declares a host program with a `build` section in `nylon.pkg`.

```text
build {
    script: "build.ny"
}
```

The program runs in its package directory before consumers compile. It has ordinary host permissions. Checking or building a package with host tools can therefore execute code from its dependencies.

## Inputs and output

`NYLON_PACKAGE_DIR`, `NYLON_PACKAGE_NAME` and `NYLON_PACKAGE_VERSION` identify the package. `NYLON_OUT_DIR` names the generated output directory. `NYLON_TARGET`, `NYLON_PROFILE` and `NYLON_FEATURES` describe the compilation context. A script runs on the host even during cross-compilation.

Directives are individual standard-output lines. Unknown `nylon:` directives are errors. Ordinary output has no directive effect.

| Example | Effect |
| --- | --- |
| `nylon:module=tables=tables.ny` | Mount generated source as a root module |
| `nylon:feature=fast` | Enable a configuration feature for this package |
| `nylon:link-lib=m` | Request a native library |
| `nylon:rerun-if-changed=data.txt` | Declare a file input |
| `nylon:rerun-if-env-changed=MODE` | Declare an environment input |

## Reuse

Generated files participate in dependency analysis by content. Changes in target, compiler, profile, features or relevant source inputs can invalidate an earlier result. A lockfile fixes dependency selections. It cannot reproduce an unrecorded network response or clock reading.

Use `--explain` to inspect build decisions. `nylon clean --dry-run` previews removal of package outputs. Clearing a separate cache requires explicitly selecting it with `--cache-dir DIR`. See [package identity](packages.md).

## Related material

[tooling and packages](../../spec/tooling-and-packages.md) · [`tests/packages/build-script`](../../tests/packages/build-script)

[Language reference](README.md)
