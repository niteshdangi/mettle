# Native compiler

This document maps the [native compiler packages](../../compiler) and describes their
compilation contracts. A package’s assigned responsibilities can extend beyond
the features available in a given build. For a behavior claim, identify the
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

Package manifests own the direct dependencies; the graph is acyclic. Library and
runtime dependencies retain their existing layer rules. Add packages when their
implementation starts; do not create empty packages. The native `frontend`
entry owns the checked model, compilation state, and pass ordering. Its modules
group declarations, resolution, types, body checking, generics, and interface
solving. Signature resolution assembles callable contracts; interface checking
validates conformance and default methods. Receiver checking branches before
entering nominal or primitive method handling so recursive checks do not retain
stack storage for unrelated method cases. `middle` separates lowering, analysis,
cleanup, and instance work. The places module constructs storage places. Match
lowering owns arm dispatch and shares nested pattern bindings with `let else`.
Field moves on a diverging branch do not replace the storage of the same
binding on the alternate branch.
Nested owned optional patterns test the tag before transferring the payload,
so a failed arm leaves the optional available to later arms.
Direct `for` loops over readonly byte-slice `windows(width)` evaluate the
slice and width once and yield overlapping borrowed subslices. Oversized
windows yield nothing; a zero width panics. Storing the iterator is not
supported by this lowering.
Dependent owned call results require a concrete layout and a specialization of
any declared destructor before they can enter lowering.
Their APIs use typed IDs and compilation-owned stores,
not mutable cross-package pointer graphs. CLI/editor share an in-memory pipeline;
the driver injects filesystem, process, macro-host and numerical services.
LLVM handles and foreign calls remain inside the backend adapter.

Within the nylon IR package, the model owns `VerifiedProgram` and constructs
it only after structural, layout and ownership verification succeeds. The
verifier never admits IR after a failed check. Lowering omits layout-only
nominals that have no supported value or read representation; it does not
promote a product merely because its individual fields can be encoded. The LLVM
emitter consumes the verified program and separates instructions, terminators,
call ABI, and cleanup. Native
compiler unit tests live under each package's `tests/unit/` directory and are
loaded only when that package's unit tests run.

## Native compilation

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
`core`, `alloc`, and `std` from `PATH/NAME/module.ny` when an active import or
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
Native `@derive` expands on active type and enum declarations and maps errors in
generated field operations back to the field declaration. `Copy` uses the
nominal copy modifier. Generated implementations use the normal interface
checker. Concrete product `Clone` and `Default` work for supported field
witnesses. Derived implementations that need compound type projections,
generic witnesses, or unsupported enum operations are limited by those native
features. User-code formatting through `BufferWriter` still requires native
support for storing and returning a mutable slice view alongside other fields.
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
owned results. Local closure literals can capture borrowed places and take
ownership of local values. Direct calls to these closures use the enclosing
frame and bind the arguments for each invocation. Capture-free scalar closures
can also use a matching thin function pointer signature. Capturing closures
cannot coerce to thin pointers. Local closures can also be wrapped with `alloc.boxed.new`,
and `List`/`Deque` support `retain`, `retain_mut`, and `List.resize_with` with
capturing closures. Escaping closures use concrete environments for captured
values, including generic return environments and closure-valued generic fields.
Iterator adapter callbacks remain unsupported.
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
witness. For eligible owned specializations, a destructor is checked with
the substituted template arguments and a mutable receiver of the exact
concrete `Self` type, then registered with ordinary drop lowering. A generic
function can return a single-parameter dependent owner and construct it by
its exact template name. A call may infer the owner's type argument from an
exact nominal product pointer without changing its access or dropping the
type argument's bounds. If the application is created during checking, the
compiler registers its destructor once it has a concrete layout. A direct
result or typed success transfers cleanup to the
caller; failure does not initialize the success root. A `take` parameter may
use the same unary application form and receives cleanup for the exact
concrete owner.

A generated constructor can infer a single type parameter from a direct
first field such as `Box(42)`, or multiple type parameters from direct
field, pointer, and optional annotations. A matching expected product supplies
its concrete arguments. Products with all-default parameters can resolve
their default application before looking up an initializer or a method, and
single-argument `String(text)` routes to `alloc.string.from_text`. Direct
destructor calls (`value.drop()`) are rejected as ownership errors.

A type-qualified call can supply an instance method's receiver as its
first argument. This uses ordinary argument access rules, so a qualified
mutable call takes its exclusive loan before checking later arguments.
Product aliases and `Self` in inherent product methods resolve to the same
nominal owner. Support for individual library methods still depends on
their signatures, bodies and required intrinsics.

Native `core.cell.RefCell<T>` construction for supported sized payloads
uses a compiler-interned, non-Copy product with a private `isize` counter
initialized to zero and the owned payload in the second field. Normal
product cleanup drops that payload. A generic function can initialize an
optional `RefCell<T>` through an unsafe `UnsafeCell.get` and return a
readonly view sourced from that parameter. Specialization preserves the
source index, and IR verification traces each return back to that input.
Guard acquisition and `from static` results are not supported by this path.

Fixed-signature and variadic `extern "C"` definitions with supported scalar,
C-layout aggregate, and pointer types, including `VaList` (`arg`, `copy`, `end`)
and cursor liveness checks, go through ordinary body checking, lowering and IR
verification. The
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
aligned storage; safe mutable views dereference for assignment without `unsafe`.
Thin pointers support `read`, `write`, `ptr<mut T?>`, and sized `PanicHookInfo` pointees;
float `to_int_unchecked<Int>` is checked in `unsafe` contexts.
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
The IR verifier permits whole-object transfers of plain array-bearing products
and applies the same restrictions through nested fields. A product with borrowed
fields or a destructor cannot use that transfer path.
Products with unconstrained region parameters can lay out readonly slice fields
that name one of those parameters. Each such field occupies a pointer and a
length, regardless of the element or region argument. Layout queries may omit
region arguments or supply `region static`. Eligible Copy products can carry
multiple readonly slices tied to one named region. The aggregate's backing
must be valid for every slice. Readonly parameters can borrow non-Copy products
made up of slices tied to that region. Projection and subslicing preserve
the slice element type.
Readonly `Text` fields tied to a named region carry the same backing as the
containing product; they are not treated as static text.
A regional product can store an exclusive view of a sized product borrowed
from a mutable parameter. The source loan covers destruction of the holder.
Projection through a shared view of the holder yields a shared place.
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
nominal array operands. Mixed type/region function signatures support region
arguments and Copy type parameters returned from readonly inputs; general
region-dependent result carriers and methods remain unsupported.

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
layouts, including nested enums and non-Copy products. Supported non-Copy
fieldless and positional payload enums can be constructed as owned values.
A payload enum is laid out as its `i32` tag followed by storage shared by all
variants, aligned for the most aligned payload and sized for the largest. In
LLVM the value type is `{ i32, [N x iA] }`; each variant is read and written
through `{ i32, [0 x iA], fields... }`, whose empty array keeps the fields out
of the tag padding. `size_of` reports the same layout.
Named region enum declarations check their view sources and compute thin or
fat product view layout. Their general applications remain unsupported.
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
enum field rooted in a readonly product parameter. Ordinary matches also
borrow non-Copy enum scrutinees and leave named scrutinees usable after the
match. Copy payload bindings are values. Non-Copy product and enum payload
bindings are lexical readonly loans and require concrete storage metadata.
Explicit `match take` can transfer positional payloads.
Ordinary matches borrow owned enum and eligible optional payloads, leaving
the named scrutinee live after the match; `match take` consumes it. Pattern
bindings therefore remain readonly unless the match explicitly takes the
value.

Inhabited Copy fieldless enum variants retain their own nominal identity in
locals, CFG joins and ordinary function signatures. The verifier checks variant
tags against the declared alternatives; LLVM emits the checked tag width.
Unguarded `match`, `if let` and `while let` accept qualified fieldless variants,
wildcards and or-patterns. Exhaustiveness uses declaration-local variant
ordinals; lowering evaluates each scrutinee once per test and joins only
completing arms. A verified tag test requires an operand of the exact nominal
enum type and a declared tag. Concrete enum `==` and `!=` can dispatch to the
corresponding `core.cmp.PartialEq` methods, including for enums implementing
`Eq`. Non-Copy operands lend readonly places to the methods. Mutable enum
matching and C signatures remain unsupported.
Native `char` has distinct type identity and four-byte storage. Verified
constants must be Unicode scalars; casts to `char` accept only `u8`, and
comparisons and integer casts out of `char` use unsigned code points. Native
C signatures pass `char` as a 32-bit unsigned value; unchecked foreign values must be Unicode scalars.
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
Copy product and supported inhabited enum success and failure payloads.
Non-Copy enums retain their ownership when raised or propagated. Direct
capture stores the active payload in an owned outcome when either payload is
non-Copy. A failure arm can bind the enum or test a positional variant.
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
places, and `Never` as a stored payload remain unsupported. Capturing a raw
byte-slice pointer preserves its address, length, access mode, and unsafe
dereference requirements. An immediate match can capture a throwing method
with a readonly byte-slice result. The match borrows the stable receiver
through the selected arm, and the success binding is a readonly slice.
Hosted entry and C ABI cannot expose typed failure.
`throws Never` uses an empty private failure payload: callers can propagate or
capture it, but it is not a stored `Never` payload.
Native typed-generic functions check `throw` against the abstract error
annotation before specialization. Direct instantiations with supported
parameter and payload types carry the exact instantiated error type into
`try` and `capture`. Concrete readonly product parameters preserve their nominal
identity and passing mode, including byte-tail views. Explicit `take` consumes
a named Outcome even when both payloads are Copy; CFG initialization checking
rejects later reads of that local or value parameter.
Native `T?` uses a distinct optional type and presence tag. `present` and
`none` use an expected optional type. The
present edge of a verified optional switch supplies its payload; the absent
edge does not. A `while let present(name)` binding is visible only in later
condition clauses and the current iteration body. Implicit injection,
optional places and general optional patterns remain unsupported.
`a ?? b` short-circuits and checks `b` against the payload type, including
owned and nested optional payloads; an owned payload is moved from a named
optional. `a?.member` yields an optional field of an optional product or
read-product payload. It borrows Copy fields (including nested Copy optionals)
and moves owned fields from an owned optional; it cannot move a field from a
readonly payload. Nested optional bases skip absent inner or outer values;
nested optional fields retain their own presence tag.
Owned optional matches no longer require an artificial `take`: a read match
borrows an eligible product payload, while an explicit `take` transfers it.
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
`split_once` with a Text or `char` pattern and `trim_matches` with a `char`
pattern lower inline: each loop and join passes exactly the values live at
that edge, and the results borrow the receiver. A `char` pattern is UTF-8
encoded without branching. Native forward iteration over `split` with a Text
or `char` separator, `lines`, and `split_ascii_whitespace` retains the
receiver and cursor in the iterator; each step returns a borrowed view of the
current part.
An `if` whose branches both yield a borrow of the same product (for example
`map.get(key).or_panic()`) joins the borrow itself; it does not copy into an
owned temporary. `to_vec` on a slice of owned products clones each element
through the element type's `clone` method.
Ordinary safe direct functions may declare trailing scalar, borrowed Text or
readonly Copy product defaults. A Text default must have static backing.
A Copy product default returning a fresh value is materialized in caller
storage and passed by readonly reference. Earlier required parameters
can also be eligible Copy products, enums, optionals, or supported read views.
Nongeneric defaults are checked in their declaration module as private
functions of the earlier parameters, even when never used. Calls evaluate
supplied positional arguments first, then call the missing defaults in
declaration order with the values already computed. These calls use the
ordinary verified IR call contract. A region-only binder may anchor a required
readonly slice parameter; a default can read that slice without transferring
its backing. Calls needing a default cannot share affine array temporaries
between a helper and the target. Inherent methods use the same path, including
an owned `take` default such as an empty `List`. Generic specializations use
parameterless helpers for trailing Text, integer, boolean and `none` literals.
Omitted arguments use the specialized parameter types.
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
Tuples with owned elements support readonly access when every field has a
readable representation. Their structural layout retains each element's drop
requirements.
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
`i128` for native values and direct calls. Hosted Linux x86-64 also admits
by-value `i128` and `u128` C parameters and results for imports, definitions,
and nonvariadic C function pointers. They use the target's unextended `i128`
ABI, corresponding to C `__int128` and `unsigned __int128`; no other native
target is currently supported.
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
invalidate a live borrow. Mutable scalar statics, repeat-array statics,
foreign static declarations, and deferred static types (tuples, pointers,
Outcome, and views) are supported in frontend checking and lowering. General
mutable aggregate statics remain unsupported.
LLVM emits typed immutable storage and checks the index before computing the
element address. Runtime scalar array literals and repeats use fixed-layout
local storage; repeats evaluate their operand once and fill with a loop.
Whole-array copies use disjoint storage and a byte copy, not LLVM aggregate SSA.
Array values do not cross IR block boundaries; indexed places preserve access
mode and are produced only after a bounds check.
Array literals of owned products or enums move each selected element into its
iteration. An early exit drops the elements that have yet to be visited.
For sized address-only products with scalar and fixed-array fields and no
destructor or region field, IR can construct a place from one initialized
operand of the exact type for each field. LLVM stores the scalar fields and
copies the arrays into the product's stack slot without forming a whole product
SSA value. Plain products also support whole-object transfers, including
products that carry shared views such as `text` alongside fixed arrays.
Copying a shared view copies the reference, not its backing storage.
A function without a receiver-borrow source can return such a place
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
Raw-pointer parameters and results can substitute a sized type argument, a
fixed scalar array (`ptr<mut [T; N]>`), or a byte slice while preserving access
and exact pointee identity. Optional pointees retain their tag and payload layout
for pointer arithmetic, copies, and drops. Type aliases to `read` or `mut` views
preserve their access mode, detect cycles and unbound region sources, and
require a declared region source when stored in a product field. Region-qualified
scalar and enumeration views (`read T from r`, `mut T from r`), `Never`, and
standalone `Text` resolve in signatures and pointee positions, and unknown type
names report `unresolved or inaccessible type '<name>'`. Trait objects
(`any Interface`) support borrowed dispatch; `heap`/`shared`/`weak` owner
construction and basic methods are supported. Generic functions can return a
concrete erased owner such as `heap any Interface` and dispatch through it.
Opaque `some Interface` results infer a hidden scalar,
product or enumeration type from the body, and every interface bound of
`some A + B` must hold for it; other hidden types are not checked.
Borrowing an optional slice element checks the index before computing its
address and retains the slice's borrow origin. A raw byte-slice
pointer carries an address and length, not a language loan or the restricted
byte-tail witness capability. Recovering a read view requires an unsafe context
and valid initialized storage for the duration of use. This does not add general
unsized-pointer support or owned generic construction.
By-value type parameters specialize to scalars and supported nominal values.
An unbounded parameter is a viewed place unless declared `take`; consuming it
requires ownership, while a declared `Copy` bound permits copying. Unused
viewed parameters are allowed. Type-only arguments can also identify supported
nominal types, slices and canonical `Text`. Explicit arguments may leave
trailing parameters or `_` placeholders for inference from value arguments or
the expected result, including supported dependent products and pointers.
Concrete functions are interned by declaration and ordered exact arguments,
not layout, before checking their instance bodies.
Const function parameters support integer, boolean and character arguments.
Required scalar expressions retain their full 128-bit value and declared type
in specialization identity; omitted declaration-scope defaults are checked even
when the generic function is unused. Const arguments can forward scalar
expressions through another generic call. A scalar array parameter or result
can use a const parameter as its length, and array arguments infer that length
subject to the declared integer range. Generic symbolic indexing retains its
runtime bounds check after instantiation. Const product parameters, arrays of
generic or owned elements and arbitrary symbolic array-length expressions
remain unsupported. Nominal type defaults can depend on earlier parameters
through nested products and optional payloads, including nested optionals;
general region-dependent defaults are not supported.
Explicit generic calls to inherent static product methods use the same
specialization path, after nominal owner and method visibility resolution.
Members declared inside a product are distinct from its stored fields and can
be materialized for a concrete generic owner. Static owner lookup also uses a
matching expected product type or an instantiated type parameter; `Self`
construction preserves that owner's arguments. Abstract static interface
projections support declared bounds with scalar or `Self` signatures and no
method-local binders or throwing effects. Static owner inference solely from
value arguments and method-local generic binders on product-declared members
remain unsupported.
Generic bodies can also invoke module-qualified library helpers (including
`core.intrinsics.fn_addr`, generic helpers like `core.hint.select_unpredictable`,
and static methods on generic products like `NonZero<T>.new`) as well as
interface-qualified UFCS and parameterized interface calls
(`T.(Interface<R>).method(...)`). Scalar witness method lookup searches
imported and library interface declarations in addition to the caller's module.
Only concrete functions enter IR. Generic const functions cannot forward to
runtime-only callees. Calls to unsafe generic free functions require an unsafe
block or function in both the abstract body and its concrete instance; the
instance retains the declaration's unsafe contract. `core.intrinsics.type_id<T>()`
keeps the supported resolved type symbolic in required constants and in CFG.
Constant evaluation compares identity tokens only for equality; native LLVM lowering takes the address of one
non-mergeable symbol per identity in the linked program. Nominal identity does
not depend on layout. Calls to `const fn` are evaluated in required constants; ordinary function
calls are rejected by design. Required product-valued declarations support
checked constructors and field projections, including named fields, forward
references, imports and const-function results. Their evaluated values are
memoized and can feed scalar constants and array lengths; runtime uses of
aggregate values are materialized by a checked initializer helper.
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
Nonvariadic `C` and `C-unwind` function pointers with supported scalar results
and C-compatible parameters retain their ABI and safety qualifiers in native
checking and LLVM emission, including when passed to a foreign function as
callbacks. The two ABIs are distinct: ordinary `C` definitions do not propagate
unwind across the boundary, while compatible `C-unwind` definitions can
propagate it after running owned cleanup.

`nylon-selfhost build INPUT -o OUTPUT` compiles scalar standalone files and
packages with executable entries for hosted Linux x86-64. It verifies emitted
LLVM with the pinned `llvm-as` from `PATH`, then links with pinned Clang and
its sibling LLD. Use `--cc` to select
Clang or `--emit llvm` to stop before linking. The runtime archive is taken
from `NYLON_RUNTIME` or from beside the compiler. `--profile` defaults to
`debug`, with `--overflow-checks on|off` overriding the profile. Output is
published atomically; host-tool execution and entryless artifacts remain unsupported.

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
units described in [Bootstrap compiled interfaces](bootstrap-compiler.md#compiled-interfaces).
Use [`tools/selfhost.py`](../../tools/selfhost.py) to build individual stages
with frozen locks and run parity suites against the C++ seed.
Independent interface loading/query reuse must be implemented in the nylon
compiler before its build architecture is declared complete. First validate
cross-package calls/generics/cleanup and clean-versus-incremental behavior,
including private/API/implementation-set edits, eviction and corruption; then
build stage 1 with C++, stage 2 with stage 1 and stage 3 with stage 2, recording
input identities and comparing behavior and reproducible artifacts. Measure
clean and edited build time, peak memory, total retained bytes and generated
program runtime separately under the existing performance protocol. Package
boundaries or self-compilation alone establish no performance or safety claim.
