# Compiler commands and diagnostics

For the options exposed by the installed compiler, consult `nylon --help`. The driver accepts a subcommand followed by inputs and options. `nylon --version` prints the compiler version. For commands accepting a package input, omitting it selects the current package.

## Command forms

Run `nylon run --help` or `nylon build --help` for usage and an example, even outside a package. Both accept `-h`.

| Invocation | Effect |
| --- | --- |
| `nylon --explain CODE` | Explain a diagnostic without opening a package |
| `nylon check [INPUT]` | Check a file or package |
| `nylon check [INPUT] --report-gaps` | Continue through independent lowering and borrow failures |
| `nylon build [INPUT] -o FILE` | Compile and name the output |
| `nylon run [INPUT] -- ARGS...` | Build and run, forwarding arguments after `--` |
| `nylon test [INPUT]` | Run selected tests and source documentation examples |
| `nylon bench [INPUT]` | Run benchmarks |
| `nylon fmt FILE... --check` | Report formatting differences without rewriting files |
| `nylon lint [INPUT]` | Report lint diagnostics |
| `nylon doc [PATH...] -o DIR` | Generate an HTML API site from source |
| `nylon clean [DIR] --dry-run` | Preview package output removal |

Square brackets here mark optional arguments. `-o` can be omitted to use the command’s default output. Omitting `--check` from `fmt` writes the formatted files. Omitting `--dry-run` from `clean` permits removal.

`nylon check [INPUT] --report-gaps` opts into continued checking after independent lowering
and borrow failures. It reports each failure and each borrow lowering gap at its source
location using ordinary diagnostics; a gap is still an error, not a successful check.
It also reports borrow failures after an initialization failure, without replacing the
first failure's exit status. Without this option, the first lowering or borrow failure
is reported as usual. The option applies to files and packages and does not change
`build`, `run`, or `test`.

## Standalone entry points

A standalone source file can be checked without `main`. Standalone `--emit llvm`,
`--emit ir` and `--emit object` also accept files without `main`. If a root
`main` is present, these commands still validate it and retain it as the entry;
an invalid `main` remains an error. A standalone executable build and `run`
still require a valid `main`. It takes no parameters and returns `Unit` or `i32`,
explicitly or by inference. Normal completion returns zero for `Unit` and the
returned integer for `i32`. An unhandled typed failure is invalid at entry.

Use `--entryless` (also spelled `--no-entry`) with standalone `check` or a
non-executable `build` to explicitly suppress entry selection, even when the
file defines `main`. It does not make an executable build entryless. Package
entries retain their manifest-selected behavior: library entries already omit
the entry requirement, and executable entries still require `main`.

```sh
nylon check helpers.ny
nylon build helpers.ny --emit object -o helpers.o
nylon build helpers.ny --emit llvm --entryless -o helpers.ll
```

## Profiles and diagnostics

`--profile debug` enables ordinary overflow checks by default. `--profile release` disables them by default. `--overflow-checks on` or `off` overrides the profile setting. `-g` requests debug information separately. Required [constant evaluation](constants.md) always checks overflow.

```sh
nylon check src/main.ny
nylon build src/main.ny --profile debug -g -o desk
nylon run src/main.ny -- requests.txt
```

A diagnostic such as `error[parse]` identifies a category. Read its primary source location and related spans together. A program that checks successfully may still fail during native linking. A nonzero status from `run` can also come from the executed program.

See [packages](packages.md), [test selection](testing.md) and [debugging](editor.md).

## Diagnostic codes

A code identifies the same kind of error across both compilers. Source locations, names and wording can change while the code stays the same. For example, assigning twice to an immutable local produces a diagnostic like this.

```text
seats.ny:3:5: error[type]: cannot assign immutable binding 'booked' more than once [N0001]
    booked += 3
    ^
seats.ny:2:5: note: declared immutable here
    let booked = 8
    ^
```

Use `nylon --explain N0001` anywhere to read the reason and possible repairs. The separate command `nylon build --explain` still reports [cache decisions](build.md). The language server uses the same identifiers in its diagnostic `code` field. Diagnostics outside this table retain their category.

| Code | Meaning |
| --- | --- |
| `N0001` | Reassignment of an immutable binding |
| `N0002` | Read before definite initialization |
| `N0003` | Use after a possible move |
| `N0004` | Conflict with a live read loan |
| `N0005` | Conflict with a live exclusive loan |
| `N0006` | Missing executable entry point |
| `N0007` | Invalid parameters or return type on `main` |
| `N0008` | Unhandled typed failure on `main` |
| `N0009` | Unresolved or inaccessible function |
| `N0010` | Unresolved value |
| `N0011` | Unknown field |
| `N0012` | Unknown loop label |
| `N0013` | Write to immutable static storage |
| `N0014` | Mutable borrow of immutable static storage |

When a move or a borrow has a known origin, the compiler can point to it in a separate source note. [Book checks](../book/README.md#check-a-chapter-from-the-repository) can require a code on a particular line without matching the English message.

## Isolate a failure

From a package containing `src/main.ny`, use a fresh output name and stop at the first command that fails. These commands assume a Bash shell.

```sh
nylon check . &&
nylon build . -o desk-debug -g &&
./desk-debug requests.txt
```

| First failure | What to inspect |
| --- | --- |
| `check` | Manifest location, dependency resolution and the first [compiler diagnostic](../errors/README.md) |
| `build` | Target tools, object generation, runtime and foreign symbols |
| `./desk-debug` | Program arguments, working directory, input permissions and the exit value of `main` |

The `&&` operators prevent an old executable from running after a failed build. To pass a program option such as `--help` through the driver, use `nylon run . -- --help`. Without the separator, the driver can interpret the option itself.

## Choose the input

Use a file for a self-contained example. Use the package directory when the manifest selects the entry or supplies dependencies. A path ending in `src/main.ny` identifies a source file even when you happen to be inside a package.

- [Lock dependency selection](packages.md#locking) with `--locked`, `--offline` or `--frozen`.
- [Select tests and documentation examples](testing.md) before running a whole suite.
- [Generate the API](../api/README.md) for the same sources you build.

## Related material

[`compiler/driver`](../../compiler/driver)

## In the book

- [Installation](../book/installation.md)

[Language reference](README.md)
