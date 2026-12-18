# Trace a value from a call to cleanup

The expression `combine(value, change(value))` in [borrow-copy-snapshot.ny](../../tests/source/run/ownership/borrow-copy-snapshot.ny) distinguishes three questions. Which place does each argument use? When is its value observed? Who owns the result?

## The first argument is a snapshot

The fixture initializes `value` to 41. The first parameter of `combine` is an ordinary `i32`, so its [parameter mode](../reference/ownership.md#parameter-modes) supplies an independent value. The second argument calls `change`, which writes 100 to the caller’s variable and returns 1.

| After evaluating | Caller’s storage | First argument | Second argument |
| --- | ---: | ---: | ---: |
| Initializer | 41 | — | — |
| `value` | 41 | 41 | — |
| `change(value)` | 100 | 41 | 1 |
| `combine(...)` | 100 | 41 | 1 |

The result must be 42. A result of 101 suggests a late load or reordered evaluation. If the program produces 42 but the caller still sees 41, investigate whether the callee updated a copy. These observations distinguish two errors that a test of the return value alone would conflate.

## A view keeps its source live

In [activation-conflicts-with-read.ny](../../tests/source/fail/ownership/activation-conflicts-with-read.ny), the argument to `c.add` is a view returned by `c.view()`. Finishing the inner call leaves a dependency on `c.value`. The outer method needs exclusive access to `c`. That overlap must be diagnosed when the receiver activates.

Follow the representation at each boundary.

| Question | Native source | Seed source |
| --- | --- | --- |
| Which access does the expression request? | [Borrow lowering](../../compiler/middle/src/borrow_lowering.ny) | [Lowering](../../bootstrap/lowering) |
| Which source does the view depend on? | [Borrow origins](../../compiler/ir/src/borrow_origins.ny) | [Origins](../../bootstrap/analysis/origins.cpp) |
| Is the read still live at the mutation? | [Conflict checking](../../compiler/ir/src/borrow_check.ny) | [Loan analysis](../../bootstrap/analysis/loans.cpp) |
| Is the representation structurally valid? | [IR verification](../../compiler/ir/src/verification.ny) | [IR verifier](../../bootstrap/ir/verify.cpp) |

If the view loses its source during lowering, changing the overlap test cannot reconstruct that source. Conversely, correct source tracking does not determine when a loan ends. Inspect both the origin and the last reachable use, including cleanup paths.

## A move changes cleanup

In [mem-drop-drops-value-immediately.ny](../../tests/source/run/ownership/mem-drop-drops-value-immediately.ny), the destructor increments a counter. The program observes the counter immediately after `core.mem.drop(guard)`. A zero at that point indicates missing or delayed destruction.

The assertion runs before the function’s final cleanup. By itself it cannot establish that a second drop never occurs there. To observe that separate property, keep the counter in an outer block, place the guard and explicit drop in an inner block, and check the count again after leaving the inner block.

For a branch that moves the guard on only one path, the merged block needs to know which path still owns it. The [initialization rules](../reference/bindings.md#definite-initialization) govern later reads. [Cleanup](../reference/cleanup.md) must preserve the path-specific obligation even when a later unconditional read would be invalid.

See [native cleanup emission](../../compiler/backend-llvm/src/cleanup.ny), [seed cleanup planning](../../bootstrap/cleanup/plan.cpp) and the [typed control-flow contract](../contributing/compiler-architecture.md#3-typed-cfg-and-verification).

[Compiler internals](README.md)
