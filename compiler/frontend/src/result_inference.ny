import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List }
import core.text.{ Text }
import nylon_syntax.{ NodeKind }
import nylon_types.{ DataType, EnumId, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.types.type_registry.{ TypeRegistry, link_all }
import super.declaration.declaration_syntax.{ enumeration }
import super.checking.body_checking.{ infer_body_result }
import super.generics.materialization.closure_envs.{ materialize_escaping_closure }
import super.generics.materialization.defaults.{ materialize_tuple_expr }
import super.{ AsyncKind, CheckError, CheckPhase, Constant, Context, Declarations, FunctionBodyState, FunctionId, GenericArgument, ProductApplications, ProductDemand, ProductState, SourceModule, ValueType, source_file }
import super.syntax_access.{ node }

// With NYLON_TIMINGS set, prints the time since `clock` for one checking phase and restarts it.
pub fn phase_time(read phase: Text, mut clock: std.time.Instant): Unit {
    if std.env.var_os(std.ffi.os_str_from_text("NYLON_TIMINGS")).is_none() { return }
    let millis = clock.elapsed().as_millis()
    std.io.eprint(f"timing: {phase} {millis} ms\n")
    clock = std.time.now()
}

internal fn inferred_result_data(mut registry: TypeRegistry, inferred: ValueType?): DataType? {
    match inferred {
        present(ValueType.Concrete(scalar)) => present(DataType.from_scalar(scalar)),
        present(ValueType.Product(pid)) => present(registry.store.product_data(pid)),
        present(ValueType.Enumeration(eid)) => present(registry.store.enumeration_data(eid)),
        present(ValueType.Optional(payload)) => present(registry.store.optional_data(payload)),
        present(ValueType.Outcome(outcome)) => present(registry.store.outcome_data(outcome)),
        present(ValueType.Array(array)) => present(registry.store.array_data(array)),
        present(ValueType.Text(SliceBacking.Temporary(_))) => present(registry.store.text_data(SliceBacking.Anonymous)),
        present(ValueType.Text(backing)) => present(registry.store.text_data(backing)),
        present(ValueType.MutableBytes(backing)) => present(registry.store.mutable_bytes(backing)),
        present(ValueType.TrackedSlice(element, backing)) => present(registry.store.tracked_slice(element, backing)),
        present(ValueType.ByteArray(_)) => present(registry.store.tracked_slice(SliceElement.Byte, SliceBacking.Static)),
        present(ValueType.RegionProduct(pid, backing)) => present(registry.store.region_product(pid, backing)),
        present(ValueType.ExclusiveByteDescriptor(pid, backing)) => present(registry.store.exclusive_byte_descriptor(pid, backing)),
        present(ValueType.Callable(cid)) => present(registry.store.callable_data(cid)),
        present(ValueType.DoublePointer(access, inner)) => {
            let inner_id = registry.store.thin_pointer(inner).id()
            let mode = if let PointerAccess.Mut = access { nylon_types.store.records.ParameterMode.Mut } else { nylon_types.store.records.ParameterMode.Read }
            present(DataType.Store(registry.store.pointer_type(inner_id, mode)))
        },
        present(ValueType.ByteSlicePointer(access)) => present(registry.store.byte_slice_pointer(access)),
        present(ValueType.Erased(shape)) => present(registry.store.erased_data(shape)),
        present(ValueType.AtomicOrdering) => present(registry.store.ordering_data()),
        present(ValueType.AtomicPlace(sc)) => present(registry.store.read_atomic_pointer(sc)),
        present(ValueType.ReadProduct(pid)) => present(registry.store.place(Pointee.Product(pid), PointerAccess.Read)),
        present(ValueType.MutReceiverResult(pid)) => present(registry.store.place(Pointee.Product(pid), PointerAccess.Mut)),
        present(ValueType.ReadByteProduct(pid)) => present(registry.store.read_byte_product(pid)),
        present(ValueType.RawBytePointer(pid, _)) => present(registry.store.raw_byte_pointer(pid)),
        present(ValueType.ScalarView(sc, m)) => present(registry.store.place(Pointee.Scalar(sc), if m { PointerAccess.Mut } else { PointerAccess.Read })),
        present(ValueType.Store(tid)) => present(if let present(sc) = super.checking.store_support.store_scalar(tid) { DataType.from_scalar(sc) } else { DataType.Store(tid) }),
        _ => none
    }
}

// An `async fn` with no declared result has the type its body yields. Its `Poll` enum was built
// with `Unit`, so the payload is filled in once the body has been inferred.
internal fn infer_async_results(read sources: List<SourceModule>, mut declarations: List<Declarations>, mut product_states: List<List<ProductState>>,
    read constant_items: List<Constant>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut applications: ProductApplications, read library_packages: Set<usize>, mut registry: TypeRegistry): Unit throws CheckError {
    for owner in 0usize..sources.len() {
        if library_packages.contains(sources[owner].package_index) { continue }
        for index in 0usize..declarations[owner].functions.len() {
            var coroutine: ProductId? = none
            var poll: EnumId? = none
            var parameters = List<DataType>()
            if let present(kind) = declarations[owner].async_functions.get(index) {
                match kind {
                    AsyncKind.Poll(found, enumeration, error, params, result) => {
                        if error.is_none() && result.is_scalar(Scalar.Unit) {
                            coroutine = present(found)
                            poll = present(enumeration)
                            for parameter in params.as_slice() { let held = parameter; parameters.push(held) }
                        }
                    },
                    _ => {}
                }
            }
            let present(coroutine_id) = coroutine else { continue }
            let present(poll_id) = poll else { continue }
            let header_index = declarations[owner].parameter_owners[index]
            if header_index >= declarations[owner].function_headers.len() { continue }
            let header = read declarations[owner].function_headers[header_index]
            if header.result.index != header.body.index { continue }
            var demands = List<ProductDemand>()
            let inferred = {
                let arguments = List<GenericArgument>()
                let context = Context(source_file(sources, owner), read sources, FunctionId(owner, index), read declarations,
                    read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                    arguments.as_slice(), read applications.tuples, read registry)
                let function = read declarations[owner].functions[index]
                match capture infer_body_result(context, function.body, function.unsafe_call, mut demands, true) {
                    success(found) => found,
                    failure(_) => none
                }
            }
            let present(output) = inferred_result_data(mut registry, inferred) else { continue }
            if output.is_scalar(Scalar.Unit) { continue }
            let owned = if let present(p) = registry.store.product_of(output) {
                !declarations[p.module_index].products[p.index].copyable
            } else if let present(e) = registry.store.enumeration_of(output) {
                !declarations[e.module_index].enumerations[e.index].copyable
            } else { false }
            declarations[poll_id.module_index].enumerations[poll_id.index].variants[0usize].types[0usize] = output
            declarations[poll_id.module_index].enumerations[poll_id.index].copyable = !owned
            let coroutine_key = coroutine_id.index + 0usize
            let _ = declarations[owner].coroutines.insert(coroutine_key, (FunctionId(owner, index), poll_id, output))
            let _ = declarations[owner].async_functions.insert(index,
                AsyncKind.Poll(coroutine_id, poll_id, none, take parameters, output))
            if let present(poll_type) = registry.store.enumeration_id_type(poll_id) {
                let fields = alloc.vec.from_array([nylon_types.store.records.TypeField.named(b"0", output.id())])
                let variants = alloc.vec.from_array([
                    nylon_types.store.records.VariantType.named(b"Ready", [0u32]),
                    nylon_types.store.records.VariantType.named(b"Pending", List<u32>().as_slice())
                ])
                registry.store.define_enumeration(poll_type, take variants, take fields)
            }
        }
    }
}

// Functions written without a result type take it from their body (the seed's
// inferFunctionResult). Callees may be inferred too, so this repeats until no result changes,
// which reaches the result the seed gets by inferring callees first. A body that cannot be
// checked yet keeps Unit here; checking it for real reports its error.
internal fn infer_results(read sources: List<SourceModule>, mut declarations: List<Declarations>, mut product_states: List<List<ProductState>>,
    read constant_items: List<Constant>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut applications: ProductApplications, read library_packages: Set<usize>, mut registry: TypeRegistry): Set<(usize, usize)> throws CheckError {
    var failed = Set<(usize, usize)>()
    var candidates = List<FunctionId>()
    for owner in 0usize..sources.len() {
        if library_packages.contains(sources[owner].package_index) { continue }
        for index in 0usize..declarations[owner].functions.len() {
            let function = read declarations[owner].functions[index]
            if function.is_c_import() || declarations[owner].async_functions.contains_key(index) { continue }
            let header_index = declarations[owner].parameter_owners[index]
            if header_index >= declarations[owner].function_headers.len() { continue }
            let header = read declarations[owner].function_headers[header_index]
            let header_syntax = read source_file(sources, owner).syntax
            let opaque = node(header_syntax, header.result).kind.is(NodeKind.TypeOpaque)
            if header.body.index != function.body.index || (header.result.index != header.body.index && !opaque) { continue }
            if !function.result.is_scalar(Scalar.Unit) { continue }
            let syntax = read source_file(sources, owner).syntax
            if !node(syntax, function.declaration).kind.is(NodeKind.Function) { continue }
            candidates.push(FunctionId(owner, index))
        }
    }
    // Results start at Never (no value yet), so a call to a function whose result is still being
    // inferred, as in mutual recursion, does not decide the caller's result.
    for id in candidates.as_slice() {
        declarations[id.module_index].functions[id.index].result = DataType.from_scalar(Scalar.Never)
    }
    let max_rounds = candidates.len() * 2usize + 2usize
    // A body whose value is a tuple with no product yet (`fn pair() { (1, 2) }`) is inferred again
    // once the tuple is materialized, as checking it would; those rounds are bounded separately.
    let materialize_limit = candidates.len() * 4usize + 8usize
    var materialized = 0usize
    var round = 0usize
    while !candidates.is_empty() && round < max_rounds {
        round += 1usize
        var changed = false
        var retry = false
        for id in candidates.as_slice() {
            var demands = List<ProductDemand>()
            let inferred = {
                let arguments = List<GenericArgument>()
                let context = Context(source_file(sources, id.module_index), read sources, FunctionId(id.module_index, id.index), read declarations,
                    read product_states, read constant_items, read mounts[sources[id.module_index].package_index], read mounts, read libraries,
                    arguments.as_slice(), read applications.tuples, read registry)
                let function = read declarations[id.module_index].functions[id.index]
                match capture infer_body_result(context, function.body, function.unsafe_call, mut demands) {
                    success(result) => {
                        let _ = failed.remove((id.module_index, id.index))
                        result
                    },
                    failure(_) => {
                        let _ = failed.insert((id.module_index, id.index))
                        none
                    }
                }
            }
            if materialized < materialize_limit {
                let demand = demands.pop()
                match take demand {
                    present(request) => {
                        match take request {
                            ProductDemand.TupleExpr(t_owner, tuple_id, components, span) => {
                                match capture materialize_tuple_expr(sources, mut declarations, mut product_states, mounts, libraries,
                                    mut registry, mut applications, t_owner, tuple_id, components.as_slice(), span) {
                                    success(_) => {
                                        link_all(sources, declarations, libraries, mut registry)
                                        materialized += 1usize
                                        retry = true
                                    },
                                    failure(_) => {}
                                }
                            },
                            ProductDemand.EscapingClosure(declaration, literal, arguments, captures, names, types, result, taking, span) => {
                                match capture materialize_escaping_closure(sources, mut declarations, mut product_states, mounts, libraries,
                                    mut registry, declaration, literal, arguments, captures, names, types, result, taking, span) {
                                    success(_) => {
                                        link_all(sources, declarations, libraries, mut registry)
                                        materialized += 1usize
                                        retry = true
                                    },
                                    failure(_) => {}
                                }
                            },
                            _ => {}
                        }
                    },
                    none => {}
                }
            }
            let inferred_data = inferred_result_data(mut registry, inferred)
            let result = if let present(found) = inferred_data { found } else { DataType.from_scalar(Scalar.Unit) }
            if !declarations[id.module_index].functions[id.index].result.is(result) {
                declarations[id.module_index].functions[id.index].result = result
                changed = true
            }
        }
        if !changed && !retry { break }
        if retry { round -= 1usize }
        if round == max_rounds {
            let first = candidates[0usize]
            let span = node(source_file(sources, first.module_index).syntax, declarations[first.module_index].functions[first.index].declaration).span
            throw CheckError(CheckPhase.Type, span, "cyclic return type inference")
        }
    }
    failed
}

internal fn set_body_state(mut body_states: List<List<FunctionBodyState>>, owner: usize, index: usize, state: FunctionBodyState): Unit {
    while body_states[owner].len() <= index {
        body_states[owner].push(FunctionBodyState.Deferred)
    }
    body_states[owner][index] = state
}
