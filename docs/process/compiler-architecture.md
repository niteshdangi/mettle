# Compiler, runtime and library architecture

Normative component and phase contracts for the full language. Future components
are responsibilities, not delivered features.

## 1. Repository and component boundaries

Keep one repository for the compiler, first-party runtime/libraries, tools and
tests. These share language contracts and must evolve atomically. Packages
compiled by Mettle are not C++ compiler components. A separate repository is
justified by an independently owned/released product, not by folder size.

`bootstrap/` contains the C++ seed/reference compiler. `compiler/` contains the
Mettle implementation. Compiler packages use `src/main.mt` as their default
entry, with imports loading supporting modules; no separate library aggregator
is required. `kind: "library"` marks source packages that provide dependency APIs;
entry maps can pair that library with named executables. The package planner
owns manifest/version/entry validation; the driver selects requested artifacts
and publishes outputs; the LLVM adapter suppresses hosted entry wrappers for
libraries. Runtime archives are position independent for native shared output.
The component table below describes the C++ bootstrap.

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
| `documentation` | `mettle doc` and doctests: documentation extraction from the lexer's comment tokens (`///` item docs, `//!` module docs, declaration headers as written, visibility filtering, `document.cpp`), reduced markdown blocks (`markdown.cpp`), fenced-example classification and generated `@test` functions (`doctest.cpp`) and deterministic dependency-free HTML (`html.cpp`). Resolved-reference rendering accepts canonical identities from the driver; the static search index remains deterministic. | Performing name resolution, type checking, filesystem I/O, process execution, LLVM |
| `resolution` | Compilation-local module identities, distinct type/value/module/macro namespaces, item/import scopes, package alias mounting, `internal`/`pub parent` visibility boundaries and canonical declaration names; source-provider-driven module assembly | Inference, backend types or filesystem I/O |
| `packages` | `.mettle` data parsing, `package.mettle`/`lock.mettle` validation, SemVer requirements, dependency solving with features over path, local-registry and Git sources, checksums, the package build plan (mounts, build scripts and macro programs handed to the driver) and the content-addressed build store (`store`) | Source parsing, semantics, network access or artifact publication |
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
| `lint` | Semantic lints (`mettle lint`) over a checked module's side tables: unused bindings and `var`s, unused imports (recorded by `resolution` lookups), unreachable statements (checker flow summaries) and ignored Outcomes; level selection (flags, function attributes) | Mutating syntax, re-resolving names, LLVM, printing or exit policy |
| `pipeline` | Backend-independent compilation entry points and stage ordering; verified symbolic declaration preparation, specialization and concrete admission; a read-only observer of the checked module before lowering | CLI parsing, output publication, package downloads |
| `lsp` | `mettle lsp` language server: JSON-RPC/LSP framing over streams (`server.cpp`), a self-contained JSON reader/writer, UTF-16 position mapping, a token-based declaration/occurrence index that works on incomplete source (`symbols.cpp`), completion/signature help (`server.cpp`/`symbols.cpp`) and definition/reference/hover/rename planning (`navigation.cpp`); diagnostics and read-only checked facts come from the real front end (`resolution::load` + `pipeline::compile`) run on in-memory documents | LLVM, file I/O (the host supplies a source provider), process lifetime, checked-IR publication |
| `backend` | LLVM adapter, target-machine setup, optimization and object emission | Discovering unresolved names/types or deciding ownership |
| `driver` | CLI, inspection serialization, Git source fetching (system `git`), source loading, build-script and procedural-macro execution (`procedural.cpp`: host build, process run, reproducible-result reuse; `observe.cpp`: declared-input state shared with build scripts), cache-key assembly and lookup, artifact publication and native link invocation, `mettle run`/`test`/`bench` execution (`execute.cpp`: temporary builds, per-test process spawning and optional timeout, human/JSON result reporting, and doctest builds that overlay generated tests on package module sources and judge `compile_fail` examples from captured diagnostics) and `mettle doc` (`document.cpp`: package graph/name-resolution orchestration, path discovery, parse validation, warnings and output files) | Typing, inference, borrow rules or dataflow algorithms |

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

### 1.1. Self-hosted compiler: package and incremental compilation contract

The self-hosted compiler uses independently compiled Mettle packages in
`compiler/`. Modules control source organization and visibility; packages control
dependency/API boundaries; declaration queries and code-generation batches
control rebuild work. A package is not an indivisible recompilation unit.

For native scalar checking, the driver supplies parsed source units and their
package mounts; it discovers declared external files and keeps their canonical
source identities. File-module edges record visibility: private edges are
traversable only from the declaring module and its descendants. Nested scalar
call paths use the caller's package mounts only at the path head. Explicit
single-name, grouped, and aliased imports bind declared modules and scalar
functions from those roots and from file and inline modules. Inline scopes share
their containing file's bytes, syntax tree, and expression facts; each retains
its own declaration identities and can load file children from its named
subdirectory. The bindings preserve the separate
module and value namespaces; `pub import` re-exports public targets without
creating new declaration identities. Glob imports remain outside native checking.
Native `check` and `build` share package entry, feature,
registry, Git source, and lock selection; both run standalone. Git dependencies
use cached mirrors and detached checkouts; offline resolution honors pins without
fetching. With `--library-dir PATH`, they mount
`core`, `alloc`, and `std` from `PATH/NAME/module.mt` when an active import or
qualified reference requests one. Declared modules and package dependency
aliases shadow these mounts. Library sources use the same canonical identities
and file-module discovery as package sources, with no package features.
Function lookup and explicit imports honor module-private, parent-subtree,
package-internal and public visibility. Scoped functions cannot be publicly reexported.
Native cfg uses the hosted `x86_64-unknown-linux-gnu` target and the requested
debug or release profile across program, dependency, and library sources;
other targets are rejected. Mounting does not install a prelude or extend
native declaration checking.
After module discovery, native compilation resolves macros in a separate
namespace, including qualified calls, explicit imports, and public re-exports
that retain the defining module. It expands expression rules with fixed tokens
and identifier or literal captures.
Expression templates may emit a fixed qualified `caller_location` reference
with a bare type argument and field projection when defined in the same file.
Lookup and field access use the defining lexical module, not the invocation scope;
caller location uses the original invocation span. Same-file item macros can emit
functions named by captures or extensions. Fixed and captured names may overlap
only when fixed occurrences are bare type references and captured occurrences
are bare type references, bare member-call or explicit interface projection
receivers, or primitive integer receivers of `BITS`, `MIN`, or `MAX`. Other
same-spelling lexical value uses still conflict. Generated file-level
calls require a fixed, unqualified name from an active definition in the defining lexical module.
Forwarded template identifiers retain their spelling origin and are limited to
member-call selectors, implementation method names, and bare interface heads that
do not overlap ordinary names in the expansion. Recursive calls can match new
arguments; exceeding the macro recursion limit reports the active path at the
original invocation. Expansion preserves token and invocation spans.
A single matcher repetition can drive non-nested template repetitions. Its
optional matcher suffix must start with a fixed token that cannot start another
iteration or serve as the repetition separator.
A `ty` capture followed by a fixed `=>` is parsed as a complete type and
substituted with its original spelling and capture span.
Unsupported rules and generated forms are rejected when invoked.
Unshadowed assembly builtins reparse their argument token trees after lookup,
preserving diagnostics at the original token spans. Hosted x86-64 native inline
assembly accepts named `i32`/`u32` `reg` and `xmm_reg` operands and `i128`/`u128`
`xmm_reg` operands, with `in`, same-place `inout`, and `lateout` to distinct
mutable locals in an unsafe context.
Verified `InlineAssembly` records ordered inputs with optional ties, ordered
output types and classes, template references, and effects. `AssemblyOutput`
projects an output from an earlier assembly instruction in the same block.
The LLVM adapter produces one scalar or aggregate call result; lowering
publishes all projected outputs to the locals after the call. Nonlocal
destinations and global and naked assembly remain unsupported.
Feature predicates select active declarations using each
unit's package features before external modules are loaded. Ordinary builds
ignore test and benchmark annotations, not the annotated bodies. The frontend
collects signatures across all supplied units
before checking bodies. Checked calls carry a module and function index, not a
source spelling. Nongeneric inherent static methods share that call path, as do
read and mutable receivers on eligible storable Copy products. The product identity owns lookup
and duplicate detection; the declaring module owns visibility and body checking.
Inherent extensions are limited to the product's package. Implicit mutable
receivers reserve one evaluated place before arguments: overlapping reads may
complete, but overlapping writes and exclusive borrows are rejected. An
explicit `mut` receiver borrow is immediately exclusive, even for a read method.
Read receivers hold a shared loan across argument evaluation; their IR parameters
and projections cannot be used for writes or mutable calls. Lowering passes the
evaluated place as the first argument only if argument evaluation completes.
Supported read declarations use `fn` or `receiver read self: Self` (or the same
nominal product type); consuming receivers, view-wrapper signatures, first-class
read views of products, and read receivers on non-Copy products remain unsupported.
Initialized locals carry function-local binding
identities. Expression facts remain indexed by the owning syntax unit.
Direct calls to unsafe native functions require an enclosing unsafe block or
unsafe function, including in unreachable source. Fixed-arity C imports use
the same check for explicitly unsafe declarations.
Native scalar constants are resolved across declarations and imports before
evaluation. Required evaluation memoizes dependencies, checks arithmetic in
every profile, and rejects cycles. Constant references lower to typed immediates.
The unshadowed `core.intrinsics.abort()` ends the current CFG path with an
explicit trap terminator; it neither yields a value nor unwinds. Direct calls
to functions returning `Never` also terminate a CFG path without a value.
Native generic functions can specialize a `fn(): T` bound to a safe named
function or an explicitly result-typed, capture-free literal. The exact target
is part of the specialization and lowers to a typed direct call, including for
owned results. This does not introduce a closure environment or indirect
calling convention.
Native checking supports same-module static scalar interface methods and
read receiver methods on scalars and eligible Copy products with scalar inputs
and results. Concrete scalar read methods can also borrow scalar arguments,
including `read other: Self`, and return an eligible Copy enum. Read receiver
calls pass a shared place and select the
implementation by exact scalar or nominal product identity. Interfaces may
have scalar type arguments, substituted in static results. An explicit
`T.(Interface).method(...)` call binds directly to the selected function,
preferring an ordinary implementation over `@fallback` and rejecting overlap
within either class for the same target and ordered type arguments. Associated
types declared without bounds or defaults may be defined with direct scalar
types. Static `Self.Output` result contracts and explicit associated projections
in scalar signatures, local annotations, casts, and layout types select the same
implementation as method dispatch.
Named associated type equalities on nongeneric interface bounds of generic
functions support direct native scalar types. One witness must satisfy all
equalities in an applied bound, preferring an ordinary matching witness over
a matching fallback. Forwarding a type parameter requires a matching clause
in the caller's bounds that supplies every requested member equality.
Abstract readonly interface defaults can match an optional Copy enum returned
by a method on `self`. The present binding stays in its arm and may call a
visible readonly enum method with no additional arguments. This checks the
abstract declaration; it does not materialize applied witnesses.
Ordinary safe functions can specialize explicit `read` parameters with bare
nongeneric interface types to eligible Copy products. Qualified names and imports
resolve to the defining interface in the function's declaration scope. A
product implementation may live in another module, but its package must own the
product or interface. Each parameter
has an independent nominal substitution and is passed as a read place.
Their bodies are checked against the declared interfaces before specialization,
and bound method calls lower directly to the selected implementations.
Inherent read receivers on eligible Copy products can return a direct
receiver or field borrow as `read T from self`. The verifier traces the
returned place through readonly field addresses to argument zero. At present
callers consume the borrow with an immediate Copy field read. Nongeneric read
interface methods can declare the same result with a concrete, sized Copy
product resolved in the interface's defining module. Implementations must match
its nominal type and receiver source; bare-bound dispatch uses the same
verified readonly return path. A non-Copy nominal product consisting solely
of a `[u8]` field has no static object layout. Its readonly view carries the
address and byte count; projection preserves both as a borrowed `[u8]` view.
The verifier requires the matching nominal declaration and exact receiver
source for an inherent `read Self from self` result. By-value uses are
rejected. For a straight-line helper with a `read T from bytes` result, the native subset supports
`core.ptr.from_ref` on the named byte-slice parameter or its subslice, unsafe
`core.mem.transmute` to `ptr<read T>`, and an unsafe readonly reborrow. The
verifier checks each typed transition and traces the returned descriptor back
to the declared parameter. Lowering preserves the address and byte count
without changing readonly authority or nominal identity. Raw descriptor values
cannot cross function signatures or block edges. Bare read-interface parameters
can specialize to both sized Copy and nominal byte-tail receivers. A readonly
method can return the exact nominal byte-tail view from `self`, directly or
through a named-source conversion of a receiver byte field. The verifier
follows that call's declared source argument back to the receiver; callers
can immediately read the byte field's length or a byte through bound dispatch.
An inherent byte-tail receiver method can return `read [u8] from self` by
projecting its byte field. A conversion can consume that result directly:
the verifier follows the named source argument and then the slice method's
receiver. The result remains a borrowed descriptor, not a static view.
Canonical `Text.as_bytes` preserves the descriptor and only produces a
static byte view from static text. The existing unsafe transmute from a
readonly raw byte-slice pointer to a Copy product with exactly
`ptr<read u8>` and `usize` fields preserves the address and length.
This is the conversion used by `core.slice.data`; it cannot produce a
mutable pointer or upgrade the backing to a safe static view.
Stored borrows, general raw casts, and mutable or general structural unsized
views remain unsupported.
Projection-based definitions, cross-module associated projections,
general bare interface parameters, generic implementations
or method inputs, and bounds on associated type declarations remain unsupported.
Abstract generic bounds propagate positional superinterface arguments by
substitution, including omitted `Self` defaults. Concrete witnesses for
applied superinterfaces are not yet supported.
For supported interface contracts, `unsafe interface` requires a matching
`unsafe extend`; a safe interface cannot be implemented with `unsafe extend`.
Nongeneric unsafe interfaces without associated types can declare mutable
receivers on sized Copy products, place parameters, and thin-pointer successes
with Copy typed errors. Witness signatures are resolved in their respective
declaration scopes and checked for exact nominal identity, access, and method
unsafety. This does not admit captured pointer outcomes, inherited default body
execution for unsafe interfaces, or mutable dispatch through a generic bound.
Bare safe interfaces can use the typed witness path for mutable receivers,
nominal parameters and representable Copy effects. An explicit `read` or `mut`
receiver of type `Self` selects the same access as the implicit receiver form.
A nonthrowing safe witness on a Copy product may return its sole mutable
receiver in the same declared region. Verified IR requires a direct return of
that parameter. A direct selected call initialized into a `var` borrows the
original place through the last statement that uses the view; forwarding the
view into another returned loan is not yet supported. Supported defaults are
checked in the interface's scope even if there is no witness. Each omitted
default is lowered against the completed concrete witness, so calls on `self`
select interface methods rather than same-named inherent methods. General
default bodies, erased witnesses and owned typed effects remain unsupported.
A nonthrowing safe typed default can consume a concrete non-Copy `Self`
into an already representable unary owned result such as `Wrapper<Self>`.
Dispatch moves the receiver into the selected witness; a borrowed or
previously moved receiver is rejected. This does not admit method-generic
consuming defaults.
A concrete safe witness may take a shared Copy descriptor containing one
region-bound byte slice. Interface and implementation use the same parameter
slot regardless of binder spelling; the nominal descriptor must match.
A concrete safe witness can also take a nominal non-Copy descriptor with one
exclusive byte-slice field. The caller constructs it directly in the argument
from writable array storage; the descriptor is consumed by that call.
The witness can reborrow its field into an immediate shared or exclusive
slice-consuming call. Backing storage and field loans cannot overlap a live
exclusive loan. These descriptors cannot be stored, returned, or copied, and
they never enter owned drop lowering. Slices of descriptors are not yet admitted.
Native checking resolves nongeneric field-only products by declaration identity
across qualified paths and explicit imports, independently of functions and
modules. Products may contain scalars, static read byte slices, other supported
products, fieldless enums, and thin raw pointers. On the hosted target,
inhabited fieldless enums without an explicit representation use native `i32`
storage and signed `i32` discriminants; empty enums have size zero and alignment
one and cannot specify an integer representation. Native checking currently
supports literal discriminants, not nonliteral required constants.
Readonly inherent methods on supported Copy enums use the enum's nominal
value in IR and preserve shared access checks at the call site.
Layout visits by-value dependencies before their containers, including
dependencies between products and supported payload enums. It rejects cycles
and non-Copy fields of Copy products. Thin pointers to sized, materializable
non-region products retain exact pointee identity and access in field construction,
projection and verified IR. Pointer edges do not participate in size calculation;
containers of unsupported pointees remain layout-only. This does not admit raw
dereference or receiver dispatch. Fixed scalar arrays in borrowed products
retain their inline layout. Indexing or reborrowing a field projects its
address directly and preserves the receiver's access. Array-bearing products
do not yet admit native construction or by-value array field extraction.
Native Copy products can store Optional
fields with supported nonrecursive Copy payloads. Layout places an `i32` presence tag
before the aligned payload, and construction of `none` initializes the inactive
payload to zero. Projection yields an Optional value, not a writable field place.
Hosted size, alignment and offsets
are recorded for default and `@layout(C)` products. Native
`core.mem.size_of<T>()` and `core.mem.align_of<T>()` lower checked layouts to
`usize` constants. Explicit applications of type-only product templates can be
queried with these intrinsics. Concrete applications in field and function type
annotations also receive nominal product identities for layout and signature
checking. An explicit argument and an equivalent default produce the same
identity. Substitution uses the template's defining scope for fields, bounds
and defaults; bounds on concrete nominal products require the exact interface
witness. For eligible owned specializations, a destructor that does not
reference template parameters or `Self` is checked with a mutable receiver of the
exact concrete type and registered with ordinary drop lowering. A generic
function can return a single-parameter dependent owner and construct it by
its exact template name. A call may infer the owner's type argument from an
exact nominal product pointer without changing its access or dropping the
type argument's bounds. The application must already be interned with a
checked destructor. A direct result or typed success transfers cleanup to the
caller; failure does not initialize the success root. A `take` parameter may
use the same unary application form and receives cleanup for the exact
concrete owner. This does not materialize new applications or admit
destructors that the compiler cannot check. General constructor inference
and symbolic destructor bodies remain unsupported.

Native `core.cell.RefCell<T>` construction for supported sized payloads
uses a compiler-interned, non-Copy product with a private `isize` counter
initialized to zero and the owned payload in the second field. Normal
product cleanup drops that payload. A generic function can initialize an
optional `RefCell<T>` through an unsafe `UnsafeCell.get` and return a
readonly view sourced from that parameter. Specialization preserves the
source index, and IR verification traces each return back to that input.
Guard acquisition and `from static` results are not supported by this path.

Fixed-signature `extern "C"` definitions with supported scalar and pointer
types go through ordinary body checking, lowering and IR verification. The
backend exports the C symbol and applies ABI extension attributes to narrow
integers on definitions and calls. Library builds can emit LLVM IR or an
object without synthesizing `main`.

A checked concrete destructor can invoke a mutable unsafe witness through
`(*self.field).method(...)` inside an explicit unsafe context. The field must
be a mutable pointer to the exact concrete type substituted for the bounded
parameter. The frontend checks the field read and selects the method through
that parameter's declared unsafe interface bounds, not unrelated methods.
IR verifies the destructor, the field and receiver types, the concrete
callee's unsafe signature, and each argument. The raw pointer
is passed directly to the witness; no general raw place or safe loan is created.
The caller of the unsafe code must ensure the pointer has provenance for live,
aligned, initialized storage of the exact pointee and exclusive access without
conflicting aliases for the whole call. Neither checking nor LLVM lowering
assumes those obligations are proved by the pointer's type.
Native checking admits positional construction and read field projection of
Copy products whose fields are scalars, `read [u8] from static`,
canonical `read Text from static`, eligible Optional values, or other eligible
Copy products. Text field projections yield static read values, never byte views
or writable field places. Product values retain nominal module and declaration
identities in checked facts and verified CFG operands, including across block edges. The
LLVM adapter emits named aggregates and uses `insertvalue` and `extractvalue`.
Safe ordinary functions pass and return eligible products by value on direct
calls. Signatures resolve after imports and product layout, and call and return
verification compare exact nominal identities across modules. Unsafe product
signatures and explicitly represented, pointer-bearing or non-Copy products
remain outside this value path.
Anonymous read slice parameters of eligible Copy products retain the nominal
element type in verified IR. Length, checked Copy indexing, and forwarding or
reslicing preserve the read view and its call-bounded lifetime. A nonempty array
literal can supply such a parameter in a direct call that returns normally and
does not require default arguments. Its elements
are evaluated left to right and the verifier checks their nominal type and the
array's storage size. Only the call operand can name the backing array; LLVM
reserves fixed entry-block storage per call site and fills it before each call.
Native source does not yet support general nominal fixed-array values or
returning these borrowed views.
Scalar fixed-array fields with literal extents participate in product layout,
including the element alignment of a zero-length field. A borrowed product can
project an array field as storage for indexing and call-scoped reborrows.
The IR verifier disallows whole values of array-bearing aggregates, including
through nested fields. Source construction of these products is not yet supported.
Products with unconstrained region parameters can lay out readonly slice fields
that name one of those parameters. Each such field occupies a pointer and a
length, regardless of the element or region argument. Layout queries may omit
region arguments or supply `region static`. Eligible Copy products can carry
one readonly byte or nominal Copy-product slice tied to a single named region.
Construction, projection and subslicing preserve the pointee and backing.
A named result borrows from its declared slice or descriptor parameter; calls
substitute the actual argument's backing. Only static backing can satisfy a
static result.

A nested builder may pass an array-backed descriptor directly into a consuming
call. The initialized array occupies a fixed entry-block slot. Verified IR
transfers its temporary backing from the slice to the returned descriptor,
across control-flow edges when necessary, and consumes it at the outer call.
It cannot be copied across an edge, reused after consumption, or returned
from the caller. The LLVM representation adds no runtime provenance field.
Region products cannot enter ordinary product storage, effect payloads, or
nominal array operands. General region signatures and methods remain unsupported.

The native IR represents whole owned products and enums with typed frame roots. The
verifier checks that consuming parameters and constructed values have exactly
one owner, that a root is initialized before borrowing, moving or dropping it,
and that only checked readonly payload projections carry a root loan across
control-flow edges. The LLVM adapter
keeps root storage and live flags in the wrapper frame across panic unwinding,
runs the destructor before its fields, and clears each flag before calling
drop glue. Only the active enum variant contributes fields to cleanup. A checked
owned default borrowed by a call is lowered to a frame
root, with reverse-order drops after normal or typed-error completion and
panic cleanup through the wrapper. Source checking does not yet register
concrete destructors or admit non-Copy product defaults.

Native layout queries accept unannotated positional enums with supported field
layouts, including nested enums and non-Copy products. Source construction and
matching of non-Copy enum values are not yet supported. Named region enum
declarations check their view sources and compute thin or fat product view
layout; their applications and runtime values remain unsupported.
Generic regional enum declarations can check a borrowed type parameter and a
payload projected from its direct interface bound. These abstract declarations
have no concrete layout and cannot construct or match runtime values.
The frozen default layout places variant fields
after the `i32` tag in declaration order, with distinct naturally aligned
slots for each alternative. Construction initializes inactive slots to zero.
An IR variant branch checks the nominal enum and yields the selected payload
fields only on the matching edge. Positional match arms bind Copy fields or
discard them, and ordinary calls and typed failures carry the nominal value
without changing its layout.
The readonly variant branch tests the tag through an enum place. Its matching
edge prepends payload parameters: Copy fields are loaded, and owning fields
remain readonly product or enum places. The verifier checks the source root
before projecting or forwarding a loan, and joins require the same root and
projection. Move and drop invalidate loans, and projected places cannot escape
as return values. Product and enum layout dependencies are checked together
before emitting storage or drop glue. Source `match read` accepts a payload
enum field rooted in a readonly product parameter. Owning product bindings
are lexical readonly loans and require concrete storage metadata. Consuming
patterns and borrowed nested non-Copy enum bindings are not admitted here.

Inhabited Copy fieldless enum variants retain their own nominal identity in
locals, CFG joins and ordinary function signatures. The verifier checks variant
tags against the declared alternatives; LLVM emits the checked tag width.
Unguarded `match`, `if let` and `while let` accept qualified fieldless variants,
wildcards and or-patterns. Exhaustiveness uses declaration-local variant
ordinals; lowering evaluates each scrutinee once per test and joins only
completing arms. A verified tag test requires an operand of the exact nominal
enum type and a declared tag. Guards, nested payload patterns, other explicit
match access modes, general enum comparison and C signatures remain unsupported.
Native `char` has distinct type identity and four-byte storage. Verified
constants must be Unicode scalars; casts to `char` accept only `u8`, and
comparisons and integer casts out of `char` use unsigned code points. Native
C signatures do not yet admit `char`.
Ordinary native functions may borrow initialized integers, booleans, characters
and eligible Copy products through `mut` parameters. Mutable locals and parameters lend
their storage, including nested scalar and product fields; computed arguments
use initialized temporaries. Checking compares structural field paths under
each resolved binding, permitting disjoint siblings but rejecting conflicting
reads, writes and reborrows through the remaining argument evaluation. Verified
IR keeps places distinct from values and raw pointers, with nominally typed
projections, exact place types on edges and calls, and no place returns or C
signatures. IR may construct an array-bearing, destructor-free product place
from exactly one initialized value per scalar or fixed-array field, without
forming a whole product value. This does not yet expose source `init`.
LLVM reserves each allocation once at function entry and stores
the initial value where the declaration or temporary executes. Unit and static
byte fields cannot yet be used as storage projections. Instance receivers are
not yet supported.
Ordinary nongeneric native functions support scalar (including Unit), eligible
Copy product and supported inhabited Copy enum success and failure payloads.
A propagating `try` requires the exact declared error type, including nominal
identity, and `throw` exits with that type. A verified invoke supplies
the selected payload as the last parameter of its success or failure edge;
`Never` success has no success edge. Propagation exits the function through
typed failure, not panic. LLVM lowers these private direct calls and exits to
a tagged result with initialized inactive storage. A direct throwing call
can instead be captured as a stored `Outcome<T, E>` with the same private
representation. Context-typed `success` and `failure` construct this value,
and an exhaustive two-arm match supplies only the selected typed payload to
its arm. Compound capture, nested outcomes, general payload patterns, outcome
places, and `Never` as a stored payload remain unsupported. Hosted entry and
C ABI cannot expose typed failure; `throws Never` and direct pointer or view
payloads remain unsupported. Product eligibility is unchanged.
Native typed-generic functions check `throw` against the abstract error
annotation before specialization. Direct instantiations with supported
parameter and payload types carry the exact instantiated error type into
`try` and `capture`. Concrete readonly product parameters preserve their nominal
identity and passing mode, including byte-tail views. Explicit `take` consumes
a named Outcome even when both payloads are Copy; CFG initialization checking
rejects later reads of that local or value parameter.
Native `T?` uses the same eligible Copy payloads but a distinct optional type
and presence tag. `present` and `none` use an expected optional type. The
present edge of a verified optional switch supplies its payload; the absent
edge does not. A `while let present(name)` binding is visible only in later
condition clauses and the current iteration body. Nested optionals, implicit
injection, optional places and general optional patterns remain unsupported.
Byte strings refer to immutable static storage and carry a separate byte count.
Native checking retains the decoded extent of a byte string as a fixed byte
array until it is coerced to a `read [u8] from static` view. A bare integer
subscript outside a fixed extent is a type error; views and other subscript
expressions use a checked byte load. Native direct functions accept anonymous
immutable byte-slice parameters (`read b: [u8]` or `b: [u8]`). Verified CFG
distinguishes those views from static views despite their identical LLVM
representation: calls and joins can shorten static provenance, and subslices
preserve their base provenance. Anonymous views cannot escape through a
return, stored product, typed failure or C ABI. A named fixed `[u8; N]` place
or a range of that place can supply a readonly view to a direct call with no
borrowed result. The shared loan starts after evaluating any range bounds and
lasts through the call. Verified CFG checks the descriptor extent against the
array place and consumes the temporary at the call. LLVM uses the original
storage address and extent without
copying the buffer. Byte loads accept both view
types and `i32` or `usize` indices. LLVM sign-extends `i32`, checks the
unsigned offset against the byte count, and loads only on the success edge.
Immutable static byte arrays, including zero-length arrays, can supply
readonly slice arguments backed by the named global storage.
Subslice ranges evaluate the base and `usize` bounds left to right, default to the
start and end of the source view, and check ordering and extent before adjusting
the pointer. An inclusive endpoint must name an element, not the end of the
view. Direct calls and concrete typed witnesses also accept scoped exclusive
byte slices from writable fixed arrays or exclusive slice parameters. A
fixed-array subrange evaluates its bounds before taking the loan. The checker
rejects overlapping source loans; the verifier checks write authority and
consumption of each temporary descriptor. Indexing uses the same bounds check
before an exclusive byte store. These slices cannot be stored or returned.
Text literals decode escapes and normalize block indentation and line endings
before emission as verified UTF-8 static storage. Native `read` parameters of
canonical `core.text.Text` accept literals and can forward borrowed Text. The
IR distinguishes Text from bytes and static backing from a parameter loan,
even though they share a pointer-and-length representation. Explicit `read Text
from static` results preserve static backing through calls and branch joins.
An `if` or exhaustive `match` may shorten a static input to an anonymous Text
loan when another branch supplies a loan; such a join cannot then be returned
as static. Text supports byte length and emptiness but not indexing.
Ordinary safe direct functions may declare trailing scalar, borrowed Text or
readonly Copy product defaults. A Text default must have static backing.
A Copy product default returning a fresh value is materialized in caller
storage and passed by readonly reference. Earlier required parameters
can also be eligible Copy products, enums, optionals, or supported read views.
Each default is checked in its declaration module as a private
function of the earlier parameters, even when never used. Calls evaluate
supplied positional arguments first, then call the missing defaults in
declaration order with the values already computed. These calls use the
ordinary verified IR call contract. A region-only binder may anchor a required
readonly slice parameter; a default can read that slice without transferring
its backing. Calls needing a default cannot share affine array temporaries
between a helper and the target. Named arguments and defaults on methods,
type-generic functions, or other parameter access modes remain unsupported.
Unsafe default expressions, typed failure propagation from a default, and caller
tracking remain unsupported. An otherwise supported direct throwing function
evaluates its defaults before the call, whether the result is propagated or
captured.
Generic bodies can bind immutable locals and capture direct nongeneric
throwing calls. Named `success` and `failure` payload patterns preserve
the exact checked result types and scope their bindings to each arm.
Concrete mutable scalar parameters in generic functions use the same exclusive
place contract as nongeneric parameters. The generic body checks reads and
assignments against the scalar type before specialization.
Explicit `read [u8]` parameters retain readonly byte-slice access in generic
bodies and after specialization. A call on a `mut` type parameter can capture
the typed failure of a method declared by a bare safe interface bound. The
body checks that declaration before specialization and the concrete call uses
the bound's witness.
Flat tuple results can use bare generic parameters as components when the
specialization makes the tuple Copy, with the same structural identity as an
equivalent nongeneric tuple annotation.
Concrete applied readonly witnesses distinguish positional nominal type
identities as well as scalars. Explicit interface calls resolve the contract
through normal imports and check borrowed arguments and associated results
against the selected witness. Mounted `core`, `alloc`, and `std` retain their
dependency layering but share the standard library's coherence identity.
Readonly witness methods can return a single-region associated family using
the receiver's declared region when the witness supplies a region-independent
result. Concrete family results must satisfy their declared associated-type
equalities; region-dependent result carriers are not lowered by this path.
Ordinary tracked functions forward a hidden caller-location pointer through
direct calls, including diverging calls. The hosted entry supplies the
declaration location; untracked functions supply the original source location
of each call or intrinsic, using the invocation for macro-generated code.
The IR verifier requires the intrinsic's nominal result to contain a static
read byte slice followed by two `u64` fields.
Native checking supports signed and unsigned 8-, 16-, 32-, 64-, and 128-bit
integers and hosted 64-bit `isize` and `usize`. Both 128-bit types use LLVM
`i128` for native values and direct calls; by-value 128-bit C imports are not
supported.
Unsuffixed literals resolve against their integer constraints before falling
back to `i32`. Checked literals and required constants retain all 128 bits;
arithmetic and explicit integer casts preserve logical scalar types in IR,
including at equal widths.
Binary bitwise operations require matching integer types. Unary `!` negates a
boolean or complements an integer at its width. Shifts preserve the left operand's
type and check or mask the independently typed count.
The primitive integer methods `trailing_zeros()`, `wrapping_add(rhs)`,
`wrapping_sub(rhs)`, `wrapping_mul(rhs)` and `rotate_right(count)` also work in
required constants.
Wrapping operands match the receiver type. Rotation takes a `u32` count modulo
the receiver width. Trailing zero count returns `u32` and yields that width for zero.
Runtime integer `to_be_bytes()` produces a fixed `u8` array of the receiver's
width in bytes, preserving its bits and placing the most significant byte first.
The hosted LLVM adapter reverses little-endian lanes and stores at byte alignment.
Primitive integer `BITS` has type `u32`; `MIN` and `MAX` have the receiver's
integer type. Local value receivers take precedence over primitive names.
Public syntax inspection projects the native tree into the reference JSON
shape; the frontend continues to consume the original lossless tree.
Checked expression facts belong to a function body or constant initializer.
Each table covers only its expression subtree; lowering pairs a function
signature with its own facts while continuing to share the source tree.
Native fixed-array constants currently admit scalar elements in explicit lists
with literal extents. The required-constant evaluator checks the entire
initializer before publishing any element; an index into an active initializer
is a dependency cycle. Lowering interns each array once in the verified IR.
Readonly scalar statics use the same required-constant evaluator, including
forward dependencies and cycle rejection. Runtime reads and shared borrows
use a verified read-only address for each declaration, lowered to immutable
LLVM storage. Canonical null-initialized `AtomicPtr<T>` statics with supported
scalar pointees instead use aligned writable storage and expose only a shared
atomic place. Loads and strong compare-exchange preserve the exact pointer
type; compare-exchange returns the observed pointer in either outcome.
Runtime order validation precedes memory access. Acquire loads synchronize
with release writes they observe; a failed compare-exchange performs only
its ordered load. A canonical `UnsafeCell<T?>` static with a supported owned
product payload can start at `none`. Unsafe dereference can replace the
optional from an owned root or enter a tag-checked match with a shared payload
place. Replacement transfers the new value even if dropping the old payload
unwinds. Matching does not move the payload, and native payload borrows stay
within the arm. Unsafe callers must synchronize accesses and must not
invalidate a live borrow. General mutable and aggregate statics remain unsupported.
LLVM emits typed immutable storage and checks the index before computing the
element address. Runtime scalar array literals and repeats use fixed-layout
local storage; repeats evaluate their operand once and fill with a loop.
Whole-array copies use disjoint storage and a byte copy, not LLVM aggregate SSA.
Array values do not cross IR block boundaries; indexed places preserve access
mode and are produced only after a bounds check.
For sized address-only products with scalar and fixed-array fields and no
destructor or region field, IR can construct a place from one initialized
operand of the exact type for each field. LLVM stores the scalar fields and
copies the arrays into the product's stack slot without forming a whole product
SSA value. A function without a receiver-borrow source can return such a place
only by directly constructing it or by finishing field-wise construction. In
either case LLVM writes into a fresh caller-provided result slot, never a
returned callee stack address. The IR verifier checks that each field is
initialized on every incoming path before a field read or successful finish.
Only the completed product can be published. Source `init` uses this path for
nonthrowing constructors on supported address-only products and hides the
generated field constructor. Both checking and building reject a field read
or successful exit that lacks initialization on an incoming path. Cleanup of
partly initialized owned fields is not supported.
Native generic free functions are resolved by declaration identity.
Their bodies are checked against abstract parameter identities before a call
can specialize them. An unresolved, unqualified `Static` adds a structural
obligation; `unsized` removes the implicit sized requirement without permitting
unsized by-value slots. Bare nominal interface bounds resolve in the declaring
module and require an exact product witness. Associated equalities in one
clause must match one witness before ordinary or fallback selection. A bounded
associated definition resolves in its implementation scope and must satisfy
its bound using exact nominal or scalar type identities. Abstract forwarding
requires a caller clause that entails the requested clause. Explicitly sourced
readonly equalities compare pointee identity and the substituted caller region
during abstract forwarding. Mixed region/type signatures also check readonly
dependent slices by element slot and region, and compare positional interface
arguments separately from associated equalities. An omitted interface argument
defaulted to `Self` resolves to the bound subject in an abstract function
bound; it does not equate the interface's abstract slots inside a default
method. Concrete witnesses for these interface parameters and runtime
specialization of mixed region/type signatures are not supported.
A fixed, region-free nominal mutable
parameter keeps its place ABI in a generic specialization and can be reborrowed
into an ordinary supported helper. Type-parameter `mut` arguments also retain
the place ABI when specialized to supported sized nominal products. Argument checking still
rejects overlapping read and mutable loans.
Free runtime generics can carry the canonical elided `format` message
parameter through specialization without treating it as an ordinary value.
Dependent Copy products can specialize thin and byte-slice raw pointer
fields while preserving the nominal identity and the field's access mode.
Mixed product templates can check sourced exclusive field declarations
without materializing a concrete regional layout. Bare nominal superinterfaces
resolve before witness checking; each implementation must have its declared
parent witnesses. Read dispatch visits
each inherited declaration once, including through a diamond. A bound alone
does not lower witness calls. Safe consuming defaults on owned receivers
can return the taken argument or construct a product of both inputs. They
specialize by declaration and ordered receiver/argument identities. A missing
concrete product instance is resolved and laid out on demand using its declared fields.
A concrete taking witness can return its resolved nominal associated
product without erasing the result's identity or copying the receiver.
Canonical `UnwindSafe` and `RefUnwindSafe` bounds on supported plain products
derive from their fields; a nominal opt-out for either marker blocks that proof
transitively without creating a witness. Unsupported structural shapes do not
silently satisfy the bound.
Raw-pointer parameters and results can substitute a sized type argument or a
byte slice while preserving access and exact pointee identity. A raw byte-slice
pointer carries an address and length, not a language loan or the restricted
byte-tail witness capability. Recovering a read view requires an unsafe context
and valid initialized storage for the duration of use. This does not add general
unsized-pointer support or owned generic construction.
By-value type parameters still specialize only to scalars;
type-only arguments can also identify supported nominal types, slices and
canonical `Text`. Concrete functions are interned by declaration and ordered
exact type arguments, not layout, before checking their instance bodies.
Explicit generic calls to inherent static product methods use the same
specialization path, after nominal owner and method visibility resolution.
Only concrete functions enter IR. Generic const functions cannot forward to
runtime-only callees. Calls to unsafe generic free functions require an unsafe
block or function in both the abstract body and its concrete instance; the
instance retains the declaration's unsafe contract. `core.intrinsics.type_id<T>()`
keeps the supported resolved type symbolic in required constants and in CFG.
Constant evaluation compares identity tokens only for equality; native LLVM lowering takes the address of one
non-mergeable symbol per identity in the linked program. Nominal identity does
not depend on layout. Ordinary function calls and product-valued declarations
are not yet supported in required constants.
Transparent aliases resolve eagerly in their defining scope. Alias and
product application identities are interned before their fields are expanded,
so a pointer to a recursive application does not create an alias cycle while
a by-value field still triggers layout cycle checking. Tuple aliases and
concrete inline tuple results share identity and layout by ordered component
types. Eligible Copy components support contextual construction, numeric
projection and typed success results. Layout-only components do not become
values, and the structural storage slot does not confer nominal ownership.
Generic functions can return canonical `read Text from static`.
`core.intrinsics.type_name<T>()` lowers supported resolved types to immutable
Text using diagnostic spelling, not a type identity token. This Text result
does not enter the native scalar constant evaluator.
Explicit `read Text from static` constants can hold literals and refer to other
such constants. The required evaluator follows the same dependency and cycle
checks as scalar constants and retains the defining literal for static-view
lowering.
Readonly generic parameters infer exact type arguments from supported places
and views. A sized argument uses the existing checked place ABI; Text, byte-tail
products, and supported slices retain their readonly descriptor ABI. Inference
checks the same bounds as explicit arguments, including implicit sizedness.
Until caller move checking is available, a consuming generic parameter can
take a temporary but cannot move from an ordinary caller's place.
Native scalar lowering emits blocks with ordered local value definitions and
explicit arguments on control-flow edges. Assignments replace the current SSA
value of a scalar local; joins merge live local values and pending expression
operands independently, including on scalar `while` backedges. Explicit returns
terminate their path without forwarding values to a join. Scalar loop transfers
forward only the target's live locals and pending operands, plus the break
value when exiting a value-producing `loop`. Bounded integer `for` ranges
evaluate their bounds once and advance before re-entering the body; an inclusive
range exits after its last value without incrementing it. Iterating over a
fixed scalar array place holds a shared loan across the loop and visits its
elements in index order without copying the array. Each iteration binds a
scalar copy that can be taken or passed by address to a `read` scalar parameter
without borrowing the array element itself. Condition chains and short-circuit
operators branch before evaluating the next operand.
Validated `@inline` hints travel on function definitions through IR to LLVM.
The IR verifier checks
operands, edge arguments, reachability, call signatures and returns before
exposing an immutable verified program. Owned values are not admitted yet.
`mettle-selfhost build INPUT -o OUTPUT` compiles scalar standalone files and
packages with executable entries for hosted Linux x86-64. It verifies emitted
LLVM with the pinned `llvm-as` from `PATH`, then links with pinned Clang and
its sibling LLD. Use `--cc` to select
Clang or `--emit llvm` to stop before linking. The runtime archive is taken
from `METTLE_RUNTIME` or from beside the compiler. `--profile` defaults to
`debug`, with `--overflow-checks on|off` overriding the profile. Output is
published atomically; host-tool execution and entryless artifacts remain unsupported.
The C++ component table above describes the bootstrap implementation; it does
not prescribe one Mettle package per C++ component.

| Package (`mettle-` prefix) | Owns | Direct compiler-package dependencies |
| --- | --- | --- |
| `foundation` | Source snapshots, spans, diagnostics, identifier/storage primitives | None |
| `syntax` | Tokens, lossless parsed syntax and recovery | foundation |
| `types` | Language types, region identities, target facts and layout contracts | foundation |
| `ir` | Typed CFG, places, structural verification and serialization model | foundation, types |
| `frontend` | Expansion, resolution, constants, typing, interface/region solving and checked facts | foundation, syntax, types |
| `middle` | Lowering, ownership/dataflow, cleanup, instantiation and language optimizations | foundation, syntax, types, ir, frontend |
| `pipeline` | Revision/query ownership, dependency tracking and verified compilation entry points | foundation, syntax, types, ir, frontend, middle |
| `packages` | Manifest/lock resolution, build graph and bounded artifact store | foundation |
| `backend-llvm` | LLVM lowering, optimization, object/debug/unwind emission and physical ABI | foundation, types, ir |
| `editor` | LSP, documentation and lint presentation through shared compiler results | foundation, syntax, types, frontend, pipeline |
| `driver` | CLI, source providers, execution, build scheduling, linking and publication | foundation, syntax, types, ir, pipeline, packages, backend-llvm, editor |

These dependencies are acyclic and explicit in package manifests. Library and
runtime dependencies retain their existing layer rules. Add packages when their
implementation starts; do not create empty packages. `frontend` retains separate
resolution/checking/solver modules; `middle` retains separate lowering/analysis/
cleanup/instance modules. Their APIs use typed IDs and compilation-owned stores,
not mutable cross-package pointer graphs. CLI/editor share an in-memory pipeline;
the driver injects filesystem, process, macro-host and numerical services.
LLVM handles and foreign calls remain inside the backend adapter.

**Independent compilation.** Each package publishes an indexed, versioned binary
interface and native object batches. Interfaces contain resolved exports, access/
region/effect contracts, required layout/drop facts, implementation-selection
metadata, and verified symbolic IR for generics, constants and cross-package
inlining, including referenced private support definitions. Consumers do not
reparse or recheck unchanged dependency source. Persist logical definition/type
identities and remap them into local stores; never serialize pointers or local
indices as cross-build identities. Validate imported lengths, references, types,
format/compiler compatibility and content hashes before admitting cached IR.
No stable public metadata ABI is promised.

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
its additional dependency edges participate in invalidation. The future native
backend consumes the same verified concrete IR through the pipeline boundary.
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

**Bootstrap and acceptance.** The current C++ compiler reuses eligible debug
dependency objects after whole-program checking and the checked native-library
units described in section 1.2. It may build the seed compiler from package sources.
Independent interface loading/query reuse must be implemented in the Mettle
compiler before its build architecture is declared complete. First validate
cross-package calls/generics/cleanup and clean-versus-incremental behavior,
including private/API/implementation-set edits, eviction and corruption; then
build stage 1 with C++, stage 2 with stage 1 and stage 3 with stage 2, recording
input identities and comparing behavior and reproducible artifacts. Measure
clean and edited build time, peak memory, total retained bytes and generated
program runtime separately under the existing performance protocol. Package
boundaries or self-compilation alone establish no performance or safety claim.

### 1.2. Bootstrap compiled interfaces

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
identity. A raw `module.mt` remains an ordinary source root, not a library entry.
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

## 2. Syntax and checked representations

Source is immutable for a compilation. Tokens retain exact original text and
byte spans, including trivia. A parsed node owns only syntactic information:
kind, children, spelling, annotations, separators and provenance. Type variables,
resolved locals/callees, normalized values and flow facts do not belong in AST
nodes.

The Mettle lexer seed stores token kinds and spans into caller-owned UTF-8
source bytes, without allocating a text string per token. Literal decoding
consumes slices of that validated source; the source owner retains the bytes
while syntax consumers use their spans.
Identifier recognition uses the compiler's pinned Unicode 16.0 XID tables,
independent of the character library's Unicode version. `Token.identifier`
returns NFC bytes on demand, stripping backticks while preserving token/source
spans; the lexer stores no normalized string per token. Canonical decomposition
is pre-expanded in generated data, Hangul is algorithmic, and out-of-order
nonstarter runs use stable counting sort before blocked canonical composition.
`tools/identifier_tables.py` verifies UCD input hashes and reproduces the tables.

The native parser owns the unchanged token list and contiguous node/child-ID
arenas. Nodes carry source/token ranges, an optional operator-token index and
the explicit-semicolon flag; semantic facts remain separate. A reusable child
stack avoids allocating a vector per node. Recovery rolls back incomplete arena
entries before adding an error node, preserving later valid syntax. Comment
newlines are exposed by the cursor without copying or splitting lexer tokens.
Consumers must reject diagnostics or a missing root before semantic compilation.
Structural type nodes retain grouping, ownership/access, optional nesting and
source annotations. Pointer closers and optional suffixes may consume part of
a symbol token through cursor offsets; the original token and its span remain
unchanged, while each node ends at its consumed source position.
Application lookahead caches rejections by opening-token index and newline
suppression context in a lazy bitset. Reusable angle/delimiter stacks exclude
nested expression delimiters from angle matching. A candidate uses the shared
type-argument parser; rejection restores cursor, arenas and diagnostics before
comparison parsing. Failed outer lookahead must preserve viable inner applications.
Generic type arguments retain their type/constant/region form and associated
binding syntax. Callable types retain region binders, modifiers, parameter
access, result and error-effect nodes; grouping controls effect attachment.
Reinterpreting a named argument as a constant expression rolls back its syntax
arena entries before reparsing. Generic expression boundaries are cursor state
and are restored during recovery.
Function declarations retain visibility/modifiers, generic parameters, defaults,
bounds, where constraints and effects as syntax nodes. Generic expression
applications retain their receiver and type/constant/region arguments separately
from runtime call arguments. Expression bodies retain their arrow-token index.
Inline module declarations own nested item bodies rather than flattened scope
copies. External modules have no body; import nodes retain paths, aliases,
grouped names, glob selection and visibility. Shared item dispatch and visibility
parsing preserve enclosing spans; source loading and module identities remain
resolution responsibilities.
Product/union/enum members, interfaces/extensions and associated items, foreign
signatures, patterns, condition chains, match arms/guards, closures, owner/error
forms and interpolations retain dedicated syntax nodes. Slice/group projection
subjects retain their structural type syntax. Attributes and macros retain
balanced token trees; expansion owns matcher/schema validation and hygiene.
The parser does not desugar these forms into library calls or checked facts.
Bodyless interface signatures preserve their terminating newline. Nested blocks
and interpolation holes isolate expression-header and generic-boundary state.

Owner type annotations retain an `Owner` syntax form and resolve in semantics to
the nominal `alloc` library types: `heap T` to `Heap<T>`, `shared T` to `Shared<T>`,
`local shared T` to `LocalShared<T>`, and the corresponding atomic/local `Weak<T>`
handles. Expression constructors and `weak owner` use ordinary checked library
calls, so allocator defaults, methods, dereference projections and destruction
remain library-owned. The loader mounts `alloc` for reserved owner syntax and
reports a structured feature diagnostic when that library is unavailable.
`Heap<T: unsized>` supports ownership-preserving coercion from a sized array
owner to a slice owner and from a sized concrete owner to an erased-interface
owner. `OwnerUnsize` transfers the original allocation and allocator while
attaching slice-count or witness metadata; it never reallocates.
Erased payload bounds do not lengthen a borrow of the owning allocation.
Dynamic `size_of_val`/`align_of_val` and drop use that metadata, and erased witness
tables carry size, alignment and a specialized drop callback. Unsized `Shared`,
`LocalShared` and `Weak` use
a separate count header followed by a metadata-aligned payload in one allocation;
their handles preserve both the fat payload pointer and the thin header pointer,
and the header retains the exact allocation layout for final-weak deallocation.
Droppable structural slice tails use the tail metadata to reach their specialized
element-drop loop. `Shared<Text>.copy_text` and `LocalShared<Text>.copy_text` accept only
validated `Text` views, preserving UTF-8 validity while copying. Pinning does not
follow merely from shared or unique heap ownership; safe pinned owning handles
are a separate S003 obligation.

Semantic checking produces a move-only checked module that owns the parsed
module plus resolved facts. Facts are indexed by stable node addresses within
that owned tree and exposed read-only after checking. Inference variables remain
private to the checker and do not cross the checked boundary.
Deferred field, indexing and dereference requests wait on the unresolved
inference representative that blocks their source type, including aggregate
children. Scoped inference-change observers wake only dependent requests after
unification, shape discovery or explicit type assignment; completed requests are
retired from scheduling. These observers and request identities never cross the
checked boundary.
Generic-call result requests use the same inference-change stream rather than
rescanning the complete request inventory. Their dependency sets include known
aggregate children and remain watched after resolution so refinement and
representative merging can update the result. Implementation method selection
uses owner-local function ordinals in original order, retaining duplicate-method
diagnostics and explicit method membership.
Syntax ownership propagates const access through child/body owners; a const
checked module must not expose mutable children through `unique_ptr` accessors.
Moving the owner preserves heap-owned node addresses; deleting/replacing nodes
would invalidate the facts and requires a new checked result.

This is a deliberate current representation, not a persistent identity scheme.
Module/source identities now have explicit owners; macros/incremental work must
extend these with expansion/definition/query identities at their owning boundaries.
Never serialize
node addresses, use offsets as globally stable declaration identities, or carry
semantic side tables across source revisions.

Import resolution schedules declarations from the module/name dependencies
observed by successful and failed lookups. Binding changes, explicit-name
reservation release and associated-item discovery wake only dependent tasks.
Glob propagation borrows source bindings, snapshotting self-globs before mutation.
Macro discovery indexes pending imports by requested qualified alias and retires
resolved entries instead of rescanning unrelated imports.

Builtin, view and nominal product types use opaque `TypeId` handles interpreted in
their compilation's `TypeStore`. Checking owns the mutable declaration-building
phase; published checked syntax and CFG retain a shared const store owner.
No AST pointer or LLVM type represents a language type. Releasing checked syntax
cannot invalidate the CFG's types. Handles are meaningful only with their store,
not across independent compilations. Name binding and constructor lookup stay
in semantics; the type store holds identities, descriptors and display names,
not the source namespace resolver. Generic/region identities must extend that
ownership model; serialization/query identities are separate from in-memory IDs.
Refreshing generic instances preserves regional/normalized fields while
propagating declaration layout, variant and cleanup metadata.
Drop and uninhabited queries retain query-local graph state so shared children
are traversed once; uninhabited proofs propagate monotonically through cycles.
Later type-store mutations cannot reuse stale query results.

Diagnostics format `TypeId`s through the types component's source-oriented
display function rather than `TypeStore::name`, which remains an internal
canonical identity. The display reconstructs source forms for views, owners,
callables, sums, tuples and arrays; it omits regions unless a separate
diagnostic explicitly concerns them. The support path formatter chooses short
nominal names unless two names in the same diagnostic collide.

`types/regions` owns compilation-local region identities, declaration binders,
universe ancestry and intersection regions; an unspecified source adds no
constraint to an intersection. A `from` clause on an owner parameter's plain
payload (`heap T from r`) names the parameter's backing region. Names resolve
to identities within each declaration; equal source spellings do not equate independent binders.
Syntax retains each lexical region/source occurrence's span and syntax context.
Semantics binds its spelling and expansion identity, including nested result
sources; only resolved `RegionId`s cross into the type store and region solver.
`semantics/region_solver` proves outlives and structural type-variance obligations
under an explicit environment. Its cache includes assumptions, substitutions and
the binder universe. Higher-ranked callable comparison uses fresh rigid target
regions and checked source instantiations; younger regions cannot solve outer
variables. Cyclic or exhausted proof searches report inconclusive results.
Generic callable shape checks use region-erased inference types; the region pass
proves full contracts, including implementation-owned quantified bounds.
Receiver candidate matching uses those shapes; selecting a method does not
waive its subsequent quantified callable obligation.
Replaying an inferred callable conversion retains the source region contract;
only an elaborated adaptation target replaces it.
`semantics/regions` invokes these checks on source declarations, expressions,
calls and returns, retaining semantic signatures separately from region-erased
runtime types. Concrete CFG origin/loan checks remain mandatory: an abstract
outlives proof does not authorize returning or storing a local owner's address.
Source dependency discovery indexes local function-name suffixes once, extending
the index for appended functions. Receiver calls retain the same conservative
candidate order; imported methods still use the archive catalog. Region checking
indexes the finalized implementation catalog by source declaration, preserving
the first matching rule without materializing unused imported rule bodies.
Value normalization operates on its type directly rather than interning an
artificial callable containing that value. Builtin identities need no contextual
substitution. Actual callable-signature normalization still incorporates its
quantified requirements; value-only normalization does not assume the value's
callable requirements as facts in its enclosing environment.
Interface bound descriptors retain region arguments and quantified identities;
selection instantiates implementation regions in the query universe, rather
than treating a `static` implementation as a universal one. Associated families
retain their own region parameters separately from type/const parameters.
Each projection substitutes those identities and checks its outlives obligations.
Normalized semantic annotation facts are retained before runtime region erasure.
Explicit borrowed erasure preserves the source view's access and region, while
opaque values retain region-bearing hidden fields.
Erased-owner coercions prove the hidden payload's borrow bounds before selecting
the destination's `from` bound; generic payloads use their declared input-source
contracts rather than assuming `static`. Erased superinterface receiver steps
preserve the original metadata bound and reborrow chain.
Generic associated-region calls substitute declaration-owned family binders.
Generic argument inference traverses slice and unsized-array elements before
substitution, retaining nominal payload regions without weakening invariance.
Open type arguments can be completed from unambiguous positional interface
contracts of known arguments. Explicit bindings remain fixed; ambiguous
queries defer inference to other bounds, and normal obligations still apply.
Inference queries reuse declaration assumptions, without proving unresolved
callee placeholders before substitution. A partial tuple retains generic
variant origins; a unique implementation target supplies its missing element
types through the inference graph. Shape matching keeps known types rigid,
and the complete target must satisfy the normal interface obligation. Owned
and borrowed endpoint tuples remain ambiguous when neither carries a payload.
Receiver searches, operator probes, constructor candidates and generic argument
inference share immutable assumption snapshots only within their lexical
environment. Span-taking solvers borrow a snapshot that outlives them and cannot
be copied or moved; owning solvers retain their own storage. Caller and callee
snapshots remain separate, while every solver keeps independent mutable region
contexts, proof budgets and normalization state.
`Within<region s>` bounds (used by scoped spawn) are enforced by the region
pass (`withinBounds`): every region captured by the argument must outlive `s`,
and closures checked against a callable bound receive a higher-ranked binder.
For method bounds that name an extension-owner region, `s` comes from the
receiver's nominal type argument before any covariant shortening of its read
view. A call-site reborrow therefore cannot weaken the bound.
Transferable/Shareable/Static and UnwindSafe/RefUnwindSafe are structural
property proofs in `semantics/interface_solver`; immutable statics must be
Shareable. Manual positive declarations are unsafe, while negative declarations
are safe and are retained in checked-library contracts. Interface implementation
candidates are indexed by interface declaration.
UnwindSafe derives through aggregate fields, variants, arrays and coroutine
components; shared views require RefUnwindSafe, while mutable views and Ref/RefMut
are negative for both properties. Cell, RefCell and UnsafeCell derive UnwindSafe
from their contents but are never RefUnwindSafe. `core.marker.PhantomData<T>`
derives Unpin and structural properties through `T`; `core.iter.Phantom` is its
reexport, not a separately recognized nominal type.
Unpin parameter flags own their binding proofs, including deferred bindings;
the remaining Unpin assumption pass owns requirements outside that path.
It elaborates assumptions only when an unhandled bound can imply Unpin,
including inherited interface properties; ordinary bound and equality proofs
remain mandatory.
Runtime normalization erases regions only after the semantic region checks;
it never substitutes for those checks. Early callable applicability may compare
temporary region-erased type shapes while retaining both semantic operands;
the regional pass opens their binders and proves the retained contracts before
publication. Slice identities describe element-count metadata and lower through
explicit unsizing, length and checked-index operations.
Recursive region well-formedness that cannot yet be established reports an
inconclusive limit diagnostic, not an accepted recursive proof.

Typing may consult syntax and definitions. Syntax cannot consult typing.
Name resolution, type constraint solving and control-flow classification have
separate implementation ownership even where one checking traversal uses them
together. Introducing modules or generics must extend those owners, not add
unrelated logic to a single `check()` body.

Declaration collection and alias expansion live in `semantics/declarations.cpp`.
Products receive nominal identities before alias targets and field annotations
resolve. Aliases introduce no `TypeStore` entry: their names resolve to an existing
identity, with cycle/depth diagnostics. Qualified associated lookup canonicalizes
only semantic names, preserving parsed source spelling. Static functions have no
receiver parameter; explicit qualified method calls retain declared parameter
access without acquiring an implicit two-phase receiver. Module/import identities live in the backend-independent `resolution` component.
Bare interface parameters desugar to implicit generic parameters; one accessed through `read`/`mut` omits the default Sized bound so unsized implementors are accepted.
Parsed declarations retain source spelling, lexical module paths and visibility
syntax; immutable resolution side tables own canonical names and compilation-local
module identities. Generic aliases expand under their declaration environment and preserve their
source/module identities; evaluated const arguments participate in identity.
The loader separately records each original and generated source's actual
package-instance identity. The pipeline passes this provenance to resolution,
which interns compilation-local package owners for semantic locality checks.
Module/cache labels are not package owners; absent provenance never proves
locality, and package zero has no special privilege.

Concrete enum, optional and outcome descriptors own their alternatives and active
payload field maps. Tuples, fixed arrays and ranges are structural identities (a range outside a `for` source is checked as a call of `core.iter.range`/`range_inclusive` when `core` is mounted);
named products/enums remain nominal. Recursive structural constraints are solved
inside inference, not by inserting unresolved types into published CFGs. Optional
injections are checked expected-type adaptations, never flattening of nested
presence. Character/byte decoding rejects invalid scalars/escapes before checking.

Pattern checking, coverage specialization and aggregate/effect rules have separate
semantic owners. Coverage includes nested constructors, integer/scalar intervals,
alternative binding compatibility and guards that cannot establish coverage.
Borrowed pattern bindings lower to views; consuming guards borrow until acceptance.
The source spelling of patterns and qualified paths remains unchanged.

Parameter defaults have declaration-checked bodies and checked caller plans.
Private default thunks reborrow already-evaluated arguments; omitted arguments run
in declaration order after explicit source-order evaluation. Constructor metadata
identifies unestablished `self` storage: normal success moves it into a result,
while failure cleanup runs initialized field destructors, not its user destructor.
Constructor candidates are registered by nominal origin in semantics, with
distinct internal function identities and target applicability constraints.
Shape intersection is checked at declaration time, and calls select a checked
candidate before ordinary call and generic substitution planning. Generated
field construction is unavailable whenever a nominal type has custom inits.
Inherent-extension inits use the same hidden-self lowering and cleanup as
type-body inits; their target and bounds remain declaration-owned conditions.
Expansion retains derive request names and spans so semantics can reject an
unsupported derive after constructors from other extensions have been collected.

Callable descriptors retain parameter access, success/error types, result-source
indices and read/mut/take capability independently of native function pointers.
Closure syntax keeps its original body and names. Checked closure records own
inferred signatures and minimal capture-place maps; lowering maps those places
into compiler-owned nominal environment products rather than rewriting syntax.
Owned environments use ordinary lexical storage and field cleanup, including
closures that are never invoked. Borrowed capture fields use the same origin and
loan analysis as other stored views.
Copying a shared inner view retains its referent loan, not the loan on the
slot holding that view; mutable inner views retain the slot's authority.

Function addresses and indirect calls are explicit CFG operations. An indirect
call references a signature-only contract function for verification and
conservative view effects, with its code-pointer SSA target kept separately.
That contract is not an executable shim, environment registry or public ABI.
Concrete closure calls instead invoke generated bodies with an explicit
environment parameter when captures exist; noncapturing bodies have thin
signatures. Neither representation requires heap allocation.

The native bootstrap path interns safe scalar contracts, including their
optional typed errors, and records their IDs on callable SSA values.
Verification checks addressed functions against those signatures and indirect
calls against their operand's contract; LLVM opaque pointers carry no signature
information. Indirect capture and propagation reuse the tagged-result ABI.
Copy products may store these callable values. A projection from a checked
product place loads only the named field. Indirect arguments share direct-call
loan checking for mutable product places; the verifier retains their nominal
identity, byte pointer access, Text view type and Copy error payload identity.

Callable generic bounds attach a checked signature/capability to a rigid type
parameter without granting Copy or converting it to a thin pointer. Concrete
instance lowering selects the function-pointer call or closure body and emits
an ABI adapter when the receiver passing mode differs. Such adapters preserve
the bound's parameter access and typed result, and consuming adapters clean any
remaining owned captures after invocation. The CFG's closure-body index map is
compilation-local metadata, never a runtime capture registry.
Implementation method environments validate their inherited and local bounds,
including callable contracts and associated-type projection constraints, before
body checking. Inherent method region environments retain owner bounds even
when the method's callable parameter is inherited implicitly. Callable bounds
are resolved from the active function and owner declaration, not from unrelated
same-named generic parameters elsewhere in the module.

Receiver selection retains each candidate type before considering its consuming,
read and exclusive receiver forms. Inherent methods precede applicable visible
interface methods at each form; a selected move or exclusivity failure does not
restart lookup at a weaker candidate. Checked receiver/conversion plans record
native dereferences, declared `Deref`/`DerefMut` projection calls and final view
adaptations without changing parsed names or inserting syntax nodes.
Projection steps retain generic/interface dispatch facts and declared returned
view types. Lowering evaluates the receiver and each projection once, emits
ordinary typed calls/borrows, and delegates slice/erased metadata formation to
their existing ABI helpers. Region and loan checking therefore see the actual
projection calls and their result-source contracts rather than an unchecked
pointer reinterpretation.
Receiver inventories index inherent method names and direct interface methods
once per appended declaration. A reverse superinterface graph visits only
descendants declaring the requested method; candidate collection reuses the
database's interface implementation index and preserves declaration order.
Interface indexes persist only after signature and method inventories are
finalized. They cache inventories, not contextual proofs or visibility decisions.
Native Ref/RefMut accessors are selected on the guard before dereferencing its
payload; the actual machine call still checks arguments and access rights.

Generic declarations use rigid, compilation-owned parameter identities. A
parameter exposes only its declared Copy/Sized, interface and callable rights;
nominal aggregate queries never treat an abstract parameter as a product.
Bound candidates do not suppress visible blanket implementations proven from
those rights; multiple applicable interfaces still require explicit selection.
Read-argument inference substitutes known generic bindings before stripping a
borrow layer, so an explicitly view-valued parameter retains its handle type.
Interface-instance argument fitting normalizes associated types before checking
symbolicity; unresolved fields must not make a concrete nominal argument accept
an unrelated type. Multiple genuinely applicable instances remain ambiguous.
Implementation method signatures resolve `Self.<Assoc>` through the implemented
interface and its superinterfaces, using the same associated-projection solver.
Static source extensions on explicitly instantiated native storage owners use
implementation applicability and substitutions before native dispatch. Builtin
factories without owner arguments retain their existing inference path.
Parsed owner arguments remain owned by the syntax tree while checked node facts
refer to their array-count expressions; resolved owners suppress rebinding, not
syntax retention.
Checking publishes separate call substitutions without rewriting parsed names,
spans or generic argument spellings. Bounds resolve in the callee declaration's
namespace but are proved only from the caller's assumptions and coherent
implementation evidence.

Regional call checking maps explicit method type arguments to the declared
method parameters, not implicit interface/implementation parameters. Constructor
arguments retain their owner-parameter ordering. Interface method contract
checking maps both Self and interface inputs into the implementation method's
region binders before normalizing associated results.

Implementation applicability combines target/interface identity matching with
declared type/const equalities before proving its requirements from caller
evidence. The same constraint helper tests coherence intersections; missing
current implementations do not prove disjointness when downstream
implementations remain possible. Closed structural outer shapes are checked
even when their generic arguments are symbolic; nominal subjects remain
potential when downstream implementations can still apply. Implementation
parameters must be determined by their target, interface inputs or equalities,
rather than surviving unresolved until specialization.
Potential interface candidates match both the target and interface arguments
before checking their constraints; a match on the target alone cannot establish
that a conversion to a different destination exists.

Thin function pointers satisfy the private `core::clone::FunctionPointer` and
public `core::ops::FnPtr` markers; neither declaration is a Copy-bound alias.
The solver derives their membership and checks their declared parent bounds.
Declared implementations of either marker are rejected. Coherence uses known
outer type constructors to rule out the marker even when generic arguments are
symbolic. The ordinary library Clone implementation copies the pointer without
changing its complete callable type or implying Clone for every Copy type.
Other negative interface proofs require a known orphan-rule owner and exhausted
applicable candidates; view subjects with unknown referent owners remain open
to downstream implementations. Genuine overlaps report both declaration spans.

The pipeline verifies and analyzes every symbolic body, including unused
declarations, before requesting concrete instances. The `instances` component
then substitutes already-checked CFGs and preserves declared parameter modes.
Its normalization/selection hooks receive compiler-owned types and dispatch
metadata, not syntax. The resulting concrete CFG is verified and analyzed again;
unresolved parameters or dispatch are never handed to LLVM.
Symbolic CFG functions retain their declaration interface bounds and equalities
as proof-only metadata. Private representation normalization can reveal an opaque
hidden representation after source checking, including associated result types;
source lookup still exposes only the opaque declaration's public bounds.
An opaque return publishes its implicit `Sized` contract before its hidden
storage is known. Checking validates every selected hidden source after closure
storage finalization and before publishing the checked module; this does not
make unresolved inference types sized.
Concrete instances discard declaration-only proof metadata.
Closure bodies and callable type contracts preserve qualified carried-region
sources for owned erased values, including owned capture environments; this
transport inventory does not impose a borrowed-result requirement on static
producers or turn every potential input into a declared source.

Compact arrays: a concrete array of non-droppable elements with more than 64
elements (1024 expanded when nested; `TypeStore::compactArrayShape`) is a
single leaf place carrying an element type and a constant length instead of one
field per element. It keeps `ArrayRepeat`, `ArrayBorrow*` and `ArrayTake`
loops unexpanded, so initialization, loan and cleanup dataflow is O(1) per
statement; constant-index projection, array patterns and by-value loops over
droppable elements are rejected with `error[feature]`. Arrays of droppable
elements stay expanded (capped at `droppableArrayElements`). The LLVM adapter
treats aggregates over `LoweringContext::indirectThreshold` bytes as memory:
the SSA value is a pointer to a snapshot temporary, copies are memcpy/memmove,
repeat is memset or a store loop, large results use a trailing `sret`
parameter, and static repeats emit `zeroinitializer`/constant arrays.
Const-array repeats have an explicit symbolic operation that concrete expansion
replaces with a construction when the array is not compact. A dynamically indexed array element is one
`ArrayBorrowRead/Mut` operation for every array, concrete or generic; it never
expands into a per-element CFG, and analyses treat it as a conservative access
to the whole array unless the index is an in-range literal. The LLVM adapter
lowers it to one unsigned bounds comparison (a negative signed index is
sign-extended so it fails the comparison) with the out-of-bounds panic, followed
by a single element GEP. Generic array iteration checks one bounded-cursor loop body with ordinary
back-edge ownership/loan analysis. A consuming element transfer is valid only
inside its verified iteration cursor. Concrete expansion clones each iteration's
SSA and locals, retaining break/continue destinations, remaining-element cleanup
and evaluation order. Resource bounds diagnose excessive instance/CFG growth.

`for` over a user iterator is not rewritten in the AST. The checker stores an
iteration plan in `CheckedModule::iterations` (mode, protocol, selected method
and a synthetic elaboration block that borrows the original body through
`NodeOwner::borrow`); ownership, region, capture and lowering passes walk the
elaboration, and lowering emits the loop, `next` call, match and cleanup from it.

Borrowed slices use a private `{data, count}` representation. Borrowed erased
interfaces use `{data, count, witness}`; the count is zero for sized implementors.
The slice `len()` primitive reads element-count metadata through the verified
`SliceLength` operation, evaluates its receiver once and returns `usize`.
Array/slice counts and compiler-generated array cursors use target-width unsigned
values verified against the full constant magnitude without truncation, including
maximum-length zero-sized arrays.
Immutable witness tables record the receiver metadata kind and concrete alignment,
then method entries and verified parent-interface links. Calls reconstruct a
slice handle when needed, rather than retaining an address into a temporary
handle. Structural unsized tails use their concrete alignment, including through
erased upcasts. Metadata temporaries are allocated at function entry, not once per
loop iteration. These are compiler-private representations, not stable foreign ABIs.
Erasing a witness-metadata implementor itself, rather than upcasting its existing
interface or structurally unsizing its tail, still requires a sized adapter.
The compiler diagnoses that unsupported conversion; it never silently allocates
an adapter or retains dangling metadata.
Ordinary concrete erasure and child-to-superinterface upcasts are unaffected.
A sized adapter retains the original handle/metadata under ordinary lifetime
rules and implements the target interface without requiring heap allocation.

Opaque return declarations retain one hidden type identity across all return
paths. Generated adapters preserve declared receiver modes, Self arguments and
Self results; the logical opaque wrapper has no physical field offset or extra
allocation. Associated-result lookup uses declared projection bounds, not
properties accidentally available on the hidden concrete type.

## 3. Typed CFG and verification

The CFG owns values, local storage, instructions, blocks and explicit exits.
It contains no AST pointers or LLVM types. Lowering copies the information
needed for executable semantics and diagnostics. Releasing checked syntax must
not invalidate a CFG.

Before any dataflow or backend traversal, verify indices, operand/result types,
function/call signatures, terminators, predecessor/phi consistency and SSA
availability. Treat a malformed compiler-owned IR as an internal defect, not
an invalid source program.

Initialization analysis is a separate CFG client. It must not be hidden inside
AST lowering. After structural validation and required semantic analyses, a
move-only verified program is the backend's input. Construction is restricted
to the checking boundary; consumers receive a const view. Transformations must
produce a new validated result, not mutate a verified program behind consumers.
Owned SSA consumption is checked separately from place initialization: non-Copy
values transfer at most once on each path, phi transfers occur on incoming edges,
and live destructible values/storage cannot disappear at a normal return or
redeclaration. Aggregate SSA projection only reads Copy fields; moving a non-Copy
field uses an explicit projected place.

Checked syntax and IR share canonical `Place` roots/projections without
depending on one another's representation. A field load/store addresses that
field, not a loaded copy of its parent. Initialization/move analysis tracks
definite/current-possible initialization, historical initialization and moved
paths. It uses sparse accessed prefixes and uniform state for unaccessed fields,
not the Cartesian expansion of all locals and all type fields.
Fixed-array rest views use validated bounded subarray projections. Canonical
projection composition preserves the original element offsets in loans, returned
origins and call effects; overlap checks distinguish disjoint element intervals.
Recognized full-range slice borrows preserve the source place rather than
introducing an opaque index, retaining known element disjointness.
Opaque projection normalization does not collapse across a dereference:
pointed-to storage is distinct from its enclosing storage.

Function parameters retain value/read/mut/take contracts. Transient IR borrow
values distinguish call access from owned first-class view handles. The former
cannot be stored or returned as owned values; the latter can, with origins tracked
through memory, aggregates, copies, calls and returns. Read views are Copy;
exclusive views are not. Backend signatures lower borrowed parameters and view
payloads to addresses, without inventing `noalias`.
Loan analysis solves backward liveness across CFG branches/back edges, retaining
declared result-source dependencies separately from precise referent projections.
Block-entry loan availability intersects reaching definitions with origins held
in incoming memory or live SSA values, including their ancestor authority.
Conflict checks exclude ancestors live only through a loan first defined at the
current instruction; reaching prior definitions remain live across loop epochs.
When a precise exclusive-view slot has alternative origins at a join, access
through that slot carries their combined authority; independent live descendants
are still checked. Moving an exclusive view checks directly live descendant
referents rather than intermediate ancestors retained only by stored contents.
Phi operands are SSA uses on their recorded predecessor edges, not ordinary uses
in the merge block. This retires unheld prior-loop outputs without introducing
future definitions or discarding independent stored aliases.
Interprocedural effects include view-storage writes by implicit destructors.
Possible writes and every-normal-return overwrites are distinct. Only definite,
uniquely resolved ordinary-call overwrites release an old stored loan; conditional
writes and caught calls retain it. Effect inputs are captured before updating
destinations so self-writeback preserves its original referent.
Same-argument writeback does not retain access loans of the argument holder when
the stored referent is disjoint from that holder.
Return/writeback disjointness is exported only when tracked partition origins
prove it on every return carrying that result. Definite replacement removes the
old holder authority, not the backing owner's lifetime. Proven replacement
pairs survive derived views within one call epoch; no such proof is applied
when a returned view reaches the call again through storage or a loop Phi.
Exclusive holder borrowing checks its frozen contents so an existing live
child cannot be hidden by replacement.
Indirect or erased mutable calls conservatively union possible view-storage
writes. Analysis-only opaque/typed element paths preserve compatible origins
through unknown aggregate shapes; they are forbidden in executable CFG places.
Generic payload paths retain enclosing field prefixes and payload field types;
logical payload fields must not be interpreted as the wrapper's physical fields.
An imprecise write cannot kill an old origin or establish a definite overwrite.
Returned generic view values retain the borrowed sources captured by their
interface arguments, even when the dispatch signature hides their concrete shape.
Overlapping reads coexist, exclusive access conflicts, and parent authority resumes
after a child loan's last use. Receiver reservations permit intervening reads but
require conflict-free activation on every incoming path. Borrow operations are
semantic effects, not pre-check CSE candidates.

Variant construction and tag tests are explicit IR operations. Initialization
dataflow refines possible variants on branch edges and invalidates refinements on
replacement or mutable calls. A payload cannot be admitted without a compatible
active tag. SSA projection cannot bypass these place checks. Cleanup flags are set
only for the active alternative; inactive representation bytes establish no owned
value or destructor obligation. Origin propagation removes impossible payload
storage on edges of an immediate tag test of uniquely resolved precise storage;
independent aliases and SSA values retain their origins, and joins union the
remaining possibilities. Default/native enum storage remains private.
Explicit C, integer and transparent representations instead use their checked
layout and physical C ABI; logical alternatives do not become stored tags in a
transparent single-variant enum.

Typed failures use ordinary discriminated outcomes at the internal call boundary,
not the panic runtime. Source success types remain distinct from that physical
result. Capture/propagation continuations clean their exited scopes and protect
owned pending values/errors before joining or returning; panic continues to unwind
through native cleanup independently.

The self-hosted IR's `SwitchOwnedOutcome` consumes an initialized Outcome root.
On the selected edge it either initializes a vacant, distinct root of the exact
owned payload type or supplies the trailing Copy payload argument. No inactive
payload is loaded or destroyed. The switch invalidates source loans and records
initialization separately for each successor. An unswitched root clears its live
flag before dropping only the active owning payload, including during panic.
A direct typed call transfers moved arguments to the callee frame before its
body can unwind. `Return` and `Raise` transfer their selected payload only
after local roots have been discharged. `InvokeTarget.DirectOwned` installs
the selected owning result in a verified vacant root before the continuation
can unwind; a Copy result still uses a trailing edge argument. `CaptureCall`
produces an owned Outcome when either arm owns, so it must be rooted or
consumed before a potentially unwinding operation. For concrete source,
`take` records the resolved local or parameter, and `match take` on an
owned Outcome binds its active payload through a destination root. The
middle layer keeps owning locals and pending operands in frame roots
rather than ordinary CFG arguments, and protects returned or raised
owners across lexical cleanup. Concrete `T?` uses the existing tagged
layout; its payload's nominal Copy property determines ownership.
`SwitchOwnedOptional` consumes the source root and initializes a payload
root only on `present`. Drop glue clears the root first and inspects the
payload only on `present`, including when the Optional is the selected
Outcome arm. Direct typed effects can transfer an Optional result or error;
Optional fields, indirect callables and readonly Optional patterns do not
gain owning payloads through this path.

For a consuming generic `Outcome<T, E>` parameter, the checker resolves
the concrete error type in the declaration and infers `T` from the success
payload at the call site. Abstract `match take` consumes the scrutinee and
checks each arm with an independent, scoped payload binding. Specializations
use concrete types and the same verified transfer as non-generic calls.

Lexical break/continue targets are resolved in `semantics/control_flow.cpp` to
function-local checked identities. Flow summaries carry target sets, so an inner
loop cannot accidentally consume an outer loop's exit or hide a path from
initialization/result inference. `lowering/control_flow.cpp` maps those checked
targets to CFG successors and cleanup depths. Break values are evaluated before
cleanup; owned pending values use protected storage until the exited scopes
finish, then incoming-edge ownership transfers feed the result phi. Neither
source labels nor AST pointers escape into the CFG.

Unreachable syntax still receives the language's required checks. Reachability
of executable CFG blocks is distinct from whether a definition is checked.
Never-returning paths, short circuit and named argument evaluation order remain
explicit across boundaries.

## 4. Evolution of representations

| Boundary | Required invariant | Owner of future expansion |
| --- | --- | --- |
| Source to syntax | Lossless tokens, spans, malformed/recovered input never executable | `source`, `syntax`, future macro expansion |
| Syntax to checked representation | Symbols/types/results resolved; no private inference handles escape | `resolution`, `semantics`, `types` |
| Checked representation to typed CFG | Evaluation order and effects explicit; no syntax dependency in CFG | `lowering`, `ir` |
| Typed CFG to ownership-checked CFG | Places/projections, moves/loans and initialization agree at joins | `analysis` |
| Ownership-checked CFG to cleanup plan | Scope/order metadata and initialized-only destruction on normal and exceptional paths | `lowering`, `analysis`, `cleanup` |
| Cleanup CFG to instantiated/runtime form | Concrete generic instances, closure/task storage, panic policy and ABI calls justified | `instances`, `pipeline`, future task/runtime/ABI expansion |
| Runtime form to backend | Layout and target features explicit; language safety decisions already made | Future target/layout layer and backend adapter |

Do not introduce a new full IR for every row merely to match another compiler.
Use distinct operations, analysis products and verified wrapper types until
a representation actually needs different structure. Do not retain one
ever-growing AST with flags standing in for all these stages.

Lowering records lexical/temporary scopes, declaration order, pending arguments,
protected return storage and explicit scope exits. The backend-independent
`cleanup` component expands owned drop places and orders reverse locals and
declaration-order fields. Native flags distinguish initialized paths and established
whole values; moving a value transfers its obligations. User destructors precede
their fields, and partially initialized products drop only initialized fields.
Hosted lexical scope exits skip runtime cleanup only when the root and every
descendant have clear flags; a partially moved root can still own live fields.
Repeated exits from the same hosted scope share one out-of-line check and drop
sequence. It reads the frame at each exit and preserves the planned drop order.
An ordinary native call frame without unwind obligations propagates panic
directly, even if it tracks borrowed places. Foreign non-unwinding boundaries
retain their panic guard.

Generated wrapper frames keep owned storage alive while body callbacks unwind;
cleanup never follows addresses into an already-unwound callback frame. The native
backend keeps unowned, nonescaping locals in the body frame. Projected loads and
stores do not expose the local slot; a read borrow is eligible only when all its
uses are direct calls whose available IR only loads that parameter by value.
Retained borrows, raw addresses, indirect aggregates and coroutine state remain
in the wrapper frame. The native runtime re-enters flag-clearing glue after the
first destructor panic, restores a pending replacement, and aborts on a second
panic before installation. Borrowed
referents are not scope-owned cleanup roots. Physical entry-block storage does not
extend a source lifetime: only eligible direct borrowed initializers extend their
temporary to the binding block. Generic instances preserve these declared
ownership rules.

A whole automatic local stored immediately after its declaration has no old
value to destroy. The backend installs it directly, transfers the pending
value's ownership flag, and retains its normal scope and unwind cleanup.
If the initializer is produced immediately before the declaration and used
only by that store, no operation can unwind between production and
installation, so the value does not need a separate pending cleanup slot.

The machine boundary shares operation signatures between checking and IR
verification in `types/machine`. Raw memory operations retain explicit unsafe
requirements: callers establish provenance, extent, alignment, initialized
validity, exclusive access and non-overlap where required. Bytewise copies and
swaps do not manufacture typed reads of uninitialized payloads. Transmutation
checks equal object sizes; target validity and retained provenance remain unsafe
obligations. No runtime provenance registry or informal `noalias` assumption
substitutes for those obligations. Copy operands remain usable unless the source
explicitly transfers them.

The numeric boundary also admits unsafe `f32`/`f64.to_int_unchecked<Int>`.
Checking and IR verification require a concrete native integer target and unsafe
permission. The LLVM adapter emits truncating `fptosi`/`fptoui`, not saturating
casts; the caller establishes finite input and representability of the truncated
integer value. Alias and result-context inference do not weaken that admission.

Packed storage never grants an unaligned safe view. Before invoking an unaligned
field's destructor, cleanup moves its bytes to aligned wrapper-frame storage and
records that location. Re-entry after panic follows the same location and
remaining field flags rather than dropping the original bytes again. Structurally
pinned unaligned fields are rejected, not silently relocated.

`--freestanding` skips the implicit hosted entry and uses aborting traps rather
than an unwind runtime. Normal destruction/replacement calls its generated glue
directly; foreign unwind requirements are rejected at emission. This initial
object-emission path does not qualify additional target ABIs or establish a
complete standalone target runtime.

Parameter default expressions retain their declaration-owned syntax and checked
facts. Lowering emits checked default thunks with earlier parameters borrowed,
then evaluates supplied arguments in written order before invoking omitted
defaults in declaration order. Pending owned arguments remain in cleanup-aware
storage until the final call; an unused default still receives declaration and
ownership checking. Custom constructors use ordinary function calls and a
hidden uninitialized product place. Successful returns move the established
whole product; partial failure uses the existing initialized-field cleanup,
without running a whole-value destructor on an incomplete product.
Irrefutable parameter patterns retain contiguous formal parameter slots and
bind their projected locals in the function prologue. Checked binding-to-formal
relationships preserve returned-view sources and expose only earlier bindings
to defaults. Default thunks reborrow those projections rather than consuming
the destructured input.

### Native machine and ownership interfaces

These interfaces cover the machine boundary, separate from portable SIMD,
thread libraries, allocator-backed pin owners and general compile-time programming.

| Workstream | Producer and shared representation | Validators and consumers |
| --- | --- | --- |
| Numeric composition/policy | `types` owns typed, canonical 128-bit integer values and checked required-constant operations. Keep projection ordinals separate from constant payloads in `TypeParameter`. Pattern/range facts carry typed numeric values, not truncated i32s. Existing IR numeric payloads remain the runtime-literal boundary. Function/module arithmetic metadata records explicit floating relaxations. | Checking validates contextual types, ranges and const failures; aggregate lengths use checked narrowing to compiler limits. Lowering preserves operand types and runtime profiles. LLVM rounds floating representations directly and applies only declared relaxations; release mode never implies fast-math. |
| Cells and borrow guards | Extend compiler-owned storage kinds with `Cell`, `RefCell`, read/exclusive guards and their checked operation signatures. Guards hold lifetime authority for their backing cell separately from a payload-access capability. Add a native cleanup action alongside user-destructor function identity; do not manufacture a user destructor index. | Checking/IR verification distinguish authorized interior exchange from ordinary writes through read views. Origin analysis captures the old value before exchange and records writeback of the new one. Runtime counters justify dynamic exclusivity; cleanup releases a guard once, without allocation or OS services. |
| Remaining Unpin conditions | Interface implementations own conditional property requirements and coherence. `types` retains structural/native properties and validated property facts, not a callback into the semantic solver. Assumed generic properties remain distinct from proven concrete facts. | The interface solver proves arbitrary permitted interface conditions before native pin signatures are admitted. Substitution, region erasure and instance planning preserve only valid facts. Unknown conditions cannot become unconditional Unpin; generated projections and pinned cleanup retain the existing view/writeback contracts. |
| Representation combinations | The existing attribute token tree expresses combined representations; `ProductLayout` records C arrangement independently of the integer tag and records a transparent enum's single logical alternative. Logical variant ordinals remain distinct from physical discriminants. ABI descriptors distinguish logical values from forwarded physical scalar/aggregate types. | Semantics rejects conflicting schemes and validates transparent payload rules. Layout, tag tests, active-field cleanup and C encode/decode share the representation. Transparent forwarding must preserve the payload's actual C ABI, not merely its byte size. Metadata and zero-size cases use the same path. |
| Statics and linkage | Add module static declarations with type, initializer, mutability, visibility, import/export/library metadata and stable resolved identity. Checked facts and typed IR retain that identity. Static storage has an explicit analysis root/lifetime category, never an overloaded caller-parameter index. Initializers use typed, validated constant representations. | Resolution handles imports/shadowing/duplicates; checking enforces required constants, unsafe mutable-static access and no move from static storage. Ownership/region analysis admits static-lifetime references without treating them as caller-owned or scope-owned locals. LLVM emits storage, relocations and linkage with no dynamic hosted startup dependency. |
| Variadic definitions | The opaque, non-Copy `core.ffi.VaList<region frame>` carries its invocation region independently of physical fields. Native start/argument/copy/end operations carry requested promoted types and ABI identity. Frozen VaArgSafe reads admit scalar and thin-pointer shapes only. Cursor cleanup uses the same native-action mechanism as guards. | The physical variadic C entry starts the cursor before logical-body/cleanup callbacks. Types and metadata select SysV64 offsets/save pointers, AAPCS64 stack/register pointers and signed offsets, or the Darwin ARM64 stack pointer. LLVM decodes the matching register/overflow areas, performs `va_copy`, and ends each owned cursor exactly once. Region/ownership analysis rejects frame escape and thread transfer. |
| Assembly | Syntax records templates, operand modes/names, register classes or explicit registers, expression/destination identities, symbols, constants, clobber ABIs and options. Checked facts resolve them. Compiler-owned IR keeps resolved constraints/effects and ordered inputs/outputs without syntax pointers. Function/module metadata distinguishes inline, global and naked assembly. | Target-aware checking validates types, features, conflicts and option combinations. Lowering evaluates operands/destination places once in source order, obtains inputs before execution and publishes outputs only on normal completion. LLVM receives validated constraints. Naked physical ABI entries bypass ordinary frame/cleanup/prologue generation; no implicit unwind permission is granted. |
| SIMD and target features | A compiler-owned target-facts record carries the selected architecture/data model, baseline and recognized features. The driver derives it from the explicit target; front-end types/IR do not include LLVM. Stable target-vector descriptors and operation signatures record element/lane shape, alignment and required features. Function features and checked feature predicates are explicit metadata. | Semantics and IR verification check availability under the function/profile or a dominating supported dispatch guard. The LLVM adapter lowers vector/target operations and validates agreement with its target machine. Detection must respect OS register-state requirements and the core/hosted boundary. Scalar intrinsics alone do not satisfy SIMD delivery. |

Shared invariants for the implementation pass:

- Keep current call sites source-compatible where practical by using explicit
  optional metadata/defaults, but never default an unknown target or capability
  to permission. Retain the current qualified host/initial target scope.
- Thread target facts through driver, checking, pipeline and the verified
  program once. Assembly, feature contracts, vector layout and varargs must use
  the same facts rather than independent host guesses.
- Required integer evaluation is checked in every profile and remains
  LLVM-independent. A bounded array/index/count conversion is not a lossy
  integer cast. Preserve selected index contracts; wider scalar support does
  not authorize an implicit numeric conversion.
- A typed constant initializer is validated before emission. Target floating
  representation uses the existing direct-rounding rule, not host `double`;
  global address constants retain symbol/relocation provenance.
- Immutable static bindings containing interior-mutable storage must not become
  LLVM read-only memory. Statics are not automatic scope-destruction roots.
  Linkage and assembly symbol references share resolved identities and target
  name mangling. Do not invent unrelated TLS or process-startup services.
- `Cell` exchange installs the new value before an owned old value is dropped.
  RefCell guards keep the cell alive; payload exclusivity comes from the checked
  runtime guard, not an unsound ordinary mutable loan derived from a read view.
  Forgetting a guard may retain the borrow state but must not enable an alias,
  owner move, invalid reference or dangling guard-counter access.
  Projected guards retain the original counter authority separately from their
  metadata-bearing payload pointer. Positive counts track shared guards;
  negative counts track exclusive split guards. Projection transfers a token,
  splitting checks count overflow before duplicating one, and each cleanup
  releases exactly one token. Unsafe unguarded borrowing retains the source
  lifetime without incrementing the counter.
- The native cleanup-action path must coexist with suppressed MaybeUninit/
  ManuallyDrop payload cleanup, packed relocation, pinned destructors and
  repeated-unwind flags. Guard/cursor release cannot repeat or introduce a
  second, hidden user destructor.
- Assembly outputs and varargs arguments are typed Copy/register or C-ABI
  values as appropriate, not arbitrary managed owners. Register/ABI/effect
  validation is a compiler-owned decision, not a repair left to the assembler.
  Unspecified memory and flag effects remain conservative.
- Required assembly constants retain their typed identity through specialization,
  including full-width arithmetic and named immutable statics. Function/static
  symbol identities use the same physical resolver. Naked physical entries
  cannot be inlined into ordinary framed code or acquire hidden cursor storage.
- Guarded vector calls use storage-only bridges when caller and callee feature
  profiles select different native vector register ABIs, including reverse
  transitions into generic baseline code. A dispatch guard does not change the
  containing function's physical ABI or permit instruction leakage before it.
- Architecture-specific SIMD/register interfaces follow the native machine
  contracts. Do not invent a portable SIMD API or silently promise every
  target/profile operation. A known but unavailable facility gets an
  explicit unsupported diagnostic, not unchecked instructions.

Acceptance fixtures are planned with these interfaces: typed numeric boundaries
and const failures; Cell replacement and RefCell conflict/forget/unwind cases;
conditional/generic Unpin and projected view effects; representation/metadata/
zero-size C probes; static symbols, initialization, visibility and freestanding
objects; C-to-Mettle variadic definitions with cursor copies and aggregates;
assembly operand order, early/late clobbers, options, symbols and naked entries;
and SIMD/feature acceptance, guarded execution and rejection. Reuse
`tests/source`, `tests/backend/machine.py` and its C/C++ callbacks, plus
`tools/test_linux_target.py`. Prepare the Linux freestanding and independent
atomic memory-model/race cases before release qualification.

### Async state-machine interfaces

The parser desugars async bodies into
`core.future.coroutine(take fn(): T { .. })` and `await` into a poll loop
around `core.intrinsics.coroutine_suspend`, so the closure body is checked and
analyzed as ordinary code; `ir::Exit::Suspend` is the suspension edge and
`ir::Function::coroutine` marks the body. `core.future.CoroutineState<T, C>`
(`AggregateKind::Coroutine`) is laid out by the backend as the body's
persistent cleanup frame through `TypeStore::coroutineLayout`; layout checks
before the backend skip coroutine-dependent types (`types::coroutineDependent`).
Pinned `Future.poll` through `any Future<Output = T>` requires a fixed associated
output. Borrowed dispatch is distinct from the explicit Static heap owner
`alloc.future.Erased<T>` with typed poll/release callbacks and from
`Heap<any Future>`'s general unsizing/drop path. Erased async-interface returns
still need an explicit source future-storage contract.

The shared interfaces must be implemented together, not enabled one at a time
for source programs:

- **Syntax and checking.** Preserve async function, closure and block bodies
  and their `await` expressions as syntax, with their original spans. Checking
  records the body result and error, captured input regions, resolved
  `Future.Output` and poll dispatch in side tables. It must create a
  compiler-owned future identity and a usable `Future` implementation before
  checking callers, while keeping the hidden representation behind the
  existing opaque return contract. An async call captures its arguments but
  does not execute its body. The implementation must resolve how generic
  future identities and interface witnesses are declared before CFG analysis
  supplies their fields; the current parser lowering avoids that cycle.
- **CFG and analyses.** Lower the checked body into a typed CFG retaining
  explicit suspension and its resume edge, evaluation order, source scopes and
  source spans. Extend structural verification, initialization, SSA ownership,
  origin and loan analyses to understand that edge before they inspect it.
  Their checked suspension facts must include live loans and their referents,
  partially initialized owned places and cleanup obligations, not just locals
  read after suspension. Values live across the edge, including SSA operands
  and phi-edge transfers, need persistent storage. Symbolic bodies must still
  be checked before specialization; generated concrete CFGs must be verified
  and analyzed again before backend admission.
- **State and pinning.** Form one inline state with captured parameters,
  retained places and temporaries, an active suspension identity and persistent
  initialization/drop flags. A started child future remains in a stable,
  structurally pinned field until its in-place completion or destruction.
  Loans into state storage are created only after the parent has pinned access;
  they cannot escape the parent or authorize moving, replacing or destroying a
  borrowed referent. The generated type must not acquire `Unpin` when its
  state can contain an address-sensitive loan or child. Moving an unpinned
  future before first poll remains subject to its ordinary type rules.
  Transferability must account for captures, retained fields, loans and child
  futures rather than treating the opaque result or executor as a proof.
- **Poll and cleanup.** Generate a constructor, a pinned poll body and
  destructor/cleanup integration using ordinary compiler-owned types and CFG
  operations wherever possible. Poll dispatch resumes the recorded edge;
  pending preserves initialized state and its loans, while ready transfers the
  output and marks completion. Poll after completion must remain memory-safe.
  Preserve the checked loop back-edges, branch joins, typed failure and lexical
  exits rather than encoding them as separate continuation closures.
  Suspension is not scope exit: normal exit and cancellation use the original
  lexical cleanup order, and cancellation destroys only initialized state,
  exactly once. Per-place flags must survive polls, partial moves and unwind;
  an instruction-level liveness set or a suspension tag alone is insufficient.
  The design must account for destructor panics, re-entry and the lifetimes of
  references and referents during cleanup.
- **Pipeline and backend.** Add a backend-independent transform after checking
  the symbolic suspension CFG and before concrete executable admission.
  Transformation must not mutate a published `VerifiedProgram`; revalidate
  its generated constructor, poll and cleanup paths. The LLVM adapter only
  consumes the verified resulting representation and must not infer pinning or
  repair missing cleanup semantics. Introduce module dependencies only with
  their actual implementation. `core.future` remains executor-free and the
  existing optional executor consumes the same `Future` protocol.

Required fixtures cover read and mutable self-borrows, non-Copy locals,
borrowed iteration, nested exits and typed failures, lexical drop order,
cancellation at each initialization state, partial moves and panic cleanup.
Negative cases must reject moves while loans remain live and invalid
cross-thread state at the intended ownership/type phase. Existing unsupported
fixtures must be updated when their cases are implemented, not merely removed.
## 5. Feature responsibilities

Each feature keeps its dependencies, interfaces, invariants and tests within
the owning component boundaries.

| Work | Owning components and boundary |
| --- | --- |
| Products, ownership and destruction | Products/views in `types`; access/source contracts in `semantics`; canonical `places`; loan/move/init/effects in `analysis`; scope elaboration in `lowering`; static plans in `cleanup` |
| Modules, enums, patterns, errors and methods | `resolution` owns modules/imports; parser families own syntax; semantics owns coverage/effects/default plans; lowering owns guarded binding and typed-failure continuations |
| Generics, interfaces, regions and dispatch | Declaration-checked bodies, canonical type/region identities, constraint/coherence solver and instance planning; backend consumes instances rather than solving bounds |
| Layout, unsafe operations and C ABI | Target facts and object layout in `types`, distinct from language type identity; physical ABI lowering in `backend`; unsafe validity checks and explicit intrinsics; target-specific probes |
| Core/alloc/hosted libraries | Native Mettle modules and minimal runtime contracts, not hardcoded collections or OS calls inside the parser/checker. `alloc` reaches memory only through the `mettle_rt_alloc/dealloc/realloc` hooks (`runtime/alloc.cpp`). `std` reaches the OS through declared libc externs and the shims in `runtime/sys.cpp` (errno, flags, `stat`, `readdir`, `spawn`, sockets, clocks); the panic hook lives in `runtime/panic.cpp` |
| Constants, macros and packages | Const evaluator over defined IR; hygienic expansion with source ancestry; package graph/build planner outside compiler semantics |
| Threads and async | Transferable/Shareable/Static and UnwindSafe/RefUnwindSafe are intrinsic properties proved structurally by `semantics/interface_solver.cpp` (`proveStructuralProperty`), with manual `unsafe extend`/negative `extend X not P` recorded in `interfaces::Database::structuralDeclarations`; thread/lock/TLS operations reach pthreads only through the `mettle_rt_thread_*`/`mettle_rt_mutex_*`/`mettle_rt_cond_*`/`mettle_rt_rwlock_*`/`mettle_rt_tls_*` hooks (`runtime/thread.cpp`), while channel selection uses its process-wide generation condition there to sleep without polling. Static TLS descriptors are keyed by their static addresses; TLS values share a per-thread active-key list so thread exit and the hosted main exit destroy them in reverse first-installation order. `std.thread`/`std.sync` and `alloc.arc` are native Mettle modules. `async` bodies are coroutine closures desugared in `syntax/parser/async.cpp`; suspension is `ir::Exit::Suspend`, the state is the backend frame (`backend/llvm/cleanup.cpp`), and its Transferable/Shareable proof includes a scope-based interior recorded by `semantics/captures.cpp`; `std.task` is the separately selected executor |
| IDE/tooling/incremental | Reusable in-memory pipeline, immutable inputs/results and revision-bound diagnostics; module/item query boundaries and dependency tracking |
| Additional backends/self-hosting | Preserve checked/runtime/ABI boundaries; replace compiler implementation/backend without importing LLVM into language representations |

Modules are not packages, compiler components are not Mettle modules, and
syntax extensions are not a public plugin system. Keep these identities distinct.
The language remains the complete agreed V1 scope; future placement is not
permission to remove capabilities.

## Source spans and debug information

Every IR instruction, terminator and function (`ir::Function::span`, set by
lowering from the declaration, closure or default body) carries one source
`Span`; IR transforms and generic instantiation copy it. Spans are LLVM-free.
Each instruction also retains its lexical scope index, and functions carry the
source-level inline hint as compiler-owned metadata; CFG verification checks
scope indices before backend emission.
Only the LLVM adapter (`backend/llvm/debug.*`, active under the driver's `-g`)
turns spans into `DILocation`s with line tables built from the loaded sources,
and builds `DISubprogram`, `DILocalVariable` and type metadata (layout offsets
come from `types/layout.h`). The driver supplies the diagnostics provenance
mapping: copied text retains its source offset and macro-produced tokens use
the invocation span. Lexical scope indices become nested DWARF lexical blocks;
local locations end at moves, drops and scope exits and are restored on
whole-place stores. Closure environment fields use captured place names. Type
names use dotted display paths and instantiated TypeStore names. Length-bearing
views expose `data_ptr` and `length`; erased views expose their data pointer,
alignment and a typed witness-table pointer. Optimizer-created inline stacks
are derived from each function's DISubprogram and call-site locations. Sums use
a discriminator and per-variant payload structures in a DWARF variant part;
offsets come from the compiler layout, including overlapping payloads. A final
pass drops locations that would not verify. Without `-g` the adapter emits no
metadata. CodeView/PDB remains open for its separately gated profile.

## 6. Compilation state, errors and side effects

One compilation owns its source, parsed/checked data, type/definition identities,
diagnostics and analysis state. No mutable global current module, implicit
allocator/runtime selection or shared singleton type universe is introduced.
Process-wide immutable backend initialization may use a synchronized one-time
mechanism.

The pipeline is callable with in-memory source and diagnostics and returns only
a checked executable representation on success. Its component entry points
remain usable separately by syntax inspection and later editor tools.
No component terminates the process for an ordinary source failure.

Recovery is a parser concern; error formatting is a diagnostic concern; final
exit status is a driver concern. Unsupported features stay distinct from
invalid source. Internal failures stop emission rather than becoming successful
compilation after catch-and-continue.

Only the driver/build tooling performs source-file loading, native linker
invocation and atomic output publication. Backends may write requested object
streams/files but do not invoke package/network operations or publish partially
checked output. Keep linker arguments as argv, not shell interpolation.

Module assembly takes an explicit source provider. The driver supplies canonical
file identities and filesystem reads; the in-memory pipeline supplies a source
catalog and never consults the filesystem. Each original source keeps its own
source identity and byte spans through diagnostics and lowering. External module
discovery requires exactly one candidate, and rejects repeated canonical file
identities rather than synthesizing duplicate module instances.

The loader also mounts the native libraries `core`, `alloc` and `std` from a
library directory (`<dir>/<name>/module.mt`). The driver defaults it to the
source-tree `library/` (a CMake definition) and `--library-dir` overrides it;
the in-memory pipeline passes a directory prefix and supplies the files in its
catalog, so no filesystem access is added. A root is mounted on demand, only
when the loaded program (or an already mounted library) names it by a
`core.`, `alloc.` or `std.` path: `core.x` mounts core only if `x` is declared or
re-exported by `library/core/module.mt`, so compiler built-ins such as
`core.mem` and the by-path interfaces needed by tests never pay for library
loading. `core.ptr` is the intentional exception: its raw-pointer operations
remain compiler-owned, while `library/core/ptr.mt` provides the `NonNull` type.
The loader mounts that source module only for an explicit pointer-module import
or a `NonNull` path, not for intrinsic pointer operations alone. Text literals
reference `core.text`. Detection is lexical and may over-load but never
under-loads. Mounted roots are ordinary modules with
their own source identities, so diagnostics point into library files and bodies
are fully checked. All three builtin tiers, including preseeded macro sources,
share one standard-library package instance in source ownership metadata; their
mount names and layer restrictions remain distinct. A user root module with the
same name shadows the library
(freestanding and test setups define their own `core`); the intentional
`core.ptr` source augmentation adds `NonNull` without replacing compiler-owned
pointer operations. Other library and built-in `core` submodule names do not
collide. Layering is enforced structurally:
`core` may not name `alloc` or `std`, `alloc` may not name `std`. `std` is
rejected in `--freestanding` builds; `core` and `alloc` are accepted.

The native pipeline checks explicit `take` from whole local integer and boolean
places, including addressed locals. Lowering records reads, moves and
initialization against checked local identities as it constructs the CFG.
The pass checks the nearest state change on each reachable predecessor path,
following backedges and rejecting reads reached by a move without intervening
initialization.
Both `check` and `build` use the pass for bodies containing these moves.
Source ownership events do not turn into executable operations.

## 7. Target and backend independence

Language type identity is distinct from physical layout. The `types` component
owns explicit target descriptions for widths/endianness/features and separate
`ObjectLayout` results; the LLVM adapter owns physical ABI classification and
maps checked operations to LLVM. It cannot
invent lifetime, aliasing or overflow assumptions. The module data layout is
taken from the LLVM target machine, and the driver verifies that the
compiler-owned scalar and pointer sizes/alignments agree with it before
lowering; the two must not silently diverge. Executable output validates
runtime/link availability for the target before code generation.

The self-hosted compiler's hosted Linux x86-64 C import path resolves
`extern "C"` declarations with ASCII C identifiers as function identities with
external symbols rather than native bodies. The frontend checks lexical unsafe
context for functions marked `unsafe` directly or by their block, and always
for direct variadic calls. Variadic trailing operands admit booleans, integers
through 64 bits, and thin pointers. Verified IR checks those operand types,
distinguishes imports from definitions, and rejects conflicting signatures for
one symbol. LLVM promotes booleans and narrow integers to `i32` and emits the
variadic function type even with no trailing operands. The adapter erases
`Unit`, lowers `Never` to a non-returning
void call, and applies narrow-integer and boolean extension attributes to both
declarations and calls. Thin raw pointers in ordinary signatures retain access
and exact scalar or sized product pointee identity through checking and IR
verification. C imports still accept only scalar pointees. The backend
transports them as opaque LLVM `ptr` values, without alignment, non-null, or
aliasing assumptions. Native raw pointer methods admit
`add(usize)` and `read_unaligned()` on fixed-width integer and `bool` pointees
in unsafe context, and explicit `cast<T>()` to these pointees without changing
access. Verified IR checks the pointee, offset and result types. LLVM uses an
in-bounds element GEP, no operation for the cast, and an alignment-one load.
`add` requires the caller to stay in the same live allocation or one-past
without signed byte displacement overflow; reading requires initialized, valid
storage and read access. The cast preserves provenance and grants no access.
Canonical `core.ptr.null<T>()` and `null_mut<T>()` produce typed thin nulls.
Equality and inequality require the same access and pointee type and lower to
LLVM pointer comparisons; neither proves aliasing nor enables dereference.
Nominal product pointers can be passed or returned and explicitly cast to a
supported scalar pointee; this does not add nominal pointer dereference or
arithmetic. Unsized pointers with metadata beyond the
existing byte-view conversions, other ABIs, variadic definitions and callable
values, aggregate C ABI, callbacks, and link directives remain unsupported.

Normalization interns derived product records instead of rewriting shared
nominal definitions under a caller's substitutions or interface assumptions.
Product coercions and branch joins normalize associated projections before
strict inference comparison; region relationships and invariance remain
separately enforced.
Erasing regions preserves those normalized field identities. Pipeline admission
also constructs and retains each compiler-owned cleanup plan in the verified
program, so its resource limits are source diagnostics during both checking and
building, not backend failures. Native frames borrow those immutable plans for
the lifetime of lowering rather than reconstructing them.

Keep LLVM headers/libraries in the LLVM backend and its driver integration.
The current adapter implements the specified scalar arithmetic profiles;
resource panic/unwind lowering consumes explicit scopes and static cleanup plans,
then emits native runtime callbacks and per-frame flags.

Backend-neutral semantic/ABI operations are the replacement point for V1.2,
not an LLVM wrapper interface claimed to be a universal backend API.
Do not implement speculative plugin loading or a second backend now.

## 8. Runtime, libraries and tools

`library/core` requires no allocator implementation, OS or executor.
`library/core/alloc.mt` owns pure layout arithmetic and the `GlobalAlloc`
interface; concrete allocation operations remain in `library/alloc`. The
`alloc` library depends on core and an explicit allocator; `std` adds hosted
services and reexports the raw global allocation surface.
Library contracts include access/regions, allocation, failure, invalidation and
complexity; they do not depend on compiler C++ AST/type structures.

`runtime` contains the minimal defined low-level support for language operations,
with versioned compiler/runtime ABI contracts and target-specific implementations.
It does not become a hidden universal dependency of core/no-OS output.
The async executor remains a separate opt-in facility.
The current hosted runtime's panic ABI is private compiler support, not a stable
public C ABI. It uses C++ exceptions, a thread-local unwind-depth indicator and
integer panic codes. `std.panic.catch_panic` is a hosted language API layered on
that boundary and returns an owned code/message payload after cleanup. This API
does not establish compatible C-unwind interoperability or a stable public ABI.

Package resolution/build planning (`packages`, planned before compilation and
handed to the loader as source/version/context-specific `Library::packages`
mounts; each package instance gets a unique internal canonical prefix, while
a path headed by a package name resolves to the owning package's root (its own
name) or to a direct dependency alias. The driver owns Git CLI execution; the lock records its immutable
commit and source checksum. Host dependency mounts and feature sets are kept
separate from target mounts. Remote HTTP registries remain unspecified and
unsupported.
Failures carry the `manifest`, `package`, `lock` or `feature` phase.
Documentation, formatting and editor protocol
handling are clients of the compiler, not branches in semantic analysis.
Expose internal library interfaces first; stabilize external APIs only with an
explicit compatibility decision. The native compiler remains independent of
an installed Rust toolchain.

## 9. Incrementality, determinism and testing

Preserve the future query boundary:
explicit inputs/options/target, compilation-scoped IDs, immutable published
results and no undeclared environment reads in semantic components.
Future cache keys must include source/dependency identities, features, target,
compiler/runtime revisions and relevant configuration. A cache miss is not
permission to guess a type or skip checking an unused generic body.

Tests attach to component contracts as well as end-to-end behavior. In
particular, syntax is usable without semantics, IR/analysis without parser or
LLVM, and the backend without the syntax/checker libraries. Malformed-IR and
dependency-violation regressions exercise the boundaries rather than checking
only directory names.

The acceptance gate is current-source Debug/Release and sanitizer builds,
static analysis, complete behavioral suites, byte-identical clean rebuilds and
Linux target execution. Documentation must distinguish existing implementation,
future boundaries and unqualified claims. Architecture changes update this
contract, the module graph and affected tests together.

The boundary suite exercises IR rejection, dominance/phis, independent
initialization, checked-tree lifetime/moves, immutable spelling, in-memory UTF-8
and rejection before verified publication. Frontend/IR/analysis compilation
receives no LLVM includes; the standalone boundary executable has no LLVM
symbol dependency. The separate historical dependency checker is retired.
Qualification requires revision-bound execution evidence, not
inferred from component counts.

## F-string lowering

The bootstrap lexer emits `FormatOpen/Piece/HoleOpen/HoleClose/Close` tokens; its parser desugars an f-string into a labelled call chain `core.fmt.message(read [field(hole, piece)...], tail)` (labels `f-string`, `f-string-internal`). The checker (`calls.cpp`, `expressions.cpp`) confines these nodes to `format` argument positions. It unwraps value-yielding groups and macro blocks around recipes or forwarded format parameters, discarding the flow facts of removed wrappers before destroying them; discarded-value blocks remain expressions.

The native parser keeps interpolation pieces and holes in the syntax tree. The native checker recognizes `format` parameters by canonical mounted `core.fmt.Message` identity and forwards those bindings through transparent groups and blocks. A no-hole interpolation calls the mounted `core.fmt.literal` with static decoded Text. Named Text and byte/slice results substitute the checked source parameter's backing at calls; `Text.as_bytes` preserves that backing. The raw slice construction in `no_fields`, Hole construction and `Message` methods are not covered by this path.

Cross-branch inference: a generic call at the tail of an `if`/`else` or `match` arm without an expected type (or an argument of such a call) may leave generic arguments open (`if c { left(a) } else { right(b) }`). `Checker::genericCall` then defers its errors and obligations (`deferredCalls`); `joinDeferred` merges the arm types structurally (`mergePartial`) and `finishDeferred` completes the bindings from the merged type, recomputes the call facts and refines its arguments top-down before the ordinary join. Arguments still open are reported as before.

A hole's type is checked through the `core.fmt.Hole` bound of `core.fmt.field`: one blanket library implementation covers every sized `Display` type and `Text` has its own; when the bound fails, `Checker::interfaceObligation` reports a dedicated "cannot fill an f-string hole" error instead of the generic obligation message.

Dotted-path resolution and generic application (grammar section 13): the parser applies the syntax-only generic-follower rule, including for `a<b>(c)`. A dotted expression chain stays a syntax-only `Field` chain; `dottedPath` (`syntax/ast.h`) flattens such a chain. The checker decides field versus qualified path in `Checker::qualifyDottedPath` (`semantics/names.cpp`), called by the `controlFlow` pre-check walk (which tracks lexical bindings) and over static initializers, before flow analysis and the call graph so both see the qualified call target: a lexically bound root is a value and keeps its field/method meaning (a local named like a type or module shadows it); otherwise the longest prefix whose leading segments are modules, types, interfaces, `Self` or generic parameters is resolved as a path (per-segment generic arguments map to `ownerGenericArguments`/`genericArguments`), and remaining links stay `Field` accesses. This syntax rewrite is done before any checked fact exists. The library loader also mounts a library root named by `core.x`/`alloc.x`/`std.x`.

`lint/lint.{h,cpp}` implements `mettle lint` through a checked-module observer.
Findings are published only after the front end and ownership checks succeed.
Rules read `CheckedModule` facts and `Resolution::importUsed`. Argument access
uses the checked parameter modes and argument mapping, not argument spelling
to infer ownership. Findings print as `warning[rule]` or, when denied,
`error[rule]`. The driver filters out library, dependency and generated-source spans.

`syntax/fingerprint.{h,cpp}` provides the syntax-tree fingerprint used by formatting checks. `syntax/format.{h,cpp}` is the token-based formatter behind `mettle fmt`: it lays out lines from the lexer's tokens (indentation from bracket nesting, normalized horizontal gaps, collapsed blank lines, no line break added or removed) and returns text only after re-lexing it and proving the same token sequence, the same fingerprint and idempotence; it has no LLVM or semantic dependency and the driver owns file I/O (atomic replace, `--check`) and passes declarative-macro expansion as the parse hook.
