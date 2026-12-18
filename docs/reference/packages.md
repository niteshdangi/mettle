# Packages, manifests and dependencies

A package directory contains `nylon.pkg`. The manifest selects its entry, dependencies and features. A standalone source file can be checked without a manifest. Package names and dependency aliases supply roots for [module paths](modules.md).

## Manifest

```text
name: "desk"
version: "0.1.0"
dependencies {
    booking: "../booking"
}
```

| Key | Meaning |
| --- | --- |
| `name`, `version` | Package identity and semantic version |
| `nylon-version` | Minimum compiler version |
| `kind` | `"executable"` by default, or `"library"` |
| `entry` | Source path or map of named entries |
| `dependencies` | Dependencies of ordinary target code |
| `dev-dependencies` | Root test and benchmark dependencies |
| `build-dependencies` | Host dependencies of build programs |
| `features` | Named combinations of features and optional dependencies |

The default executable entry is `src/main.ny`. A library defaults to `src/lib.ny`. An entry map requires `main`, allows at most one library and cannot be combined with root `kind` or `emit`. Select another entry with `--entry NAME`. Unknown manifest keys are errors.

## Resolution

A relative path starts at the declaring manifest directory. The example imports the sibling package through `import booking`. Version requirements select registry packages. Git dependencies can select a revision, tag or branch. The dependency alias determines the spelling in source independently of its origin.

An optional dependency can be activated through a feature. `dep:x` enables dependency `x` and `x/f` requests its feature `f`. Host and target contexts are resolved separately. Development dependencies cannot be optional.

## Locking

`nylon.lock` records resolved identities and checksums. Ordinary resolution can update it. An immutable source checksum mismatch is an error. Changing a local path dependency can require a lock update.

| Option | Restriction |
| --- | --- |
| `--locked` | Reject a missing lock or a required change |
| `--offline` | Resolve Git sources from locally available commits without fetching |
| `--frozen` | Require both locked and offline operation |

A locked dependency graph alone does not constrain the host capabilities of [build scripts](build.md).

## Which lock policy applies?

| Situation | Ordinary | `--locked` | `--offline` | `--frozen` |
| --- | --- | --- | --- | --- |
| Lock missing, inputs available locally | May create | Reject | May create | Reject |
| Lock matches, required Git commit absent locally | May fetch | May fetch | Reject | Reject |
| Selection must change, all inputs available locally | May update | Reject | May update | Reject |
| Lock matches and all inputs are local | Reuse | Reuse | Reuse | Reuse |

The table assumes compatible versions and valid checksums. A missing local checkout and a mismatched checksum are different failures. Fetching a missing commit can supply the first. Investigate a checksum mismatch before trusting the source.

## Follow a dependency from import to disk

For the example manifest in `/work/desk/nylon.pkg`, the dependency path resolves to `/work/booking`. Its own manifest selects the library entry, normally `/work/booking/src/lib.ny`. The directory from which the driver was invoked does not change that calculation.

If `import booking` resolves but a function is inaccessible, check its visibility and re-exports. Changing the lockfile cannot make a private declaration public. See [the two-package walkthrough](../guides/packages.md).

## Related material

[`compiler/packages`](../../compiler/packages)

## In the book

- [Packages and dependencies](../book/packages.md)

[Language reference](README.md)
