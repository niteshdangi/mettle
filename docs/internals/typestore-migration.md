# Native TypeStore migration plan

This planning document records the migration from closed `DataType`, `ValueType`
and `TypeIdentity` enums to TypeStore `TypeId`s. The old conversions could lose
information, for example by mapping `any I` to a byte-slice pointer or unknown
pointees to `ptr<u8>`. See the [current type store](../../compiler/types/src/store)
for the representation used in this checkout.

Each migration step targets a [Stage 2 and Stage 3 fixed point](stages.md).
The [milestone log](#milestone-log) records progress at particular revisions.
A completed milestone alone cannot establish that a later revision self-hosts.

## Migration strategy

1. `DataType.Store(TypeId)`: a type the closed enum cannot express is carried as a store id.
   `Program` carries the `TypeStore`; layout comes from `store/layout.ny`, identity from
   `store/identity.ny`. Every stage (checker facts, middle, IR verifier, ownership, LLVM)
   handles `Store` by asking the store.
2. Generic substitution (`generics/materialization.ny`) produces `Store` ids instead of lossy
   fallbacks: `TypeIdentity.Erased` carries its shape, `ptr<mut any I>` is a store pointer to an
   erased payload (fat: data + table), `Heap<any I>` is a real instance.
3. Owned erasure on top: tables gain drop/size/align slots; `Heap<T>` -> `Heap<any I>` coercion
   (seed `ownerUnsizeCoercion`), `drop_in_place`/`size_of_val`/`align_of_val` on erased payloads.
4. Move the remaining closed variants onto `Store` one family at a time (pointers, places,
   optionals, slices, products), deleting the special cases each replaces, until `DataType`
   is only `Store`.
5. Port seed generic checking (bootstrap/semantics/generics.cpp, instances/specialize.cpp)
   onto TypeIds once facts are TypeId-based, retiring per-type materialization helpers.

## Owned erasure design (step 3 detail)

`Heap<any I>` body operations on `p: ptr<mut any I>` and what each needs:
- `ptr<mut any I>` field: fat `{ data, table }`, same bits as `DataType.Erased(shape)`; the
  application argument must carry its shape (`TypeIdentity.ErasedView(shape)`), so `Heap<any A>` and
  `Heap<any B>` are distinct instances.
- `read *self.p` (get): the erased view itself (no load).
- `self.p.cast<u8>()`: extract the data pointer.
- `layout_of_val(self.get())`, `size_of_val`/`align_of_val` on an erased view: table slots.
- `drop_in_place(self.p)`: call the table's drop slot with `(data, i32 0)`.
- Table layout grows to `[methods..., parents..., drop, size, align]`; drop points at the
  backend's existing `@nylon.drop.{family}.{owner}.{index}` (or a no-op for copy/non-owning
  types), size/align are pointer-sized constants.
- Coercion `Heap<T>` -> `Heap<any I>` (seed `Checker::ownerUnsizeCoercion`, semantics/unsizing.cpp):
  same generic origin, first field `ptr<mut T>` -> `ptr<mut any I>`, other fields identical; lowering
  projects the fields, builds the fat pointer from the thin one plus the table (like `EraseView`),
  constructs the target and forgets the source.

## Milestone log

- Done: TypeStore core, registry, erased views, opaque results, dispatchability (e1cec509).
- Done: alloc mounted for owner keywords (a8351f2e); scalar view results `read/mut S from self`,
  making `Heap.get` work (000ad162); `heap x` / `shared x` construction checked as the alloc
  constructor call (parser shapes it like a call).
- The native checker now maps shaped erased arguments into the registry and preserves their
  identities during specialization. Erased pointer fields retain access mode during checking.
  IR operations `ErasedData`, `ErasedSize`, `ErasedAlign` and `ErasedDrop` use the table above.
  The LLVM backend uses the concrete payload layout for the hosted 64-bit target.
- `weak owner` resolves the shared owner's `downgrade` method. Generic constructor inference
  can infer a single type parameter from a later field, as needed by `WeakRelease`.
- Resolved optional erased views (`CopyPayload.Erased`, `EffectPayload.Erased`/`OptionalErased`,
  `Pointee.OptionalErased`), mutable `BranchOptionalCell` places, erased read-parameter bounds
  and projection dispatch, `Operation.ErasedData` pointer-slot tracking in LLVM codegen,
  dereferenced pointer places (`Binding.Ext(26/5)`), and scalar `core.sync.atomic`
  (`Atomic*.new`, `fence`, `load`, `store`, `swap`, `fetch_add`, `fetch_sub`, `compare_exchange`,
  `compare_exchange_weak`).
- Step 1 (`DataType.Store(TypeId)` + `Program.types: TypeStore`) is wired end-to-end:
  `DataType.Store(TypeId)` and `ValueType.Store(TypeId)` exist; `TypeRegistry.store` transfers
  zero-copy from frontend (`CheckedModule[0].types`) through `middle.lower` to `ir.Program.types`
  after post-specialization `link_tuples`/`link_instances`; IR (`ExtOp`, `is_owned`, `layout.ny`,
  `verification.ny`, `ownership.ny`), `driver/native_ir.ny`, and `backend-llvm` (`data_layout`,
  `append_store_type`, thin/fat pointer classification) handle `DataType.Store(TypeId)`.
- Replaced remaining lossy `ByteSlicePointer`/`ptr<u8>` fallbacks for erased pointers/views in
  `generics/materialization.ny`, `types/nominal_types.ny`, and `interface_solving/interface_signatures.ny`,
  completed `TypeRegistry` linking for `Pointee.OptionalErased` and remaining tuple field types,
  and enabled general `weak <expr>` beyond places in `checking/calls.ny`.
- Collapsed redundant closed-enum optional and payload families onto `CopyPayload` / `TypeStore`:
  `Pointee` shrank from 14 to 6 variants (collapsing all 9 `Pointee.Optional*` variants into
  `Pointee.Optional(CopyPayload)`), and `EffectPayload` shrank from 16 to 5 variants (collapsing
  all 6 `EffectPayload.Optional*` and 7 duplicate value variants into `EffectPayload.Optional(CopyPayload)`
  and `EffectPayload.Value(CopyPayload)`).
- Wired `GenericType.Store(TypeId)` and `TypeStore` / `TypeId` support across `generics/`
  (`generic_bodies.ny`, `specialization.ny`, `materialization.ny`, `obligations.ny`): generic
  substitution, tuple/slice/optional/pointer materialization via `typed_annotations`, concrete
  bound & auto-trait (`Send`/`Sync`/`Unpin`/`Freeze`) checks, and `hash_one$s$<id>` hash encoding.
- Step 4 slice/text/place families: `DataType.StaticText`/`BorrowedText`/`NamedText(i)` became
  `DataType.Text(SliceBacking)`; `StaticBytes`/`BorrowedBytes`/`BorrowedProducts(P)` became
  `TrackedSlice(Byte, Static)`/`TrackedSlice(Byte, Anonymous)`/`TrackedSlice(Product(P), Anonymous)`;
  the place family (`ScalarPlace`, `ProductPlace`, `ReadScalarPlace`, `ReadProductPlace`, `ReadEnumPlace`,
  `ArrayPlace`, `ReadArrayPlace`) became `DataType.Place(Pointee, PointerAccess)`; `FieldType.StaticText`/
  `BorrowedText` became `FieldType.Text(SliceBacking)`. Arms that previously did not see the old byte
  variants keep their behaviour through `DataType.is_static_bytes`/`is_borrowed_products`/`is_plain_view`
  (IR verifier, coercions, ownership). IR serialization tags are unchanged.
- Step 5: generic `[T]` arguments bind `TypeIdentity.Slice(element)` instead of always `[u8]`
  (`generics/materialization.ny`, `types/type_resolution.ny` for empty/outer bindings; arguments under
  local application bindings still bind the byte view). `SliceElement.from_pointee` returns `none` for
  arrays instead of panicking.
- 3-stage fixed-point bootstrap (`tools/selfhost.py`, `b == c`), all 6 focused machine
  owner tests, general `weak <expr>`, and `verify_store_datatype_and_ext_roundtrip` pass.
- Done (Step 4): frontend `ValueType` text/bytes now `Text(SliceBacking)` and `TrackedSlice`;
  optional cells are `DataType.OptionalCell(ProductId, PointerAccess)` (Read = `read T?` place,
  Mut = cell pointer); fields use `FieldType.Text(SliceBacking)`, `FieldType.Slice(Pointee, SliceBacking)`
  and `FieldType.RegionProduct(ProductId, usize, PointerAccess)`.
- Done (Step 5): `ptr<[T]>` arguments with non-byte elements bind the annotation's TypeStore id;
  slice arguments under local bindings resolve their element against that application's substitutions.
- Still open: moving the remaining closed families onto `DataType.Store(TypeId)` and replacing the
  per-type materialization helpers in `generics/` with TypeId-based checking ported from
  bootstrap/semantics/generics.cpp and bootstrap/instances/specialize.cpp.

Focused fixtures live in `tests/source/run/machine`. Start with `native-heap-owner`,
`native-heap-mut-scalar` and `native-heap-erased-owner-drop`. The latter checks size,
alignment, dispatch and exactly one drop. Then exercise `native-local-shared-owner`,
`native-weak-owner-upgrade-after-drop` and `native-shared-unsized-erased-weak-drop`.
