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

## Related material

[tooling and packages](../../spec/tooling-and-packages.md) · [`compiler/driver`](../../compiler/driver)

## In the book

- [Installation](../book/installation.md)

[Language reference](README.md)
