# Native compiler gaps (measured at HEAD 2fa41c3, debug profile)

## [89 cases] src/checking/receiver_calls.mt:3504
Integer-receiver methods not recognised: generic-turbofish calls on iterators, e.g. `iter().sum<Total>()` / `product<T>()` (only a fixed set of integer methods is handled)
- alloc/bidirectional_iterator_adapters.mt
- alloc/collection_remaining.mt
- collections_iterator-copied-infers-item-from-where-equality.mt
- collections_review-list-extraction-splice-unwind.mt
- collections_review-sequence-split-boundaries.mt
- library_collections_i13-array-into-iter-clone-cleanup.mt
- library_collections_i13-array-iterator-cleanup.mt
- library_collections_i13-collection-iteration-hints.mt
- library_collections_i13-collection-stateful-callbacks.mt
- library_collections_i13-iter-comparisons.mt
- library_collections_i13-iterator-adapter-capabilities.mt
- library_collections_i13-iterator-closure-cache-cleanup.mt
- …

## [73 cases] src/types/nominal_types.mt:128
Type annotation not resolvable from typed-annotation table: associated/qualified type forms in `let` annotations & calls such as `Command.new(...)` (library std.process types)
- alloc/i13_owner_pinned_traits.mt
- async-and-traits_i13-ffi-osstring-traits.mt
- calls_function-pointer-address-intrinsic.mt
- collections_collection-inits.mt
- collections_deref-slice-length-and-index.mt
- collections_review-sequence-selection-progress.mt
- const-eval_const-raw-pointer-casts.mt
- const-eval_constant-hints.mt
- const-eval_constant-integer-pointer-transmute-bits.mt
- control-flow_try-from-fallback-coexists-with-custom-conversion.mt
- library_collections_i13-iter-adapters.mt
- library_collections_i13-slice-split-off-views.mt
- …

## [67 cases] src/checking/receiver_calls.mt:2152
Generic-method call on a product receiver that is not yet materialised (e.g. `self.get_mut()` inside `deref_mut` in core.mem; hit via std/alloc code: buffered io, Cell/RefCell, etc.)
- alloc/btree_stress.mt
- alloc/collection_iteration.mt
- alloc/collection_traits.mt
- alloc/collection_work_regressions.mt
- alloc/string_text.mt
- async-and-traits_async-blocks-and-closures.mt
- async-and-traits_async-branches-and-subexpressions.mt
- async-and-traits_async-fn-state-machine.mt
- async-and-traits_i13-box-trait-impls.mt
- async-and-traits_pinned-heap-owner-drop-and-unpin-access.mt
- async-and-traits_pinned-owner-forms-and-awaiting-pinned-futures.mt
- async-and-traits_static-across-coroutine-suspension.mt
- …

## [51 cases] src/generics/materialization.mt:1316
Materialising generic fn with `T: unsized` where target is not a product/enum (e.g. `core.any.type_name<T>()` on primitives/slices/text)
- alloc/collection_node_transfer.mt
- alloc/drop_counting.mt
- alloc/i13_owner_boxed_text_allocator.mt
- alloc/i13_text_pointer_box_conversions.mt
- async-and-traits_boxed-borrowing-future-stays-in-scope.mt
- collections_deque-list-heap-owned-iteration.mt
- collections_list-index-region-view-elements.mt
- library_collections_i13-deque-stateful-retain.mt
- library_collections_i13-list-cow-from.mt
- library_core_i17-any-type-name.mt
- library_numeric_i13-integer-conversion-interfaces.mt
- library_numeric_i13-numeric-wrapping-folds.mt
- …

## [49 cases] src/checking/receiver_calls.mt:2167
Inherent methods on specialised generic product (inherent impls selected by argument equalities, e.g. `value.answer()` on `Wrapper<42>`-style specialisations)
- alloc/i13_owner_arc_traits.mt
- alloc/i13_owner_boxed_slice_allocator.mt
- alloc/i13_owner_shared_slice_allocator.mt
- alloc/i13_slice_collections.mt
- alloc/iterator_adapter_drop_count.mt
- alloc/owner_extensions.mt
- arrays_array-layout-pointer-iteration-drop-closure.mt
- collections_deref-slice-length-keeps-authored-method.mt
- collections_into-takes-target-from-expected-type.mt
- collections_iterator-associated-item-through-callable-bound.mt
- collections_open-ended-range-values.mt
- library_collections_i13-iterator-closure-callable-clones.mt
- …

## [32 cases] src/resolution/name_lookup.mt:112
Callable-bound generic parameter `F: take fn(): V` invoked through a name that isn't resolvable as a local (btree `or_insert_with`, entry APIs)
- alloc/collection_set_algebra.mt
- alloc/map_entry.mt
- alloc/sorted_entry.mt
- alloc/stable_sort.mt
- alloc/vec_basic.mt
- alloc/vec_core_traits.mt
- library_collections_i13-collections-map-operations.mt
- library_collections_i13-collections-sorted-map-operations.mt
- library_collections_i13-list-stateful-retain.mt
- library_concurrency_i13-oncecell-operations.mt
- library_concurrency_i13-oncecell-unwind-reentrant.mt
- library_core_i13-conversion-blanket-owners.mt
- …

## [31 cases] src/types/nominal_types.mt:177
Nested/parenthesised generic types in annotations, e.g. `Poll<(Outcome<i32,i32>)>`; pointee annotation not in typed-annotation table
- calls_indirect-call-typed-failure-and-returned-product-view.mt
- calls_receiver-form-priority-precedes-dereference.mt
- collections_hash-map-collisions-entry-and-owned-iteration.mt
- collections_hash-map-index-failure-unwind.mt
- collections_hash-map-index-tags.mt
- collections_range-indexing-user-protocol-read-and-mut.mt
- library_collections_i13-slice-nested-range-regions.mt
- library_concurrency_i13-cell-guard-projections.mt
- library_concurrency_i13-cell-unguarded-borrow.mt
- library_concurrency_i13-task-future-protocol.mt
- library_core_i13-any-callable-source-identity.mt
- library_core_i13-any-type-identity-structure.mt
- …

## [30 cases] src/interface_solving/interfaces.mt:1336
Interface witness method lookup fails for associated-interface projection `R.(RangeBounds<usize>).start_bound(...)` (VecDeque range APIs, drain)
- alloc/btree_heap.mt
- alloc/i13_owner_cstr_cow_conversions.mt
- alloc/string_core_traits.mt
- alloc/syntax_stored_view_conversions.mt
- alloc/vec_drain.mt
- async-and-traits_i13-primitive-ord-provided-hash-one.mt
- collections_btree-range-order-and-removal.mt
- collections_review-collections-owner-unwind.mt
- library_collections_i13-collection-iterator-value-traits.mt
- library_collections_i13-collections-borrowed-defaults.mt
- library_collections_i13-collections-deque-traits-drop.mt
- library_collections_i13-collections-heap-operations.mt
- …

## [19 cases] src/main.mt:1710
Unresolved primitive scalar spelling: `Never` as array element / uninhabited element types (`[Never; 65]`)
- alloc/collection_array_cleanup.mt
- arrays_compact-array-c-compatible-elements.mt
- arrays_compact-array-uninhabited-element.mt
- arrays_fixed-array-rest-patterns-and-borrowed-subarrays.mt
- calls_overloaded-compound-assignment-receiver-order.mt
- library_collections_i13-collection-next-ops.mt
- library_core_i13-cmp-reference-slice-array-interops.mt
- library_core_i13-core-array-construction.mt
- library_ownership_i13-cow-closure-conversion.mt
- machine_native-heap-unsized-slice.mt
- machine_native-shared-unsized-slice-weak-drop.mt
- machine_native-unsized-structural-tail-drops.mt
- …

## [18 cases] src/resolution/name_lookup.mt:370
Products with unsized/raw layout not value-eligible: `NonNull.slice_from_raw_parts`, `NonNull<T>.dangling()` projections
- library_collections_i13-range-unit-cursor-traits.mt
- library_concurrency_i13-mutex-error-conversions.mt
- library_core_i13-nested-iterator-bound-coherence.mt
- library_ownership_i13-nonnull-const-checked-construction.mt
- library_ownership_i13-nonnull-const-projections.mt
- library_ownership_i13-nonnull-unsized-projections-drop.mt
- machine_machine-unpin-nested-conditional-and-associated-condition.mt
- machine_machine-unsafe-manual-unpin-preserves-generic-conditions.mt
- macros_derive-product-and-enum.mt
- modules_extension-methods-keep-distinct-callable-bounds.mt
- ownership_owners-generic-holder-of-view-infers-shared-region-for-exclusive-call.mt
- ownership_owners-optional-view-results-name-their-source.mt
- …

## [14 cases] src/generics/materialization.mt:1303
Path resolution through `core.pin.Pin.new_unchecked(...)` in std.task (module link not declared/imported)
- library_core_i13-mem-discriminant-ordinal.mt
- library_text_i13-text-ffi-const.mt
- machine_c-variadic-definition-direct-indirect-and-zero-size-arguments.mt
- ownership_borrowing-iteration-over-user-collection.mt
- ownership_stored-exclusive-view-read-result-used-before-mutation.mt
- types_erased-read-argument-erases-referent.mt
- types_erased-view-inherent-receiver.mt
- types_generic-iteration-through-family-bounded-protocols.mt
- std/async-scope-reentrant-executor.mt
- std/task_owned.mt
- std/task_panic_isolation.mt
- std/task_reclamation.mt
- …

## [10 cases] error[feature]: native item macros must emit functions, extensions, or unqualified file-level macro calls

- library_numeric_i13-integer-const-arithmetic.mt
- library_numeric_i13-integer-const-kernel.mt
- library_numeric_i13-integer-const-parse.mt
- machine_machine-target-direct-guarded-vector.x86_64.mt
- machine_machine-target-dominating-feature-dispatch.x86_64.mt
- machine_machine-target-feature-default-thunk-contract.x86_64.mt
- machine_machine-target-guarded-register-feature.x86_64.mt
- machine_machine-target-integer-vector-construction-requires-avx-not-avx2.x86_64.mt
- macros_review-macro-destructor-receiver-context.mt
- syntax_syntax-composition-feature-conditions.x86_64.mt

## [10 cases] src/generics/obligations.mt:1104
Interface obligations on arrays/slices/tuples (e.g. Debug on `[i32; N]` and views) – target kind not product/enum/scalar
- async-and-traits_i13-primitive-traits-compound.mt
- library_core_i13-core-cstr.mt
- library_core_i13-core-wrapper-trait-matrix.mt
- library_core_i13-coremisc-option-result-traits.mt
- library_core_i13-function-pointer-raw-pointer-traits.mt
- library_core_i13-traits-static-unsized-probe.mt
- library_ownership_i13-owned-view-iteration.mt
- library_traits_i13-blanket-primitives.mt
- library_traits_i13-blanket-wrappers.mt
- types_generic-view-bound-independent-nominal-regions.mt

## [8 cases] src/checking/patterns.mt:141
`if let none = present(Guard())` – pattern matching on optional temporaries/enum-pattern owner resolution
- alloc/i13_owner_rc_from_vec_allocator.mt
- async-and-traits_async-static-erased-error-does-not-borrow-awaited-future.mt
- async-and-traits_async-try-await.mt
- control-flow_review-conditional-temporary-drop-order.mt
- library_collections_i13-range-bound-contracts.mt
- ownership_owned-erased-box-downcast-roundtrip.mt
- std/collection_panic_safety_maps.mt
- std/i13_io_missing_error_conversions.mt

## [8 cases] src/generics/specialization.mt:2110
Closure demand/arguments for formatted panic and `argument(..)` closures; closure as generic callback during specialisation
- library_collections_i13-iter-source-clone.mt
- library_concurrency_i13-cell-guard-unwind.mt
- library_core_i17-assert-matches-root-exports.mt
- library_core_i17-debug-assert-matches-format.mt
- library_macros_i13-macro-equality-assertions.mt
- text_formatted-panic-message.mt
- types_core-cmp-selection-and-convert-identity.mt
- types_generic-callable-bounds-and-concrete-environments.mt

## [8 cases] src/checking/body_checking.mt:1354
Compound/assignment-operator on non-scalar place, e.g. `unsafe { value.assume_init_ref() }` / MaybeUninit-style machine storage
- library_const-eval_i13-const-text-literals.mt
- library_core_i13-unsafe-cell-traits.mt
- library_text_i13-char-constants-encode.mt
- library_traits_i13-primitive-slice-array-tuple.mt
- machine_machine-storage-references-and-interior-mutation.mt
- runtime_resource-nonnull-order-includes-metadata.mt
- types_optional-and-mutable-view-results-reborrow-matched-views.mt
- std/i13_net_value_traits.mt

## [8 cases] src/main.mt:1689
Identifier token lookup: `name()` on items with no identifier token (e.g. `as_ref(): read B from self` in alloc.borrow)
- library_core_i13-e-error-traits.mt
- library_numeric_i13-num-primitive-conversions-and-operators.mt
- library_numeric_i13-numeric-wrapping-value-format.mt
- library_system_i13-ffi-os-string-operations.mt
- machine_machine-large-volatile-pointer-accesses.mt
- runtime_os-string-lossy-subsequence-and-shrink.mt
- types_nullary-enum-region-result.mt
- std/i13_io_error_kinds.mt

## [7 cases] error[feature]: native item macro cannot separate overlapping template and captured names

- library_numeric_i13-integer-closure-power-boundaries.mt
- macros_macro-hygiene-quoted-and-generic-fn-parameters.mt
- macros_macro-nested-expansion.mt
- macros_review-cfg-disabled-macro-invocation.mt
- macros_review-macro-definition-site-locals.mt
- macros_review-macro-distinct-generic-identities.mt
- macros_review-macro-qualified-generic-receiver.mt

## [7 cases] src/declaration/declaration_signatures.mt:1933
`take` parameter of region-parameterised owned product (`take value: Guard<region r>`) not value-eligible
- ownership_default-failure-cleans-pending-arguments.mt
- ownership_destructor-move-and-return.mt
- ownership_destructor-writeback-through-owned-call.mt
- ownership_named-region-covariance-and-mutable-reborrow.mt
- ownership_owned-phi-and-loop-transfers.mt
- ownership_review-replace-preserves-region.mt
- syntax_syntax-composition-cleanup.mt

## [6 cases] src/checking/value_checks.mt:2417
Closure body not found in declaration table: `match take catch_panic(body) {...}` closures
- calls_callable-pointers-context-and-local-coercion.mt
- library_numeric_i13-integer-closure-zero-divisors.mt
- library_numeric_i13-integer-i128-u64-u8-invalid-radix-panics.mt
- library_numeric_i13-integer-i16-and-pointer-invalid-radix-panics.mt
- library_numeric_i13-integer-i8-u16-u32-invalid-radix-panics.mt
- library_numeric_i13-integer-numeric4-invalid-radix-panics.mt

## [5 cases] src/generics/applications.mt:893
Generic application with unsized arg (`type Tail<T: unsized> { header: i32; values: T }`) – text/slice/erased arguments
- arrays_slice-metadata-reborrowing-and-unsized-tails.mt
- library_traits_i13-interface-bound-regional-proofs.mt
- ownership_named-region-owner-array-unsizing.mt
- types_erased-tail-retains-runtime-alignment.mt
- types_unsized-slice-and-tail-owners-preserve-metadata.mt

## [5 cases] src/generics/generic_bodies.mt:2282
Generic view-method check needs product owner: `let slice: mut [i32] = mut values` view unsizing in generic body
- arrays_compact-array-symbolic-element-and-unpin.mt
- arrays_slice-length-uses-view-metadata.mt
- machine_machine-generic-unpin-bound-and-safe-pin-construction.mt
- ownership_region-array-slice-arguments.mt
- types_generic-borrowed-view-handles.mt

## [5 cases] src/types/nominal_types.mt:1240
`Outcome<T,E>` typed annotation from `capture f()` (typed outcome spec)
- library_core_i13-std-core-trait-facades.mt
- library_outcome_i13-outcome-copied-cloned.mt
- library_outcome_i13-outcome-operations.mt
- library_traits_i13-coretraits-option-outcome-followup.mt
- types_typed-outcome-spec.mt

## [5 cases] src/generics/generic_bodies.mt:1539
Generated constructor/macro-scope call inside generic body (`drive(add(7))` async arrow closure)
- async-and-traits_async-arrow-closure.mt
- async-and-traits_async-interface-method.mt
- async-and-traits_async-mut-parameter-writes-reach-the-caller.mt
- async-and-traits_async-opaque-sized-before-definition.mt
- async-and-traits_borrowed-parameter-captures-keep-views.mt

## [5 cases] src/declaration/declaration_syntax.mt:1049
Const expressions in types: `[u8; width()]` (call in array length)
- calls_review-positional-explicit-const-generic.mt
- const-eval_review-const-typed-array-count.mt
- macros_review-derive-const-generic-target.mt
- types_inherent-associated-constants.mt
- types_review-inferred-const-result.mt

## [5 cases] error[type]: overlapping implementations cannot be selected by order

- calls_callable-blanket-disjoint-from-generic-arrays.mt
- types_blanket-iterator-into-iterator-coexists-with-concrete-impl.mt
- types_coherence-matches-interface-arguments.mt
- types_coherent-implementation-type-and-const-equality-selection.mt
- types_sealed-fnptr-blanket-is-disjoint.mt

## [5 cases] src/checking/calls.mt:1571
`capture valid?.checked()` – optional-chaining method with typed failure propagation
- control-flow_optional-chaining-skips-arguments.mt
- machine_static-interface-call-without-qualification.mt
- numeric_scalar-array-initialization-unwind.mt
- ownership_raw-pointer-default-thin.mt
- types_optional-method-propagates-typed-failure.mt

## [5 cases] error[feature]: internal compiler error: invalid IR

- calls_capture-failure-cleans-local-owners.mt
- calls_parameter-ownership.mt
- machine_machine-asm-constant-immediate-and-raw.x86_64.mt
- machine_machine-asm-physical-lateout-overlaps-input.x86_64.mt
- ownership_borrow-temporaries.mt

## [5 cases] src/checking/calls.mt:1665
Associated-equality conditions on `Pin.new(mut value)` (Unpin bounds)
- machine_machine-unpin-arbitrary-condition-concrete-and-generic.mt
- machine_machine-unpin-associated-equality-condition.mt
- machine_machine-unpin-contextual-product-bound.mt
- machine_machine-unpin-opaque-condition-preserves-contract.mt
- machine_machine-unpin-region-condition-under-declared-context.mt

## [5 cases] src/checking/value_checks.mt:645
Optional injection: `fn answer(): i32? { 42 }` (implicit T -> T? coercion on return/nesting)
- control-flow_review-coalesce-diverging-fallback.mt
- syntax_fstring-forwarding.mt
- types_interface-associated-constant-of-aggregate-type.mt
- types_optional-coalesce-is-short-circuiting.mt
- types_optional-injection-preserves-nesting.mt

## [5 cases] src/main.mt:1703
`core.mem.transmute<ptr<read CStr>>(...)` – transmute to pointer-to-unsized/CStr
- arrays_array-repeat-contextual-copy.mt
- arrays_review-array-element-region.mt
- library_core_i13-core-cstr-checked-const.mt
- library_core_i13-core-cstr-until-nul-const.mt
- library_core_i13-ptr-const-copy-nonoverlapping.mt

## [4 cases] error[ownership]: array repetition requires Copy element type

- arrays_array-dynamic-index-nested-and-products.mt
- arrays_array-dynamic-nested-inner-bound.mt
- arrays_array-large-struct-repeat-and-nested.mt
- arrays_review-array-repeat-overlapping-source.mt

## [4 cases] src/interface_solving/interface_signatures.mt:273
Interface declaring `Self`-returning methods with `Sized` super-bound (`interface Clone: Sized`)
- machine_static-interface-array-owner-syntax.mt
- types_associated-projection-clone-bound-dispatch.mt
- types_qualified-interface-call-validates-actual-self.mt
- types_review-associated-error-region-normalization.mt

## [4 cases] src/resolution/name_lookup.mt:433
Qualified macro-path invocation `source_helpers.drive!(future)` (module-qualified macro call)
- async-and-traits_async-await-anywhere.mt
- async-and-traits_async-await-in-loops.mt
- async-and-traits_async-await-loop-retains-local.mt
- async-and-traits_async-drop-order-across-await.mt

## [4 cases] src/declaration/source_items.mt:559
`@link("m")` attribute (explicit library linkage)
- machine_machine-static-explicit-library-linkage.mt
- machine_machine-static-union-enum-and-nested-relocations.mt
- machine_machine-target-guarded-wide-vector-function-abi.x86_64.mt
- machine_machine-union-overlap-safe-write-and-delayed-initialization.mt

## [4 cases] error[macro]: no rule of macro 'X' matches the invocation

- library_macros_i13-macro-debug-matches-boundaries.mt
- library_macros_i13-macro-equivalents-panic-print.mt
- macros_review-macro-comment-newline.mt
- macros_review-macro-repetition-cardinality.mt

## [4 cases] src/checking/receiver_calls.mt:1803
`cell.try_borrow()` on RefCell-like (interior borrow API returning outcome)
- machine_machine-cell-fallible-success-and-partial-path-release.mt
- machine_machine-cell-forgetting-leaks-only-the-counter-state.mt
- machine_machine-cell-try-borrow-failure-does-not-release-another-guard.mt
- machine_machine-static-native-cell-constructors-and-guard-cleanup.mt

## [4 cases] error[name]: unresolved or inaccessible macro invocation

- library_core_i17-root-builtins.mt
- machine_native-address-layout-and-copy.mt
- macros_macro-match-hygiene-and-expression-grouping.mt
- modules_root-macros.mt

## [3 cases] error[feature]: borrow checker cannot translate this construct yet

- calls_closure-minimal-disjoint-captures-and-modes.mt
- control-flow_labeled-while-condition-transfers.mt
- control-flow_review-pattern-temporary-drop-order.mt

## [3 cases] src/checking/calls.mt:1340
Explicit interface projection with region-carrying generic: `String.(From<BorrowedOrOwned<region static, Text>>).from(...)`
- alloc/i13_ffi_cstrings.mt
- async-and-traits_i13-ffi-cstring-traits.mt
- library_text_i13-text-owned-conversions.mt

## [3 cases] src/checking/value_checks.mt:1787
Interface with associated type used in operator interfaces (`Add<Rhs=Self>` with `Self.Output` projection)
- library_numeric_i13-wrapping-signed-operator-forms.mt
- library_numeric_i13-wrapping-unsigned-operator-forms.mt
- types_field-inference-through-aggregate-aliases.mt

## [3 cases] src/checking/receiver_calls.mt:3155
Tuple-field method calls `segments.0.len()` on tuple of slices (deque as_slices)
- library_collections_i13-collections-deque-operations.mt
- library_collections_i13-deque-drain.mt
- std/i13_io_bufread.mt

## [3 cases] src/checking/receiver_calls.mt:765
Atomic RMW methods `fetch_and/…` with runtime `order` argument
- library_concurrency_i13-sync-atomic-fetch-update.mt
- library_concurrency_i13-sync-atomics.mt
- machine_machine-atomic-pointer-provenance-and-raw-access.mt

## [3 cases] src/checking/calls.mt:162
Cell `replace(read value)` – call on interior-mutable cell
- machine_machine-cell-exchange-returns-old-view-and-records-new.mt
- machine_machine-cell-owned-exchange-drops-once.mt
- machine_machine-explicit-destruction-keeps-the-original-address.mt

## [3 cases] src/checking/calls.mt:3288
Inclusive range index on mut slice `mut values[..=end]`
- collections_inclusive-before-max-list-mut-range-traps.mt
- collections_inclusive-user-range-max-bound-panics-with-wrapping-arithmetic.mt
- ownership_exclusive-max-list-range-traps.mt

## [3 cases] src/declaration/declaration_signatures.mt:1945
`VaList<region frame>` (C variadic list parameter)
- calls_closure-owned-called-and-uncalled-cleanup.mt
- library_core_i13-va-list-clone.mt
- machine_machine-cell-refmut-view-writeback.mt

## [3 cases] src/checking/statement_checks.mt:1293
Indexing/len on `viewed(items)` / `borrowed(items)` temporaries
- library_collections_i13-array-slice-view-traits.mt
- library_core_i13-prim-array-operations.mt
- library_text_i13-string-operations.mt

## [3 cases] error[type]: expression does not match the generic signature

- calls_explicit-generic-view-read-parameter.mt
- types_generic-region-declaring-callable-bound.mt
- types_higher-ranked-function-pointers-closures-and-bounds.mt

## [3 cases] src/generics/specialization.mt:4080

- library_collections_i13-iter-consumers.mt
- library_collections_i13-iterator-adapters-and-bidirectional.mt
- library_core_i13-coremisc-collect-adapters.mt

## [3 cases] src/generics/specialization.mt:2648

- std/async-scope-abandon.mt
- std/async-scope-pinned-children.mt
- std/async-scope-wake-close-race.mt

## [3 cases] src/checking/value_checks.mt:1560

- calls_indirect-mut-calls-select-native-index-mut.mt
- types_index-implementation-with-explicit-regions.mt
- types_index-literal-takes-sole-integer-index-type.mt

## [3 cases] src/checking/value_checks.mt:2161
Function item used as first-class value (`let consuming = consume`) with clone/to_owned
- calls_function-pointer-clone-and-to-owned.mt
- library_core_i13-random-state.mt
- types_generic-implementation-matches-function-pointer-shape.mt

## [3 cases] src/checking/value_checks.mt:1239
`static X: read i32 from static = read values.ANSWER` (static borrowing another static)
- machine_machine-static-aggregate-address-relocations-and-shadowing.mt
- machine_machine-static-initializers-imports-lifetimes-and-interior-mutation.mt
- machine_static-view-origin-through-calls.mt

## [3 cases] error[type]: expected Unit, found iN

- control-flow_unreachable-operands.mt
- ownership_borrowed-diverging-argument.mt
- ownership_loan-control-flow.mt

## [2 cases] error[name]: unresolved or inaccessible type 'X'

- types_associated-families-and-typed-constants.mt
- types_associated-family-applies-dependent-default.mt

## [2 cases] error[type]: method is not declared by this type parameter's bounds

- types_generic-bound-visible-blanket-method.mt
- types_superinterface-associated-projection.mt

## [2 cases] src/checking/body_checking.mt:978

- control-flow_for-initializer-transfers-cleanup-and-evaluation.mt
- control-flow_for-protocol-initializer-transfers-cleanup.mt

## [2 cases] src/types/nominal_types.mt:828
Alias with region parameter `alias TextView<region r> = read Text from r`
- library_core_i13-core-array-conversions.mt
- library_text_i13-text-slice-reference-traits.mt

## [2 cases] src/generics/applications.mt:745

- library_traits_i13-blanket-cursor-pin-core.mt
- library_traits_i13-blanket-iterators.mt

## [2 cases] src/types/nominal_types.mt:769
`@layout(C,u8)` attribute form
- machine_machine-combined-c-integer-enum-layout.mt
- modules_dotted-paths-in-constant-positions.mt

## [2 cases] src/generics/generic_bodies.mt:1541

- machine_machine-concurrency-properties-region-projection.mt
- macros_review-macro-type-scope-and-private-helper.mt

## [2 cases] src/checking/value_checks.mt:340

- const-eval_review-const-nested-index-mutation.mt
- machine_machine-atomic-bool-not-pointer-masks.mt

## [2 cases] src/generics/specialization.mt:2736

- alloc/i13_owner_box_array_iterator_allocator.mt
- machine_native-shared-unsized-weak-dealloc-layout.mt

## [2 cases] src/generics/generic_bodies.mt:345

- calls_closure-argument-takes-generic-result-from-explicit-type-argument.mt
- types_projection-callable-and-closure-inference.mt

## [2 cases] src/checking/calls.mt:2526

- async-and-traits_generic-mut-receiver-dispatches-through-any.mt
- library_core_i13-prim-mem-operations.mt

## [2 cases] src/generics/specialization.mt:2059

- library_text_i13-char-encode-utf16-buffer-too-small.mt
- library_text_i13-char-encode-utf8-buffer-too-small.mt

## [2 cases] src/checking/places.mt:565

- ownership_borrowed-view-handle-parameter.mt
- ownership_view-alias-preserves-reborrow-and-return.mt

## [2 cases] src/main.mt:1000

- library_core_i17-ascii-escape-default.mt
- library_text_i13-text-owned-const.mt

## [2 cases] src/main.mt:3149

- const-eval_const-generic-static-owner-bindings.mt
- types_generic-numeric-associated-constants.mt

## [2 cases] src/declaration/declaration_syntax.mt:449
`union` with uninhabited (`Never`) member
- machine_machine-union-manual-destruction-has-no-implicit-field-drop.mt
- ownership_review-uninitialized-and-union-inhabitance.mt

## [2 cases] src/interface_solving/interface_defaults.mt:602

- types_generic-parameter-inferred-from-associated-binding-bound.mt
- types_interface-method-infers-subject-from-slice-argument.mt

## [2 cases] src/checking/statement_checks.mt:824

- arrays_array-tuple-range-composition.mt
- const-eval_constant-array-lengths-are-profile-independent.mt

## [2 cases] src/checking/body_checking.mt:538

- library_collections_i13-collections-set-operations.mt
- library_collections_i13-collections-sorted-set-operations.mt

## [2 cases] src/types/type_registry.mt:1145

- machine_static-variant-names-and-associated-constants.mt
- types_enum-payloads-and-exhaustiveness.mt

## [2 cases] src/types/layouts.mt:28

- ownership_custom-init-shapes.mt
- types_generic-products-enums-aliases-and-owner-methods.mt

## [2 cases] src/declaration/declaration_syntax.mt:309

- machine_machine-enum-c-layout-drops-only-the-active-overlapping-payload.mt
- types_transparent-zero-sized-layout.mt

## [2 cases] error[name]: unresolved or inaccessible type namespace

- machine_machine-target-native-vector-shape-copy-and-lanes.x86_64.mt
- machine_machine-target-vector-load-store-and-instruction-overflow.x86_64.mt

## [2 cases] src/generics/generic_bodies.mt:386

- collections_iterator-exhausted-result-retirement.mt
- machine_machine-unpin-associated-property-survives-validated-substitution.mt

## [2 cases] error[name]: unresolved or inaccessible module

- macros_review-macro-constructor-field-authority.mt
- modules_restricted-visibility-enclosing-module.mt

## [2 cases] error[limit]: array size exceeds target address space

- machine_review-static-wide-array-repeat.mt
- numeric_unsigned-wide-array-to-slice-counts.mt

## [2 cases] src/generics/generic_bodies.mt:3046

- numeric_scalar-deref-mut-inherits-readonly.mt
- types_generic-mutable-view-slot.mt

## [2 cases] src/generics/generic_bodies.mt:1693

- async-and-traits_review-async-inferred-output.mt
- calls_hint-selection-preserves-owned-cleanup.mt

## [2 cases] error[name]: unresolved, inaccessible, ambiguous or cyclic import 'X'

- modules_package-name-roots-nested-import.mt
- modules_review-imported-extension-members.mt

## [2 cases] src/interface_solving/interfaces.mt:1735

- types_generic-associated-type-and-const-binding-syntax.mt
- types_review-projection-owner-region-bound.mt

## [2 cases] error[type]: range indexing protocol requires bounds usize and core.ops.RangeEnd

- collections_range-indexing-borrowed-bounds.mt
- collections_range-indexing-mutable-start.mt

## [2 cases] src/generics/obligations.mt:111

- machine_machine-unpin-higher-ranked-interface-condition.mt
- types_higher-ranked-interface-bound-retains-quantifier.mt

## [2 cases] src/interface_solving/interface_defaults.mt:327

- control-flow_throwing-view-call-keeps-nested-read-static-error-independent.mt
- control-flow_throwing-view-call-keeps-static-erased-error-independent.mt

## [2 cases] error[type]: cannot assign immutable binding 'X' more than once

- arrays_array-million-elements-copy-pass-return-loop.mt
- control-flow_while-let-and-array-mutable-iteration.mt

## [2 cases] src/declaration/declaration_syntax.mt:1038

- syntax_syntax-composition-values.mt
- types_product-rest-and-parameter-patterns.mt

## [2 cases] src/generics/generic_bodies.mt:3295

- calls_closure-inherits-generic-interface-associated-equalities.mt
- machine_machine-asm-required-full-width-and-generic-constants.x86_64.mt

## [2 cases] src/checking/receiver_calls.mt:629

- library_ownership_i13-cow-closure-hosted-owners.mt
- std/fs_nonunicode.mt

## [1 cases] error[feature]: unsupported expression in native required constant

- syntax_syntax-composition-conditions.mt

## [1 cases] error[type]: generic type argument must be sized

- library_core_i13-manuallydrop-projections.mt

## [1 cases] error[name]: unresolved value 'X'

- macros_review-macro-module-header-newline.mt

## [1 cases] src/generics/generic_bodies.mt:2577

- library_numeric_i13-num-nonzero-operations.mt

## [1 cases] error[ownership]: cannot write through a read parameter

- ownership_destructor-partial-initialization.mt

## [1 cases] src/declaration/declaration_signatures.mt:1188

- runtime_unwind-properties-are-structural.mt

## [1 cases] error[attribute]: object layout cannot be established for this representation

- machine_machine-transparent-enum-preserves-payload-and-drop.mt

## [1 cases] src/interface_solving/interface_conformance.mt:403

- ownership_region-family-associated-product-iteration.mt

## [1 cases] error[type]: range indexing requires an array, slice or a type implementing core.ops.IndexRange

- collections_range-indexing-throwing-protocol.mt

## [1 cases] src/generics/specialization.mt:2308

- types_review-generic-array-capture-try-edges.mt

## [1 cases] src/checking/calls.mt:2799

- ownership_named-region-dereference-view-coercions.mt

## [1 cases] error[name]: unresolved module

- types_nominal-associated-constants.mt

## [1 cases] src/checking/calls.mt:75

- machine_machine-cell-returned-generic-guard-keeps-cell-authority.mt

## [1 cases] src/checking/receiver_calls.mt:3942

- numeric_numeric-int-stable-methods.mt

## [1 cases] src/declaration/declaration_syntax.mt:234

- machine_machine-numeric-wide-associated-constants-and-enum-expressions.mt

## [1 cases] src/declaration/declaration_syntax.mt:663

- types_bare-interface-read-mut-unsized.mt

## [1 cases] src/resolution/intrinsics.mt:428

- runtime_resource-owner-allocator-unwind.mt

## [1 cases] src/generics/generic_bodies.mt:2062

- library_core_i13-unit-tuple-extend-collect.mt

## [1 cases] src/checking/calls.mt:1860

- types_review-recursive-generic-permutation.mt

## [1 cases] src/declaration/declaration_syntax.mt:580

- ownership_failed-constructor-drops-fields-not-self.mt

## [1 cases] src/types/nominal_types.mt:1151

- library_core_i13-core-optional-outcome-collection.mt

## [1 cases] src/checking/statement_checks.mt:1311

- ownership_owners-external-mut-receiver-accepts-local-index-argument.mt

## [1 cases] src/generics/specialization.mt:2942

- text_debug-formatted-panic-message.mt

## [1 cases] error[feature]: native lowering does not support this construct yet

- ownership_partial-moves-and-reinit.mt

## [1 cases] src/generics/generic_bodies.mt:1352

- ownership_mutable-view-interface-associated-result.mt

## [1 cases] error[type]: operator is not available for this scalar type

- numeric_bool-bits.mt

## [1 cases] src/main.mt:1915

- library_collections_i13-iterator-stateful-callbacks.mt

## [1 cases] src/generics/specialization.mt:4086

- collections_review-sequence-iterator-boundaries.mt

## [1 cases] error[ownership]: mut view requires a mutable place

- ownership_borrowed-erased-mutation-and-superinterface-upcast.mt

## [1 cases] error[effects]: throwing call requires try or capture

- calls_capture-composes-across-expressions.mt

## [1 cases] src/declaration/declarations.mt:475

- machine_machine-static-function-pointer-slice-default-and-closure.mt

## [1 cases] src/checking/calls.mt:2516

- alloc/collection_debug.mt

## [1 cases] error[type]: if branches must have the same result type

- control-flow_grouped-conditions.mt

## [1 cases] src/resolution/intrinsics.mt:349

- collections_review-deque-capacity-wrap-and-clone-cleanup.mt

## [1 cases] src/generics/generic_bodies.mt:2713

- macros_expanded-and-nested-compact-consuming-array-loops.mt

## [1 cases] error[type]: unexpected assembly argument

- machine_machine-asm-static-symbol-global-and-naked-entry.x86_64.mt

## [1 cases] src/checking/body_checking.mt:248

- const-eval_const-value-snapshots.mt

## [1 cases] src/interface_solving/interface_defaults.mt:324

- async-and-traits_async-interface-default-explicit-output.mt

## [1 cases] error[feature]: unsupported matcher or template in native macro expansion

- library_collections_i13-vec-construction-macro.mt

## [1 cases] src/generics/specialization.mt:1198

- library_core_i13-key-range-clone.mt

## [1 cases] error[ownership]: access or storage conflicts with a live exclusive loan

- library_core_i13-full-slice-disjoint-elements.mt

## [1 cases] error[type]: expected Inner, found Wrapper

- ownership_user-dereference-projections-evaluate-once.mt

## [1 cases] src/interface_solving/interface_signatures.mt:393

- library_collections_i13-iter-sources-and-bounds.mt

## [1 cases] error[name]: associated type is not declared by this interface

- types_generic-associated-enum-owner-projection.mt

## [1 cases] src/generics/generic_bodies.mt:2328

- library_ownership_i13-pin-view-traits.mt

## [1 cases] src/declaration/declaration_syntax.mt:398

- machine_machine-enum-integer-tags-and-overlapping-variant-layout.mt

## [1 cases] src/checking/body_checking.mt:1384

- types_recursive-operator-inference.mt

## [1 cases] src/checking/calls.mt:1514

- library_collections_i13-slice-assume-init-runtime.mt

## [1 cases] src/types/nominal_types.mt:907

- types_interface-disambiguation-and-shorthand.mt

## [1 cases] src/declaration/declarations.mt:631

- ownership_read-default-of-unsized-view.mt

## [1 cases] src/generics/generic_bodies.mt:1398

- types_generic-call-preserves-stored-view-argument.mt

## [1 cases] error[type]: value does not match the expected byte array or view type

- syntax_byte-text-literals-are-static-byte-arrays.mt

## [1 cases] error[feature]: constant assignment requires a local variable

- const-eval_review-const-assignment-order.mt

## [1 cases] error[type]: pattern literal is outside the iN range

- machine_machine-numeric-wide-patterns-and-exhaustive-endpoints.mt

## [1 cases] src/generics/generic_bodies.mt:430

- types_erased-owner-bound-follows-expected-type.mt

## [1 cases] error[type]: implementation method strengthens its interface bounds

- types_review-impl-matching-callable-bound.mt

## [1 cases] src/generics/specialization.mt:713

- std/erased_future.mt

## [1 cases] error[name]: private or restricted field 'X' is inaccessible

- macros_review-macro-private-member-definition-access.mt

## [1 cases] src/declaration/declarations.mt:190

- modules_internal-visibility-package.mt

## [1 cases] error[type]: method signature does not match the interface

- machine_unsafe-interface-provider-retains-safe-method-calls.mt

## [1 cases] error[constant]: constant initializer requires a validated constant expression

- const-eval_const-items-in-expressions-lengths-and-patterns.mt

## [1 cases] error[unsafe]: operation requires an unsafe block or unsafe function

- control-flow_loop-result-view-parent-restoration.mt

## [1 cases] src/interface_solving/interfaces.mt:564

- types_interface-default-self-and-owner-generic-scope.mt

## [1 cases] src/checking/value_checks.mt:2204

- async-and-traits_async-throwing-without-await.mt

## [1 cases] src/interface_solving/interface_defaults.mt:345

- control-flow_expression-bodied-functions.mt

## [1 cases] error[region]: returned mutable place must come from the receiver

- calls_indirect-opaque-view-bearing-writeback.mt

## [1 cases] src/generics/specialization.mt:1508

- std/async_net_echo.mt

## [1 cases] error[type]: argument does not match the parameter type

- control-flow_review-throwing-view-unsize.mt

## [1 cases] src/checking/statement_checks.mt:1074

- library_core_i17-any-method-downcast.mt

## [1 cases] src/interface_solving/interfaces.mt:1818

- types_generic-lending-associated-region-call.mt

## [1 cases] src/checking/calls.mt:1290

- std/i13_owner_arc_path_os.mt

## [1 cases] src/declaration/declaration_syntax.mt:1316

- const-eval_review-const-nested-expansion.mt

## [1 cases] error[type]: expected iN, found bool

- control-flow_review-assignment-diverging-replacement.mt

## [1 cases] src/generics/specialization.mt:3101

- library_system_i13-path-native-view-construction.mt

## [1 cases] src/declaration/declaration_signatures.mt:1436

- library_numeric_i13-num-primitive-operations.mt

## [1 cases] src/interface_solving/interfaces.mt:116

- async-and-traits_async-heap-interface-methods-dispatch-through-any.mt

## [1 cases] error[type]: function argument count does not match its parameters

- ownership_mutable-erased-region-writeback.mt

## [1 cases] src/types/layouts.mt:134

- types_generic-associated-qualified-interface-region.mt

## [1 cases] src/declaration/constants.mt:2785

- types_nominal-associated-constant-required-projections.mt

## [1 cases] src/generics/generic_bodies.mt:3671

- library_text_i17-char-escape-fused.mt

## [1 cases] src/resolution/intrinsics.mt:1483

- machine_machine-target-preserves-distinct-vector-shapes-through-generics.x86_64.mt

## [1 cases] src/interface_solving/interfaces.mt:440

- types_opaque-self-results-and-generic-bound-dispatch.mt

## [1 cases] error[type]: associated family arguments do not satisfy their declared constraints

- types_associated-family-accepts-alpha-equivalent-callable-bound.mt

## [1 cases] src/resolution/expansion.mt:47

- macros_review-macro-hygiene-erased-carried-sources.mt

## [1 cases] src/checking/receiver_calls.mt:726

- library_traits_i13-primitive-slice-operations-more.mt

## [1 cases] src/checking/body_checking.mt:381

- alloc/i13_list_array_boxed_slice.mt

## [1 cases] src/declaration/declaration_signatures.mt:2215

- types_review-never-default-failure.mt

## [1 cases] src/types/type_resolution.mt:172

- library_traits_i13-primitive-array-operations.mt

## [1 cases] error[signature]: explicit receiver must be first and bind self

- arrays_slice-interface-implementations.mt

## [1 cases] src/types/layouts.mt:282

- types_uninhabited-payloads-and-inferred-failure.mt

## [1 cases] error[ownership]: returned view escapes local storage or its declared input sources

- calls_closure-over-exclusive-views-releases-after-last-call.mt

## [1 cases] src/checking/body_checking.mt:265

- std/i13_process_stdio_conversions.mt

## [1 cases] src/types/nominal_types.mt:1423

- library_collections_i13-collection-const-views.mt

## [1 cases] src/generics/generic_bodies.mt:565

- machine_machine-numeric-full-width-constant-type-identity.mt

## [1 cases] src/checking/value_checks.mt:545

- syntax_new-syntax-generics-extend-types.mt

## [1 cases] src/generics/specialization.mt:1438

- std/vec_range_panic.mt

## [1 cases] error[type]: expected iN, found *const iN

- types_nested-view-returned-origins.mt

## [1 cases] src/checking/patterns.mt:123

- types_generic-inference-joined-across-branches.mt

## [1 cases] error[type]: range bounds must be integers

- const-eval_review-const-lazy-inclusive-ranges.mt
