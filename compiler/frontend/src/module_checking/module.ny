import alloc.hash_map.{ Map, Set }
import alloc.string.String
import alloc.vec.{ List, with_capacity }
import alloc.vec_deque
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ DataType, InlineHint, ProductId, Scalar }
import nylon_types.store.records.TypeId
import super.types.type_registry.{ TypeRegistry, annotate_modules, check_interface_arguments, declare_nominals, define_nominals, link_all }
import super.declaration.constants
import super.declaration.declaration_signatures.{ resolve_signatures }
import super.interface_solving.interfaces
import super.types.type_resolution.{ collect_callable_types, collect_erased_types, record_callable_annotations, fill_erased_shapes }
import super.types.layouts.layout_products
import super.resolution.imports.collect_scopes
import super.types.nominal_types.{ annotation_nominal }
import super.generics.applications.{ collect_product_applications }
import super.generics.generic_bodies.body_checks.{ check_generic_product_and_extension_methods }
import super.resolution.name_lookup.{ declared_module }
import super.resolution.intrinsics.{ atomic_pointer_initializer, empty_cell_initializer }
import super.generics.obligations.{ check_generic_alias_bounds, check_generic_extension_region_constraints }
import super.checking.places.{ cell_payload }
import super.checking.body_checking.{ expression }
import super.declaration.declarations.{ check_foreign_symbols, resolve_defaults }
import super.{ AliasId, AsyncKind, Binding, BodyFacts, CheckError, CheckPhase, CheckReason, CheckedConstantArray, CheckedModule, ConstantType, Context, DefinitionWork, Function, FunctionBodyState, FunctionId, FunctionQueryEntry, GenericArgument, InstanceQueryEntry, NominalType, Product, QueryCache, QuerySnapshot, QueryStats, ReportedError, SourceModule, source_file }
import super.error_reporting.{ is_constant_fallback, is_several_errors, move_reported, record_error, several_errors }
import super.opaque_results.{ check_opaque_results }
import super.query_hashing.{ clone_fn_entry, clone_inst_entry, clone_spec_key }
import super.result_inference.{ infer_async_results, infer_results, phase_time }
import super.syntax_access.{ child, name, node, root_node, unsupported_reason }
import nylon_types.{ Pointee, PointerAccess, SliceBacking, TypeIdentity }
import super.interface_solving.interface_conformance.typed_witnesses.{ materialize_regional_witness }
import super.types.nominal_types.{ signature_type }
import super.generics.generic_bodies.body_checks.{ check_generic_body }
import super.generics.obligations.{ dependent_product_instance }
import super.generics.specialization.interning.{ intern_specialization }
import super.checking.body_checking.{ check_body_reporting, check_body_with_detail }
import super.generics.materialization.closure_envs.{ materialize_binary_product, materialize_escaping_closure, materialize_ref_cell }
import super.generics.materialization.application_flush.{ materialize_generic_apply_product }
import super.generics.materialization.structural_members.{ materialize_generic_enum_member, materialize_generic_optional_member, materialize_generic_outcome_member, materialize_generic_scalar_member, materialize_generic_slice_member }
import super.generics.materialization.generic_members.{ materialize_generic_member }
import super.generics.materialization.defaults.{ materialize_multi_generic, materialize_multi_generic_enum, materialize_tuple, materialize_tuple_expr, materialize_unary_default, materialize_unary_enum_default, prematerialize_specialized_body_types }
import super.{ CheckedDefinition, ProductDemand, Specialization, SpecializedEffect, ValueType }
import super.error_reporting.{ specialization_limit_detail }
import super.query_hashing.{ append_reverse_dep, append_spec_rev_dep, compute_decl_fingerprint, compute_library_digests, has_global_asm_items, is_const_fn_decl, qhash_bytes }
import super.result_inference.{ set_body_state }
import super.type_formatting.{ demand_materialized }


pub fn check_modules(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, read libraries: Map<List<u8>, usize> = Map<List<u8>, usize>()): List<CheckedModule> throws CheckError {
    var detail = alloc.string.from_text("")
    try check_modules_with_detail(sources, mounts, executable, mut detail, libraries)
}

pub fn check_modules_with_detail(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: String, read libraries: Map<List<u8>, usize> = Map<List<u8>, usize>()): List<CheckedModule> throws CheckError {
    let empty_queries = QueryCache.new()
    var reported = List<ReportedError>()
    let (modules, _, _, _, _) = try check_modules_impl(sources, mounts, executable, mut detail, libraries, false, 0u64, empty_queries,
        false, mut reported)
    take modules
}

// Checks as check_modules_with_detail does, going on past an error in one function body or constant
// to report the others. When only one error stopped checking it is thrown as before, its detail in
// `detail`. When errors were recorded, several_errors() is thrown and every error, each with its own
// detail, is left in `extra` in the order found.
pub fn check_modules_reporting(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: String, mut extra: List<ReportedError>,
    read libraries: Map<List<u8>, usize> = Map<List<u8>, usize>()): List<CheckedModule> throws CheckError {
    let empty_queries = QueryCache.new()
    var reported = List<ReportedError>()
    let (modules, _, _, _, _) = match take capture check_modules_impl(sources, mounts, executable, mut detail, libraries, false, 0u64,
        empty_queries, true, mut reported) {
        success(result) => take result,
        failure(error) => {
            if reported.is_empty() { throw error }
            // A failure after recorded errors is reported after them unless it repeats one.
            if !is_several_errors(error) { record_error(mut reported, error, mut detail) }
            let span = reported[0usize].error.span
            move_reported(mut reported, mut extra)
            throw several_errors(span)
        }
    }
    take modules
}

pub fn check_modules_with_queries(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: String, read libraries: Map<List<u8>, usize>,
    config_fingerprint: u64, read queries: QueryCache): (List<CheckedModule>, QuerySnapshot, QueryStats, Set<(usize, usize)>, Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>) throws CheckError {
    var reported = List<ReportedError>()
    let (modules, snapshot_opt, stats, reused_fns, spec_keys_by_fn) = try check_modules_impl(sources, mounts, executable, mut detail, libraries,
        true, config_fingerprint, queries, false, mut reported)
    (take modules, snapshot_opt.or_panic(), stats, take reused_fns, take spec_keys_by_fn)
}

// With `recover` false every error is thrown at once, as it is found, and nothing is recorded. With
// `recover` true an error in one function body or constant is recorded in `reported` with its detail
// and the other items are still checked; checking stops before constant evaluation (and again after
// it) when errors were recorded, throwing several_errors().
internal fn check_modules_impl(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: String, read libraries: Map<List<u8>, usize>,
    record_queries: bool, config_fingerprint: u64, read queries: QueryCache,
    recover: bool, mut reported: List<ReportedError>): (List<CheckedModule>, QuerySnapshot?, QueryStats, Set<(usize, usize)>, Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>) throws CheckError {
    if sources.is_empty() { throw unsupported_reason(Span(0, 0, 0), CheckReason.UnsupportedModuleInput) }
    var clock = std.time.now()
    var registry = TypeRegistry.for_target(sources.len(), sources[0usize].target_facts())
    let (scopes, raw_constant_items) = try collect_scopes(mut registry.store, sources, mounts, libraries, false)
    phase_time("scopes", mut clock)
    var declarations = take scopes
    var constant_items = take raw_constant_items
    // Erased shapes first: owner applications over `any I` (`heap any I`) carry their shape.
    collect_erased_types(sources, mut declarations, mounts, libraries)
    declare_nominals(sources, declarations, mut registry)
    for shape in 0usize..declarations[0usize].erased_shapes.len() {
        let _ = registry.store.register_native_erased(shape)
    }
    registry.store.intern_native_views()
    var applications = try collect_product_applications(sources, mut declarations, mounts, libraries, constant_items, mut registry)
    link_all(sources, declarations, libraries, mut registry)
    try define_nominals(sources, declarations, mounts, libraries, mut registry)
    try annotate_modules(sources, declarations, mounts, libraries, mut registry)
    // Interface arguments of each implementation against the interface's declared parameters; each
    // implementation's error is its own, so the others are still checked.
    for owner in 0usize..declarations.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let package_mounts = read mounts[sources[owner].package_index]
        for implementation_index in 0usize..declarations[owner].nominal_implementations.len() {
            let extension = declarations[owner].nominal_implementations[implementation_index]
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            if offset + 1u32 >= item.children.end - item.children.begin { continue }
            let contract = node(parsed, child(parsed, item, offset + 1u32))
            match capture check_interface_arguments(sources, declarations, package_mounts, libraries, mut registry,
                owner, contract, item.span) {
                success(_) => {},
                failure(error) => {
                    if !recover { throw error }
                    record_error(mut reported, error, mut detail)
                }
            }
        }
    }
    // Interface bounds of the generic types a generic alias applies, for every argument it admits.
    for owner in 0usize..declarations.len() {
        for alias_index in 0usize..declarations[owner].aliases.len() {
            match capture check_generic_alias_bounds(sources, declarations, mounts, libraries, AliasId(owner, alias_index)) {
                success(_) => {},
                failure(error) => {
                    if !recover { throw error }
                    record_error(mut reported, error, mut detail)
                }
            }
        }
    }
    for shape in 0usize..declarations[0usize].erased_shapes.len() {
        let _ = registry.store.register_native_erased(shape)
    }
    registry.store.intern_native_views()
    collect_callable_types(mut registry.store, sources, mut declarations, mounts, libraries)
    for owner in 0usize..declarations.len() {
        declarations[owner].typed_annotations = core.mem.replace(mut registry.annotations[owner], Map<u32, TypeId>())
    }
    record_callable_annotations(mut registry.store, sources, mut declarations)
    var product_states = try layout_products(sources, mut declarations, mounts, libraries, mut registry.store)
    phase_time("types and layouts", mut clock)
    try resolve_signatures(mut registry.store, sources, mut declarations, mut constant_items, mut product_states, mounts, libraries)
    registry.store.intern_native_views()
    phase_time("signatures", mut clock)
    match capture resolve_defaults(mut registry.store, sources, mut declarations, product_states) {
        success(_) => {},
        failure(error) => { throw error }
    }
    match capture check_foreign_symbols(sources, declarations) {
        success(_) => {},
        failure(error) => { throw error }
    }
    var library_packages = Set<usize>()
    var lib_roots = libraries.values()
    while let present(root) = lib_roots.next() {
        let pkg = sources[*root].package_index
        if pkg != sources[0usize].package_index { let _ = library_packages.insert(pkg) }
    }
    let uninferred = try infer_results(sources, mut declarations, mut product_states, constant_items, mounts, libraries, mut applications, library_packages, mut registry)
    try infer_async_results(sources, mut declarations, mut product_states, constant_items, mounts, libraries, mut applications, library_packages, mut registry)
    fill_erased_shapes(sources, mut declarations)
    // Filling adds the parent shapes an upcast passes through; each needs its native type too.
    for shape in 0usize..declarations[0usize].erased_shapes.len() {
        let _ = registry.store.register_native_erased(shape)
    }
    try check_opaque_results(registry.store, sources, declarations, mounts, libraries)
    var pending = vec_deque.new<DefinitionWork>()
    for owner in 0usize..sources.len() {
        if library_packages.contains(sources[owner].package_index) { continue }
        let count = declarations[owner].function_headers.len()
        for index in 0usize..count {
            loop {
                let demand = {
                    let scope = read declarations[owner]
                    let header = read scope.function_headers[index]
                    if let present(signature) = header.generics.as_view() {
                        let arguments = List<GenericArgument>()
                        let context = Context(source_file(sources, owner), read sources, FunctionId(owner, index), read declarations,
                            read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                            arguments.as_slice(), read applications.tuples, read registry)
                        try check_generic_body(context, header, signature, scope.parameters[index])
                    } else { none }
                }
                match take demand {
                    none => { break },
                    present(ProductDemand.UnaryDefault(origin, argument, span)) => {
                        try materialize_unary_default(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, origin, present(argument), span, owner)
                        link_all(sources, declarations, libraries, mut registry)
                        if dependent_product_instance(declarations, origin, argument).is_none() { throw unsupported_reason(span, CheckReason.GenericApplicationDemand) }
                    },
                    present(ProductDemand.MultiGeneric(scope, origin, args, span)) => {
                        try materialize_multi_generic(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, scope, origin, take args, span)
                        link_all(sources, declarations, libraries, mut registry)
                        if !declarations[scope].product_applications.contains_key(span.begin) { throw unsupported_reason(span, CheckReason.GenericApplicationDemand) }
                    },
                    present(ProductDemand.MultiGenericEnum(scope, origin, args, span)) => {
                        try materialize_multi_generic_enum(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, scope, origin, take args, span)
                        link_all(sources, declarations, libraries, mut registry)
                    },
                    present(ProductDemand.UnaryEnumDefault(origin, argument, span)) => {
                        try materialize_unary_enum_default(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, origin, argument, span)
                        link_all(sources, declarations, libraries, mut registry)
                    },
                    present(ProductDemand.GenericMethod(product, name, span)) => {
                        try materialize_generic_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, product, name, false, span)
                        link_all(sources, declarations, libraries, mut registry)
                        let key = (0u8, product.index, name.as_slice().to_vec())
                        if !declarations[product.module_index].inherent_methods.contains_key(key) { throw unsupported_reason(span, CheckReason.GenericMethodDemand) }
                    },
                    present(ProductDemand.GenericEnumMethod(target, name, span)) => {
                        try materialize_generic_enum_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, target, name, span)
                        link_all(sources, declarations, libraries, mut registry)
                        let key = (1u8, target.index, name.as_slice().to_vec())
                        if !declarations[target.module_index].inherent_methods.contains_key(key) { throw unsupported_reason(span, CheckReason.GenericMethodDemand) }
                    },
                    present(ProductDemand.GenericSliceMethod(element, name, span)) => {
                        try materialize_generic_slice_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, element, name, span)
                        link_all(sources, declarations, libraries, mut registry)
                        let key = (4u8, element.index as usize, name.as_slice().to_vec())
                        if !declarations[0usize].inherent_methods.contains_key(key) { throw unsupported_reason(span, CheckReason.GenericMethodDemand) }
                    },
                    present(ProductDemand.GenericOptionalMethod(payload, name, span)) => {
                        try materialize_generic_optional_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, payload, name, span)
                        link_all(sources, declarations, libraries, mut registry)
                        let key = (5u8, payload.index as usize, name.as_slice().to_vec())
                        if !declarations[0usize].inherent_methods.contains_key(key) { throw unsupported_reason(span, CheckReason.GenericMethodDemand) }
                    },
                    present(ProductDemand.GenericOutcomeMethod(outcome, name, span)) => {
                        try materialize_generic_outcome_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, outcome, name, span)
                        link_all(sources, declarations, libraries, mut registry)
                        let key = (6u8, outcome.index as usize, name.as_slice().to_vec())
                        if !declarations[0usize].inherent_methods.contains_key(key) { throw unsupported_reason(span, CheckReason.GenericMethodDemand) }
                    },
                    present(ProductDemand.GenericScalarMethod(scalar, name, span)) => {
                        try materialize_generic_scalar_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, scalar, name, span)
                        link_all(sources, declarations, libraries, mut registry)
                        let key = (2u8, scalar as usize, name.as_slice().to_vec())
                        if !declarations[0usize].inherent_methods.contains_key(key) { throw unsupported_reason(span, CheckReason.GenericMethodDemand) }
                    },
                    present(ProductDemand.GenericApplyProduct(scope, callee_id, span)) => {
                        let empty_env = Map<List<u8>, TypeIdentity>()
                        try materialize_generic_apply_product(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, scope, callee_id, span, empty_env)
                        link_all(sources, declarations, libraries, mut registry)
                        if !declarations[scope].product_applications.contains_key(span.begin) &&
                            !declarations[scope].enum_applications.contains_key(span.begin) { throw unsupported_reason(span, CheckReason.GenericApplicationDemand) }
                    },
                    present(ProductDemand.ArrayType(array, _)) => {
                        let _ = registry.store.array_data(array)
                        link_all(sources, declarations, libraries, mut registry)
                    },
                    present(ProductDemand.StoredArray(element, count, _)) => {
                        let length = registry.store.constant(TypeId.usize(), count as i64)
                        let _ = registry.store.array_type(element, length)
                        link_all(sources, declarations, libraries, mut registry)
                    },
                    present(ProductDemand.OutcomeType(outcome, _)) => {
                        let _ = registry.store.outcome_data(outcome)
                        link_all(sources, declarations, libraries, mut registry)
                    },
                    present(_) => { panic("invalid generic body product demand") }
                }
            }
        }
    }
    try check_generic_extension_region_constraints(sources, declarations, mounts, libraries, library_packages)
    try check_generic_product_and_extension_methods(sources, declarations, mounts, libraries)
    if executable, let present(main) = declarations[0].names.get(b"main".to_vec()),
        let present(index) = declarations[0].definition_ids[*main],
        uninferred.contains((0usize, index)) {
        // A body that could not be inferred is checked against i32, so its own error is the one
        // reported, as the seed reports it, rather than the entry signature.
        declarations[0].functions[index].result = DataType.from_scalar(Scalar.I32)
    }
    let no_type_arguments = List<GenericArgument>()
    var initializers = with_capacity<BodyFacts>(constant_items.len())
    var deferred_helpers = List<(usize, usize, DataType, NodeId, usize)>()
    for cidx in 0usize..constant_items.len() {
        let constant = constant_items[cidx]
        if let ConstantType.StaticProduct(ann_id, _, _) | ConstantType.Deferred(ann_id) = constant.ty, !constant.elements.is_present() {
            let is_static_product = if let ConstantType.StaticProduct(_, _, _) = constant.ty { true } else { false }
            let owner = constant.module_index
            let annotation = node(source_file(sources, owner).syntax, ann_id)
            let sig_res = capture signature_type(registry.store, sources, declarations, product_states,
                mounts[sources[owner].package_index], libraries, owner, annotation, true, true, false, true)
            let dt_opt: DataType? = match sig_res {
                success(dt) => present(dt),
                failure(err) => {
                    if !is_static_product { throw err }
                    none
                }
            }
            if let present(dt) = dt_opt {
                let expected_vt = ValueType.from_data(registry.store, dt)
                var req_const = true
                var resolved_helper = false
                var attempts = 0usize
                while attempts < 64usize {
                    attempts += 1usize
                    let context = Context(source_file(sources, owner), read sources, FunctionId(owner, 0usize), read declarations,
                        read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                        no_type_arguments.as_slice(), read applications.tuples, read registry)
                    match take capture check_body_with_detail(context, constant.initializer, expected_vt, req_const, false, false, mut detail) {
                        success(definition) => {
                            match take definition {
                                CheckedDefinition.Body(facts, locals, _) => {
                                    var facts = take facts
                                    facts.resolve_pending(mut registry.store)
                                    deferred_helpers.push((cidx, owner, dt, constant.initializer, locals))
                                    initializers.push(take facts)
                                    resolved_helper = true
                                    break
                                },
                                CheckedDefinition.Product(request) => {
                                    let mat = match take request {
                                        ProductDemand.Binary(req) =>
                                            capture materialize_binary_product(sources, mut declarations, mut product_states, mounts, libraries, mut registry, mut applications, req),
                                        ProductDemand.RefCell(core, payload, span) =>
                                            capture materialize_ref_cell(sources, mut declarations, mut product_states, mounts, libraries, mut registry, core, payload, span),
                                        ProductDemand.Tuple(t_owner, t_ann, components) =>
                                            capture materialize_tuple(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, t_owner, t_ann, components.as_slice()),
                                        ProductDemand.TupleExpr(t_owner, tuple_id, components, span) =>
                                            capture materialize_tuple_expr(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, t_owner, tuple_id, components.as_slice(), span),
                                        ProductDemand.GenericApplyProduct(scope, callee_id, span) =>
                                            capture materialize_generic_apply_product(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, scope, callee_id, span, Map<List<u8>, TypeIdentity>()),
                                        ProductDemand.DefaultProduct(scope, origin, span) =>
                                            capture materialize_unary_default(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, origin, none, span, scope),
                                        ProductDemand.UnaryDefault(origin, argument, span) =>
                                            capture materialize_unary_default(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, origin, present(argument), span, owner),
                                        ProductDemand.MultiGeneric(scope, origin, args, span) =>
                                            capture materialize_multi_generic(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, scope, origin, take args, span),
                                        ProductDemand.MultiGenericEnum(scope, origin, args, span) =>
                                            capture materialize_multi_generic_enum(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, scope, origin, take args, span),
                                        ProductDemand.UnaryEnumDefault(origin, argument, span) =>
                                            capture materialize_unary_enum_default(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, origin, argument, span),
                                        ProductDemand.EscapingClosure(_, _, _, _, _, _, _, _, span) =>
                                            throw CheckError(CheckPhase.Constant, span, "closure is not allowed in deferred constant initializer"),
                                        ProductDemand.GenericMethod(_, _, span) | ProductDemand.GenericEnumMethod(_, _, span) | ProductDemand.GenericSliceMethod(_, _, span) | ProductDemand.GenericScalarMethod(_, _, span) | ProductDemand.GenericOptionalMethod(_, _, span) | ProductDemand.GenericOutcomeMethod(_, _, span) | ProductDemand.GenericConstructor(_, span) | ProductDemand.RegionalWitness(_, _, span) | ProductDemand.ArrayType(_, span) | ProductDemand.StoredArray(_, _, span) | ProductDemand.OutcomeType(_, span) =>
                                            throw CheckError(CheckPhase.Constant, span, "unresolved demand in deferred constant initializer")
                                    }
                                    if let failure(err) = mat { throw err }
                                    link_all(sources, declarations, libraries, mut registry)
                                    continue
                                },
                                CheckedDefinition.Closure(request) => {
                                    throw CheckError(CheckPhase.Constant, node(source_file(sources, owner).syntax, request.expression).span,
                                        "closure is not allowed in deferred constant initializer")
                                }
                            }
                        },
                        failure(error) => {
                            if let CheckPhase.Type = error.phase {
                                throw error
                            }
                            if is_static_product && req_const {
                                detail = alloc.string.from_text("")
                                req_const = false
                                continue
                            }
                            throw error
                        }
                    }
                }
                if resolved_helper { continue }
                throw CheckError(CheckPhase.Constant, annotation.span, "deferred constant initializer did not converge")
            }
            initializers.push(BodyFacts.empty())
            continue
        }
        if constant.elements.is_present() || (if let ConstantType.StaticAtomic(_, _) | ConstantType.StaticOptionalCell(_, _) | ConstantType.StaticProduct(_, _, _) | ConstantType.Deferred(_) = constant.ty { true } else { false }) {
            initializers.push(BodyFacts.empty())
            continue
        }
        let owner = constant.module_index
        if let ConstantType.StaticText(id) = constant.ty {
            let annotation = node(source_file(sources, owner).syntax, id)
            let ty = try signature_type(registry.store, sources, declarations, product_states, mounts[sources[owner].package_index],
                libraries, owner, annotation, true, true)
            if !ty.is(registry.store.text_data(SliceBacking.Static)) { throw unsupported_reason(annotation.span, CheckReason.UnsupportedStaticStorage) }
        }
        let definition = {
            let context = Context(source_file(sources, owner), read sources, FunctionId(owner, 0usize), read declarations,
                read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                no_type_arguments.as_slice(), read applications.tuples, read registry)
            let checked = capture check_body_with_detail(context, constant.initializer, constant.ty.value_type(), true, false, false, mut detail)
            match take checked {
                success(definition) => take definition,
                failure(error) => {
                    // A literal of another type is not a validated initializer shape either.
                    let initializer = node(source_file(sources, owner).syntax, constant.initializer)
                    let mistyped_literal = (if let CheckPhase.Type = error.phase { true } else { false }) &&
                        error.span.begin == initializer.span.begin && error.span.end == initializer.span.end &&
                        (initializer.kind.is(NodeKind.Boolean) || initializer.kind.is(NodeKind.Integer) ||
                         initializer.kind.is(NodeKind.Floating) || initializer.kind.is(NodeKind.Character) ||
                         initializer.kind.is(NodeKind.Byte) || initializer.kind.is(NodeKind.Text))
                    if is_constant_fallback(error) || mistyped_literal {
                        detail = alloc.string.from_text("")
                        if !recover {
                            if constant.is_static {
                                throw CheckError(CheckPhase.Constant, error.span, "static initializer requires a validated constant expression",
                                    super.CheckReason.InvalidConstantInitializer)
                            }
                            throw CheckError(CheckPhase.Constant, error.span, "constant initializer requires a validated constant expression",
                                super.CheckReason.InvalidConstantInitializer)
                        }
                        let shown = if constant.is_static {
                            CheckError(CheckPhase.Constant, error.span, "static initializer requires a validated constant expression",
                                super.CheckReason.InvalidConstantInitializer)
                        } else {
                            CheckError(CheckPhase.Constant, error.span, "constant initializer requires a validated constant expression",
                                super.CheckReason.InvalidConstantInitializer)
                        }
                        record_error(mut reported, shown, mut detail)
                    } else {
                        if !recover { throw error }
                        record_error(mut reported, error, mut detail)
                    }
                    // The error is this constant's own: the remaining items are still checked.
                    initializers.push(BodyFacts.empty())
                    continue
                }
            }
        }
        let CheckedDefinition.Body(facts, _, _) = take definition else {
            throw unsupported_reason(node(source_file(sources, owner).syntax, constant.initializer).span, CheckReason.UnsupportedConstantValue)
        }
        var facts = take facts
        facts.resolve_pending(mut registry.store)
        initializers.push(take facts)
    }
    var enqueued = Set<(usize, usize)>()
    var instances = Map<(usize, bool, usize, List<(usize, usize, usize)>), FunctionId>()
    var bodies = with_capacity<List<BodyFacts>>(sources.len())
    var body_states = with_capacity<List<FunctionBodyState>>(sources.len())
    var counts = with_capacity<List<usize>>(sources.len())
    for owner in 0usize..sources.len() {
        let count = declarations[owner].functions.len()
        let is_lib = library_packages.contains(sources[owner].package_index)
        var owner_bodies = with_capacity<BodyFacts>(count)
        var owner_states = with_capacity<FunctionBodyState>(count)
        var owner_counts = with_capacity<usize>(count)
        for index in 0usize..count {
            owner_bodies.push(BodyFacts.empty())
            let is_decl_only = declarations[owner].functions[index].is_c_import() || (if let present(kind) = declarations[owner].async_functions.get(index) {
                match kind { AsyncKind.Constructor(_, _) => true, _ => false }
            } else { false })
            owner_states.push(if is_decl_only { FunctionBodyState.DeclarationOnly } else { FunctionBodyState.Deferred })
            owner_counts.push(0usize)
            if !is_lib {
                let fn_decl = node(source_file(sources, owner).syntax, declarations[owner].functions[index].declaration)
                let fn_bytes = source_file(sources, owner).bytes.as_slice()
                var is_test_fn = false
                for ai in fn_decl.children.begin..fn_decl.children.end {
                    let ch = node(source_file(sources, owner).syntax, source_file(sources, owner).syntax.children[ai as usize])
                    if !ch.kind.is(NodeKind.Attribute) { break }
                    let attr_id = node(source_file(sources, owner).syntax, child(source_file(sources, owner).syntax, ch, 0u32))
                    let asp = read fn_bytes[attr_id.span.begin as usize..attr_id.span.end as usize]
                    if asp == b"test" || asp == b"bench" { is_test_fn = true; break }
                }
                if !is_test_fn {
                    let _ = enqueued.insert((owner, index))
                    pending.push_back(DefinitionWork(FunctionId(owner, index), List<GenericArgument>()))
                }
            }
        }
        bodies.push(take owner_bodies)
        body_states.push(take owner_states)
        counts.push(take owner_counts)
    }
    // Functions named only by a static or constant initializer (a function-pointer table such as core's
    // no-op waker vtable) are never demanded by a checked body, so lazy library checking would leave them
    // bodiless and the IR verifier rejects their addresses. Demand them here.
    for init_facts in initializers.as_slice() {
        for entry in init_facts.expressions.as_slice() {
            if let present(expr) = entry {
                let ref_fn = match expr.binding {
                    present(Binding.Function(t) | Binding.EnumComparison(t)) => present(t),
                    present(Binding.ValueReceiverCall(t)) => present(t),
                    present(Binding.ThrowingCall(t, _, _)) => present(t),
                    present(Binding.CaptureCall(t, _, _)) => present(t),
                    present(Binding.FunctionAddress(t)) => present(t),
                    _ => none
                }
                if let present(t) = ref_fn {
                    if t.module_index < body_states.len() && t.index < body_states[t.module_index].len() &&
                        enqueued.insert((t.module_index, t.index)) {
                        pending.push_back(DefinitionWork(t, List<GenericArgument>()))
                    }
                }
            }
        }
    }
    if record_queries {
        var declared_product_counts = with_capacity<usize>(sources.len())
        var declared_enum_counts = with_capacity<usize>(sources.len())
        for owner in 0usize..sources.len() {
            declared_product_counts.push(declarations[owner].products.len())
            declared_enum_counts.push(declarations[owner].enumerations.len())
        }
        registry.store.seal_declared_nominals(declared_product_counts.as_slice(), declared_enum_counts.as_slice())
    }
    phase_time("defaults and setup", mut clock)
    var query_stats = QueryStats(0usize, 0usize, 0usize, 0usize)
    var cur_lib_digests = Map<List<u8>, u64>()
    var eligible_concrete = Set<(usize, usize)>()
    var cur_body_hashes = Map<(usize, usize), u64>()
    var decl_fingerprint = 0u64
    var can_reuse = false
    var reusable_lib_pkgs = Set<usize>()
    var reused_lib_pkgs = Set<usize>()
    var dirty_fns = Set<(usize, usize)>()
    var reusable_instances = Set<(usize, bool, usize, List<(usize, usize, usize)>)>()
    var reused_spec_keys = List<(usize, bool, usize, List<(usize, usize, usize)>)>()
    var new_instance_keys = Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>()
    var all_instance_keys = Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>()
    var reused_fns = Set<(usize, usize)>()
    var had_side_effects = Set<(usize, usize)>()
    var next_functions = Map<(usize, usize), FunctionQueryEntry>()
    var next_instances = Map<(usize, bool, usize, List<(usize, usize, usize)>), InstanceQueryEntry>()
    if record_queries {
        let has_global_asm = has_global_asm_items(sources)
        var destructor_set = Set<(usize, usize)>()
        for m in 0usize..declarations.len() {
            for p in 0usize..declarations[m].products.len() {
                if let present(dtor) = declarations[m].products[p].destructor_function {
                    let _ = destructor_set.insert((dtor.module_index, dtor.index))
                }
            }
        }
        for owner in 0usize..sources.len() {
            let sf = source_file(sources, owner)
            let bytes = sf.bytes.as_slice()
            for fi in 0usize..declarations[owner].functions.len() {
                let f = read declarations[owner].functions[fi]
                let bspan = node(sf.syntax, f.body).span
                let b = bspan.begin as usize
                let e = bspan.end as usize
                let bhash = if b <= e && e <= bytes.len() {
                    qhash_bytes(14695981039346656037u64, read bytes[b..e])
                } else { 0u64 }
                let _ = cur_body_hashes.insert((owner, fi), bhash)
                let po = declarations[owner].parameter_owners[fi]
                let has_generics = po < declarations[owner].function_headers.len() &&
                    declarations[owner].function_headers[po].generics.is_present()
                let is_ctor = node(sf.syntax, f.declaration).kind.is(NodeKind.Constructor)
                let is_eligible = !has_global_asm && !f.is_c_import() &&
                    !declarations[owner].async_functions.contains_key(fi) &&
                    !is_ctor && !destructor_set.contains((owner, fi)) &&
                    f.defaults.is_none() && !has_generics &&
                    !is_const_fn_decl(bytes, sf.syntax, f.declaration) &&
                    b < e && e <= bytes.len()
                if is_eligible {
                    let _ = eligible_concrete.insert((owner, fi))
                }
            }
        }
        cur_lib_digests = compute_library_digests(sources, mounts, libraries)
        decl_fingerprint = compute_decl_fingerprint(sources, mounts, executable, libraries,
            library_packages, declarations, cur_lib_digests, eligible_concrete, config_fingerprint)
        if let present(prev) = queries.snapshot.as_view(), !has_global_asm && prev.decl_fingerprint == decl_fingerprint {
            can_reuse = true
            for lk in cur_lib_digests.keys() {
                if let present(cur_h) = cur_lib_digests.get(lk),
                    let present(prev_h) = prev.library_digests.get(lk),
                    *cur_h == *prev_h {
                    if let present(root_ref) = libraries.get(lk), *root_ref < sources.len() {
                        let _ = reusable_lib_pkgs.insert(sources[*root_ref].package_index)
                    }
                }
            }
            var bfs = List<(usize, usize)>()
            for fn_key_ref in cur_body_hashes.keys() {
                let k0 = fn_key_ref.0
                let k1 = fn_key_ref.1
                let cur_h = *cur_body_hashes.get((k0 + 0usize, k1 + 0usize)).or_panic()
                let is_clean = if let present(pe) = prev.functions.get((k0 + 0usize, k1 + 0usize)) {
                    pe.eligible && pe.body_hash == cur_h && eligible_concrete.contains((k0 + 0usize, k1 + 0usize))
                } else { false }
                if !is_clean && dirty_fns.insert((k0 + 0usize, k1 + 0usize)) {
                    bfs.push((k0 + 0usize, k1 + 0usize))
                }
            }
            for prev_key_ref in prev.functions.keys() {
                let k0 = prev_key_ref.0
                let k1 = prev_key_ref.1
                if !cur_body_hashes.contains_key((k0 + 0usize, k1 + 0usize)) && dirty_fns.insert((k0 + 0usize, k1 + 0usize)) {
                    bfs.push((k0 + 0usize, k1 + 0usize))
                }
            }
            // Build reverse dependency graph and transitively invalidate all callers of dirty functions.
            var reverse_deps = Map<(usize, usize), List<(usize, usize)>>()
            for caller_ref in prev.functions.keys() {
                let c0 = caller_ref.0
                let c1 = caller_ref.1
                if let present(pe) = prev.functions.get((c0 + 0usize, c1 + 0usize)) {
                    for callee in pe.callees.as_slice() {
                        append_reverse_dep(mut reverse_deps, (callee.0 + 0usize, callee.1 + 0usize), (c0 + 0usize, c1 + 0usize))
                    }
                }
            }
            var bfs_head = 0usize
            while bfs_head < bfs.len() {
                let d0 = bfs[bfs_head].0
                let d1 = bfs[bfs_head].1
                bfs_head += 1usize
                if let present(callers) = reverse_deps.get((d0 + 0usize, d1 + 0usize)) {
                    for caller in callers.as_slice() {
                        let c0 = caller.0
                        let c1 = caller.1
                        if dirty_fns.insert((c0 + 0usize, c1 + 0usize)) {
                            bfs.push((c0 + 0usize, c1 + 0usize))
                        }
                    }
                }
            }
            // Compute clean reusable specialization instances via O(V + E) reverse-dependency BFS.
            var dirty_specs = Set<(usize, bool, usize, List<(usize, usize, usize)>)>()
            var spec_bfs = List<(usize, bool, usize, List<(usize, usize, usize)>)>()
            var spec_rev_deps = Map<(usize, bool, usize, List<(usize, usize, usize)>), List<(usize, bool, usize, List<(usize, usize, usize)>)>>()
            for sk in prev.instances.keys() {
                if let present(ie) = prev.instances.get(sk) {
                    var is_dirty = false
                    for c in ie.callees.as_slice() {
                        if dirty_fns.contains((c.0, c.1)) { is_dirty = true; break }
                    }
                    for sc in ie.spec_callees.as_slice() {
                        if !prev.instances.contains_key(sc) {
                            is_dirty = true
                        } else {
                            append_spec_rev_dep(mut spec_rev_deps, sc, clone_spec_key(sk))
                        }
                    }
                    if is_dirty && dirty_specs.insert(clone_spec_key(sk)) {
                        spec_bfs.push(clone_spec_key(sk))
                    }
                }
            }
            var sbfs_head = 0usize
            while sbfs_head < spec_bfs.len() {
                let cur_sk = clone_spec_key(spec_bfs[sbfs_head])
                sbfs_head += 1usize
                if let present(parents) = spec_rev_deps.get(cur_sk) {
                    for parent_sk in parents.as_slice() {
                        if dirty_specs.insert(clone_spec_key(parent_sk)) {
                            spec_bfs.push(clone_spec_key(parent_sk))
                        }
                    }
                }
            }
            for sk in prev.instances.keys() {
                if !dirty_specs.contains(sk) {
                    let _ = reusable_instances.insert(clone_spec_key(sk))
                }
            }
        }
    }
    // How many generic specializations deep each instance was first reached: a specialization that
    // grows its own type arguments (`deep(Wrap(value))` inside `deep<T>`) never reaches a fixed point.
    var specialization_depths = Map<(usize, usize), usize>()
    while !pending.is_empty() {
        let work = pending.pop_front().or_panic()
        let id = work.id
        let _ = enqueued.insert((id.module_index, id.index))
        let arguments = take work.arguments
        let owner = id.module_index
        // After an error only the package's own bodies are checked for further errors: library
        // bodies reached from it report nothing of the package's own.
        if !reported.is_empty() && library_packages.contains(sources[owner].package_index) { continue }
        if record_queries && can_reuse && arguments.is_empty() &&
            eligible_concrete.contains((owner, id.index)) && !dirty_fns.contains((owner, id.index)) {
            if let present(prev) = queries.snapshot.as_view(), let present(pe) = prev.functions.get((owner, id.index)) {
                let is_lib_fn = library_packages.contains(sources[owner].package_index)
                if !is_lib_fn || reusable_lib_pkgs.contains(sources[owner].package_index) {
                    let first_reuse = reused_fns.insert((owner + 0usize, id.index + 0usize))
                    set_body_state(mut body_states, owner, id.index, FunctionBodyState.Cached)
                    var lib_walk = List<(usize, usize)>()
                    for callee in pe.callees.as_slice() {
                        let c0 = callee.0
                        let c1 = callee.1
                        if dirty_fns.contains((c0 + 0usize, c1 + 0usize)) && enqueued.insert((c0 + 0usize, c1 + 0usize)) {
                            pending.push_back(DefinitionWork(FunctionId(c0 + 0usize, c1 + 0usize), List<GenericArgument>()))
                        } else if c0 < sources.len() && reusable_lib_pkgs.contains(sources[c0].package_index) &&
                            prev.functions.contains_key((c0 + 0usize, c1 + 0usize)) && reused_fns.insert((c0 + 0usize, c1 + 0usize)) {
                            set_body_state(mut body_states, c0, c1, FunctionBodyState.Cached)
                            query_stats.library_function_hits += 1usize
                            if reused_lib_pkgs.insert(sources[c0].package_index + 0usize) {
                                query_stats.library_import_hits += 1usize
                            }
                            lib_walk.push((c0 + 0usize, c1 + 0usize))
                        }
                    }
                    var lw_head = 0usize
                    while lw_head < lib_walk.len() {
                        let l0 = lib_walk[lw_head].0
                        let l1 = lib_walk[lw_head].1
                        lw_head += 1usize
                        if let present(lpe) = prev.functions.get((l0 + 0usize, l1 + 0usize)) {
                            for lcallee in lpe.callees.as_slice() {
                                let lc0 = lcallee.0
                                let lc1 = lcallee.1
                                if lc0 < sources.len() && reusable_lib_pkgs.contains(sources[lc0].package_index) &&
                                    prev.functions.contains_key((lc0 + 0usize, lc1 + 0usize)) && reused_fns.insert((lc0 + 0usize, lc1 + 0usize)) {
                                    set_body_state(mut body_states, lc0, lc1, FunctionBodyState.Cached)
                                    query_stats.library_function_hits += 1usize
                                    if reused_lib_pkgs.insert(sources[lc0].package_index + 0usize) {
                                        query_stats.library_import_hits += 1usize
                                    }
                                    lib_walk.push((lc0 + 0usize, lc1 + 0usize))
                                }
                            }
                        }
                    }
                    let _ = next_functions.insert((owner + 0usize, id.index + 0usize), clone_fn_entry(pe))
                    if first_reuse {
                        if is_lib_fn {
                            query_stats.library_function_hits += 1usize
                            if reused_lib_pkgs.insert(sources[owner].package_index + 0usize) {
                                query_stats.library_import_hits += 1usize
                            }
                        } else {
                            query_stats.function_hits += 1usize
                        }
                    }
                    continue
                }
            }
        }
        let is_decl_only_fn = declarations[owner].functions[id.index].is_c_import() || (if let present(kind) = declarations[owner].async_functions.get(id.index) {
            match kind { AsyncKind.Constructor(_, _) => true, _ => false }
        } else { false })
        if !is_decl_only_fn {
            let origin_hdr = declarations[owner].parameter_owners[id.index]
            let has_region_binder = origin_hdr < declarations[owner].function_headers.len() &&
                declarations[owner].function_headers[origin_hdr].region_binder.is_present()
            if !arguments.is_empty() || declarations[owner].member_substitutions.contains_key(id.index) || has_region_binder {
                if prematerialize_specialized_body_types(sources, mut declarations, mut product_states, mounts, libraries,
                    mut registry, mut applications, id, arguments.as_slice()) {
                    link_all(sources, declarations, libraries, mut registry)
                }
            }
        }
        let checked = {
            let function = read declarations[owner].functions[id.index]
            if is_decl_only_fn {
                CheckedDefinition.Body(BodyFacts.empty(), 0usize, List<Specialization>())
            } else {
                let context = Context(source_file(sources, owner), read sources, id, read declarations,
                    read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                    arguments.as_slice(), read applications.tuples, read registry)
                let (expected, asynchronous) = if let present(kind) = declarations[owner].async_functions.get(id.index) {
                    match kind {
                        AsyncKind.Poll(_, _, _, _, body_result) => (ValueType.from_result(registry.store, body_result), true),
                        _ => (ValueType.Concrete(Scalar.Unit), false)
                    }
                } else {
                    let expected = if node(context.source.syntax, function.declaration).kind.is(NodeKind.Constructor) {
                        ValueType.Concrete(Scalar.Unit)
                    } else { ValueType.body_result(registry.store, super.generics.specialization.type_helpers.specialized_body_result(context, function.result)) }
                    (expected, false)
                }
                var more = List<ReportedError>()
                match take capture check_body_reporting(context, function.body, expected, false, function.unsafe_call, asynchronous,
                    mut detail, mut more, recover) {
                    success(d) => take d,
                    failure(error) => {
                        if !recover { throw error }
                        // An error in one body does not stop checking the other bodies; checking
                        // stops before constant evaluation, which needs every body. A body with
                        // several statement errors throws several_errors() and leaves them in `more`.
                        if !is_several_errors(error) { record_error(mut reported, error, mut detail) }
                        while !more.is_empty() {
                            var head = more.remove(0usize)
                            record_error(mut reported, head.error, mut head.detail)
                        }
                        continue
                    }
                }
            }
        }
        let (facts, count, requests) = match take checked {
            CheckedDefinition.Body(facts, count, requests) => (take facts, count, take requests),
            CheckedDefinition.Product(request) => {
                let mat = match take request {
                    ProductDemand.Binary(request) =>
                        capture materialize_binary_product(sources, mut declarations, mut product_states, mounts, libraries, mut registry, mut applications, request),
                    ProductDemand.EscapingClosure(declaration, literal, arguments, captures, names, types, result, taking, span) => capture {
                        let target = try materialize_escaping_closure(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, declaration, literal, arguments, captures, names, types, result, taking, span)
                        if enqueued.insert((target.module_index, target.index)) {
                            pending.push_back(DefinitionWork(target, List<GenericArgument>()))
                        }
                    },
                    ProductDemand.RefCell(core, payload, span) =>
                        capture materialize_ref_cell(sources, mut declarations, mut product_states, mounts, libraries, mut registry, core, payload, span),
                    ProductDemand.Tuple(owner, annotation, components) =>
                        capture materialize_tuple(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, owner, annotation, components.as_slice()),
                    ProductDemand.TupleExpr(owner, tuple_id, components, span) =>
                        capture materialize_tuple_expr(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, owner, tuple_id, components.as_slice(), span),
                    ProductDemand.ArrayType(array, _) => capture {
                        let _ = registry.store.array_data(array)
                        try demand_materialized()
                    },
                    ProductDemand.StoredArray(element, count, _) => capture {
                        let length = registry.store.constant(TypeId.usize(), count as i64)
                        let _ = registry.store.array_type(element, length)
                        try demand_materialized()
                    },
                    ProductDemand.OutcomeType(outcome, _) => capture {
                        let _ = registry.store.outcome_data(outcome)
                        try demand_materialized()
                    },
                    ProductDemand.GenericApplyProduct(scope, callee_id, span) => {
                        var outer_env = Map<List<u8>, TypeIdentity>()
                        if !arguments.is_empty() {
                            let po = declarations[owner].parameter_owners[id.index]
                            if po < declarations[owner].function_headers.len(),
                                let present(gs) = declarations[owner].function_headers[po].generics.as_view() {
                                for gi in 0usize..gs.names.len() {
                                    if gi < arguments.len(), let present(id_ty) = arguments[gi].identity(mut registry.store) {
                                        let _ = outer_env.insert(gs.names[gi].as_slice().to_vec(), id_ty)
                                    }
                                }
                            }
                        }
                        if let present(subs) = declarations[owner].member_substitutions.get(id.index) {
                            var sit = subs.keys()
                            while let present(sk) = sit.next() {
                                if let present(sv) = subs.get(*sk) {
                                    let _ = outer_env.insert(sk.as_slice().to_vec(), *sv)
                                }
                            }
                        }
                        capture materialize_generic_apply_product(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, scope, callee_id, span, outer_env)
                    },
                    ProductDemand.GenericMethod(product, method_name, span) =>
                        capture materialize_generic_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, product, method_name, false, span),
                    ProductDemand.GenericEnumMethod(target, method_name, span) =>
                        capture materialize_generic_enum_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, target, method_name, span),
                    ProductDemand.GenericSliceMethod(element, method_name, span) =>
                        capture materialize_generic_slice_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, element, method_name, span),
                    ProductDemand.GenericOptionalMethod(payload, method_name, span) =>
                        capture materialize_generic_optional_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, payload, method_name, span),
                    ProductDemand.GenericOutcomeMethod(outcome, method_name, span) =>
                        capture materialize_generic_outcome_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, outcome, method_name, span),
                    ProductDemand.GenericScalarMethod(scalar, method_name, span) =>
                        capture materialize_generic_scalar_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, scalar, method_name, span),
                    ProductDemand.GenericConstructor(product, span) =>
                        capture materialize_generic_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, product, b"".to_vec(), true, span),
                    ProductDemand.RegionalWitness(contract, product, span) => capture {
                        let (implementation_owner, first) = try materialize_regional_witness(sources, mut declarations,
                            mut product_states, mounts, libraries, mut registry, mut applications, contract, product, span)
                        if !library_packages.contains(sources[implementation_owner].package_index) {
                            for function in first..declarations[implementation_owner].functions.len() {
                                if enqueued.insert((implementation_owner, function)) {
                                    pending.push_back(DefinitionWork(FunctionId(implementation_owner, function), List<GenericArgument>()))
                                }
                            }
                        }
                    },
                    ProductDemand.DefaultProduct(scope, origin, span) =>
                        capture materialize_unary_default(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, origin, none, span, scope),
                    ProductDemand.UnaryDefault(origin, argument, span) =>
                        capture materialize_unary_default(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, origin, present(argument), span, owner),
                    ProductDemand.MultiGeneric(scope, origin, args, span) =>
                        capture materialize_multi_generic(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, scope, origin, take args, span),
                    ProductDemand.MultiGenericEnum(scope, origin, args, span) =>
                        capture materialize_multi_generic_enum(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, scope, origin, take args, span),
                    ProductDemand.UnaryEnumDefault(origin, argument, span) =>
                        capture materialize_unary_enum_default(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, origin, argument, span)
                }
                match mat {
                    success(_) => {
                        if record_queries {
                            let _ = had_side_effects.insert((id.module_index, id.index))
                        }
                        link_all(sources, declarations, libraries, mut registry)
                        pending.push_front(DefinitionWork(id, take arguments))
                        continue
                    },
                    failure(error) => {
                        throw error
                    }
                }
            },
            CheckedDefinition.Closure(request) => {
                if record_queries {
                    let _ = had_side_effects.insert((id.module_index, id.index))
                }
                let index = declarations[owner].functions.len()
                let parameter_owner = declarations[owner].parameters.len()
                declarations[owner].parameter_owners.push(parameter_owner)
                var names = Map<List<u8>, usize>()
                var inputs = List<DataType>()
                var env_product: ProductId? = none
                if request.env_closure {
                    let env_span = node(source_file(sources, owner).syntax, request.expression).span
                    var cap_types = with_capacity<DataType>(request.captures.len())
                    for ci in 0usize..request.captures.len() { cap_types.push(request.captures[ci].ty) }
                    let (env_id, copyable) = try super.generics.materialization.closure_envs.materialize_closure_env(
                        sources, mut declarations, mut product_states, mounts, libraries, mut registry,
                        owner, request.expression, cap_types.as_slice(), env_span)
                    env_product = present(env_id)
                    let env_param = if request.taking || copyable {
                        registry.store.product_data(env_id)
                    } else {
                        registry.store.place(Pointee.Product(env_id), PointerAccess.Mut)
                    }
                    inputs.push(env_param)
                    for pi in 0usize..request.param_types.len() {
                        if pi < request.param_names.len() {
                            let _ = names.insert(request.param_names[pi].as_slice().to_vec(), pi + 1usize)
                        }
                        let pt = request.param_types[pi]
                        inputs.push(pt)
                    }
                } else if let present(contract) = request.contract {
                    let src = source_file(sources, owner)
                    let syntax = read src.syntax
                    let closure = node(syntax, request.expression)
                    let offset = node(syntax, child(syntax, closure, 0u32)).kind.is(NodeKind.Modifier) as u32
                    let params = node(syntax, child(syntax, closure, offset))
                    let expected = read declarations[0usize].callables[contract]
                    for position in 0usize..expected.parameters.len() {
                        let param = node(syntax, child(syntax, params, position as u32))
                        let identifier = node(syntax, child(syntax, param, 0u32))
                        let key = try name(src.bytes.as_slice(), syntax, identifier)
                        let input = expected.parameters[position]
                        let _ = names.insert(take key, position)
                        inputs.push(input)
                    }
                }
                declarations[owner].parameters.push(take names)
                declarations[owner].functions.push(Function(request.expression, request.body, request.result, take inputs,
                    false, 0usize, InlineHint.Default, false, false, none, none, none, none, List<usize>()))
                if let present(parent_subs) = declarations[owner].member_substitutions.get(id.index) {
                    var copy_subs = Map<List<u8>, TypeIdentity>()
                    var sit = parent_subs.keys()
                    while let present(sk) = sit.next() {
                        if let present(sv) = parent_subs.get(*sk) {
                            let _ = copy_subs.insert(sk.as_slice().to_vec(), *sv)
                        }
                    }
                    let _ = declarations[owner].member_substitutions.insert(index + 0usize, take copy_subs)
                }
                let key = (id.index, request.expression.index)
                let invoke_id = FunctionId(owner, index)
                if let present(env_id) = env_product {
                    let env_mod = env_id.module_index
                    let env_idx = env_id.index
                    let _ = declarations[owner].closure_envs.insert(key, (ProductId(env_mod, env_idx), FunctionId(owner, index)))
                    let _ = declarations[owner].closure_product_fns.insert(env_idx + 0usize, FunctionId(owner, index))
                    let _ = declarations[owner].closure_fn_captures.insert(index + 0usize, (ProductId(env_mod, env_idx), take request.captures))
                    let _ = declarations[owner].closure_fn_envs.insert(index + 0usize, ProductId(env_mod, env_idx))
                } else {
                    let _ = declarations[owner].closure_bodies.insert(key, FunctionId(owner, index))
                }
                let _ = enqueued.insert((owner, index))
                pending.push_back(DefinitionWork(invoke_id, List<GenericArgument>()))
                pending.push_front(DefinitionWork(id, take arguments))
                continue
            }
        }
        var facts = take facts
        facts.resolve_pending(mut registry.store)
        let had_requests = !requests.is_empty()
        var fn_callees = List<(usize, usize)>()
        var fn_callee_seen = Set<(usize, usize)>()
        // An async constructor has no body of its own: its body is the poll function, so reaching one reaches the other.
        let ctor_poll: FunctionId? = if let present(kind) = declarations[owner].async_functions.get(id.index) {
            match kind { AsyncKind.Constructor(_, poll) => present(poll), _ => none }
        } else { none }
        if let present(poll) = ctor_poll {
            if record_queries && cur_body_hashes.contains_key((poll.module_index, poll.index)) &&
                fn_callee_seen.insert((poll.module_index, poll.index)) {
                fn_callees.push((poll.module_index, poll.index))
            }
            if enqueued.insert((poll.module_index, poll.index)) {
                pending.push_back(DefinitionWork(poll, List<GenericArgument>()))
            }
        }
        var fn_spec_callees = List<(usize, bool, usize, List<(usize, usize, usize)>)>()
        let caller_depth = if let present(depth) = specialization_depths.get((owner, id.index)) { *depth } else { 0usize }
        for request in take requests {
            let call = request.call
            let effect = request.effect
            let generic_module = request.declaration.module_index
            let generic_index = request.declaration.index
            let known_functions = declarations[generic_module].functions.len()
            let prev_reused_len = reused_spec_keys.len()
            let target = try intern_specialization(mut registry.store, take request, sources, product_states,
                mut declarations, mut instances, mut pending, record_queries, reusable_instances, mut reused_spec_keys, mut new_instance_keys, owner)
            if target.module_index == generic_module && target.index >= known_functions {
                // A specialization that pairs its own type argument doubles the type's name at every
                // step, long before the nesting limit is reached.
                let products = declarations[owner].products.len()
                if products > 0usize && declarations[owner].products[products - 1usize].name.len() > (1usize << 20usize) {
                    detail = specialization_limit_detail(sources, declarations, generic_module, generic_index,
                        "generic specialization type grows beyond the compiler size limit")
                    throw CheckError(CheckPhase.Limit, node(source_file(sources, owner).syntax, call).span,
                        "generic specialization type grows beyond the compiler size limit")
                }
                let depth = caller_depth + 1usize
                if depth > 128usize {
                    detail = specialization_limit_detail(sources, declarations, generic_module, generic_index,
                        "generic specialization nesting limit exceeded")
                    throw CheckError(CheckPhase.Limit, node(source_file(sources, owner).syntax, call).span,
                        "generic specialization nesting limit exceeded")
                }
                let _ = specialization_depths.insert((target.module_index, target.index), depth)
            }
            let _ = enqueued.insert((target.module_index, target.index))
            if record_queries {
                if reused_spec_keys.len() > prev_reused_len {
                    let rk = clone_spec_key(reused_spec_keys[reused_spec_keys.len() - 1usize])
                    let _ = reused_fns.insert((target.module_index + 0usize, target.index + 0usize))
                    set_body_state(mut body_states, target.module_index, target.index, FunctionBodyState.Cached)
                    if target.module_index < sources.len() && library_packages.contains(sources[target.module_index].package_index) &&
                        reused_lib_pkgs.insert(sources[target.module_index].package_index + 0usize) {
                        query_stats.library_import_hits += 1usize
                    }
                    if let present(prev) = queries.snapshot.as_view(), let present(ie) = prev.instances.get(rk) {
                        for ic in ie.callees.as_slice() {
                            if ic.0 < sources.len() && library_packages.contains(sources[ic.0].package_index) &&
                                reused_lib_pkgs.insert(sources[ic.0].package_index + 0usize) {
                                query_stats.library_import_hits += 1usize
                            }
                        }
                    }
                    let _ = all_instance_keys.insert((target.module_index, target.index), clone_spec_key(rk))
                    fn_spec_callees.push(take rk)
                } else if let present(nk) = new_instance_keys.get((target.module_index, target.index)) {
                    let _ = all_instance_keys.insert((target.module_index, target.index), clone_spec_key(nk))
                    fn_spec_callees.push(clone_spec_key(nk))
                } else if let present(ek) = all_instance_keys.get((target.module_index, target.index)) {
                    fn_spec_callees.push(clone_spec_key(ek))
                } else {
                    let _ = had_side_effects.insert((id.module_index, id.index))
                }
            }
            let binding = match effect {
                SpecializedEffect.Plain => if node(source_file(sources, owner).syntax, call).kind.is(NodeKind.GenericApply) {
                    Binding.FunctionAddress(target)
                } else { Binding.Function(target) },
                SpecializedEffect.FunctionAddress => Binding.FunctionAddress(target),
                SpecializedEffect.ErasedWriteSink(sink_id, param_idx) => Binding.ErasedWriteSink(sink_id, target, param_idx),
                SpecializedEffect.ConsumingReceiver => Binding.ValueReceiverCall(target),
                SpecializedEffect.Propagate(error) => Binding.ThrowingCall(target, error, false),
                SpecializedEffect.Capture(outcome) => Binding.CaptureCall(target, outcome, false)
            }
            facts.set_call(call, binding)
        }
        {
            var prod_queue = List<ProductId>()
            var seen_prods = Set<(usize, usize)>()
            for entry in facts.expressions.as_slice() {
                if let present(expr) = entry {
                    let ref_fn = match expr.binding {
                        present(Binding.Function(t) | Binding.EnumComparison(t)) => present(t),
                        present(Binding.ValueReceiverCall(t)) => present(t),
                        present(Binding.ClosureEnvCall(t)) => present(t),
                        present(Binding.ThrowingCall(t, _, _)) => present(t),
                        present(Binding.CaptureCall(t, _, _)) => present(t),
                        present(Binding.FunctionAddress(t)) => present(t),
                        present(Binding.FormatLiteral(t)) => present(t),
                        present(Binding.ErasedWriteSink(_, t, _)) => present(t),
                        present(Binding.RawWitnessCall(t, _, _)) => present(t),
                        present(Binding.Await(t, _)) => present(t),
                        present(Binding.IteratorLoop(t, _)) => present(t),
                        present(Binding.ResizeWith(_, _, _, _, t)) => present(t),
                        _ => none
                    }
                    if let present(t) = ref_fn {
                        if record_queries && cur_body_hashes.contains_key((t.module_index, t.index)) &&
                            fn_callee_seen.insert((t.module_index, t.index)) {
                            fn_callees.push((t.module_index, t.index))
                        }
                        if enqueued.insert((t.module_index, t.index)) {
                            pending.push_back(DefinitionWork(t, List<GenericArgument>()))
                        }
                    }
                    if let present(Binding.FormatRecipe(m_fn, tf_fn, p_fn, _)) = expr.binding {
                        for fn_id in [m_fn, tf_fn, p_fn] {
                            if record_queries && cur_body_hashes.contains_key((fn_id.module_index, fn_id.index)) &&
                                fn_callee_seen.insert((fn_id.module_index, fn_id.index)) {
                                fn_callees.push((fn_id.module_index, fn_id.index))
                            }
                            if enqueued.insert((fn_id.module_index, fn_id.index)) {
                                pending.push_back(DefinitionWork(fn_id, List<GenericArgument>()))
                            }
                        }
                    }
                    if let present(Binding.IterableLoop(make_fn, next_fn, _)) = expr.binding {
                        for fn_id in [make_fn, next_fn] {
                            if record_queries && cur_body_hashes.contains_key((fn_id.module_index, fn_id.index)) &&
                                fn_callee_seen.insert((fn_id.module_index, fn_id.index)) {
                                fn_callees.push((fn_id.module_index, fn_id.index))
                            }
                            if enqueued.insert((fn_id.module_index, fn_id.index)) {
                                pending.push_back(DefinitionWork(fn_id, List<GenericArgument>()))
                            }
                        }
                    }
                    if let present(Binding.ToVec(push_fn, _)) = expr.binding {
                        if record_queries && cur_body_hashes.contains_key((push_fn.module_index, push_fn.index)) &&
                            fn_callee_seen.insert((push_fn.module_index, push_fn.index)) {
                            fn_callees.push((push_fn.module_index, push_fn.index))
                        }
                        if enqueued.insert((push_fn.module_index, push_fn.index)) {
                            pending.push_back(DefinitionWork(push_fn, List<GenericArgument>()))
                        }
                    }
                    if let present(Binding.ClonedToVec(push_fn, clone_fn, _)) = expr.binding {
                        for fn_id in [push_fn, clone_fn] {
                            if record_queries && cur_body_hashes.contains_key((fn_id.module_index, fn_id.index)) &&
                                fn_callee_seen.insert((fn_id.module_index, fn_id.index)) {
                                fn_callees.push((fn_id.module_index, fn_id.index))
                            }
                            if enqueued.insert((fn_id.module_index, fn_id.index)) {
                                pending.push_back(DefinitionWork(fn_id, List<GenericArgument>()))
                            }
                        }
                    }
                    if let present(Binding.HashWrite(wf, _, _) | Binding.MapIndex(wf, _, _)) = expr.binding {
                        if record_queries && cur_body_hashes.contains_key((wf.module_index, wf.index)) &&
                            fn_callee_seen.insert((wf.module_index, wf.index)) {
                            fn_callees.push((wf.module_index, wf.index))
                        }
                        if enqueued.insert((wf.module_index, wf.index)) {
                            pending.push_back(DefinitionWork(wf, List<GenericArgument>()))
                        }
                    }
                    if let present(Binding.Construct(p) | Binding.ConstructRefCell(p) | Binding.ResizeWith(_, _, p, _, _)) = expr.binding,
                        seen_prods.insert((p.module_index, p.index)) {
                        prod_queue.push(p)
                    }
                    if let present(p) = expr.product, seen_prods.insert((p.module_index, p.index)) {
                        prod_queue.push(p)
                    }
                }
            }
            let fn_sig = read declarations[owner].functions[id.index]
            if let present(p) = registry.store.product_or_place(fn_sig.result),
                seen_prods.insert((p.module_index, p.index)) {
                prod_queue.push(p)
            }
            for param_ty in fn_sig.parameters.as_slice() {
                if let present(p) = registry.store.product_or_place(param_ty),
                    seen_prods.insert((p.module_index, p.index)) {
                    prod_queue.push(p)
                }
            }
            while let present(p) = prod_queue.pop() {
                if let present(dtor) = declarations[p.module_index].products[p.index].destructor_function {
                    if record_queries && cur_body_hashes.contains_key((dtor.module_index, dtor.index)) &&
                        fn_callee_seen.insert((dtor.module_index, dtor.index)) {
                        fn_callees.push((dtor.module_index, dtor.index))
                    }
                    if enqueued.insert((dtor.module_index, dtor.index)) {
                        pending.push_back(DefinitionWork(dtor, List<GenericArgument>()))
                    }
                }
                for field in product_states[p.module_index][p.index].fields.as_slice() {
                    let ftid = field.field_type.id()
                    if let present(sub) = registry.store.product_of(DataType.Store(ftid)),
                        seen_prods.insert((sub.module_index, sub.index)) {
                        prod_queue.push(sub)
                    }
                }
            }
        }
        if record_queries {
            if let present(cur_h) = cur_body_hashes.get((owner, id.index)) {
                let fn_eligible = eligible_concrete.contains((owner, id.index)) &&
                    !had_side_effects.contains((owner, id.index)) && !had_requests
                let _ = next_functions.insert((owner, id.index),
                    FunctionQueryEntry(*cur_h, fn_eligible, take fn_callees))
            } else if let present(sk) = new_instance_keys.get((owner, id.index)) {
                if !had_side_effects.contains((owner, id.index)) {
                    let _ = next_instances.insert(clone_spec_key(sk),
                        InstanceQueryEntry(take fn_callees, take fn_spec_callees))
                }
            }
        }
        while bodies[owner].len() <= id.index {
            bodies[owner].push(BodyFacts.empty())
            counts[owner].push(0usize)
        }
        bodies[owner][id.index] = take facts
        set_body_state(mut body_states, owner, id.index,
            if is_decl_only_fn { FunctionBodyState.DeclarationOnly } else { FunctionBodyState.Checked })
        counts[owner][id.index] = count
    }
    for owner in 0usize..sources.len() {
        let total = declarations[owner].functions.len()
        while bodies[owner].len() < total {
            bodies[owner].push(BodyFacts.empty())
            counts[owner].push(0usize)
        }
        while body_states[owner].len() < total {
            body_states[owner].push(FunctionBodyState.Deferred)
        }
    }
    phase_time("check bodies", mut clock)
    if !reported.is_empty() { throw several_errors(reported[0usize].error.span) }
    var evaluation_errors = List<CheckError>()
    let values = try constants.eval_nodes.evaluate(sources, constant_items, initializers, recover, mut evaluation_errors)
    for index in 0usize..evaluation_errors.len() {
        record_error(mut reported, evaluation_errors[index], mut detail)
    }
    if !reported.is_empty() { throw several_errors(reported[0usize].error.span) }
    var constant_arrays = List<CheckedConstantArray>()
    var statics = List<(nylon_types.StaticInitializer, Span)>()
    var static_values = List<List<(Scalar, u128)>>()
    for index in 0usize..constant_items.len() {
        let constant = constant_items[index]
        if let ConstantType.StaticScalar(scalar, _) = constant.ty {
            let span = node(source_file(sources, constant.module_index).syntax, constant.initializer).span
            let present(constants.Value.Bits(bits)) = values[index] else { throw unsupported_reason(span, CheckReason.UnsupportedConstantValue) }
            let static_init = if constant.mutable {
                nylon_types.StaticInitializer.MutableScalar(scalar, bits)
            } else {
                nylon_types.StaticInitializer.Scalar(scalar, bits)
            }
            statics.push((static_init, span))
            static_values.push(List<(Scalar, u128)>())
        }
        if let ConstantType.StaticAtomic(scalar, _) = constant.ty {
            let owner = constant.module_index
            let context = Context(source_file(sources, owner), read sources, FunctionId(owner, 0usize), read declarations,
                read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                no_type_arguments.as_slice(), read applications.tuples, read registry)
            let initializer = try atomic_pointer_initializer(context, constant.initializer, scalar)
            statics.push((initializer, node(context.source.syntax, constant.initializer).span))
            static_values.push(List<(Scalar, u128)>())
        }
        if let ConstantType.StaticOptionalCell(annotation, _) = constant.ty {
            let owner = constant.module_index
            let context = Context(source_file(sources, owner), read sources, FunctionId(owner, 0usize), read declarations,
                read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                no_type_arguments.as_slice(), read applications.tuples, read registry)
            let payload = try cell_payload(context, owner, annotation)
            try empty_cell_initializer(context, constant.initializer)
            statics.push((nylon_types.StaticInitializer.EmptyOptionalCell(payload), node(context.source.syntax, constant.initializer).span))
            static_values.push(List<(Scalar, u128)>())
        }
        if let ConstantType.StaticProduct(annotation_id, decl_span, slot) = constant.ty {
            let owner = constant.module_index
            let context = Context(source_file(sources, owner), read sources, FunctionId(owner, 0usize), read declarations,
                read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                no_type_arguments.as_slice(), read applications.tuples, read registry)
            let annotation = node(context.source.syntax, annotation_id)
            if let present(storage) = slot {
                if storage != statics.len() { panic("mutable aggregate static slot is out of order") }
                let dt = try signature_type(registry.store, sources, declarations, product_states,
                    mounts[sources[owner].package_index], libraries, owner, annotation, true, true, false, true)
                let data = try constants.static_storage.static_aggregate(sources, constant_items, initializers, registry.store, index, dt)
                statics.push((nylon_types.StaticInitializer.Aggregate(dt), annotation.span))
                static_values.push(take data)
            }
            let product = if let present(applied) = declarations[owner].product_applications.get(annotation.span.begin) {
                present(*applied)
            } else {
                let head = if annotation.kind.is(NodeKind.TypeApply) { node(context.source.syntax, child(context.source.syntax, annotation, 0u32)) } else { annotation }
                if let success(present(NominalType.Product(found))) = capture annotation_nominal(sources, declarations,
                    mounts[sources[owner].package_index], libraries, owner, head) { present(found) } else { none }
            }
            if !constant.mutable, let present(product) = product {
                let origin = if let present(app) = declarations[product.module_index].products[product.index].application.as_view() { app.origin } else { product }
                let bare_unsafe_cell = if let present(core_root) = libraries.get(b"core".to_vec()),
                    let present(cell) = declared_module(sources, *core_root, b"cell".to_vec()),
                    origin.module_index == cell.index {
                    declarations[origin.module_index].products[origin.index].name.as_slice() == b"UnsafeCell"
                } else { false }
                if !bare_unsafe_cell, let present(pid) = registry.store.product_id_type(product),
                    super.generics.obligations.thread_denied(context, GenericArgument.Store(pid), true) {
                    throw CheckError(CheckPhase.Type, decl_span, "immutable static storage requires a Shareable type")
                }
            }
        }
        if let present(array) = constant.elements {
            var elements = with_capacity<u128>(array.count)
            if array.repeat {
                let present(value) = values[array.start] else { panic("missing evaluated array element") }
                let constants.Value.Bits(bits) = value else {
                    let syntax = read source_file(sources, constant.module_index).syntax
                    throw unsupported_reason(node(syntax, constant_items[array.start].initializer).span, CheckReason.UnsupportedConstantValue)
                }
                for _ in 0usize..array.count { elements.push(bits + 0u128) }
            } else {
                for position in array.start..array.start + array.count {
                    let present(value) = values[position] else { panic("missing evaluated array element") }
                    let constants.Value.Bits(bits) = value else {
                        let syntax = read source_file(sources, constant.module_index).syntax
                        throw unsupported_reason(node(syntax, constant_items[position].initializer).span, CheckReason.UnsupportedConstantValue)
                    }
                    elements.push(bits)
                }
            }
            let span = node(source_file(sources, constant.module_index).syntax, constant.initializer).span
            constant_arrays.push(CheckedConstantArray(index, constant.ty.scalar(), take elements, span, array.static_storage))
        }
    }
    var entry: usize? = none
    if executable {
        let parsed = read source_file(sources, 0).syntax
        let present(main) = declarations[0].names.get(b"main".to_vec()) else {
            let root = try root_node(parsed)
            throw CheckError(CheckPhase.Name, Span(root.span.source, 0, 0), "missing entry function 'main'", CheckReason.MissingEntry)
        }
        let present(index) = declarations[0].definition_ids[*main] else {
            throw CheckError(CheckPhase.Type, node(parsed, declarations[0].function_headers[*main].declaration).span,
                "entry function cannot be generic")
        }
        let function = read declarations[0].functions[index]
        let entry_node = node(parsed, function.declaration)
        let entry_features = super.declaration.source_items.function_target_features(source_file(sources, 0).bytes.as_slice(), parsed, entry_node)
        for feat in entry_features.as_slice() {
            if !super.declaration.source_items.baseline_target_feature(feat.as_slice()) {
                var attr_count = 0u32
                let child_count = entry_node.children.end - entry_node.children.begin
                while attr_count < child_count && node(parsed, child(parsed, entry_node, attr_count)).kind.is(NodeKind.Attribute) {
                    attr_count += 1u32
                }
                throw CheckError(CheckPhase.Feature, super.declaration.source_items.item_keyword_span(parsed, entry_node, attr_count),
                    "hosted entry requires baseline target feature availability")
            }
        }
        if function.error.is_present() {
            throw CheckError(CheckPhase.Effects, node(parsed, function.declaration).span,
                "entry function cannot expose an unhandled typed failure", CheckReason.UnhandledEntryFailure)
        }
        if (!function.result.is_scalar(Scalar.I32) && !function.result.is_scalar(Scalar.Unit)) || !function.parameters.is_empty() {
            throw CheckError(CheckPhase.Type, node(parsed, function.declaration).span, "entry function must have no parameters and return i32 or Unit", CheckReason.InvalidEntry)
        }
        entry = present(index)
    }
    bodies.reverse()
    body_states.reverse()
    product_states.reverse()
    {
        var await_edges = Map<(usize, usize), List<(ProductId, Span)>>()
        var coro_order = List<(usize, usize)>()
        for m in 0usize..declarations.len() {
            let bmod = read bodies[bodies.len() - 1usize - m]
            let src = source_file(sources, m)
            let parsed = read src.syntax
            for fn_idx in 0usize..declarations[m].functions.len() {
                if let present(akind) = declarations[m].async_functions.get(fn_idx),
                    let AsyncKind.Poll(coro_id, _, _, _, _) = *akind,
                    fn_idx < bmod.len() {
                    let key = (coro_id.module_index, coro_id.index)
                    let base_node = bmod[fn_idx].first_node()
                    var edges = List<(ProductId, Span)>()
                    for ei in 0usize..bmod[fn_idx].expression_count() {
                        let nid = NodeId((base_node + ei) as u32)
                        if let present(f) = bmod[fn_idx].expression(nid),
                            let present(Binding.Await(_, fut_id)) = f.binding {
                            let await_n = node(parsed, nid)
                            let err_span = if await_n.kind.is(NodeKind.Await) && await_n.children.end > await_n.children.begin {
                                node(parsed, child(parsed, await_n, 0u32)).span
                            } else { await_n.span }
                            edges.push((fut_id, err_span))
                        }
                    }
                    if !edges.is_empty() {
                        coro_order.push((key.0, key.1))
                        let _ = await_edges.insert(key, take edges)
                    }
                }
            }
        }
        var visited = Set<(usize, usize)>()
        for idx in 0usize..coro_order.len() {
            let start_m = coro_order[idx].0
            let start_i = coro_order[idx].1
            if visited.contains((start_m, start_i)) { continue }
            var active = Set<(usize, usize)>()
            var stack = List<((usize, usize), usize, Span)>()
            stack.push(((start_m, start_i), 0usize, Span(0, 0, 0)))
            let _ = active.insert((start_m, start_i))
            while !stack.is_empty() {
                let top_idx = stack.len() - 1usize
                let cur_m = stack[top_idx].0.0
                let cur_i = stack[top_idx].0.1
                let next_i = stack[top_idx].1
                let has_more = if let present(list) = await_edges.get((cur_m, cur_i)) { next_i < list.len() } else { false }
                if !has_more {
                    let _ = active.remove((cur_m, cur_i))
                    let _ = visited.insert((cur_m, cur_i))
                    let _ = stack.pop()
                    continue
                }
                stack[top_idx].1 = next_i + 1usize
                let (nxt_p, edge_sp) = (*await_edges.get((cur_m, cur_i)).or_panic())[next_i]
                let nxt_m = nxt_p.module_index
                let nxt_i = nxt_p.index
                if active.contains((nxt_m, nxt_i)) {
                    let report_sp = if stack.len() > 1usize { stack[1usize].2 } else { edge_sp }
                    throw CheckError(CheckPhase.Type, report_sp, "recursive async future cycle")
                }
                if !visited.contains((nxt_m, nxt_i)) {
                    let _ = active.insert((nxt_m, nxt_i))
                    stack.push(((nxt_m, nxt_i), 0usize, edge_sp))
                }
            }
        }
    }
    link_all(sources, declarations, libraries, mut registry)
    phase_time("finish", mut clock)
    var result = List<CheckedModule>()
    for scope in take declarations {
        let locals = read counts[result.len()]
        var scope_bodies = bodies.pop().or_panic()
        let scope_states = body_states.pop().or_panic()
        if !values.is_empty() {
            for index in 0usize..scope_bodies.len() {
                scope_bodies[index].resolve_constants(values)
            }
        }
        var functions = take scope.functions
        for index in 0usize..functions.len() { functions[index].local_count = locals[index] }
        var states = product_states.pop().or_panic()
        states.reverse()
        var products = List<Product>()
        for header in take scope.products {
            let state = states.pop().or_panic()
            products.push(Product(header.declaration, take header.name, take state.fields, state.layout,
                header.c_layout, header.copyable, header.visibility.exported(), state.value_eligible, state.read_eligible,
                state.region_field, !header.parameters.is_empty(), header.destructor_function))
        }
        let arrays = if result.is_empty() {
            core.mem.replace(mut constant_arrays, List<CheckedConstantArray>())
        } else { List<CheckedConstantArray>() }
        let storage = if result.is_empty() {
            core.mem.replace(mut statics, List<(nylon_types.StaticInitializer, Span)>())
        } else { List<(nylon_types.StaticInitializer, Span)>() }
        let storage_values = if result.is_empty() {
            core.mem.replace(mut static_values, List<List<(Scalar, u128)>>())
        } else { List<List<(Scalar, u128)>>() }
        let store = if result.is_empty() {
            core.mem.replace(mut registry.store, nylon_types.TypeStore.for_target(sources[0usize].target_facts()))
        } else { nylon_types.TypeStore.for_target(sources[0usize].target_facts()) }
        result.push(CheckedModule(take arrays, take storage, take storage_values, take scope.callables, take functions, take products, take scope.enumerations,
            take scope_bodies, take scope_states, take scope.async_functions, if result.is_empty() { entry } else { none }, take scope.erased_shapes, take store,
            Map<usize, FunctionId>(), take scope.closure_fn_envs))
    }
    if !deferred_helpers.is_empty() && !result.is_empty() {
        for (cidx, owner, dt, init_node, locals) in deferred_helpers.as_slice() {
            var facts = core.mem.replace(mut initializers[cidx], BodyFacts.empty())
            if !values.is_empty() {
                facts.resolve_constants(values)
            }
            let fn_idx = result[owner].functions.len()
            result[owner].functions.push(Function(init_node, init_node, dt, List<DataType>(), false, locals,
                InlineHint.Default, false, false, none, none, none, none, List<usize>()))
            result[owner].bodies.push(take facts)
            result[owner].body_states.push(FunctionBodyState.Checked)
            let _ = result[0usize].constant_helpers.insert(cidx, FunctionId(owner, fn_idx))
        }
    }
    let snapshot_opt: QuerySnapshot? = if record_queries {
        query_stats.instance_hits = reused_spec_keys.len()
        if can_reuse, let present(prev) = queries.snapshot.as_view() {
            for prev_key_ref in prev.functions.keys() {
                let m = prev_key_ref.0
                let fi = prev_key_ref.1
                if m < sources.len() && reusable_lib_pkgs.contains(sources[m].package_index) &&
                    !next_functions.contains_key((m + 0usize, fi + 0usize)),
                    let present(pe) = prev.functions.get((m + 0usize, fi + 0usize)) {
                    let _ = next_functions.insert((m + 0usize, fi + 0usize), clone_fn_entry(pe))
                }
            }
            var spec_carry = List<(usize, bool, usize, List<(usize, usize, usize)>)>()
            for rk in reused_spec_keys.as_slice() {
                spec_carry.push(clone_spec_key(rk))
            }
            var spec_head = 0usize
            while spec_head < spec_carry.len() {
                let sk = clone_spec_key(spec_carry[spec_head])
                spec_head += 1usize
                if next_instances.contains_key(sk) { continue }
                if let present(ie) = prev.instances.get(sk) {
                    for child_sk in ie.spec_callees.as_slice() {
                        if !next_instances.contains_key(child_sk) {
                            spec_carry.push(clone_spec_key(child_sk))
                        }
                    }
                    let _ = next_instances.insert(take sk, clone_inst_entry(ie))
                }
            }
        }
        present(QuerySnapshot(decl_fingerprint, take cur_lib_digests, take next_functions, take next_instances))
    } else { none }
    (take result, take snapshot_opt, query_stats, take reused_fns, take all_instance_keys)
}
