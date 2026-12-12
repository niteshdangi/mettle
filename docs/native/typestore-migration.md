# Native TypeStore migration plan

Goal: the native compiler types programs with TypeStore `TypeId`s, ported from the seed
(bootstrap/types, bootstrap/semantics, bootstrap/lowering, bootstrap/instances), replacing the
closed `DataType`/`ValueType`/`TypeIdentity` enums and their lossy fallbacks
(e.g. `identity_to_data` mapping `any I` to a byte-slice pointer, unknown pointees to `ptr<u8>`).

Constraint: the compiler must build itself (stage1 -> stage3 fixed point) after every step,
so the migration is incremental, not a parallel rewrite.

## Strategy: strangler variant

1. `DataType.Store(TypeId)`: a type the closed enum cannot express is carried as a store id.
   `Program` carries the `TypeStore`; layout comes from `store/layout.mt`, identity from
   `store/identity.mt`. Every stage (checker facts, middle, IR verifier, ownership, LLVM)
   handles `Store` by asking the store.
2. Generic substitution (`generics/materialization.mt`) produces `Store` ids instead of lossy
   fallbacks: `TypeIdentity.Erased` carries its shape, `ptr<mut any I>` is a store pointer to an
   erased payload (fat: data + table), `Heap<any I>` is a real instance.
3. Owned erasure on top: tables gain drop/size/align slots; `Heap<T>` -> `Heap<any I>` coercion
   (seed `ownerUnsizeCoercion`), `drop_in_place`/`size_of_val`/`align_of_val` on erased payloads.
4. Move the remaining closed variants onto `Store` one family at a time (pointers, places,
   optionals, slices, products), deleting the special cases each replaces, until `DataType`
   is only `Store`.
5. Port seed generic checking (bootstrap/semantics/generics.cpp, instances/specialize.cpp)
   onto TypeIds once facts are TypeId-based, retiring per-type materialization helpers.

## Prerequisites found on the way

- Owner sugar (`heap T` etc.) never worked natively: alloc was not mounted for owner keywords
  (fixed: declaration/source_items.mt, ported from resolution/load.cpp), and `heap expr`
  plus view results through pointers (`read *self.p`, as in `Heap.get`) are unsupported.

## Status

- Done: TypeStore core, registry, erased views, opaque results, dispatchability (e1cec509).
- In progress: step 1.
