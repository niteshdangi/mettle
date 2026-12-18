import alloc.vec.{ List }
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ DataType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking }
import super.super.super.{ Binding, Body, CheckError, Context, FunctionDeclaration, FunctionId, InherentOwner, ValueType, child, name, node, source_file }
import super.super.super.types.nominal_types.{ signature_type }
import super.super.super.checking.places.{ checked_fact }
import super.super.super.checking.store_support.{ store_product_id }

pub parent fn capture_data_type<region r>(read context: Context<region r>, mut body: Body, value: ValueType): DataType? {
    let store = read context.types.store
    match value {
        ValueType.Integer(slot) => present(DataType.from_scalar(body.integers.known(ValueType.Integer(slot)).or(Scalar.I32))),
        ValueType.Concrete(scalar) => present(DataType.from_scalar(scalar)),
        ValueType.Product(id) => present(store.product_data(id)),
        ValueType.ReadProduct(id) => present(store.place(Pointee.Product(id), PointerAccess.Read)),
        ValueType.MutReceiverResult(id) => present(store.place(Pointee.Product(id), PointerAccess.Mut)),
        ValueType.ReadByteProduct(id) => present(store.read_byte_product(id)),
        ValueType.Enumeration(id) => present(store.enumeration_data(id)),
        ValueType.Optional(payload) => store.find_optional_data(payload),
        ValueType.Outcome(outcome) => store.find_outcome_data(outcome),
        ValueType.Array(array) => store.find_array_data(array),
        ValueType.ByteArray(count) | ValueType.ConstantArray(count) => store.find_array_data(nylon_types.ScalarArray(Scalar.U8, count)),
        ValueType.Store(tid) => present(DataType.Store(tid)),
        ValueType.ByteSlicePointer(acc) => present(store.byte_slice_pointer(acc)),
        ValueType.DoublePointer(access, inner) => {
            let inner_id = store.thin_pointer(inner).id()
            if let present(found) = store.find_thin_pointer(nylon_types.ThinPointer(access, Pointee.Store(inner_id))) {
                present(DataType.Store(found))
            } else { none }
        },
        ValueType.Text(SliceBacking.Temporary(_)) => store.find_text_data(SliceBacking.Anonymous),
        ValueType.Text(b) => store.find_text_data(b),
        ValueType.TrackedSlice(se, b) => store.find_backing_view(b, se),
        ValueType.MutableBytes(b) => store.find_mutable_bytes(b),
        ValueType.RegionProduct(id, b) => store.find_region_product(id, b),
        ValueType.ExclusiveByteDescriptor(id, b) => store.find_exclusive_byte_descriptor(id, b),
        ValueType.ScalarView(sc, m) => present(store.place(Pointee.Scalar(sc), if m { PointerAccess.Mut } else { PointerAccess.Read })),
        ValueType.AtomicPlace(sc) => present(store.read_atomic_pointer(sc)),
        ValueType.AtomicOrdering => present(store.ordering_data()),
        ValueType.VaList => present(store.va_list_data()),
        ValueType.Callable(id) => present(store.callable_data(id)),
        ValueType.Erased(shape) | ValueType.ErasedPointer(_, shape) => present(store.erased_data(shape)),
        ValueType.RawBytePointer(id, _) => present(store.raw_byte_pointer(id)),
        _ => none
    }
}

pub parent fn closure_env_from_value<region r>(read context: Context<region r>, value: ValueType?): (ProductId, FunctionId)? {
    let present(val) = value else { return none }
    let env_opt: ProductId? = match val {
        ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.MutReceiverResult(p) => present(p),
        ValueType.Store(tid) => store_product_id(context, tid),
        _ => none
    }
    let present(env_id) = env_opt else { return none }
    let present(invoke_fn) = context.declarations[env_id.module_index].closure_product_fns.get(env_id.index) else { return none }
    present((env_id, *invoke_fn))
}

// The local or parameter that a name in a local closure's body captured where the closure was defined.
pub parent fn alias_capture_source(read body: Body, id: NodeId): (bool, usize)? {
    let present(fact) = checked_fact(body, id) else { return none }
    match fact.binding {
        present(Binding.Local(index) | Binding.TakeLocal(index) | Binding.MutableAlias(index)) => present((false, index)),
        present(Binding.Parameter(index)) => present((true, index)),
        present(Binding.TakeOwned(parameter, index)) => present((parameter, index)),
        _ => none
    }
}

// A local closure's capture at an argument: its source, value and writability, when the name still
// names that source here, or, for a `take fn` closure, the local it moved the capture into.
pub parent fn alias_capture<region r>(read context: Context<region r>, read body: Body, read spelling: List<u8>, id: NodeId,
    owning: bool): (bool, usize, ValueType?, bool)? {
    let present((parameter, index)) = alias_capture_source(body, id) else { return none }
    if let present(found) = context.resolve(body, spelling) {
        let same = match found.binding {
            Binding.Local(slot) | Binding.MutableAlias(slot) => !parameter && slot == index,
            Binding.Parameter(slot) => parameter && slot == index,
            _ => false
        }
        if same { return present((parameter, index, found.scalar, found.writable)) }
    }
    if !owning { return none }
    let present(fact) = checked_fact(body, id) else { return none }
    present((parameter, index, fact.scalar, true))
}

pub parent fn resolve_deferred_callback_output<region r>(read context: Context<region r>, declaration: FunctionDeclaration,
    out_id: NodeId): DataType throws CheckError {
    let decl_module = declaration.module_index
    let decl_src = source_file(context.sources, decl_module)
    let decl_parsed = read decl_src.syntax
    let decl_bytes = decl_src.bytes.as_slice()
    let decl_mounts = read context.package_mounts[context.sources[decl_module].package_index]
    let out_node = node(decl_parsed, out_id)
    if out_node.kind.is(NodeKind.TypeName) && out_node.children.end - out_node.children.begin == 1u32,
        let success(out_name) = capture name(decl_bytes, decl_parsed, node(decl_parsed, child(decl_parsed, out_node, 0u32))) {
        let header = read context.declarations[decl_module].function_headers[declaration.index]
        if let present(mr) = header.method_receiver {
            if let InherentOwner.Product(recv_prod) = mr.owner {
                if let present(app) = context.declarations[recv_prod.module_index].products[recv_prod.index].application.as_view() {
                    let origin_params = read context.declarations[app.origin.module_index].products[app.origin.index].parameters
                    let limit = if origin_params.len() < app.arguments.len() { origin_params.len() } else { app.arguments.len() }
                    for pi in 0usize..limit {
                        if origin_params[pi].name == out_name {
                            return DataType.Store(app.arguments[pi].id())
                        }
                    }
                }
            } else if let InherentOwner.Enumeration(recv_enum) = mr.owner {
                if let present(app) = context.declarations[recv_enum.module_index].enumerations[recv_enum.index].application.as_view() {
                    let origin_params = read context.declarations[app.origin.module_index].enumerations[app.origin.index].parameters
                    let limit = if origin_params.len() < app.arguments.len() { origin_params.len() } else { app.arguments.len() }
                    for pi in 0usize..limit {
                        if origin_params[pi].name == out_name {
                            return DataType.Store(app.arguments[pi].id())
                        }
                    }
                }
            }
        }
        // Owner parameters bound when the member was materialized (`extend<T> T?`, `extend<K, V> Entry<K, V>`).
        if let present(subs) = context.declarations[decl_module].header_substitutions.get(declaration.index),
            let present(identity) = subs.get(out_name.as_slice().to_vec()) {
            return DataType.Store(identity.id())
        }
    }
    try signature_type(context.types.store, context.sources, context.declarations, context.layouts, decl_mounts,
        context.libraries, decl_module, out_node, true, true, false, true)
}
