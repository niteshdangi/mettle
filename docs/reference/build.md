# Build scripts and caching

A package declares a host program with a `build` section in `nylon.pkg`.

```text
build {
    script: "build.ny"
}
```

The program runs in its package directory before consumers compile. It has ordinary host permissions. Checking or building a package with host tools can therefore execute code from its dependencies.

## Inputs and output

`NYLON_PACKAGE_DIR`, `NYLON_PACKAGE_NAME` and `NYLON_PACKAGE_VERSION` identify the package. `NYLON_OUT_DIR` names the generated output directory. `NYLON_TARGET`, `NYLON_PROFILE` and `NYLON_FEATURES` describe the compilation context. A script runs on the host even during cross-compilation. For a target package, `NYLON_TARGET` is the selected target; for a host dependency, it is the host triple. Procedural macros always execute on the host. Use `NYLON_OUT_DIR` rather than assuming the output directory: target scripts use `build/nylon/out` on the host target, `build/nylon/targets/<triple>/out` for a different target, and host dependency scripts use `build/nylon/host/out`.

Directives are individual standard-output lines. Unknown `nylon:` directives are errors. Ordinary output has no directive effect.

| Example | Effect |
| --- | --- |
| `nylon:module=tables=tables.ny` | Mount generated source as a root module |
| `nylon:feature=fast` | Enable a configuration feature for this package |
| `nylon:link-lib=m` | Request a native library |
| `nylon:rerun-if-changed=data.txt` | Declare a file input |
| `nylon:rerun-if-env-changed=MODE` | Declare an environment input |

Host tools see only host dependencies and their script outputs. A target package's script-declared features and link libraries belong to its target context; they do not configure the package's procedural macro program. Link libraries are forwarded for target executables and shared libraries, not for object or static artifacts.

## Reuse

Generated files participate in dependency analysis by content. Changes in target, compiler, profile, features or relevant source inputs can invalidate an earlier result. Changing the ordered link-library declarations invalidates linked executable cache entries; object output ignores them. A lockfile fixes dependency selections. It cannot reproduce an unrecorded network response or clock reading.

Use `--explain` to inspect build decisions. `nylon clean --dry-run` previews removal of package outputs. Clearing a separate cache requires explicitly selecting it with `--cache-dir DIR`. See [package identity](packages.md).

## Related material

[`tests/packages/build-script`](../../tests/packages/build-script)

[Language reference](README.md)
