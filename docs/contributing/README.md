# Contributing

Start with the [repository contribution instructions](../../CONTRIBUTING.md) and [code quality standard](code-quality.md). The [build instructions](../../README.md#building-the-compiler) describe the host environment and toolchain.

## Start with a reproducible case

[Write a compiler regression case](regressions.md) explains how to select a single fixture, specify expected output and check the location of a rejection. When comparing compiler binaries, record [which stage produced each one](../internals/stages.md).

## Choose the evidence for a change

| Change | Relevant contract | Where to look for a similar case |
| --- | --- | --- |
| Syntax or name lookup | [Grammar](../../spec/language-grammar.md) | [Accepted](../../tests/source/run) and [rejected](../../tests/source/fail) source programs |
| Ownership, inference or cleanup | [Semantic rules](../../spec/semantic-rules.md) | [Conformance cases](../../tests/conformance) and [compiler tests](../../tests/compiler) |
| Library behavior | [Library source](../../library) | [Library tests](../../tests/library) |
| Memory or thread behavior | [Memory and concurrency](../../spec/memory-and-concurrency.md) | [Runtime tests](../../tests/runtime) |
| Package resolution or CLI behavior | [Tooling and packages](../../spec/tooling-and-packages.md) | [Package fixtures](../../tests/packages) and [driver cases](../../tests/harness/driver_cases.py) |
| Native compiler behavior | [Native compiler](native-compiler.md) | [Self-hosting tests](../../tests/selfhost) |
| Documentation | [Writing documentation](writing.md) | [Source examples and doctests](../guides/documentation.md) |

## Describe the boundary

A useful regression case records the smallest input that exhibits the problem and the observable result. For a rejection, identify the phase and the source operation responsible. Include a nearby valid case when an overly broad rejection could otherwise pass.

For example, the [receiver conflict](../../tests/source/fail/ownership/activation-conflicts-with-read.ny) must fail because the argument is a live view into the receiver. The [nearby valid case](../book/borrowing.md#when-two-arguments-overlap) uses an independent integer. Both parse successfully. A parser failure would tell us nothing about the borrow rule.

Use the [validation requirements for the change](code-quality.md#7-required-validation-by-change) and [local checks](../../CONTRIBUTING.md#local-checks) to select the relevant checks. Report what ran, the host and target, and any known failing case that remains.

## Architecture

- [Find the component responsible](../internals/README.md)
- [Compiler, runtime and library architecture](compiler-architecture.md)
- [Bootstrap compiler](bootstrap-compiler.md)
- [Native compiler](native-compiler.md)

[nylon documentation](../README.md)
