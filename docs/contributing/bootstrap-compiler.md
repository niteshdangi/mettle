# Bootstrap compiler

This component map describes the [C++ seed](../../bootstrap). The seed builds
[Stage 1](../internals/stages.md). Later stages run the [native compiler](native-compiler.md),
whose package boundaries and feature coverage can differ. Both implementations
share the [phase contracts](compiler-architecture.md).

## Components and implementation boundaries

The current compiler targets and direct link dependencies live in `CMakeLists.txt`.
CMake discovers sources within each component directory. Include isolation,
public-header use and the LLVM boundary are reviewed at source level; target
dependencies alone do not prove them.
The design below also identifies later components; do not create empty targets
for them.

| Component | Owns | Must not own |
| --- | --- | --- |
| `support` | Named compiler resource limits and small domain-independent facilities | Language types, compilation state, a miscellaneous service locator |
| `source` | Original source bytes, spans and encoding validation | Diagnostics policy, AST or filesystem command orchestration |
| `diagnostics` | Structured failures and source rendering | Parsing/recovery decisions or process exit |
| `syntax` | Tokens, keyword/operator metadata, lexer, parsed AST and parser/recovery | Resolved bindings, inferred types, CFG slots, LLVM |
| `expansion` | Attribute validation, `@cfg` target/feature predicate evaluation (inactive items are parsed but dropped before resolution), `@derive` generation of ordinary `extend` declarations as separately registered generated sources with span provenance back to the attribute and offending field/variant; test/benchmark collection and harness synthesis (`harness.cpp`: in a test build, the selected package's `@test`/`@bench` functions are recorded with qualified module paths, the root `main` is dropped and a synthesized harness entry is loaded beside it; each test then runs in its own process); declarative macro expansion (`macros.cpp`, token-level, before parsing; qualified lookup and explicit/grouped macro imports resolve through an injected loader callback, public imports become macro reexports, and macro declaration syntax facts are retained for resolution; the loader owns source discovery; generated tokens retain definition-site hygiene, template/argument provenance and invocation spans) and the procedural-macro protocol (`procedural.{h,cpp}`: versioned request/response encoding and parsing; `macros.cpp` calls an injected host callback, re-lexes its text output and attributes the tokens to the invocation, and never starts a process itself) | Name resolution, type checking, LLVM |
| `documentation` | `nylon doc` and doctests: documentation extraction from the lexer's comment tokens (`///` item docs, `//!` module docs, declaration headers as written, visibility filtering, `document.cpp`), reduced markdown blocks (`markdown.cpp`), fenced-example classification and generated `@test` functions (`doctest.cpp`) and deterministic dependency-free HTML (`html.cpp`). Resolved-reference rendering accepts canonical identities from the driver; the static search index remains deterministic. | Performing name resolution, type checking, filesystem I/O, process execution, LLVM |
| `resolution` | Compilation-local module identities, distinct type/value/module/macro namespaces, item/import scopes, package alias mounting, `internal`/`pub parent` visibility boundaries and canonical declaration names; source-provider-driven module assembly | Inference, backend types or filesystem I/O |
| `packages` | package data parsing, `nylon.pkg`/`nylon.lock` validation, SemVer requirements, dependency solving with features over path, local-registry and Git sources, checksums, the package build plan (mounts, build scripts and macro programs handed to the driver) and the content-addressed build store (`store`) | Source parsing, semantics, network access or artifact publication |
| `types` | Compiler-owned language type identities/operations, source-oriented diagnostic type display, target facts and target-layout results, including thin-pointee metadata | Parsed AST, LLVM types/target machines, toolchain state |
| `metadata` | Versioned logical type/region graph encoding, bounded validation and transactional remapping into consumer stores; validation distinguishes constant declarations from scalar values and preserves type/constant associated bindings | Source checking, cache/filesystem policy, executable admission, LLVM |
| `consteval` | Pure target-aware compile-time interpreter over syntax: scalar/aggregate values at the selected target's integer widths, `const fn` calls, control flow, step/depth budgets (`error[limit]`); names and diagnostics come from a host interface | Name resolution, checker state, LLVM, host-width arithmetic |
| `places` | Function-local storage roots, typed field paths and structural overlap | AST traversal, CFG control flow, mutability/loan policy |
| `semantics` | Lexical resolution, module-resolution consumption, inference, flow facts and checked syntax | LLVM, code emission, filesystem/linker side effects |
| `ir` | Typed CFG model, structural/type/SSA verification and inspection | AST traversal, ownership policy implemented in a printer, LLVM |
| `lowering` | Checked syntax to typed CFG with explicit evaluation order | Accepting unchecked AST or invoking the linker |
| `analysis` | CFG initialization/moves, view origins, call/destructor effects and loan liveness | Mutating the parsed tree or inferring semantics from LLVM |
| `instances` | Canonical concrete function planning, type/const substitution, callable ABI adapters and const-array repeat/iteration expansion | Rechecking source under stronger instantiated ownership rights or selecting LLVM representations |
| `cleanup` | Static owned-place flag hierarchy, lexical/unwind cleanup plans and ordering | LLVM types, per-object runtime registration, region inference |
| `lint` | Semantic lints (`nylon lint`) over a checked module's side tables: unused bindings and `var`s, unused imports (recorded by `resolution` lookups), unreachable statements (checker flow summaries) and ignored Outcomes; level selection (flags, function attributes) | Mutating syntax, re-resolving names, LLVM, printing or exit policy |
| `pipeline` | Backend-independent compilation entry points and stage ordering; verified symbolic declaration preparation, specialization and concrete admission; a read-only observer of the checked module before lowering | CLI parsing, output publication, package downloads |
| `lsp` | `nylon lsp` language server: JSON-RPC/LSP framing over streams (`server.cpp`), a self-contained JSON reader/writer, UTF-16 position mapping, a token-based declaration/occurrence index that works on incomplete source (`symbols.cpp`), completion/signature help (`server.cpp`/`symbols.cpp`) and definition/reference/hover/rename planning (`navigation.cpp`); diagnostics and read-only checked facts come from the real front end (`resolution::load` + `pipeline::compile`) run on in-memory documents | LLVM, file I/O (the host supplies a source provider), process lifetime, checked-IR publication |
| `backend` | LLVM adapter, target-machine setup, optimization and object emission | Discovering unresolved names/types or deciding ownership |
| `driver` | CLI, inspection serialization, Git source fetching (system `git`), source loading, build-script and procedural-macro execution (`procedural.cpp`: host build, process run, reproducible-result reuse; `observe.cpp`: declared-input state shared with build scripts), cache-key assembly and lookup, artifact publication and native link invocation, `nylon run`/`test`/`bench` execution (`execute.cpp`: temporary builds, per-test process spawning and optional timeout, human/JSON result reporting, and doctest builds that overlay generated tests on package module sources and judge `compile_fail` examples from captured diagnostics) and `nylon doc` (`document.cpp`: package graph/name-resolution orchestration, path discovery, parse validation, warnings and output files) | Typing, inference, borrow rules or dataflow algorithms |

Components are build/link units, not processes or public plugin APIs. Public
headers expose the minimum boundary; algorithm context and mutable state stay
private. Trivial file splits, line limits and directory counts are not quality
criteria.

The package planner retains authoritative instance and checkout provenance.
The driver alone materializes and locks writable host/target package views for
host-tool execution, preserving relative paths while leaving verified Git
sources immutable. Physical remapping does not change graph, lock, cache-routing
or semantic package identities; generated sources inherit the declaring
instance. No component dependency or public ABI changes are required.

Conditional lists are source-owned `ConditionChain` nodes containing `Condition`
clauses. Checking owns sequential binding scope, bool/pattern requirements and
region facts; lowering emits existing branches, pattern operations and scope
exits. It must not duplicate an else body or let failed-chain bindings escape.
Each header scope owns its temporaries through later clauses and the body;
failure and loop exits clean up initialized values exactly once. Const evaluation
uses the same short-circuit and scope rules. `Outcome<T, E>` maps to the existing
native Outcome type and IR; parameter access remains declaration metadata,
separate from its payload type. No component target, dependency or runtime ABI
changes are required.

Raw-pointer view projections bind an optional explicit caller region during
checking. Lowering uses ordinary view borrows and, for nullable projections,
a null-data branch with ordinary optional variants; existing IR verification
and view-origin analysis remain the admission boundary. Constant projections
require valid initialized storage and writable provenance for exclusive views.
Wrapping constant offsets preserve provenance while using target-width modular
arithmetic; dereferencing still checks extent and alignment. Thin raw static
addresses carry no slice-count metadata.
Slice-to-array pointer projection binds a constant length in checking and
compares only slice metadata at runtime or during constant evaluation. It
preserves the data pointer and access mode, returning an ordinary optional
thin array pointer without asserting storage validity.

Owned unpredictable selection evaluates and stores both inputs before branching.
The selected value remains cleanup-owned while the other value is destroyed;
only then is it moved to the join. Conditional-branch hints are explicit IR
metadata, valid only on branches and preserved by the IR archive.
Formatted panic passes a synchronous C callback backed by `fmt.Write` to the
runtime. Its intrinsic read-borrows the checked Message directly, without
storing a format parameter or taking its raw address in source.
The source renderer captures writer failures instead of propagating across C.
The runtime renders once to owned Text before custom hooks or unwinding; default
reporting in a non-unwinding C ABI context streams without materialization.
Rendering allocation failure aborts with a fixed static report.
A nested catch restores unwinding within that boundary; a C ABI boundary inside
the catch still aborts if the panic would escape it.
`panic_fmt` also packs a literal and positional arguments into the existing
recipe before call checking. Only sequential `{}` and escaped `{{`/`}}` are
accepted; unsupported placeholders, count mismatches and unbalanced braces
diagnose the literal. Native f-strings and forwarded recipes remain unchanged,
and release debug assertions erase their entire invocation during expansion.
Attributed macro definitions retain a separate visibility start from their
attribute-inclusive removal range, so cfg-gated public macros remain reexportable.
Expansion registers input and generated sources before diagnostic publication;
lexical and cfg failures stop expansion, and cfg predicates ignore newline tokens.
Receiver search materializes explicit view candidates for inherent extensions
on `read T` and `mut T`; checking, captures, regions, constant evaluation and
lowering retain the selected borrow rather than treating it as a dereference.
Interface method lookup infers implementation parameters carried only by the
method arguments before proving applicability, including array-to-slice inputs.
Potential matching can retain these parameters, but the completed obligation
must pass ordinary constraint proof before a method is selected.
Compiler-owned Cell has a canonical namespace binding for imports and static
constructors. Callable admission compares erased shapes on both sides; the
region pass still proves quantified lifetime compatibility.
Static type-name intrinsic results retain their checked static lifetime during
region reconstruction rather than inheriting the caller's local scope.
Explicit pointer-cast target regions survive dereferencing. Interface conformance
fixes owner regions carried by Self, not regions used only by its method borrow.
Static-view machine signatures accept the region-erased read-view CFG shape;
the static lifetime proof remains a semantic prerequisite.
Raw-pointee layout queries consume pointer metadata without constructing a view
or reading the pointee, under an unsafe metadata-validity contract. Generic
transmute admission can prove equal symbolic array layouts through MaybeUninit;
otherwise it still requires equal concrete sizes. Expected results supply
generic operand contexts without overriding argument-inferred bindings.
Synchronous native `track_caller` functions carry a hidden location pointer
through cleanup frames; direct tracked calls forward it. Function-address,
catch and pinned-witness adapters preserve their public calling convention.
The typed caller-location intrinsic requires a Copy product containing a read
byte slice and two u64 coordinates. The IR archive persists tracking.
`core.intrinsics.variant_ordinal<T>` read-borrows a Sized value and returns its
logical declaration-order ordinal as usize, independent of explicit enum tags;
non-enum values have ordinal zero. Const evaluation is not implemented.

Floating constant evaluation uses a per-compilation numeric callback, injected
by the driver through the backend-independent pipeline and checker (including
LSP compilations). `types` owns its scalar interface and exact binary32/binary64
IEEE-bit carrier; the carrier is mutually exclusive with decimal text and is
invalid for integer values. `backend/llvm/numeric` owns target software
APFloat/APInt folding, without host floating arithmetic or libm. `consteval`
owns contextual types, stable-const admission, source function frames, byte
arrays and target endianness; semantics owns method/type/variant resolution and
typed static materialization. IR verification validates the carrier before LLVM
lowering.

Machine operation wire names remain strings. The types component owns exact
family and method decoding; semantics, signature validation and LLVM lowering
compare the decoded values rather than redispatching by string. Prefix
normalization redecodes the remaining method, and unknown spellings remain
unknown rather than aliasing a recognized operation.

Integer constant methods reuse `types`' 128-bit magnitude arithmetic and native
machine signatures; `consteval` owns aggregate results, target byte order and
provenance-checked mutable writeback. Typed throws propagate as interpreter
control flow through calls and loops. Capture handles only typed errors, never
evaluation faults; checked semantic facts distinguish Outcome propagation.
Nominal error construction and patterns select the active variant's fields,
including named payloads and empty variants in payload-bearing enums.

Constant aggregate elements are shared value snapshots. Mutable access detaches
the affected aggregate before exposing an element; nested writes detach each
aggregate on the projection path. Mutable references and iterators are scoped to
one write and must not survive copying a containing value. Places retain a root
and indices, read through const elements, and reacquire a writable projection
after intervening evaluation.
Successful complete coercions retain the immutable aggregate shape identity;
mutable element access invalidates that proof. Scalar storage and provenance
remain value-owned, and logical copy-cost limits do not depend on physical sharing.

Constant pointer operations use target layouts and allocation-relative offsets,
not host addresses. Raw byte transfers retain initialization and pointer
provenance; typed reads validate the reconstructed value. Unaligned operations
relax only alignment, overlapping copies snapshot their input, and writes require
exclusive writable provenance. Native MaybeUninit shapes distinguish a valid
storage wrapper from its uninitialized payload. Constant construction preserves
uninitialized bytes; payload extraction and typed pointee reads still require
initialization. Storage pointer projections retain receiver write authority;
`as_ptr` cannot upgrade a shared receiver and `as_mut_ptr` requires mutable
storage. Empty accesses still enforce alignment; a
zero-sized operation does not manufacture allocation authority.

The evaluator's host supplies checked expression shapes and inferred function
results; evaluation does not independently re-infer integer locals.
Function and static identities are registered before header elaboration.
An early constant requesting an inferred result checks the declaration and its
dependencies through ordinary inference, preserving the caller's checking
context. Referenced static headers resolve lazily with cycle detection;
prechecked bodies and resolved signatures are reused by the ordinary pass.
Static initializers containing lazy control flow are checked through temporary
function contexts borrowing their existing syntax. These contexts are removed
before publishing the checked module; the parsed static owns the syntax
throughout. Type checking visits dead branches, while evaluation remains lazy.
No component target or dependency changes are required.

Constant aggregate views retain evaluator storage provenance, byte offsets and
slice extents, never host addresses. `semantics` supplies concrete target shapes,
generic bindings and selected interface implementations, including implicit
receiver projections; the interpreter preserves parameter access, const/unsafe
admission and storage lifetime. Views of expired locals cannot become statics.
Raw-pointer casts use the existing machine cast contract and retain backing
storage, offsets, extents and writable provenance independently of pointer
mutability. Cell/UnsafeCell constants use their single offset-zero payload;
Cell projection retypes the live address without creating replacement storage.
Static constant-call owner probes retain explicit owner arguments.
Native atomic, cell and storage constructors use static aggregate materialization,
not const-function evaluator dispatch merely because they have a machine-operation
tag. Optional payloads materialize only their selected variant.
`types::StaticConstant` carries static-symbol interior relocations and
address-only empty/zero-sized pointers. `ir` validates their target alignment,
extent, metadata and mutability before `backend` lowers them. Library checked
expression descriptors preserve symbolic shapes for concrete call preparation.

Literal byte roots are owned by the evaluation host; interpreter references stay
non-owning and retain immutable provenance even through mutable pointer casts.
Literal-backed static views preserve the complete backing bytes, interior offset
and explicit extent rather than copying a substring. `types::textConstantCount`
shares their shape/extent validation between checked archives and IR admission;
LLVM materializes interior addresses into the complete interned literal.
IR and checked-library archives are versioned; incompatible archives must be
rebuilt.
Checked expressions retain interface dispatch identities and Outcome propagation
so imported const bodies select concrete implementations and typed effects.

Generic nominal associated constants retain their checked symbolic initializer
through checked library contracts; body-free headers omit initializer syntax,
so imports restore it through the checked implementation/declaration identity.
A concrete owner type supplies the complete type/const implementation binding
vector; bounds and equalities are checked before the initializer is evaluated
with the selected target's integer width, endianness and numeric evaluator.
Results are cached per declaration and binding vector inside one target-specific
checker, with cycles diagnosed per instantiation and the established
constant-evaluation nesting limit covering expanding cycles. Uses whose owner
remains symbolic are not yet lowered through generic function specialization.
Region-generic nominal constants also remain unsupported because the current
generic binding model does not substitute region arguments.
The resulting typed `StaticConstant` is materialized as a fresh value at each
use, with its own cleanup ownership, rather than moved from shared storage.
Required projections preserve field visibility and evaluator storage lifetime;
constant expression roots are evaluated before aggregate projection, subject to
the existing Copy and mutability checks.
Region normalization decorates nominal arguments and associated bindings in
source interface bounds before expanding their inherited obligations.
Associated implementation bounds are proved after nominal region decoration,
inside the implementation/family region environment; method contracts are
prepared earlier so the region pass can validate them.

## Compiled interfaces

The reusable boundary includes indexed imports, immutable dependency contracts
with consumer-owned mutation overlays, and resident compilation/query reuse.
Checked `core`, `alloc` and `std` use the same format and import path. The format
must remain implementable by the self-hosted compiler; no public metadata ABI
stability is promised.

Native interfaces are dependency-closed units: `core`, `core` plus `alloc`,
or the hosted `core`/`alloc`/`std` closure. Each unit keys every included source
and dependency identity. Loading a larger closure replaces smaller compiled
headers before resolution; it does not append duplicate declarations or mix
type stores. User-shadowed dependency roots disable that closure's compiled
provider. Code generation still partitions eligible objects by native root.
The same bounded store owns all units; source compilation remains the fallback
when a closure cannot be snapshotted. This is a bootstrap packaging boundary,
not a self-hosted package ABI or permission to add OS dependencies to `core`.

The compiler-owned interface model separates exported declarations/contracts
from verified symbolic IR and referenced private support definitions. Persist
logical package/definition identities and structural type records, not C++
objects, pointer graphs or compilation-local IDs. Readers remap references into
consumer-owned stores and validate lengths, tags, references, compatibility,
content identity and IR before use. Source revisions and source maps remain
available for diagnostics. Constants, default arguments, macros, associated
families, regions, implementation selection and cleanup are dependencies, not
exceptions to the import contract.
Failed checked-library preparation remaps real diagnostic and generation spans
into the consumer; source-zero optional provenance stays source-less rather
than invalidating otherwise valid library diagnostics.

The frontend imports declaration/type/region/effect/implementation information
without parsing or checking dependency bodies. Interfaces retain separate
pre-region checking and finalized region implementation databases. Consumer
body checking imports the former; region validation restores the finalized
imported prefix while preserving consumer declarations. Regional implementation
targets must not enter nominal receiver selection before that phase boundary.
Finalization decorates both the implementation target and its interface
arguments in the same declaration-region context.
Imported implementation-owned callable bounds still populate consumer region
context; only target decoration and dependency contract rechecking are skipped.
The pipeline combines imported
symbolic IR with newly checked consumer IR, resolves new instantiations and
performs the required concrete verification. Existing constant evaluation must
be able to consume imported constant bodies before those exports are eligible
for reuse. The backend consumes only admitted IR and emits independently
linkable objects in both profiles; no cross-package optimization is implicit.
Cache eligibility must not silently erase any of these obligations.

**Resident import queries.** Validation and materialization are separate
boundaries: successful queries retain immutable validated records and their
archive backing; consumers materialize or detach only the state they modify.
Malformed archives never become successful query results. Cached references own
their source remaps, symbol maps and backing bytes, not a prior invocation's
driver, diagnostics or stack. Query identities include archive content, complete
source/symbol remaps, target and configuration. Inputs are content-checked again
for every request, including source inventories and absent lookup candidates.
Changing an input, implementation set or remap invalidates the dependent result.
Eviction drops recomputable results, never changes semantics, and releases
superseded generations once no active consumer owns them.

Linux `check` and `build` automatically share a same-user local compiler keyed
by compiler/runtime identity, working directory, selected cache directory and
host resource limits. Finite CPU budgets use standalone execution so retained
process time cannot exhaust a later invocation's allowance.
`--standalone` and `--no-cache` retain independent execution; other hosts remain
standalone. Explicit `serve` uses stream requests and exits at EOF. Both
transports share the same compilation session and validated query stores.
Successful reuse must preserve fresh-process diagnostics, source revisions,
generated code and target/profile separation. Resident edit latency and
first-process compilation are separate performance endpoints; one cannot
substitute for the other.

The automatic Linux transport authenticates both peers through native socket
credentials. Private startup files serialize worker creation; framing preserves
argument, environment and output bytes, including non-UTF8 operating-system
strings. Requests propagate the caller's creation mask and complete environment;
an environment change discards retained queries before compilation. The worker
exits after ten idle minutes or `serve --stop` in the matching working-directory
and cache context. Transport inactivity is bounded to ten seconds while
receiving requests or delivering results, not while compiling. A disconnected
compiling client terminates the isolated worker process group, including its
linker children. Interrupted or failed requests are not automatically replayed.
Host resource limits and other process-level execution policy require
`--standalone` when independent process accounting is needed.

The bootstrap retains one successful remapped import, one decoded header and one
unmounted archive snapshot per native root. Decoded headers require matching
archive content and the exact mounted source-ID order. Top-level checked
declarations share stable, read-only records; source declarations own their
syntax. Explicit consumer edits detach a record before borrowing its addresses,
and package composition changes only declarations requiring index/scope remaps.
Archive admission retains immutable Store mappings: published blobs are replaced
atomically, never rewritten in place. Matching source/configuration identities
reuse that snapshot without rereading the persistent blob; Store replacement or
pruning cannot change its bytes. Consumers copy source/remap state before
mounting. Source-provenance validation survives these copies; source recording
or recapture invalidates it. Admission validates every generated mapping,
context extent and provenance cycle directly from the archive, retaining framed
records rather than constructing their mapping strings and syntax contexts.
Archive v6 stores each generation's shared hygiene contexts once, in first-use
order; mappings retain their complete extents and refer to that table. Admission
validates every table entry, including unused entries, and every context
reference before publishing retained records.
Generated-source registration and lookup inspect source IDs before demanding a
record. Mounting reserves bound hygiene identities in archive encounter order
and retains immutable source/binder remaps; only requested records are decoded
and rebased, once per shared record. Exact encoded contexts share storage within
a generation without merging distinct scopes, definition spans, unbound marks
or present-but-null contexts. Deferred loaders own their archive backing and
remaps, never a diagnostics instance or caller stack.
Archive sections share immutable storage. Replacing an entry releases its
backing when no active import still owns it.

Query-driven native admission (`ValidationMode::OnUse`) verifies
complete archive integrity and structural
index bounds before lookup. Declared canonical identities and index memberships
are authoritative; each queried projection must match them before its facts are
published, and demanded descriptors and their dependencies must pass semantic
validation before use. Unused malformed record contents need not fail an import.
Eager admission retains complete semantic validation. Canonical aliases, lookup
completeness and regional cycles remain checked at the relevant publication
boundary; a lazy path cannot publish an unchecked proof or executable IR.

The indexed-v6 native path validates directory framing, ordering, ordinal bounds
and the IR query directory before lookup. Declaration payloads validate their
queried keys, inverse identities and destination bounds before returning facts.
Type projections validate lookup membership and their reachable structural and
origin graphs before returning candidates or scalar facts. Failed queries do
not acquire a successful validation proof. The strict `OnDemand` path retains
complete index/projection validation and canonical merging for general metadata
consumers. Native constructor patterns admit their owner
on a type-table miss before inspecting its product or variant contract.
Empty type stores directly adopt validated graph
records only when structural identities need no canonical remapping; duplicate
keys, existing consumer types and logical lookups retain canonical merging.
Strict indexed projection admission uses independent readers and arenas for contiguous
worker ranges. Workers only inspect immutable archive/index data and write
disjoint record facts. Symbol callbacks run after joining, in archive order;
complete lookup membership, canonical identities and regional cycles must pass
before the candidate graph is published. Worker failures retain transaction
atomicity, and exceptional exits join started workers before releasing backing.
Indexed type graphs validate lookup keys directly against producer bytes
instead of serializing each query again. Canonical integer hashing and encoding
consume complete integer words rather than repeating byte-wise buffer/hash
updates. Exact key comparisons, malformed unused-key rejection and canonical
alias merging remain mandatory on that strict path. Indexed v6 adds aggregate
kind to structural keys and exact generic-argument and erased-interface keys.
The latter include associated bindings and region identities/requirements;
coarse origin/interface indexes remain available for inventory queries.
This prevents a unit tuple or one instantiation from decoding thousands of
unrelated candidates. Older indexed snapshots are invalidated, not reinterpreted.
Canonical keys retain fixed-word symbol fixups applied after complete structural
admission and symbol resolution; symbol-bearing records are not parsed again.
Resolved aliases still undergo exact canonical-key comparison and merging.
Scalar type facts are retained from those validated projections in a separate
ordinal table. Worker-local interface references are globally remapped before
publication; scalar queries neither decode records again nor publish unchecked
descriptors. Header-directory validation joins forward and reverse identities
through declaration ordinals and matching cardinalities after checking unique
keys, rather than performing a name search for each direction.
Demand imports retain neither eager replay offsets nor the initial resolved-symbol
inventory. Canonical encoding reuses one scratch buffer per admission.
Deferred validation retains regions and target ABI,
not another TypeStore whose shared, uninitialized pages must then be detached.
Previously validated immutable dependencies reuse their drop and array-expansion
proofs instead of being enqueued again when a new type record is demanded.
Demand validation reuses reachability bits and clears only queued ordinals on
every exit, rather than zeroing the complete library inventory for each query.
Structural-key admission uses one bounded ordinal table rather than allocating
a hash node per key; hash collisions still compare the complete canonical bytes.
Header syntax and types retain their actual section owners. Header source-span
admission can bind each revision to a complete destination range once, validating
relative bounds before adding the range's origin. Cached ranges make identical
references map identically without a consistency sort. Arbitrary point remapping
retains its resolver and conflicting-binding checks; that fallback reuses
revision storage between bindings. Neither resolver is retained by lazy syntax.
Consumers share paged type records, immutable declaration contracts and indexed
function facts; mutating access detaches the affected records. Overlay insertion
and lookup reuse their ordered positions instead of repeating membership probes.
Native type
and implementation records retain separate checking/finalized COW snapshots.
Finalized quantified callable-bound contracts travel with the interface
database, and consumer coherence compares only pairs containing a source rule.
Native type interning indices have one immutable shared prefix and
consumer-local additions;
lookups preserve full identity checks and canonical ordering across both.
Imported candidate groups use immutable archive projections and contiguous
ordinal arrays; retained archive owners outlive their borrowed lookup data.
Changing an imported identity key invalidates the consumer's index, not its
shared prefix in other consumers. Generic function and type environments are
materialized on first use rather than recreated for every imported declaration.
Declaration header schema 6 and checked contracts 21 persist producer-built
module/name and declaration-ID directories separately from framed syntax and
signatures. Consumers reserve stable native declaration ranges without building
header or parameter inventories. Resolution queries those immutable directories
with a consumer-local overlay; demanded records must reproduce their admitted
projections. Deferred readers retain archive storage, source mappings and
resolver lifetimes. Defaults/private helpers use indexed native ordinals;
checking, closure discovery, lowering and package mapping enumerate local or
demanded declarations rather than the reserved range. Producer-persisted link
presence preserves external-library caching decisions without scanning unused
function/static attributes.
Fixed directory rows retain archive-backed symbol tables; ordinal symbol
queries do not decode name/binding records. Both interface phases persist their
complete implementation candidate groups. Imported implementation headers use
sparse immutable records, and candidate selection does not reconstruct the
library's declaration-to-implementation index. Consumer additions remain local
overlays without hiding blanket implementations.
Selection headers also retain the checked nominal target origin. Incompatible
nominal candidates are rejected before demanding their implementation payload;
non-nominal and blanket candidates retain ordinary matching. Raw admission
compares each persisted origin with its implementation target. Nominal
classification reads product kind and generic/regional origins from retained
type projections without constructing private type bodies. Archive ownership
and validated origin references remain authoritative until consumer mutation.
Inherent receiver selection uses the same nominal headers before loading
candidate details. Applicability rejects incompatible nominal origins before
creating region variables. Asymmetric complete matching applies this rejection
without narrowing symmetric or partial matching.
Matching discovers parameters through nominal identity arguments, not private
layouts; structural and callable shapes retain their ordinary traversal.
Generic declaration roots include unused declared parameters. Occurs checks
follow the same identity dependency, preventing recursive bindings through
unused parameters. Representation-dependent type queries retain full field
traversal. Equal type identities need no substitution during shape comparison.
Call and annotation normalization apply explicit bindings and enclosing
equalities before constructing an interface solver. A resulting builtin scalar,
Unit, Never or unresolved sentinel cannot contain an associated projection and
needs no assumption elaboration. Bound validation and binding obligations remain
independent mandatory checks; non-builtin types retain ordinary normalization.
Interface phases share unchanged immutable records and
encode only phase replacements, retaining phase-specific selection contracts.
Interface database admission validates framed records and their references
without retaining full definitions, implementations or structural-property
values. Compact headers preserve method names, parent relationships, candidate
groups and declaration spans. Checking and finalized phases share unchanged
deferred records; consumer mutations detach locally. Selection and coherence use
the compact indexes before demanding candidate details, without hiding imported
implementations or weakening cross-boundary overlap checks.
IR v15 persists a compact callable query record separately from each full
callable header and private implementation payload. Authenticated native
admission reads the query records without scanning unused callable headers.
Retained headers reserve a sparse immutable prefix rather than allocating a
deferred slot per function. Raw/unsealed admission still validates full headers
against the producer index; demanded native headers must reproduce that index
and preserve cross-record symbol-binding consistency.
The query also retains ABI, external-name and variadic-cursor presence, so native
object eligibility does not materialize otherwise unused callable headers.
Private locals, lexical scopes and array-loop metadata remain in the
authenticated deferred implementation payload.
Demand authenticates and decodes that payload before CFG validation; nested
readers borrow its string table. Archive storage and remap tables remain owned
by the shared import. Source body destinations use ordinal slots with explicit
duplicate, range and completeness checks rather than rebuilding ordered maps.
Native IR definition bindings use immutable borrowed ID/name directories, with
consumer-demanded external bindings in a separate overlay. Directory admission
checks the complete bijection; demanded headers and bodies cannot alias an
unused definition or change its identity.

**Source function queries.** Resident requests also retain successful user
declaration/type contracts and pre-normalization symbolic IR. Reuse requires
identical declaration context, native import, target, evaluator, package/source
identities and entry mode. Changed body fingerprints invalidate transitive callers using semantic
dependencies, including checked references omitted from lowered IR. Propagation
stops at parameterless, nongeneric, non-async functions with explicit builtin
results and no error/region contract; those bodies cannot alter their callers'
call contract, but the edited function itself is still rechecked. Request-local indirect-call contracts are rebound during replay.
Unchanged functions reuse their successful initialization/loan-analysis proof;
their IR still passes current normalization and structural verification and is
never marked as trusted native-library IR. Concrete executable admission remains
mandatory. Failed preparation does not replace the previous successful snapshot.
Native bodies remain borrowed separately rather than copied into user snapshots.
Successful source snapshots project their live type/region closure onto the
immutable native prefix, retaining reachable binder/universe relationships
without retaining obsolete body-only types from earlier edits.

Source query eligibility currently excludes const/default/constructor/destructor
and async bodies; source interfaces/implementations, closures, static locals and
global assembly conservatively fall back to ordinary checking. Exact spans
participate in fingerprints, so shifted declarations can invalidate more than
the edited function. First-load admission still validates the complete type and
signature inventories; full records need not materialize for unused declarations.
Focused sustained-edit coverage establishes
discarding obsolete body types, not general bounded RSS or lifetime/sanitizer
qualification.

**Specialization queries.** Eligible instantiated IR is retained before callee
binding, under the source-query context and transitive invalidation contract.
Keys use portable recipes for builtins/native identities, eligible structural
types, scalar constants and generic instances. Source nominal recipes resolve
unique declaration names in the current consumer; the enclosing declaration
context must match before reuse. Their current region patterns are retained,
not replayed by old numeric type identity. Region-free field normalization
replays current origins and remapped field types only when generic arguments,
region patterns and field names match. Closed function-pointer recipes resolve a portable signature identity to an
existing type in the current request, including alpha-equivalent higher-ranked
binders. Memoized free-region analysis rejects unsupported cycles and captured
nonstatic regions rather than retaining their old numeric identities. Runtime
region erasure may make a checked callback eligible; its current region
signature and ordinary executable admission remain mandatory. Callable type
parameters project their constraints like other source parameters; only actual
closure environments require the closure fallback.
Generated indirect-call references retain instruction positions, not generated
function IDs, and rebind to the current declaration's complete contract before
concrete callee binding. Missing current callable types or incompatible
instruction shapes cause ordinary cache misses. Other regional shapes, assembly
and generated helper identities still fall back. Imported region
signatures are created from checked contracts on demand. Region signatures are
recomputed, and calls and destructor demand are rebound
against the current result table. Only successful concrete admission publishes
entries; each successful compilation drops entries it did not reach. Library
object construction does not populate this cache.

Check and lint reuse checked non-generic native declaration contracts without
loading their executable bodies. Demanded generic bodies still specialize and
pass concrete IR admission; executable builds retain the native object and
cross-object optimization policy.

Indexed type-graph v5 admission retains archive-backed record, projection and
lookup directories rather than building consumer shells, compact descriptor
inventories or retained canonical keys. A stable native TypeId address range
reserves identities without constructing its Entry or descriptor records.
Consumer-local types start after that range; copying a store preserves native
identities without allowing later native demand to collide with local IDs.
Kind, parameter-category and erased-declaration queries read admitted archive
facts without constructing Entry or descriptor records. Materialized consumer
overrides remain authoritative; the prefix and scalar readers retain their
archive owner.
Sparse deferred prefixes allocate pages on demand, share immutable read caches
and detach before mutation. Published pages support concurrent const reads
without a steady-state cache mutex or shared-pointer copy.

The producer builds interning candidate indexes. Strict admission validates their
framing, ordering, candidate membership and correspondence to scratch
projections, alongside all structural references, nominal identities, roots
and regional cycles. Fingerprint collisions receive exact canonical-key
comparisons. Actual duplicate nonnominal identities retain the ordinary eager
canonicalization path, including aliases that resolve to the same symbol.
Region tables and structural validation remain eager, not consumer type records.
On the unique-identity indexed path, interning searches immutable archive
directories and retains candidate vectors only for requested keys. Demanded
records must reproduce their admitted projections and pass dependency-closure
validation before publication. Owned and borrowed records share one wire schema
and semantic validator; the destination remains unchanged on admission failure.
Owned materialization copies the already validated compact definition rather
than decoding the full payload again. Validation, shared arena allocation and
copying are serialized; immutable archive records remain authoritative until a
consumer detaches its own definition.

Successful region erasure is memoized within each TypeStore, including nested
and recursive normalized identities. Store copies own independent memo tables.
Mutation of a previously memoized definition clears the table and advances its
revision; an in-flight traversal cannot publish against a changed revision.
Failed erasure removes newly memoized entries rather than publishing partial
normalization. Interned identities retain the existing allocation semantics.

The admitted graph retains its immutable archive owner or snapshots caller bytes.
Borrowed descriptors are constructed only when inspected.
Parameter classification, interface ordinals, region carriers and variadic
escape checks read those descriptors without expanding owned records. A
materialized or modified slot uses its current owned definition instead; copies
retain the original immutable view. Adapter discovery starts from consumer
functions, reusing imported adapter metadata rather than walking every native
signature again. Sized/Copy and symbolic-type queries, solver candidate indexes
and IR layout/type validation use the same borrowed representation. Read-only
sequences expose const elements through const records; inspection pins the
record owner across callbacks that can extend or detach the consumer store.

Native function admission retains compact parameter/result/external-symbol
indexes and deferred checked expressions. Complete facts, generic environments
and region contracts materialize once through `ImportedFunction::contract()`;
mutable consumers detach shared contracts. Global annotation and return checks
use signature indexes rather than forcing every contract. Structural scanning
still validates discarded syntax, collection inventories and logical references.
Declaration tables expose explicit metadata headers; ordinary indexed
access always supplies complete syntax, materialized once from retained immutable
bytes and frozen remaps. Metadata rebasing updates both the immediate header and
its deferred complete record without expanding syntax. Compact signature admission avoids temporary parameter
and default vectors. Stable declaration IDs link signatures to demand-installed
syntax annotations. Imported function names retain one immutable index with a
consumer-local overlay, including cross-boundary constructor/name conflicts.

Checked constructor applicability is retained in immutable groups. Each group
records the jointly checked constructor inventory for one resolved dependency
context; its function IDs and nominal origins are eager, while applicability
constraints are archive-backed records loaded for selection or cross-group
overlap checks. Consumer checking reuses overlap results only within the same
imported group. Local/local, local/imported and independently imported groups
still undergo shape and constraint intersection checks. Retaining declarations
shares groups without loading their records; re-exporting checks all records
it serializes and binds their types and functions to the new archive identities.

Interface admission decodes the checking database once and applies finalized
record differences, sharing unchanged definitions, projections, implementations,
maps and implementation-candidate indexes. Consumer changes detach records or
enter ordered map overlays; checking and finalized region contracts remain
distinct. Initial checking metadata validation and complete coherence/selection
visibility are not deferred away.

Checked-expression admission validates every encoded syntax node, operand
inventory, fact, reference and interface dispatch without retaining an AST or
per-node fact maps. Compact root spans and dispatch summaries suffice for
admission; owned encoded slices materialize once on demand. Deferred readers
retain frozen successful remaps or explicitly retained immutable driver-owned
resolver tables, never caller-borrowing callbacks. Function-relative slices
translate deferred expression offsets back to the enclosing archive. Header
schema 4 and contract schema 18 encode each source revision once, followed by
ordinal references. Admission rejects forward or conflicting definitions before
source resolution; deferred readers retain the completed revision table.
Span extents still pass through the admitted source resolver. The driver
retains both owned declaration sections and borrowed archive backing. Demanded
nodes and cast annotations enter checker-local overlays.

Native annotation, expression and span indexes retain their immutable owners.
Function and associated-constant header matches are established at admission;
consumers bypass reconstruction only for the exact admitted header objects.
Changed or ambiguous implementation headers retain the ordinary matching path.
Constant-evaluator callable shapes are also created once on demand.

Native source inventories and generated-source provenance are immutable shared
snapshots. Diagnostics retain their owners, and archive edits detach before
mutation. Source text and encoded revisions retain slices of the immutable
archive snapshot; text mutation first acquires owned storage. Admission validates
UTF-8 and binds each encoded revision to its package identity, source ordinal,
path and text without reconstructing the text. Sections independently retain
their backing, so copied archives and surviving diagnostics never borrow a
destroyed envelope. A resident mount reuses a snapshot only when every allocated
source ID and the initial hygiene allocator position match; replay reserves the same
hygiene range. Otherwise provenance is remapped normally. Each archive retains
one mutex-protected mounted snapshot; diagnostics can outlive its archive.

Resident IR type verification retains immutable record-only snapshots and
dependency edges. Shared record identity and destructor-signature identity
invalidate changed proofs transitively; target and declaration/normalizer
contexts must match. By-value layout cycles are checked independently of
reference traversal. Proofs publish only after complete successful verification.
Snapshots do not copy type interning indexes or region/normalization caches.
Dependency publication traverses checked types and their referenced closure,
not the entire stored graph.
Function validation keeps its existing trusted-library boundary; static and
target validation still run for each request.

IR function tables share immutable native headers with their archive owner.
Reads do not detach pages; mutations use explicit indexed edits. Fixed page
storage and release/acquire publication keep deferred record references stable
while different readers materialize records. Page copying and first
materialization serialize on the page mutex. Native IR admission validates the
shared header schema directly into compact indexes, without constructing
disposable full functions. Demanded executable records decode locals, scopes and
loops without decoding their admitted headers again. The verifier's header-type
inventory remains eager; this is not a demand-only verifier.

The constant evaluator accepts either an existing source declaration or a
checked callable descriptor with resolved parameter/result shapes and borrowed
expression storage. Both paths use the same interpreter, target arithmetic,
default evaluation, unsafe checks and resource budgets. This removes the
source-body requirement from constant calls. `semantics/library` owns the
portable checked-expression arenas, resolved facts, declaration contracts and
header codec. Imported calls retain the source path's declaration eligibility
checks; importing a runtime-only declaration does not make it const-callable.
Const eligibility precedes body availability, since runtime-only imported
declarations intentionally have no constant-expression body.

Evaluation reuses a large-stack worker per calling thread; nested evaluations
run synchronously on that worker's stack with independent interpreter budgets.
Every job finishes before its borrowed host or expression storage can expire.
Constant hosts cache completed shapes as immutable shared aggregate graphs;
recursive or incomplete builds are not published, and cache hits still enforce
the caller-relative type-depth budget.

Expansion can export and import complete indexed macro inventories with private
support rules, imports/reexports, hygiene and token provenance. Logically equal
overlapping inventories deduplicate; conflicting module inventories reject.
The loader exports each source inventory to the host, which merges them through
the same expansion validation instead of replacing earlier modules' exports.
The host validates compiler/configuration/dependency identities and remaps
revision-qualified sources into receiving diagnostics, restoring source bytes
and generation provenance. Compiled rule mounting does not lex dependency
source. This boundary alone does not establish whole-library reuse eligibility.

`pipeline::prepare` seals symbolic IR only after declaration verification,
initialization and loans. Its move-only `PreparedProgram` retains the language
type store and implementation database, not the checked syntax tree.
`pipeline::compile` consumes this state for specialization and concrete
admission; ordinary source compilation uses that same path. This in-memory
boundary does not bypass metadata validation or supply a persistent interface.
Prepared state also retains successful loan-effect summaries. After
specialization, exactly unchanged functions reuse initialization results;
loan results are reused only when the function and its transitive callees
are unchanged. Static-storage users are conservatively reanalyzed. Type IDs
retain their analysis meaning across the specialization store copy; destructor
symbol remapping does not change those facts. New specializations, changed
bodies and consumer-dependent calls are analyzed again. Concrete structural
verification and cleanup planning still run for every function.

`metadata::exportTypeGraph` and `importTypeGraph` encode semantic type/region
records with logical definition/package/symbol references. Imports stage a
candidate store and commit only after validation; archive references never
become cross-build IDs. Structural types remain canonical with existing and
future consumer-created types, and region ancestry/binders remap consistently.
Regional instance interning and metadata identities include generic arguments
even when no field uses them.
The host resolves logical function/interface/package identities without
mutating the destination during import. Closure ordinals use a separate symbol
domain from source function IDs; static identities have their own domain.
The bootstrap metadata component depends on `types`, `source` and `support`,
not the frontend or LLVM. Declaration/expression encoding belongs to semantics;
symbolic-body encoding belongs to IR. Their shared references use the same
artifact-local type roots and logical symbol domains.
The declaration inventory retains package identities from type, implementation
and module declarations, even when no callable, static or interface symbol exists.

The driver-owned library archive retains revision-qualified source snapshots,
generation mappings, syntax-context binder groups and source-module scopes.
Wire source references are archive-relative; mounting allocates fresh IDs and
restores provenance before imported declarations or macros use it. Native macro
exports instead identify their original source by the logical package owner,
package-relative path and source-text revision, independent of archive keys and
source insertion order; import and definition equality retain that identity.
Header and IR source references remain archive-relative. The envelope
checks format, expected compiler/content/configuration identity and a SHA-256
commitment; its sections still require their owning semantic decoders.
Envelope v5 authenticates every metadata byte, source revision binding and
ordered, section-specific function payload digest, excluding source text and
the owning codecs' framed checked-function and IR body payloads. Its root
commitment changes when an encoded source revision or payload digest changes.
Source identity, ordinal, path and extent bindings and complete generation
provenance are validated at admission. Retained source text validates its revision
SHA and UTF-8 before first text access or mutation; copies share successful
validation. Extent-only queries do not read or validate the text.
Library discovery snapshots source bytes and the module inventory, including
in-root source links, rather than trusting timestamps. Links outside the
declared library root make that snapshot ineligible; the driver reports the
reason with `--explain` and uses ordinary source compilation. Compiler, target,
profile, checks, features and declared dependency identities participate in its key.
Compiler image identity uses its linker build ID, or a full image hash when
absent, not its installation path. Identical relocated images share cache
entries; runtime paths and content remain independently keyed.
Each native root is scanned and content-hashed once per coordinator snapshot;
larger closures reuse those captured dependency bytes and keys, not filesystem
timestamps or process-global source caches. Archive section decoding avoids
intermediate payload copies, and source mounting remaps provenance without
copying the immutable source-text inventory.
The checked-library coordinator connects these sections through lazy native
providers and a post-resolution pipeline importer. Unused native roots are not
prepared, and user roots retain shadowing priority. Imported declarations and
bodies still pass ordinary specialization and concrete admission.
Checked IR v13 records independently frame and intern callable interfaces and
implementation payloads. Private locals, parameter storage/scope details,
values, lexical scopes and array-loop metadata are deferred with the CFG;
signature, safety and linkage information remain eager. The codec owns the
shared frame index used by envelope integrity and semantic decoding; checked
declarations likewise expose their function-block extents. Checked contracts
v22 independently frame function summaries, type declarations, associated
constants and interface implementation records with their own source-revision
dictionaries. A function summary is
followed by its committed checked-function payload. Offset and
frame validation does not decode unrelated summaries. A selected summary
validates its signature inventory, source identity and default-helper joins
before publication. Native implementation admission scans frames without
classifying unused type parameters. Selection headers validate candidate
ownership and cross-phase source identity without decoding implementation
bodies. A selected body validates against the appropriate phase's interface
inventory, and its target, interface, source span, inherent names and fallback
status must reproduce every phase's selection header that shares that body.
Contract checking and region finalization skip unchanged imported bodies. The driver
does not parse either schema. Import preflights every record extent and
definition identity, decodes callable interfaces and statics, and rejects
trailing data while leaving implementation payloads encoded. Native
imports require the envelope's immutable retained payload verifiers. Each demanded
checked-function block or IR body passes its committed digest check before its
contents enter semantic decoding, then is fully validated before specialization.
Body-private string tables are included in those checks; each body's symbol
bindings are merged against the archive and previously loaded bodies.
The move-only symbol tables own each name once in stable ordered-map nodes;
reverse identity bindings borrow those names, not caller or archive strings.
Moving a table preserves its nodes and views; merging copies names into the
destination's own nodes.
The checked archive owner remains live through compilation. Library-object misses load every body
they emit, while object hits need not load bodies referenced as external
declarations. The ordinary `decodeProgram` path remains eager and validates all
bodies.
For authenticated standalone imports, IR directory decoding can overlap root
semantic checking. It uses retained archive storage and symbol references,
not the mutable root type store. The pipeline joins and validates the IR
inventory before lowering; resident and unauthenticated imports finish IR
admission before semantic checking.
Authenticated standalone imports decode the macro section only on the first
macro lookup. Producer validation and archive authentication cover unused
macro bytes; a lookup still validates the macro records and their source
bindings before expansion. Native macro revisions use the canonical snapshot
path, so a mount through a symlinked native root binds the same revision as a
direct mount. Unauthenticated and resident mounts still decode macros eagerly.
First admission retains the Store's read-only mapping without copying or
explicitly reading unused payload bytes. Store writers atomically publish new
read-only blob inodes; replacement and pruning cannot modify a live mapping.
External in-place mutation of published blobs is outside that storage contract.
Admission hashes only metadata, including source revision bindings,
checked-function summaries, type-graph storage, IR headers, statics and the
program tail, plus the payload commitments. Included fragments form logical
1 MiB digest blocks hashed on up to eight workers, matching contiguous archive
digests without concatenating the metadata stream.
Unused source text, checked-function blocks, IR body bytes and body-private
string tables are not hashed at admission. Demand hashes only the selected payload;
no whole-archive payload digest is repeated. The blob store delegates
these authenticated deferred checks to the native importer instead of adding
an eager full-blob hash.
Checked-contract admission propagates that trust to indexed declaration
framing, avoiding an unused-record rescan. Queried records still validate their
frames and directory identities; unauthenticated admission keeps its scans.
Mounting archives checks their registered physical source paths against loaded
sources; later source reads also reject an already-mounted path with the same
module-identity diagnostic. Generated-source provenance is not a physical module
identity. A raw `module.ny` remains an ordinary source root, not a library entry.
Consumer checks using `--no-cache` import native roots from `--library-dir` and
check all loaded function bodies and symbolic initialization/loans before
specialization, including unused and generic functions.
Preparation preserves already-normalized imported bodies when adapter lowering
has not changed them; imported IR still undergoes structural/type verification,
initialization and loan analysis before sealing consumer preparation. No
serialized analysis result is accepted as an executable-admission proof.
Native object keys include the actual lowered partition and its symbol
references; differing consumer generic instances remain consumer-owned. Native
partition verification failures stop compilation rather than silently switching
emission paths.
Coroutine frames use logical body identities. In split emission their body and
unwind callbacks have hidden external linkage, and only the partition owning
the coroutine body emits those definitions; layout-only users emit declarations.
O2 runs over the whole module unless an eligible Linux release entry split
allows independent O2 pipelines. Optimized IR is partitioned into
independently linkable machine units grouped by operation family and data
dependencies; cleanup/drop callbacks inherit their owner's family. Native
archive representation v3 replaces monolithic native object inputs. The linker
extracts required units rather than reading every native function's object
sections. Retention-sensitive assembly, initializers and other unsupported
partition shapes preserve the monolithic path and explicit force-loading.

Root cache misses still check and lower root code. Eligible Linux release roots
isolate loop-entry families from cold call closures, up to 16 optimization units,
matching Rust's release codegen-unit budget. Splitting stops when the cold
closure no longer dominates; the partition plan is independent of CPU count.
Exact unoptimized bitcode and compiler/target/profile/overflow identities allow
unchanged isolated units to skip both O2 and machine emission. Other units retain
whole-module O2 followed by exact optimized-unit reuse. Only the coordinator
mutates the original LLVM context or queries the unit cache. Workers parse owned
bitcode into private contexts. The pool is bounded by available CPUs; the
coordinator submits units immediately and then waits rather than delaying the
largest unit for local emission. Single-CPU execution avoids the pool and emits
the largest unit in its original context. Jobs join before module owners are
destroyed.
Native archive hits bypass native lowering, optimization and emission. The
existing bounded Store retains aggregate unit
buckets with current membership, validates object digests and rebuilds malformed
archives. Cache-only native archives may use a size-framed zstd encoding when
it is smaller; larger or uncompressible archives stay raw. The driver reads
authenticated mappings and writes decoded bytes directly to private scratch,
without first copying compressed blobs there. Raw archives also remain private
copies; neither path exposes writable shared blobs to the linker.
Invalid compressed entries are cache misses that successful builds replace.
Family batching avoids a target-machine/codegen setup for every small
native function; cold unit generation and warm selective linking remain separate
performance endpoints.
Shipped-store preparation emits complete native package archives, rooting every
nongeneric package definition and its transitive specializations and statics.
These archives use the package's complete source/configuration identity without
an application-demand suffix. Consumers first try that complete archive, so a
fresh application does not recompile native definitions absent from the
toolchain's preparation program. Normal digest admission and private scratch
restoration still apply.
Without a complete archive, native code misses specialize only the consumer's
requested nongeneric native declarations and their transitive calls, generic
instances, drop helpers and static initializer support, not every nongeneric
declaration in the archive.
Explicit exported definitions remain roots even when referenced only through
foreign aliases or assembly symbol names; their dependencies are instantiated
normally. The exported-definition index supplies this inventory without
materializing unrelated headers.
Available-externally bodies remain demanded definitions: offering a body for
inlining does not prove that LLVM will inline every call. The full checked
declaration, implementation and static catalogs remain available; unused
declarations still undergo producer semantic checking before archive publication.
Native artifact keys include the requested declaration names and external
symbols as well as the package's complete source/configuration identity.
An expanded demand selects a distinct fragment; unchanged demand reuses it
across consumer bodies. Whole-module O2 runs on that complete demanded native
closure. Function-address identity, static storage and cleanup retain the
existing cross-object contracts. This boundary does not claim fully
demand-driven metadata admission.
Cold source failures retain their original phase, source spans, related notes
and generated-source provenance when forwarded into consumer diagnostics.

Use the existing content-addressed store, lease/publication/corruption handling
and shared storage budget. Interface/object identities include compiler and
format compatibility, dependency content/facts, target, features, macro inputs
and relevant codegen/runtime policy. Visible implementation-set changes and
failed name lookups participate in invalidation. Unknown dependencies cause a
reported conservative miss; failed checking never publishes a success artifact.
Corrupt or incompatible data is reported and rebuilt, never treated as proof
that a package is valid.

Core-first completion requires two different consumers to reuse one checked
core interface and eligible native objects. Tests must distinguish that from
whole-program cache hits and from merely reusing an object after rechecking
core. Focused acceptance covers clean/warm equivalence, generics, constants,
regions and cleanup, implementation/API/private-body edits, target/profile/
feature changes, corruption, eviction and concurrent publication. Reused
unchanged work and newly required instantiations must be distinguishable in
the evidence. Record cold/warm time, memory and retained bytes; make no speedup
claim before measurement. Runner changes alone do not complete this scope.
