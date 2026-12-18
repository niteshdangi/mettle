# Compiler and library code quality standard

This standard applies to new and modified code. Tests and sanitizers can expose defects but cannot prove memory safety.

## 1. Language behavior

Check observable behavior against the [language reference](../reference/README.md).
Preserve evaluation order, integer overflow policy, cleanup and diagnostic locations
when changing representations. Pair a rejected program with a nearby valid case
when the same rule determines both outcomes.

## 2. Compiler boundaries and invariants

Follow the [compiler architecture](compiler-architecture.md). Keep target layout
separate from type identity and keep LLVM dependencies inside the backend.
Published results must retain their source revision and every identity needed to
interpret them. Verify imported IR before using it.

Bound work driven by input, including nested syntax, generic instantiation and
constant evaluation. Report exhausted limits at the operation that exceeded
them. Never publish a partial result as a successful cache entry.

### Review structural lint findings

Run `nylon lint` on the affected package. The repository [lint policy](../../nylon.lint) sets warning and denial thresholds for nylon sources. Use the [structural rules](../reference/commands.md#structural-lints)
to locate code that mixes responsibilities. For example, a parser routine
that also resolves names belongs in two phases. Keep token handling in the
parser and move lookup into the frontend. Splitting the routine into numbered
helpers would leave the dependency in place.

For a large dispatch table, check whether the cases share one invariant before
splitting them. If an exception is justified, document the invariant beside
the narrowest applicable override.

## 3. Ownership and cleanup

For a change to moves or borrows, trace the affected place from initialization to
its last use on every path. Test both sides of a branch that moves a field.
On a failure edge, check that each initialized resource is released exactly once.
A destructor counter checked inside the owner’s scope can miss a second drop
at scope exit. Read it again after leaving the scope.

## 4. nylon library and runtime rules

nylon uses four-space indentation. Type/interface names use UpperCamelCase;
functions, modules and bindings use snake_case; constants use UPPER_SNAKE_CASE.
Fixed primitive spellings such as `i32` and `bool` are unchanged.
Use approved syntax: `: Type` or result inference, `Unit` as a type, `()` as its
value, `Never` for uninhabited results, and explicit intentional discards.
Prefer explicit result annotations for public APIs; do not make them mandatory
where the language permits inference.

`core` requires no allocator implementation, OS or executor. `alloc` depends on `core` and an
explicit allocator; `std` adds hosted services. The optional async runtime is
not imported implicitly. Check these dependency boundaries when reviewing module imports.

Public operations specify ownership/access, returned-view sources, effects,
allocation/retention, failure, panic/cancellation, invalidation and complexity.
Compatibility includes Copy eligibility and default parameter access.
Do not promise a stable native ABI, layout, iteration order or target property
unless its owning contract and evidence establish it.

Follow the [library contracts](../internals/library.md) and
[thread safety rules](../reference/threads.md).

## 5. Unsafe, memory and concurrency

Keep unsafe operations and platform intrinsics in the smallest reviewable
boundary with a safe interface where sound. State the reason for unsafety and
the required provenance, extent, alignment, initialization, lifetime, aliasing,
threading and cleanup invariants. Explain which checks establish them.

Test partial initialization, failure/unwind/cancellation, repeated cleanup,
zero-size/alignment cases and invalid external representations as applicable.
Atomics need a documented ordering/happens-before argument; volatile is not
synchronization. FFI needs ABI/layout and ownership/destruction probes.
Do not add `noalias`, `nsw`/`nuw`, unreachable assumptions or equivalent shortcuts
from an informal ownership description.

Use address and undefined-behavior sanitizers for memory and unsafe changes.
For concurrency changes, add a race check and explain which operation establishes
the required ordering. Verify that the sanitizer instruments the affected program
and that a report cannot count as an expected rejection.

## 6. Diagnostics and behavioral tests

Use [existing test suites](README.md#choose-the-evidence-for-a-change). A
[rejection case](regressions.md#check-a-rejection) must identify the phase,
location and expected diagnostic. For execution tests, check observable output
and exit status. Keep inputs deterministic and use separate temporary directories
for tests that write files.

## 7. Required validation by change

| Change | Required evidence |
| --- | --- |
| Documentation | Check links, anchors and affected examples |
| Compiler or runtime | Build the affected packages and run focused regressions |
| Memory/unsafe/ownership | Sanitizer checks and relevant boundary/cleanup regressions |
| Language behavior or IR/backend | Debug/Release source-profile checks; Linux source execution when target behavior/lowering is affected |
| Library/API | Applicable access/failure/invalidation/complexity cases and layer restrictions; target/ABI cases when relevant |
| Release qualification | Clean reproducible builds, current source/tool/sysroot/artifact identities and applicable target checks |
| Performance | Equivalent contracts/datasets; separate compiler time/memory from program runtime |

Build, sanitizer, reproducibility and target checks are different evidence
scopes; none substitutes for another.

## 8. Dependencies and review

Declare package dependencies in `nylon.pkg`. Review lockfile changes against
the requested dependency change. For a performance claim, compare the same
inputs, target, profile and cache state. Report build time and program run time
separately.
