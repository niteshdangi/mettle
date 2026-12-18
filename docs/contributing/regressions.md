# Write a compiler regression case

Choose a case by the behavior a user can observe. An accepted program with the wrong answer belongs in [run cases](../../tests/source/run). A program that should be rejected belongs in [fail cases](../../tests/source/fail). Package resolution, multi-process behavior and editor interactions have their own [harnesses](../../tests/harness).

## Reproduce a single case

The commands below assume an existing Linux x86-64 Release seed build. Run them at the repository root. The compiler binary’s build configuration and the profile of a program it compiles are separate choices.

```sh
compiler=build/linux-x86_64/Release/nylon
python3 tests/harness/source.py run "$compiler" build/cases/snapshot \
    --filter '^borrow-copy-snapshot$' -j 1
python3 tests/harness/source.py fail "$compiler" build/cases/receiver \
    --filter '^activation-conflicts-with-read$' -j 1
```

The filter matches the filename without `.ny`. Anchoring both ends selects that exact stem. Confirm that the intended case ran. A run case normally runs under both debug and release profiles. A failure before the compiler starts, such as a missing runtime archive, says nothing about the expected program behavior.

## Check observable behavior

A source case is one standalone program under `tests/source/run/<feature>/`. The runner reads directives from the leading comment lines. Here is a complete case for a half-open range.

```nylon
// expect-stdout: "2\n3\n"
fn main(): i32 {
    for n in 2..4 {
        std.io.print(f"{n}\n")
    }
    0
}
```

The output includes the final newline. Printing only the number of iterations would also accept a loop that visited 3 and 4. Choose evidence that distinguishes the failure you are trying to catch.

| Directive | Use |
| --- | --- |
| `expect-exit` | Expected process status, zero by default, or `trap` for an abort |
| `expect-exit-debug`, `expect-exit-release` | Profile-specific expectations when the language rule differs |
| `expect-stdout` | Exact standard output as a JSON string |
| `expect-stderr` | Required standard error substring as a JSON string |
| `profiles` | Explicit subset of `debug release` when a case applies only to that subset |

## Check a rejection

A fail case records the phase, source location and a stable piece of diagnostic text. The [receiver conflict](../../tests/source/fail/ownership/activation-conflicts-with-read.ny) uses this directive.

```text
// expect-error: ownership 3:27 live read loan
```

All three parts must match one diagnostic. The comment itself counts as a source line. If you reformat the fixture, check the operation at the new position before changing the expectation. A parser error on a preceding line cannot stand in for the intended ownership error.

The runner also checks that rejection returns status 1 and preserves a pre-existing output file. Use `expect-error-source` when the error belongs to an imported source. Pin the total diagnostic count only when the count itself matters, for example when preventing a cascade of duplicate diagnostics.

## Pair it with a nearby valid program

For the conflicting read, copy the integer into a separate local before calling the mutable method. The [book example](../book/borrowing.md#when-two-arguments-overlap) shows the change. If the compiler rejects both forms, the fix is too broad. If it accepts both, the unsafe overlap remains.

Record the revision, exact compiler or [stage](../internals/stages.md), target, command and observed result before and after the change. Identify any checks you could not run. Use the [validation table](code-quality.md#7-required-validation-by-change) to choose broader coverage.

[Source runner](../../tests/harness/source.py) · [Contributing](README.md)
