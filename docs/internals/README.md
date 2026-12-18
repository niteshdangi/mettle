# Compiler internals

The repository has two compiler implementations. The [bootstrap compiler](../contributing/bootstrap-compiler.md) is the C++ seed in [bootstrap/](../../bootstrap). The [native compiler](../contributing/native-compiler.md) is written in nylon under [compiler/](../../compiler). The [architecture contract](../contributing/compiler-architecture.md) describes the responsibilities shared by both.

## Which document answers the question?

| Question | Evidence |
| --- | --- |
| What must a compiler phase preserve? | The [architecture contract](../contributing/compiler-architecture.md) defines required behavior. |
| Where can I trace a compiler operation? | Use the [seed component map](../contributing/bootstrap-compiler.md) or [native package map](../contributing/native-compiler.md#packages-and-responsibilities) to find the source. Check the relevant [regression case](../contributing/regressions.md) with the exact compiler stage in question. |
| How does the compiler preserve type identity? | [Type identity and layout](type-store.md) covers generic substitution and owned interface values. |

## Runtime and library

[Library contracts](library.md) cover allocation, resource ownership and target-specific operations.

## Investigations

- [Which compiler built this binary?](stages.md) distinguishes a stage build failure from a failure in the executable it produced.
- [Trace a value from a call to cleanup](ownership.md) compares snapshots, live views and explicit destruction.
- [Investigate a stale build](incremental.md) compares the results of an edit with and without cache reuse.

## Locate a fault

Find the earliest stage where the program’s meaning changes. The table uses native package names. The bootstrap compiler splits some responsibilities across more components.

| Observation | First place to inspect |
| --- | --- |
| A package loads the wrong entry or dependency | [Package resolution](../../compiler/packages) and the [driver](../../compiler/driver) |
| A token has the wrong source location | [Source snapshots and spans](../../compiler/foundation) and [syntax](../../compiler/syntax) |
| A name resolves to the wrong declaration | [Front end](../../compiler/frontend) |
| A call selects the wrong receiver mode or result type | [Front end](../../compiler/frontend) and [type system](../../compiler/types) |
| A move, borrow or cleanup occurs on the wrong path | [Typed IR](../../compiler/ir) and [middle end](../../compiler/middle) |
| A clean build works but an edit produces stale results | [Pipeline](../../compiler/pipeline) and [incremental compilation](../contributing/native-compiler.md#incremental-compilation) |
| The checked program is correct but emitted code disagrees | [LLVM back end](../../compiler/backend-llvm) and [runtime](../../runtime) |
| An editor diagnostic differs from the saved file | [Editor services](../../compiler/editor) and [analysis context](../reference/editor.md#analysis-context) |

## Trace a borrow through the compiler

The [conflicting receiver case](../../tests/source/fail/ownership/activation-conflicts-with-read.ny) fits on three lines. The expression `c.add(c.view())` needs exclusive access to `c` while its argument still refers to a field inside `c`.

1. **Syntax** preserves the two calls and their source positions. A parser can accept the expression without knowing the receiver types.
2. **Resolution and typing** identify `add` as a mutable method and `view` as a method returning a read view from its receiver. Losing the result source here would hide the overlap from later analysis.
3. **Lowering** preserves which place is borrowed and when the receiver becomes active. The inner call finishes before the outer call starts, but the view it returned remains in use.
4. **Ownership analysis** checks for a conflicting live read when the outer receiver activates. The expected diagnostic points at that conflict.

Compare the [repaired example](../book/borrowing.md#when-two-arguments-overlap). Copying the integer into a separate local changes the borrowed place. If both versions fail, inspect how the compiler represents the independent local. If both pass, inspect whether the result of `view` still carries its source.

## Follow a successful call

A successful call can still expose a cleanup bug. The [explicit drop example](../../tests/source/run/ownership/mem-drop-drops-value-immediately.ny) distinguishes immediate destruction from cleanup at the end of a scope. Compare the initialized places before and after the call. An explicit drop consumes its input. A later cleanup edge must skip that place.

See [typed control flow and verification](../contributing/compiler-architecture.md#3-typed-cfg-and-verification), [source spans and debug information](../contributing/compiler-architecture.md#source-spans-and-debug-information) and [runtime responsibilities](../contributing/compiler-architecture.md#8-runtime-libraries-and-tools).

[Contributing](../contributing/README.md) · [nylon documentation](../README.md)
