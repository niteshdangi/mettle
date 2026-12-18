import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_syntax.{ NodeKind }
import nylon_types.{ DataType, EffectPayload, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import nylon_types.TypeIdentity
import super.super.super.{ Body, CheckError, CheckPhase, CheckReason, Context, GenericArgument, GenericBounds, ProductState, ValueType, has_byte_tail, node, unsupported_reason }
import super.super.super.types.nominal_types.{ read_product_type }
import super.super.super.checking.store_support.{ copy_payload_to_store_id, store_scalar, value_type_to_store_id }
import super.call_arguments.{ generic_call_argument }

pub parent fn generic_value_argument(read store: nylon_types.TypeStore, argument: GenericArgument): DataType? {
    match argument {
        GenericArgument.DirectCallback(_) => present(DataType.from_scalar(Scalar.Unit)),
        GenericArgument.Constant(_, _) => none,
        GenericArgument.Store(id) => {
            let ident = TypeIdentity.Store(id)
            if store.identity_is_text(ident) { store.find_text_data(SliceBacking.Anonymous) }
            else if let present(pt) = store.identity_slice_element(ident) {
                if let Pointee.Scalar(Scalar.U8) = pt { store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous) }
                else if let present(se) = SliceElement.from_pointee(pt) { store.find_backing_view(SliceBacking.Anonymous, se) }
                else { none }
            } else { present(DataType.Store(id)) }
        }
    }
}

pub parent fn generic_value_argument_mut(mut store: nylon_types.TypeStore, argument: GenericArgument): DataType? {
    match argument {
        GenericArgument.DirectCallback(_) => present(DataType.from_scalar(Scalar.Unit)),
        GenericArgument.Constant(_, _) => none,
        GenericArgument.Store(id) => {
            let ident = TypeIdentity.Store(id)
            if store.identity_is_text(ident) { present(store.text_data(SliceBacking.Anonymous)) }
            else if let present(pt) = store.identity_slice_element(ident) {
                if let Pointee.Scalar(Scalar.U8) = pt { present(store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)) }
                else if let present(se) = SliceElement.from_pointee(pt) { present(store.backing_view(SliceBacking.Anonymous, se)) }
                else { none }
            } else { present(DataType.Store(id)) }
        }
    }
}

pub parent fn outcome_success_identity(read store: nylon_types.TypeStore, payload: EffectPayload, span: Span): GenericArgument throws CheckError {
    match payload {
        EffectPayload.Value(inner) =>
            if let present(tid) = copy_payload_to_store_id(store, inner) { GenericArgument.Store(tid) } else { throw unsupported_reason(span, CheckReason.UnsupportedGenericOutcome) },
        EffectPayload.Optional(inner) =>
            if let present(dt) = store.find_optional_data(inner) { GenericArgument.Store(dt.id()) } else { throw unsupported_reason(span, CheckReason.UnsupportedGenericOutcome) },
        EffectPayload.BorrowedBytes =>
            if let present(id) = store.find_identity_slice(Pointee.Scalar(Scalar.U8)) { GenericArgument.Store(id.id()) } else { throw unsupported_reason(span, CheckReason.UnsupportedGenericOutcome) },
        EffectPayload.ByteSlicePointer(_) => throw unsupported_reason(span, CheckReason.UnsupportedGenericOutcome)
    }
}

pub parent fn readonly_generic_type(read store: nylon_types.TypeStore, argument: GenericArgument, read layouts: List<List<ProductState>>): DataType? {
    let GenericArgument.Store(id) = argument else { return none }
    let ident = TypeIdentity.Store(id)
    if store.identity_is_text(ident) { return store.find_text_data(SliceBacking.Anonymous) }
    if let present(pt) = store.identity_slice_element(ident) {
        let present(element) = SliceElement.from_pointee(pt) else { return none }
        return store.find_backing_view(SliceBacking.Anonymous, element)
    }
    if store.erased_of(DataType.Store(id)).is_present() || store.optional_payload_of(DataType.Store(id)).is_present() {
        return present(DataType.Store(id))
    }
    if let present(scalar) = store_scalar(id) { return store.as_read_place(DataType.from_scalar(scalar)) }
    if let present(pid) = store.product_of(DataType.Store(id)) {
        let state = read layouts[pid.module_index][pid.index]
        if !state.read_eligible && !state.value_eligible && !has_byte_tail(store, state) && state.layout.is_none() { return none }
        return present(read_product_type(store, pid, state))
    }
    if let present(eid) = store.enumeration_of(DataType.Store(id)) {
        return present(store.place(Pointee.Enumeration(eid), PointerAccess.Read))
    }
    present(DataType.Store(id))
}

pub parent fn readonly_generic_type_mut(mut store: nylon_types.TypeStore, argument: GenericArgument, read layouts: List<List<ProductState>>): DataType? {
    let GenericArgument.Store(id) = argument else { return none }
    let ident = TypeIdentity.Store(id)
    if store.identity_is_text(ident) { return present(store.text_data(SliceBacking.Anonymous)) }
    if let present(pt) = store.identity_slice_element(ident) {
        let present(element) = SliceElement.from_pointee(pt) else { return none }
        return present(store.backing_view(SliceBacking.Anonymous, element))
    }
    readonly_generic_type(store, argument, layouts)
}

pub parent fn mutable_generic_type(read store: nylon_types.TypeStore, argument: GenericArgument, read layouts: List<List<ProductState>>): DataType? {
    let GenericArgument.Store(id) = argument else { return none }
    if let present(pid) = store.product_of(DataType.Store(id)) {
        let state = read layouts[pid.module_index][pid.index]
        if (!state.value_eligible && state.layout.is_none()) || has_byte_tail(store, state) { return none }
        return present(store.place(Pointee.Product(pid), PointerAccess.Mut))
    }
    present(DataType.Store(id))
}

pub parent fn readonly_generic_identity(read store: nylon_types.TypeStore, mut body: Body, value: ValueType): GenericArgument? {
    if let ValueType.Integer(_) = value, body.integers.known(value).is_none() {
        return present(GenericArgument.Store(nylon_types.store.records.TypeId.i32()))
    }
    if let ValueType.TrackedSlice(_, SliceBacking.Temporary(_)) = value { return none }
    if let present(tid) = value_type_to_store_id(store, body.integers, value) {
        present(GenericArgument.Store(tid))
    } else { none }
}

internal fn require_generic_bounds(read bounds: GenericBounds, unsized: bool, is_static: bool, span: Span): Unit throws CheckError {
    if unsized && !bounds.unsized {
        throw CheckError(CheckPhase.Type, span, "generic type argument must be sized")
    }
    if bounds.static_bound.is_present() && !is_static {
        throw CheckError(CheckPhase.Region, span, "viewed source does not outlive the required region")
    }
}

// A result whose application names the body's own parameters (`Wrap<(T, Flag)>`, `ExtractIf<region self, T, A, F>`)
// is deferred as Unit in the template's signature; a specialized body expects that application of its arguments.
internal fn specialized_body_result<region r>(read context: Context<region r>, declared: DataType): DataType {
    if !declared.is_scalar(Scalar.Unit) { return declared }
    let scope = read context.declarations[context.owner.module_index]
    if context.type_arguments.is_empty() && !scope.member_substitutions.contains_key(context.owner.index) { return declared }
    if context.owner.index >= scope.parameter_owners.len() { return declared }
    let origin = scope.parameter_owners[context.owner.index]
    if origin >= scope.function_headers.len() { return declared }
    let parsed = read context.source.syntax
    let annotation = node(parsed, scope.function_headers[origin].result)
    if !annotation.kind.is(NodeKind.TypeApply) { return declared }
    if let success(GenericArgument.Store(tid)) = capture generic_call_argument(context, annotation) {
        let candidate = DataType.Store(tid)
        // An application it cannot resolve comes back as a byte placeholder, which is no result.
        if !candidate.is_scalar(Scalar.U8) && !candidate.is_scalar(Scalar.Unit) &&
            (context.types.store.product_of(candidate).is_present() || context.types.store.enumeration_of(candidate).is_present()) { return candidate }
    }
    declared
}
