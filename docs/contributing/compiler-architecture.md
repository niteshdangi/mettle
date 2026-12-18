# Compiler, runtime and library architecture

This document defines the required behavior of each compiler phase. It includes
planned capabilities. For implementation details, use the [component maps](../internals/README.md)
and identify [which compiler stage](../internals/stages.md) produced the result.

## 1. Repository and component boundaries

Keep one repository for the compiler, first-party runtime/libraries, tools and
tests. These share language contracts and must evolve atomically. Packages
compiled by nylon are not C++ compiler components. A separate repository is
justified by an independently owned/released product, not by folder size.

`bootstrap/` contains the C++ seed/reference compiler. `compiler/` contains the
nylon implementation. Executable packages such as the [driver](../../compiler/driver/nylon.pkg)
default to `src/main.ny`. Packages with `kind: "library"`, such as the
[type system](../../compiler/types/nylon.pkg), default to `src/lib.ny`.
An explicit [entry map](../reference/packages.md#manifest) can pair a library
with named executables. The package planner
owns manifest/version/entry validation; the driver selects requested artifacts
and publishes outputs; the LLVM adapter suppresses hosted entry wrappers for
libraries. Runtime archives are position independent for native shared output.

- [Bootstrap compiler](bootstrap-compiler.md): C++ components and compiled interfaces.
- [Native compiler](native-compiler.md): nylon packages, stage contracts and incremental compilation.

## 2. Syntax and checked representations

Source is immutable for a compilation. Tokens retain exact original text and
byte spans, including trivia. A parsed node owns only syntactic information:
kind, children, spelling, annotations, separators and provenance. Type variables,
resolved locals/callees, normalized values and flow facts do not belong in AST
nodes.

The nylon lexer seed stores token kinds and spans into caller-owned UTF-8
source bytes, without allocating a text string per token. Literal decoding
consumes slices of that validated source; the source owner retains the bytes
while syntax consumers use their spans.
Identifier recognition uses the compiler's pinned Unicode 16.0 XID tables,
independent of the character library's Unicode version. `Token.identifier`
returns NFC bytes on demand, stripping backticks while preserving token/source
spans; the lexer stores no normalized string per token. Canonical decomposition
is pre-expanded in generated data, Hangul is algorithmic, and out-of-order
nonstarter runs use stable counting sort before blocked canonical composition.
`tools/generators/identifier_tables.py` verifies UCD input hashes and reproduces the tables.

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
erased upcasts. Cleanup projects structural slice tails with their original
element count. Metadata temporaries are allocated at function entry, not once per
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
remaining possibilities. Default/native payload enums share storage across
alternatives. Their tag and field offsets remain private.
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
objects; C-to-nylon variadic definitions with cursor copies and aggregates;
assembly operand order, early/late clobbers, options, symbols and naked entries;
and SIMD/feature acceptance, guarded execution and rejection. Reuse
`tests/source`, `tests/compiler/backend/machine.py` and its C/C++ callbacks, plus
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
| Core/alloc/hosted libraries | Native nylon modules and minimal runtime contracts, not hardcoded collections or OS calls inside the parser/checker. `alloc` reaches memory only through the `nylon_rt_alloc/dealloc/realloc` hooks (`runtime/alloc.cpp`). `std` reaches the OS through declared libc externs and the shims in `runtime/sys.cpp` (errno, flags, `stat`, `readdir`, `spawn`, sockets, clocks); the panic hook lives in `runtime/panic.cpp` |
| Constants, macros and packages | Const evaluator over defined IR; hygienic expansion with source ancestry; package graph/build planner outside compiler semantics |
| Threads and async | Transferable/Shareable/Static and UnwindSafe/RefUnwindSafe are intrinsic properties proved structurally by `semantics/interface_solver.cpp` (`proveStructuralProperty`), with manual `unsafe extend`/negative `extend X not P` recorded in `interfaces::Database::structuralDeclarations`; thread/lock/TLS operations reach pthreads only through the `nylon_rt_thread_*`/`nylon_rt_mutex_*`/`nylon_rt_cond_*`/`nylon_rt_rwlock_*`/`nylon_rt_tls_*` hooks (`runtime/thread.cpp`), while channel selection uses its process-wide generation condition there to sleep without polling. Static TLS descriptors are keyed by their static addresses; TLS values share a per-thread active-key list so thread exit and the hosted main exit destroy them in reverse first-installation order. `std.thread`/`std.sync` and `alloc.arc` are native nylon modules. `async` bodies are coroutine closures desugared in `syntax/parser/async.cpp`; suspension is `ir::Exit::Suspend`, the state is the backend frame (`backend/llvm/cleanup.cpp`), and its Transferable/Shareable proof includes a scope-based interior recorded by `semantics/captures.cpp`; `std.task` is the separately selected executor |
| IDE/tooling/incremental | Reusable in-memory pipeline, immutable inputs/results and revision-bound diagnostics; module/item query boundaries and dependency tracking |
| Additional backends/self-hosting | Preserve checked/runtime/ABI boundaries; replace compiler implementation/backend without importing LLVM into language representations |

Modules are not packages, compiler components are not nylon modules, and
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
library directory (`<dir>/<name>/module.ny`). The driver defaults it to the
source-tree `library/` (a CMake definition) and `--library-dir` overrides it;
the in-memory pipeline passes a directory prefix and supplies the files in its
catalog, so no filesystem access is added. A root is mounted on demand, only
when the loaded program (or an already mounted library) names it by a
`core.`, `alloc.` or `std.` path: `core.x` mounts core only if `x` is declared or
re-exported by `library/core/module.ny`, so compiler built-ins such as
`core.mem` and the by-path interfaces needed by tests never pay for library
loading. `core.ptr` is the intentional exception: its raw-pointer operations
remain compiler-owned, while `library/core/ptr.ny` provides the `NonNull` type.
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
`library/core/alloc.ny` owns pure layout arithmetic and the `GlobalAlloc`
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

`lint/lint.{h,cpp}` implements `nylon lint` through a checked-module observer.
Findings are published only after the front end and ownership checks succeed.
Rules read `CheckedModule` facts and `Resolution::importUsed`. Argument access
uses the checked parameter modes and argument mapping, not argument spelling
to infer ownership. Findings print as `warning[rule]` or, when denied,
`error[rule]`. The driver filters out library, dependency and generated-source spans.

`syntax/fingerprint.{h,cpp}` provides the syntax-tree fingerprint used by formatting checks. `syntax/format.{h,cpp}` is the token-based formatter behind `nylon fmt`: it lays out lines from the lexer's tokens (indentation from bracket nesting, normalized horizontal gaps, collapsed blank lines, no line break added or removed) and returns text only after re-lexing it and proving the same token sequence, the same fingerprint and idempotence; it has no LLVM or semantic dependency and the driver owns file I/O (atomic replace, `--check`) and passes declarative-macro expansion as the parse hook.
