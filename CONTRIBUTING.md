# Contributing to nylon

## Getting started

For a bug, start with the smallest program that reproduces it. Include the
command you ran, what happened and what you expected. For a language or public
API change, open an issue with an example of how callers would use it and
explain how the change affects existing programs.

Follow the [build guide](docs/contributing/build.md) to set up a compiler.
For documentation edits, go straight to [Documentation](#documentation).

## Making changes

Create a branch from `main`. Use the [native compiler package map](docs/contributing/native-compiler.md#packages-and-responsibilities)
to find the component responsible for the behavior. For a library change,
start with the public declaration in [library/](library/).

Keep related interface changes and their callers together. Leave unrelated
refactoring for a separate pull request. Follow the [code quality standard](docs/contributing/code-quality.md)
and check language behavior against the [reference](docs/reference/README.md).

## Testing

[Find a similar test](docs/contributing/README.md#choose-the-evidence-for-a-change)
and run it with the compiler you changed. For a bug fix, add a
[regression case](docs/contributing/regressions.md) that fails before the fix
and passes afterwards. If the compiler rejects a program, check that it flags
the intended operation for the right reason.

Use the [validation table](docs/contributing/code-quality.md#7-required-validation-by-change)
to select additional checks. The [build guide](docs/contributing/build.md#contributor-checks)
lists the commands.

## Documentation

Update the relevant rules and examples when behavior changes. Document public
APIs in source comments. Follow the [writing guide](docs/contributing/writing.md)
to check links and examples, including programs that should fail to compile.

## Submitting a pull request

Open a pull request against `main`. Link the issue if there is one, describe
the change from the caller’s perspective and include a before-and-after example
when it helps explain the result.

List the checks you ran and their results. For compiler changes, include the
[compiler stage](docs/internals/stages.md), configuration, host and target.
Mention any required checks you skipped and why.
