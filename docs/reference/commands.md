# Compiler commands and diagnostics

For the options exposed by the installed compiler, consult `nylon --help`. The driver accepts a subcommand followed by inputs and options. `nylon --version` prints the compiler version. For commands accepting a package input, omitting it selects the current package.

## Command forms

| Invocation | Effect |
| --- | --- |
| `nylon check [INPUT]` | Check a file or package |
| `nylon build [INPUT] -o FILE` | Compile and name the output |
| `nylon run [INPUT] -- ARGS...` | Build and run, forwarding arguments after `--` |
| `nylon test [INPUT]` | Run selected tests and source documentation examples |
| `nylon bench [INPUT]` | Run benchmarks |
| `nylon fmt FILE... --check` | Report formatting differences without rewriting files |
| `nylon lint [INPUT]` | Report lint diagnostics |
| `nylon doc [PATH...] -o DIR` | Generate an HTML API site from source |
| `nylon clean [DIR] --dry-run` | Preview package output removal |

Square brackets here mark optional arguments. `-o` can be omitted to use the command’s default output. Omitting `--check` from `fmt` writes the formatted files. Omitting `--dry-run` from `clean` permits removal.

## Profiles and diagnostics

`--profile debug` enables ordinary overflow checks by default. `--profile release` disables them by default. `--overflow-checks on` or `off` overrides the profile setting. `-g` requests debug information separately. Required [constant evaluation](constants.md) always checks overflow.

```sh
nylon check src/main.ny
nylon build src/main.ny --profile debug -g -o desk
nylon run src/main.ny -- requests.txt
```

A diagnostic such as `error[parse]` identifies a category. Read its primary source location and related spans together. A program that checks successfully may still fail during native linking. A nonzero status from `run` can also come from the executed program.

See [packages](packages.md), [test selection](testing.md) and [debugging](editor.md).

## Structural lints

Run `nylon lint .` from a package directory or supply a single source file.
Each rule reports the measured value and the threshold it exceeded. A denied
finding gives the command a failing exit status.

| Rule | Warn above | Deny above |
| --- | ---: | ---: |
| `file-length` | 500 lines | 800 lines |
| `function-length` | 50 lines | 100 lines |
| `nesting-depth` | 4 levels | 5 levels |
| `parameter-count` | 6 parameters | 8 parameters |
| `cyclomatic-complexity` | 15 | 25 |

A 50-line function passes the length check, a 51-line function warns and a
101-line function fails. Physical lines include blank lines and comments within
the measured span. A final newline ends the last line. The file count uses the
original source before macro expansion.

Functions, methods, constructors, destructors and closures are measured
independently. A closure occupies lines in the enclosing function, but its
branches and parameters count only toward the closure. Count explicit
parameters, excluding generic parameters and implicit receivers.

- Nesting increases inside `if`, `match`, loops and `let else`. An `else if`
  continues the chain at the same depth. Plain blocks add no level.
- Complexity starts at one. Add one per `if`, loop, `let else`, match guard,
  `&&`, `||` and `??`. Add one for each match arm or comma-separated
  condition after the first. For example, a function containing only
  `if a && b { 1 } else { 0 }` scores three.

### Adjust severity

```sh
nylon lint . --deny function-length
nylon lint . --warn file-length --format json
nylon lint . --allow warnings --deny nesting-depth
```

An explicit level replaces the default severity above the warning threshold.
For example, `--warn file-length` also downgrades files over 800 lines.
A rule-specific option takes precedence over the group selector `warnings`.
A declaration attribute such as `@allow(parameter_count)` takes precedence
over command-line settings for that declaration. Set file length policy on
the command line.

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
