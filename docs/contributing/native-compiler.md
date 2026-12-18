# Native compiler

This document maps the [native compiler packages](../../compiler) and describes their
compilation contracts. To reproduce a result, identify the
[compiler stage](../internals/stages.md) and the case that exercises it.

Modules control source organization and visibility. Packages define API and
dependency boundaries. The incremental compilation design tracks declaration
queries and code-generation batches within those boundaries.

## Packages and responsibilities

| Package (`nylon-` prefix) | Owns |
| --- | --- |
| `foundation` | Source snapshots, spans, diagnostics, identifier/storage primitives |
| `syntax` | Tokens, lossless parsed syntax and recovery |
| `types` | Language types, region identities, target facts and layout contracts |
| `ir` | Typed CFG, places, structural verification and serialization model |
| `frontend` | Expansion, resolution, constants, typing, interface/region solving and checked facts |
| `middle` | Lowering, ownership/dataflow, cleanup, instantiation and language optimizations |
| `pipeline` | Revision/query ownership, dependency tracking and verified compilation entry points |
| `packages` | Manifest/lock resolution, build graph and bounded artifact store |
| `backend-llvm` | LLVM lowering, optimization, object/debug/unwind emission and physical ABI |
| `editor` | LSP, documentation and lint presentation through shared compiler results |
| `driver` | CLI, source providers, execution, build scheduling, linking and publication |

Package manifests declare direct dependencies. The graph is acyclic. The driver supplies filesystem, process and macro-host services to the pipeline. Editor requests and command-line builds share the same analysis.

### Current-host package tools

The native driver’s `host_tools` module plans build scripts and procedural
macros from the resolved package graph. It preserves dependency-first script
order, keeps host dependency aliases separate from target dependencies, and
derives work directories and host-program paths. The current-host driver
compiles these programs as executable host sources, runs scripts in their
package directories, parses stdout, and mounts generated modules and script
features before target source discovery. It compiles procedural macro programs
before expansion and sends API 1.0 requests on stdin; explicit macro errors
are reported at the invocation. The parsers preserve directive order and
reject malformed lines. Generated module paths are lexically normalized and
checked against the canonical output directory.

The native runner currently reruns host tools on each invocation; it does not
yet persist reproducibility records or use declared inputs for reuse. Host
programs are compiled for the current Linux x86-64 host only; cross-target
host-tool execution is outside this scope. Script `link-lib` declarations
are forwarded to native executable and shared-library links. The
[build-script](../reference/build.md) and [macro](../reference/macros.md)
contracts remain the behavior to match.

## Native compilation

Follow a call from source to machine code by tracking the resolved declaration, the places used for arguments and the control-flow edges leaving the call. Each representation answers a different question.

### Which declaration does the call select?

The [frontend](../../compiler/frontend) resolves names in their lexical scopes, checks argument modes and determines generic substitutions. For a method, start with the receiver type. Check its bounds and the visible implementations before inspecting the body of any candidate. The selected signature determines which arguments transfer ownership and where a returned view can originate.

An import from an unmounted standard-library namespace is an ordinary name-resolution
failure for the requested symbol, not an unsupported declaration. Grouped imports report
the failing selector and its qualified path; mounted imports and local shadows use the
same lookup rules.

Generic checking uses the bounds declared on the function. During specialization, substitute concrete type identities through the [type store](../internals/type-store.md). Equal sizes alone do not justify substituting one type for another.

### What executes on each path?

The [middle end](../../compiler/middle) lowers checked expressions to a typed control-flow graph. A place identifies storage, including projections such as a field or an indexed element. A value records the result of an operation. Keeping these distinct lets ownership analysis track which parts of a value remain initialized after a move.

Consider a match on an optional owner. The tag test precedes the payload move. A failed arm leaves the payload available to the next arm. On a successful move, cleanup must skip the transferred payload. At a join, inspect the initialization facts on each incoming edge. A branch that returns contributes no state to the join.

For a throwing call, follow both the normal and failure edges. The result exists only on the normal edge. Each edge must clean up the temporaries and local values it owns in the order specified by the [cleanup rules](../reference/cleanup.md).

### What reaches the backend?

The [IR verifier](../../compiler/ir) checks control flow, types, layout and ownership before constructing a `VerifiedProgram`. The [LLVM backend](../../compiler/backend-llvm) consumes that program along with target facts and cleanup plans. It maps arguments and results to the target calling convention, emits object code and records source locations for debugging.

If a program passes checking but produces the wrong result, compare the verified operations with the emitted instructions. For a foreign call, compare the symbol, parameter widths, extension attributes and result convention on both sides of the boundary. See [target and backend independence](compiler-architecture.md#7-target-and-backend-independence).

## Representation and call boundaries

### Generic results and captures

An escaping closure stores its captures in a concrete environment. Preserve that environment when substituting a generic return type or a closure-valued field. For an opaque result such as `some A + B`, infer the hidden type from the body and verify every bound against that same type. A result of type `heap any Interface` instead carries the data and dispatch table needed for erased calls.

Resolve nominal defaults in declaration order. Substitute earlier parameters through nested products and optional payloads. For a function with both type and region parameters, preserve region arguments when checking a copy returned from a read-only input.

### Constants and optional values

The evaluator memoizes checked product constants. A field projection can supply a scalar constant or an array length. Runtime uses materialize the product through a checked initializer. See [constant evaluation](../reference/constants.md).

Fixed array literals with concrete nominal product elements infer a fixed array value when no slice is expected. An explicitly expected array retains its element identity and length; a contextual slice remains a view. Native lowering preserves that stored type and indexes it through a length-bearing view. Generic array-bearing products and returned read array views can use concrete element types at specialization; generic or region-dependent element inference is not implied.

Regional products may be stored in ordinary products, effect payloads and fixed arrays; they may also be stored in generic wrappers and enum variants. An array of a regional product can itself be an effect payload, and a generic enum application can be a specialized result carrier. These forms preserve the declared region relationships (including `static`); a `Copy` wrapper does not make a non-`Copy` array element copyable.

Each `T?` has a presence tag. For `a ?? b`, check `b` against the payload type but evaluate it only when `a` is absent. Taking an owned payload moves it out of the optional. For `a?.member`, skip the access if an outer or inner base is absent. Preserve a nested optional field’s own tag. A read-only payload permits copying a field but forbids moving an owned field out of it.

For `throws Never`, propagation and capture use an empty private failure representation. No value of type `Never` is stored.

### Foreign calls

On Linux x86-64, C parameters and results of type `i128` and `u128` use the unextended 128-bit ABI for C `__int128` and `unsigned __int128`. A `char` crosses the boundary as an unsigned 32-bit value. Foreign producers must supply valid Unicode scalars.

Preserve ABI and safety qualifiers on function pointers passed as callbacks. Ordinary `C` definitions prevent unwinding across the boundary. Compatible `C-unwind` definitions run owned cleanup before propagating an unwind. Check variadic cursor liveness through body checking, lowering and IR verification.
On the hosted x86-64 baseline, C aggregates larger than 16 bytes pass by
address (`byval` for parameters and `sret` for results) while logical calls
retain their value representation. A copied variadic cursor is mutable only
when bound with `var`; `copy` itself only reads the original cursor.
Inline assembly without outputs is valid when it is not `pure`; a
`noreturn` assembly ends its control-flow path.

These are hosted Linux x86-64 baseline conformance claims, not a second-target
ABI contract. Global assembly, naked assembly, and lowering `const`/`sym`
assembly operands are separate follow-on work; recognizing those forms in the
frontend does not establish backend emission or runtime behavior. Keep their
validation separate from ordinary inline assembly and the C aggregate callback
fixtures. Source checking alone does not establish runtime ABI conformance.

Linux AArch64 (`aarch64-unknown-linux-gnu`) is selectable for native LLVM IR,
objects, archives and links. Its target facts use 64-bit, 8-byte-aligned pointers,
the AAPCS64 variadic cursor and the GNU C++ exception personality. C aggregates
above 16 bytes are indirect except for up to four identical floating-point or
64/128-bit vector members on AArch64; x86-64 keeps the indirect boundary. Ordinary inline
assembly uses AArch64 general and SIMD register constraints and explicit `x0`–
`x30`/`w0`–`w30` and `v0`–`v31` aliases; it does not accept Intel/AT&T dialect
selection or x86 flags. `--target` on `check` also accepts the Apple ARM64
check-only configuration for package host/target isolation; it does not promise
native emission for Apple. Cross-target runtime links require a separately built
target archive in `NYLON_RUNTIME_AARCH64`; `NYLON_SYSROOT_AARCH64` optionally
selects its sysroot. The hosted archive is never reused for cross-target links.
Cross-target `run` and `bench` are rejected; target execution requires an
explicit external runner and is not implied by successful object emission.

## Incremental compilation

**Independent compilation.** Each package publishes an indexed, versioned binary
interface and native object batches. Interfaces contain resolved exports, access/
region/effect contracts, required layout/drop facts, implementation-selection
metadata, and verified symbolic IR for generics, constants and cross-package
inlining, including referenced private support definitions. Consumers do not
reparse or recheck unchanged dependency source. Persist logical definition/type
identities and remap them into local stores; never serialize pointers or local
indices as cross-build identities. Validate imported lengths, references, types,
format/compiler compatibility and content hashes before admitting cached IR.
The binary interface format is private to the compiler.

**Invalidation.** Separate syntax, declaration/signature, body checking,
ownership, specialization, optimization, object and link results. Queries record
the facts actually read, including name-lookup failures, visible implementation
candidate sets, cfg/features, macro inputs and relevant target facts. Changed
inputs re-evaluate their dependents; unchanged result fingerprints stop further
invalidation. A private body edit does not recheck consumers unless they depend
on that body or its derived facts. Layout, constants, generics and inlining are
dependencies even when an exported function's spelling/signature is unchanged.
Content hashes establish equality; timestamps may only accelerate discovery.
Diagnostic/source-map identities include source revisions even when executable
code is reusable after a comment edit. Unknown dependencies invalidate
conservatively; failed or incomplete analyses never become successful artifacts.

**Compilation and optimization.** Check generic bodies once under declared
contracts, retain symbolic verified IR, then instantiate and reverify concrete
forms. Contextual `Sized` bounds travel with checked declarations and symbolic
IR; verification must not turn them into global type capabilities. Concrete
instances discard these assumptions and reverify their substituted storage.
Canonical instance ownership includes definition, substitutions, target
and codegen policy; consumers share identical instances. Check mutually dependent
declarations as strongly connected groups. Schedule independent queries with
bounded workers and memory, using compact stores and releasing temporary phase
data. Batch code generation by package with deterministic bounded partitions;
do not create a file/cache entry per function. Normal builds support independent
objects in both profiles. Cross-package optimization is explicit and optional;
its additional dependency edges participate in invalidation. The backend consumes the same verified concrete IR through the pipeline boundary.
The LLVM adapter may omit the Linux hosted entry wrapper only when the lowered
reachable call graph has no runtime, foreign, indirect or unwinding calls and
no static or external-library initialization can require teardown. Unknown
effects, sanitizers and custom link environments retain the runtime entry.
Eligible Linux release executables optimize the entry and outlined code with
the same LLVM O2 pipeline in separate contexts. A local definition referenced
across that boundary keeps a single body and receives a stable hidden symbol.
Modules whose linkage or metadata cannot be split remain whole. Machine-unit
cache keys still cover the optimized unit's bitcode; archive assembly starts
only once all required objects have been generated or restored.

**Storage.** Use one content-addressed, deduplicated store with an
unbounded default cache size, an age limit and an optional byte limit. Interface/query/object data
share that budget; do not retain complete compiler heaps, duplicate syntax trees
or full historical generations. Evict recomputable unused entries and reclaim
unreferenced blobs; a missing/evicted entry changes work, never behavior. Active
builds protect their inputs; temporary/live excess is reported and pruned after
release, rather than claiming an absolute bound on live working storage. Account
for package sources, outputs, debug data, linker scratch and temporary/cache
bytes in build-storage measurements even where they are outside the cache cap.
Clean builds must remain usable without a warm store.

### Checking reuse

Compare a clean build with an incremental build after a private body edit, a public signature change and a change to the set of visible implementations. Check the invalidated queries as well as the final output. Repeat with an evicted or corrupt entry to verify that rebuilding produces the same result.

[Investigate a stale build](../internals/incremental.md) · [Compiler stages](../internals/stages.md) · [Compiler internals](../internals/README.md)
