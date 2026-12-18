import alloc.vec.List
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ DataType, EnumId, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeIdentity }
import nylon_types.store.records.{ ParameterMode, TypeId }
import nylon_types.TypeStore
import super.super.{ Binding, Body, CheckError, CheckPhase, Context, GenericArgument, IntegerTypes, ValueType, checked_fact, child, node, require_type, ungroup }

internal fn copy_payload_to_pointee(payload: nylon_types.CopyPayload): Pointee? {
    match payload {
        nylon_types.CopyPayload.Scalar(s) => present(Pointee.Scalar(s)),
        nylon_types.CopyPayload.Product(p) | nylon_types.CopyPayload.ReadProduct(p) => present(Pointee.Product(p)),
        nylon_types.CopyPayload.Enumeration(e) | nylon_types.CopyPayload.ReadEnumeration(e) => present(Pointee.Enumeration(e)),
        nylon_types.CopyPayload.Store(id) => present(Pointee.Store(id)),
        nylon_types.CopyPayload.Text | nylon_types.CopyPayload.Callable(_) | nylon_types.CopyPayload.Erased(_) => none
    }
}

internal fn slice_element_to_pointee(element: SliceElement): Pointee? {
    match element {
        SliceElement.Byte => present(Pointee.Scalar(Scalar.U8)),
        SliceElement.Scalar(s) => present(Pointee.Scalar(s)),
        SliceElement.Product(p) => present(Pointee.Product(p)),
        SliceElement.Enumeration(e) => present(Pointee.Enumeration(e)),
        SliceElement.Store(id) => present(Pointee.Store(id)),
        SliceElement.Optional(_) | SliceElement.Text => none
    }
}

internal fn copy_payload_to_store_id(read store: TypeStore, payload: nylon_types.CopyPayload): TypeId? {
    let tid = store.find_copy_payload_type(payload)
    if tid.is_unknown() { none } else { present(tid) }
}

internal fn value_type_to_store_id(read store: TypeStore, read integers: IntegerTypes, value: ValueType): TypeId? {
    match value {
        ValueType.Concrete(s) => present(scalar_to_store(s)),
        ValueType.Integer(_) => present(scalar_to_store(integers.peek_known(value).or(Scalar.I32))),
        ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.ReadByteProduct(p) | ValueType.RegionProduct(p, _) | ValueType.MutReceiverResult(p) => store.product_id_type(p),
        ValueType.Enumeration(e) => store.enumeration_id_type(e),
        ValueType.Optional(cp) => if let present(dt) = store.find_optional_data(cp) { present(dt.id()) } else { none },
        ValueType.Outcome(outcome) => if let present(dt) = store.find_outcome_data(outcome) { present(dt.id()) } else { none },
        ValueType.Erased(shape) => if let present(id) = store.find_identity_erased(shape) { present(id.id()) } else { none },
        ValueType.Text(backing) => if let present(id) = store.find_identity_text() { present(id.id()) }
            else if let present(dt) = store.find_text_data(SliceBacking.Anonymous) { present(dt.id()) }
            else if let present(dt) = store.find_text_data(backing) { present(dt.id()) }
            else { none },
        ValueType.TrackedSlice(se, _) => {
            if let present(pt) = slice_element_to_pointee(se), let present(id) = store.find_identity_slice(pt) {
                present(id.id())
            } else { none }
        },
        ValueType.ByteSlicePointer(_) => if let present(id) = store.find_identity_slice(Pointee.Scalar(Scalar.U8)) { present(id.id()) } else { none },
        ValueType.Array(a) => if let present(dt) = store.find_array_data(a) { present(dt.id()) } else { none },
        ValueType.Store(id) => present(id),
        _ => none
    }
}

internal fn generic_arg_pointee(read store: TypeStore, arg: GenericArgument): Pointee? {
    let GenericArgument.Store(tid) = arg else { return none }
    store.identity_pointee(TypeIdentity.Store(tid))
}

internal fn generic_arg_scalar(arg: GenericArgument): Scalar? {
    let GenericArgument.Store(tid) = arg else { return none }
    store_scalar(tid)
}

internal fn generic_arg_product(read store: TypeStore, arg: GenericArgument): ProductId? {
    let GenericArgument.Store(tid) = arg else { return none }
    store.product_of(DataType.Store(tid))
}

internal fn generic_arg_erased(read store: TypeStore, arg: GenericArgument): usize? {
    let GenericArgument.Store(tid) = arg else { return none }
    store.erased_of(DataType.Store(tid))
}

internal fn generic_arg_is_text(read store: TypeStore, arg: GenericArgument): bool {
    let GenericArgument.Store(tid) = arg else { return false }
    store.is_text_data(DataType.Store(tid))
}

internal fn generic_arg_slice_element(read store: TypeStore, arg: GenericArgument): Pointee? {
    let GenericArgument.Store(tid) = arg else { return none }
    store.identity_slice_element(TypeIdentity.Store(tid))
}

internal fn generic_arg_optional_payload(read store: TypeStore, arg: GenericArgument): nylon_types.CopyPayload? {
    let GenericArgument.Store(tid) = arg else { return none }
    store.optional_payload_of(DataType.Store(tid))
}

internal fn generic_arg_is_slice(read store: TypeStore, arg: GenericArgument): bool {
    let GenericArgument.Store(tid) = arg else { return false }
    store.is_slice(tid)
}

internal fn identity_to_generic_arg<region r>(read context: Context<region r>, identity: TypeIdentity): GenericArgument? {
    if identity.is_unknown() { none } else { present(GenericArgument.Store(identity.id())) }
}

internal fn generic_arg_find_identity<region r>(read context: Context<region r>, argument: GenericArgument): TypeIdentity? {
    if let GenericArgument.Store(id) = argument { present(TypeIdentity.Store(id)) } else { none }
}

internal fn identity_to_value_type<region r>(read context: Context<region r>, identity: TypeIdentity,
    read_noncopy: bool = false): ValueType? {
    let tid = identity.id()
    let store = read context.types.store
    if tid.is_unknown() { return none }
    if store.identity_is_text(identity) { return present(ValueType.Text(SliceBacking.Static)) }
    if let present(shape) = store.identity_erased_shape(identity) { return present(ValueType.Erased(shape)) }
    if let present(elem) = store.identity_slice_element(identity) {
        if let Pointee.Scalar(Scalar.U8) = elem {
            return present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous))
        }
        return if let present(se) = SliceElement.from_pointee(elem) {
            present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
        } else { none }
    }
    if let present(cp) = store.identity_optional_payload(identity) {
        return present(ValueType.Optional(cp))
    }
    if let present(pt) = store.identity_pointee(identity) {
        return match pt {
            Pointee.Scalar(s) => present(ValueType.Concrete(s)),
            Pointee.Product(p) => {
                let copyable = context.declarations[p.module_index].products[p.index].copyable
                present(if read_noncopy && !copyable { ValueType.ReadProduct(p) } else { ValueType.Product(p) })
            },
            Pointee.Enumeration(e) => present(ValueType.Enumeration(e)),
            other => present(ValueType.from_data(store, store.pointee_value_type(other)))
        }
    }
    present(ValueType.Store(tid))
}

internal fn store_scalar(tid: TypeId): Scalar? {
    match tid.index {
        1u32 => present(Scalar.I32),
        2u32 => present(Scalar.Bool),
        3u32 => present(Scalar.Unit),
        4u32 => present(Scalar.Never),
        5u32 => present(Scalar.Char),
        6u32 => present(Scalar.U8),
        7u32 => present(Scalar.I8),
        8u32 => present(Scalar.I16),
        9u32 => present(Scalar.I64),
        10u32 => present(Scalar.I128),
        11u32 => present(Scalar.Isize),
        12u32 => present(Scalar.U16),
        13u32 => present(Scalar.U32),
        14u32 => present(Scalar.U64),
        15u32 => present(Scalar.U128),
        16u32 => present(Scalar.Usize),
        17u32 => present(Scalar.F32),
        18u32 => present(Scalar.F64),
        _ => none
    }
}

internal fn scalar_to_store(scalar: Scalar): TypeId {
    match scalar {
        Scalar.I32 => TypeId.i32(),
        Scalar.Bool => TypeId.bool(),
        Scalar.Unit => TypeId.unit(),
        Scalar.Never => TypeId.never(),
        Scalar.Char => TypeId.char(),
        Scalar.U8 => TypeId.u8(),
        Scalar.I8 => TypeId.i8(),
        Scalar.I16 => TypeId.i16(),
        Scalar.I64 => TypeId.i64(),
        Scalar.I128 => TypeId.i128(),
        Scalar.Isize => TypeId.isize(),
        Scalar.U16 => TypeId.u16(),
        Scalar.U32 => TypeId.u32(),
        Scalar.U64 => TypeId.u64(),
        Scalar.U128 => TypeId.u128(),
        Scalar.Usize => TypeId.usize(),
        Scalar.F32 => TypeId.f32(),
        Scalar.F64 => TypeId.f64()
    }
}

internal fn mode_is_mut(mode: ParameterMode): bool {
    if let ParameterMode.Mut = mode { true } else { false }
}

internal fn mode_is_read(mode: ParameterMode): bool {
    if let ParameterMode.Read = mode { true } else { false }
}

internal fn pointer_access_from_mode(mode: ParameterMode): PointerAccess {
    if mode_is_mut(mode) { PointerAccess.Mut } else { PointerAccess.Read }
}

internal fn value_scalar<region r>(read context: Context<region r>, mut body: Body, ty: ValueType): Scalar? {
    if let ValueType.Store(tid) = ty { return store_scalar(tid) }
    body.integers.known(ty)
}

internal fn value_is_non_scalar<region r>(read context: Context<region r>, ty: ValueType): bool {
    if let ValueType.Store(tid) = ty { return store_scalar(tid).is_none() }
    ty.is_non_scalar()
}

internal fn value_is_owned<region r>(read context: Context<region r>, value: ValueType?): bool {
    match value {
        present(ValueType.Store(tid)) => !context.types.store.is_copy(tid),
        present(ValueType.Optional(nylon_types.CopyPayload.Store(tid))) => !context.types.store.is_copy(tid),
        present(ValueType.Outcome(out)) => {
            let ok_owned = match out.ok {
                nylon_types.EffectPayload.Value(nylon_types.CopyPayload.Store(tid)) | nylon_types.EffectPayload.Optional(nylon_types.CopyPayload.Store(tid)) =>
                    !context.types.store.is_copy(tid),
                _ => context.owns_value(present(ValueType.from_data(context.types.store, context.types.store.effect_value_type(out.ok))))
            }
            let err_owned = match out.err {
                nylon_types.EffectPayload.Value(nylon_types.CopyPayload.Store(tid)) | nylon_types.EffectPayload.Optional(nylon_types.CopyPayload.Store(tid)) =>
                    !context.types.store.is_copy(tid),
                _ => context.owns_value(present(ValueType.from_data(context.types.store, context.types.store.effect_value_type(out.err))))
            }
            ok_owned || err_owned
        },
        _ => context.owns_value(value)
    }
}

internal fn store_product_id<region r>(read context: Context<region r>, tid: TypeId): ProductId? {
    context.types.store.product_of(DataType.Store(tid))
}

internal fn store_enum_id<region r>(read context: Context<region r>, tid: TypeId): EnumId? {
    context.types.store.enumeration_of(DataType.Store(tid))
}

internal fn store_value_type<region r>(read context: Context<region r>, tid: TypeId): ValueType {
    let store = read context.types.store
    let dt = DataType.Store(tid)
    if let present((id, backing)) = store.exclusive_byte_descriptor_of(dt) { return ValueType.ExclusiveByteDescriptor(id, backing) }
    if let present((id, backing)) = store.region_product_of(dt) { return ValueType.RegionProduct(id, backing) }
    if let present((element, backing)) = store.tracked_slice_of(dt) { return ValueType.TrackedSlice(element, backing) }
    if let present(element) = store.slice_element(tid), let present(slice_element) = store.slice_element_from_data(DataType.Store(element)) {
        return ValueType.TrackedSlice(slice_element, SliceBacking.Anonymous)
    }
    if let present(backing) = store.text_backing_of(dt) {
        return if let SliceBacking.Temporary(_) = backing { ValueType.Text(SliceBacking.Anonymous) } else { ValueType.Text(backing) }
    }
    if let present(backing) = store.mutable_bytes_of(dt) { return ValueType.MutableBytes(backing) }
    if let present(array) = store.array_of(dt) { return ValueType.Array(array) }
    if let present(payload) = store.optional_payload_of(dt) { return ValueType.Optional(payload) }
    if let present(outcome) = store.outcome_of(dt) { return ValueType.Outcome(outcome) }
    if store.is_ordering(dt) { return ValueType.AtomicOrdering }
    if store.is_va_list(dt) { return ValueType.VaList }
    if let present(sc) = store.read_atomic_of(DataType.Store(tid)) { return ValueType.AtomicPlace(sc) }
    if let present(acc) = store.byte_slice_pointer_of(DataType.Store(tid)) { return ValueType.ByteSlicePointer(acc) }
    if let present(id) = store.read_byte_product_of(DataType.Store(tid)) { return ValueType.ReadByteProduct(id) }
    if let present(id) = store.raw_byte_pointer_product(DataType.Store(tid)) { return ValueType.RawBytePointer(present(id), none) }
    if store.is_raw_byte_pointer(DataType.Store(tid)) { return ValueType.RawBytePointer(none, none) }
    if let present(id) = store.callable_of(DataType.Store(tid)) { return ValueType.Callable(id) }
    if let present(shape) = store.erased_of(DataType.Store(tid)) { return ValueType.Erased(shape) }
    if store.optional_cell_of(DataType.Store(tid)).is_present() { panic("owned optional cell is an internal storage operand") }
    if let present(sc) = store_scalar(tid) { return ValueType.Concrete(sc) }
    if let present(p) = store_product_id(context, tid) { return ValueType.Product(p) }
    if let present(e) = store_enum_id(context, tid) { return ValueType.Enumeration(e) }
    if store.is_view(tid) {
        let inner = store.view(tid).payload
        if !mode_is_mut(store.view(tid).mode), let present(p) = store_product_id(context, inner) {
            return ValueType.ReadProduct(p)
        }
    }
    ValueType.Store(tid)
}

internal fn store_to_data_type<region r>(read context: Context<region r>, tid: TypeId): DataType {
    if let present(sc) = store_scalar(tid) { return DataType.from_scalar(sc) }
    DataType.Store(tid)
}

internal fn store_is_text<region r>(read context: Context<region r>, tid: TypeId): bool {
    let store = read context.types.store
    let inner = if store.is_view(tid) { store.view(tid).payload } else { tid }
    if store.is_text_data(DataType.Store(inner)) { return true }
    let nm = store.name(inner).as_slice()
    nm == b"Text" || nm == b"core::text::Text"
}

internal fn store_is_bytes<region r>(read context: Context<region r>, tid: TypeId): bool {
    let store = read context.types.store
    let inner = if store.is_view(tid) { store.view(tid).payload } else { tid }
    if let present(el) = store.slice_element(inner), el.same(TypeId.u8()) { return true }
    if let present((el, _)) = store.array_parts(inner), el.same(TypeId.u8()) { return true }
    false
}

internal fn store_deref_info<region r>(read context: Context<region r>, tid: TypeId): (TypeId, bool, bool)? {
    let store = read context.types.store
    if store.is_pointer(tid) {
        let v = read store.pointer(tid)
        return present((v.payload, true, mode_is_mut(v.mode)))
    }
    if store.is_view(tid) {
        let v = read store.view(tid)
        return present((v.payload, false, mode_is_mut(v.mode)))
    }
    if let present((s, acc)) = store.scalar_place(DataType.Store(tid)) {
        return present((DataType.from_scalar(s).id(), false, if let PointerAccess.Mut = acc { true } else { false }))
    }
    if let present((p, acc)) = store.product_place(DataType.Store(tid)) {
        return present((store.product_data(p).id(), false, if let PointerAccess.Mut = acc { true } else { false }))
    }
    if let present((e, acc)) = store.enumeration_place(DataType.Store(tid)) {
        return present((store.enumeration_data(e).id(), false, if let PointerAccess.Mut = acc { true } else { false }))
    }
    none
}

internal fn store_unwrap_view<region r>(read context: Context<region r>, tid: TypeId): (TypeId, bool, bool) {
    let store = read context.types.store
    if store.is_view(tid) {
        let v = read store.view(tid)
        return (v.payload, true, mode_is_mut(v.mode))
    }
    (tid, false, true)
}

internal fn store_index_info<region r>(read context: Context<region r>, tid: TypeId): (TypeId, u64?, bool)? {
    let store = read context.types.store
    let (inner, _, writable) = store_unwrap_view(context, tid)
    if let present((elem, len)) = store.array_parts(inner) {
        return present((elem, present(len), writable))
    }
    if let present(elem) = store.slice_element(inner) {
        return present((elem, none, writable))
    }
    none
}

fn parse_tuple_field_index(read member: [u8]): usize? {
    if member.is_empty() { return none }
    var value = 0usize
    for b in member {
        if b < b'0' || b > b'9' { return none }
        let present(shifted) = value.checked_mul(10usize) else { return none }
        let present(next) = shifted.checked_add((b - b'0') as usize) else { return none }
        value = next
    }
    present(value)
}

internal fn store_field_info<region r>(read context: Context<region r>, tid: TypeId, read member: [u8]): (usize, TypeId, bool)? {
    let store = read context.types.store
    let (inner, _, writable) = store_unwrap_view(context, tid)
    if !store.is_product(inner) { return none }
    let rec = read store.product(inner)
    if store.is_tuple(inner) {
        let present(idx) = parse_tuple_field_index(member) else { return none }
        if idx < rec.components.len() { return present((idx, rec.components[idx], writable)) }
        if idx < rec.fields.len() { return present((idx, rec.fields[idx].ty, writable)) }
        return none
    }
    for i in 0usize..rec.fields.len() {
        if rec.fields[i].name.as_slice() == member {
            return present((i, rec.fields[i].ty, writable))
        }
    }
    none
}

internal fn store_tuple_components<region r>(read context: Context<region r>, tid: TypeId): List<TypeId>? {
    let store = read context.types.store
    let (inner, _, _) = store_unwrap_view(context, tid)
    if !store.is_tuple(inner) { return none }
    let rec = read store.product(inner)
    var out = List<TypeId>()
    if !rec.components.is_empty() {
        for c in rec.components.as_slice() {
            let copied = c
            out.push(copied)
        }
    } else {
        for f in rec.fields.as_slice() {
            let copied = f.ty
            out.push(copied)
        }
    }
    present(take out)
}

internal fn store_enum_variant<region r>(read context: Context<region r>, tid: TypeId, read variant_name: [u8]): (usize, List<TypeId>)? {
    let store = read context.types.store
    let (inner, _, _) = store_unwrap_view(context, tid)
    if !store.is_sum(inner) { return none }
    let rec = read store.product(inner)
    for vi in 0usize..rec.variants.len() {
        if rec.variants[vi].name.as_slice() == variant_name {
            var payloads = List<TypeId>()
            for fi in rec.variants[vi].fields.as_slice() {
                if (fi as usize) < rec.fields.len() {
                    let copied = rec.fields[fi as usize].ty
                    payloads.push(copied)
                }
            }
            return present((vi, take payloads))
        }
    }
    none
}

fn store_erased_compatible(read store: TypeStore, actual: TypeId, expected: TypeId): bool {
    let ae = read store.erased(actual)
    let ee = read store.erased(expected)
    if ae.declaration != ee.declaration { return false }
    if ae.arguments.len() != ee.arguments.len() { return false }
    for i in 0usize..ae.arguments.len() {
        if !store_types_storage_compatible(store, ae.arguments[i], ee.arguments[i]) { return false }
    }
    if ae.associated.len() != ee.associated.len() { return false }
    for i in 0usize..ae.associated.len() {
        let ab = ae.associated[i]
        var matched = false
        for j in 0usize..ee.associated.len() {
            let eb = ee.associated[j]
            if eb.parameter.same(ab.parameter) {
                matched = store_types_storage_compatible(store, ab.argument, eb.argument)
                break
            }
        }
        if !matched { return false }
    }
    true
}

internal fn store_types_storage_compatible(read store: TypeStore, actual: TypeId, expected: TypeId): bool {
    if actual.same(expected) { return true }
    if actual.is_unknown() || expected.is_unknown() { return false }
    if store.is_view(actual) && store.is_view(expected) {
        let av = read store.view(actual)
        let ev = read store.view(expected)
        if mode_is_mut(av.mode) != mode_is_mut(ev.mode) { return false }
        return store_types_storage_compatible(store, av.payload, ev.payload)
    }
    if store.is_pointer(actual) && store.is_pointer(expected) {
        let ap = read store.pointer(actual)
        let ep = read store.pointer(expected)
        if mode_is_mut(ap.mode) != mode_is_mut(ep.mode) { return false }
        return store_types_storage_compatible(store, ap.payload, ep.payload)
    }
    if let present(a_pay) = store.optional_payload(actual),
        let present(e_pay) = store.optional_payload(expected) {
        return store_types_storage_compatible(store, a_pay, e_pay)
    }
    if let present((a_ok, a_err)) = store.outcome_parts(actual),
        let present((e_ok, e_err)) = store.outcome_parts(expected) {
        return store_types_storage_compatible(store, a_ok, e_ok) &&
            store_types_storage_compatible(store, a_err, e_err)
    }
    if store.is_tuple(actual) && store.is_tuple(expected) {
        let ar = read store.product(actual)
        let er = read store.product(expected)
        if ar.components.len() != er.components.len() { return false }
        for i in 0usize..ar.components.len() {
            if !store_types_storage_compatible(store, ar.components[i], er.components[i]) { return false }
        }
        return true
    }
    if let present((a_el, a_len)) = store.array_parts(actual),
        let present((e_el, e_len)) = store.array_parts(expected) {
        return a_len == e_len && store_types_storage_compatible(store, a_el, e_el)
    }
    if let present(a_el) = store.slice_element(actual),
        let present(e_el) = store.slice_element(expected) {
        return store_types_storage_compatible(store, a_el, e_el)
    }
    if store.is_callable(actual) && store.is_callable(expected) {
        let ac = read store.callable(actual)
        let ec = read store.callable(expected)
        if ac.parameters.len() != ec.parameters.len() || ac.variadic != ec.variadic { return false }
        if ac.unsafe_call != ec.unsafe_call || ac.abi.as_slice() != ec.abi.as_slice() { return false }
        if !store_types_storage_compatible(store, ac.result, ec.result) { return false }
        if !ac.error.is_unknown() || !ec.error.is_unknown() {
            if ac.error.is_unknown() || ec.error.is_unknown() { return false }
            if !store_types_storage_compatible(store, ac.error, ec.error) { return false }
        }
        for i in 0usize..ac.parameters.len() {
            if ac.parameters[i].mode.ordinal() != ec.parameters[i].mode.ordinal() { return false }
            if !store_types_storage_compatible(store, ac.parameters[i].ty, ec.parameters[i].ty) { return false }
        }
        return true
    }
    if store.is_erased(actual) && store.is_erased(expected) {
        return store_erased_compatible(store, actual, expected)
    }
    false
}

internal fn store_types_compatible(read store: TypeStore, actual: TypeId, expected: TypeId): bool {
    if actual.same(expected) { return true }
    if actual.same(TypeId.never()) { return true }
    if actual.is_unknown() || expected.is_unknown() { return false }
    if store.is_view(expected) {
        let ev = read store.view(expected)
        if store.is_view(actual) {
            let av = read store.view(actual)
            if mode_is_mut(ev.mode) {
                if !mode_is_mut(av.mode) { return false }
                if store_types_storage_compatible(store, av.payload, ev.payload) { return true }
                if let present((a_el, _)) = store.array_parts(av.payload),
                    let present(e_el) = store.slice_element(ev.payload) {
                    return store_types_storage_compatible(store, a_el, e_el)
                }
                return false
            }
            return store_types_compatible(store, av.payload, ev.payload)
        }
        if !mode_is_mut(ev.mode) {
            return store_types_compatible(store, actual, ev.payload)
        }
        return false
    }
    if store.is_pointer(actual) && store.is_pointer(expected) {
        let ap = read store.pointer(actual)
        let ep = read store.pointer(expected)
        if mode_is_mut(ep.mode) && !mode_is_mut(ap.mode) { return false }
        if let present(Scalar.Usize) = store_scalar(ep.payload), store.is_pointer(ap.payload) { return true }
        return store_types_storage_compatible(store, ap.payload, ep.payload)
    }
    if let present(e_pay) = store.optional_payload(expected) {
        if let present(a_pay) = store.optional_payload(actual) {
            return store_types_compatible(store, a_pay, e_pay)
        }
        return store_types_compatible(store, actual, e_pay)
    }
    if let present((a_ok, a_err)) = store.outcome_parts(actual),
        let present((e_ok, e_err)) = store.outcome_parts(expected) {
        return store_types_compatible(store, a_ok, e_ok) && store_types_compatible(store, a_err, e_err)
    }
    if store.is_tuple(actual) && store.is_tuple(expected) {
        let ar = read store.product(actual)
        let er = read store.product(expected)
        if ar.components.len() != er.components.len() { return false }
        for i in 0usize..ar.components.len() {
            if !store_types_compatible(store, ar.components[i], er.components[i]) { return false }
        }
        return true
    }
    if let present((a_el, a_len)) = store.array_parts(actual) {
        if let present((e_el, e_len)) = store.array_parts(expected) {
            return a_len == e_len && store_types_storage_compatible(store, a_el, e_el)
        }
        if let present(e_el) = store.slice_element(expected) {
            return store_types_storage_compatible(store, a_el, e_el)
        }
    }
    if let present(a_el) = store.slice_element(actual),
        let present(e_el) = store.slice_element(expected) {
        return store_types_storage_compatible(store, a_el, e_el)
    }
    if store.is_callable(actual) && store.is_callable(expected) {
        let ac = read store.callable(actual)
        let ec = read store.callable(expected)
        if ac.parameters.len() != ec.parameters.len() || ac.variadic != ec.variadic { return false }
        if ac.unsafe_call && !ec.unsafe_call { return false }
        if !store_types_compatible(store, ac.result, ec.result) { return false }
        if !ac.error.is_unknown() || !ec.error.is_unknown() {
            if ac.error.is_unknown() || ec.error.is_unknown() { return false }
            if !store_types_compatible(store, ac.error, ec.error) { return false }
        }
        for i in 0usize..ac.parameters.len() {
            if ac.parameters[i].mode.ordinal() != ec.parameters[i].mode.ordinal() { return false }
            if !store_types_compatible(store, ec.parameters[i].ty, ac.parameters[i].ty) { return false }
        }
        return true
    }
    if store.is_erased(actual) && store.is_erased(expected) {
        return store_erased_compatible(store, actual, expected)
    }
    false
}

fn store_matches_legacy<region r>(read context: Context<region r>, mut body: Body,
    tid: TypeId, legacy: ValueType, store_is_expected: bool): bool {
    let store = read context.types.store
    if let present(sc) = store_scalar(tid) {
        return if store_is_expected {
            body.integers.unify(legacy, ValueType.Concrete(sc))
        } else {
            body.integers.unify(ValueType.Concrete(sc), legacy)
        }
    }
    if let ValueType.Concrete(sc) = legacy {
        let sc_tid = scalar_to_store(sc)
        return if store_is_expected {
            store_types_compatible(store, sc_tid, tid)
        } else {
            store_types_compatible(store, tid, sc_tid)
        }
    }
    if let ValueType.Integer(_) = legacy {
        if let present(sc) = body.integers.known(legacy) {
            let sc_tid = scalar_to_store(sc)
            return if store_is_expected {
                store_types_compatible(store, sc_tid, tid)
            } else {
                store_types_compatible(store, tid, sc_tid)
            }
        }
        if store_is_expected, let present(e_pay) = store.optional_payload(tid),
            let present(sc) = store_scalar(e_pay), sc.integer_width() != 0u32 {
            return body.integers.unify(legacy, ValueType.Concrete(sc))
        }
        if store_is_expected && store.is_view(tid) && !mode_is_mut(store.view(tid).mode),
            let present(sc) = store_scalar(store.view(tid).payload), sc.integer_width() != 0u32 {
            return body.integers.unify(legacy, ValueType.Concrete(sc))
        }
        return false
    }
    if store_is_expected, let present(e_pay) = store.optional_payload(tid) {
        if let ValueType.Optional(cp) = legacy {
            return store_unify(context, mut body, ValueType.from_data(context.types.store, context.types.store.copy_value_type(cp)), ValueType.Store(e_pay))
        }
        if store_unify(context, mut body, legacy, ValueType.Store(e_pay)) { return true }
    }
    if !store_is_expected, let ValueType.Optional(cp) = legacy {
        if let present(a_pay) = store.optional_payload(tid) {
            return store_unify(context, mut body, ValueType.Store(a_pay), ValueType.from_data(context.types.store, context.types.store.copy_value_type(cp)))
        }
        if store_unify(context, mut body, ValueType.Store(tid), ValueType.from_data(context.types.store, context.types.store.copy_value_type(cp))) { return true }
    }
    match legacy {
        ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.MutReceiverResult(p) | ValueType.RegionProduct(p, _) | ValueType.ReadByteProduct(p) => {
            if let present(p_tid) = context.types.product_type(p) {
                let is_read_legacy = if let ValueType.ReadProduct(_) | ValueType.ReadByteProduct(_) = legacy { true } else { false }
                let (inner, was_view, is_mut) = store_unwrap_view(context, tid)
                if store_is_expected {
                    if was_view && is_mut && is_read_legacy { return false }
                    return store_types_compatible(store, p_tid, inner)
                } else {
                    return store_types_compatible(store, inner, p_tid)
                }
            }
            false
        },
        ValueType.Enumeration(e) => {
            if let present(e_tid) = context.types.enumeration_type(e) {
                let (inner, _, _) = store_unwrap_view(context, tid)
                return if store_is_expected {
                    store_types_compatible(store, e_tid, inner)
                } else {
                    store_types_compatible(store, inner, e_tid)
                }
            }
            false
        },
        ValueType.Outcome(out) => {
            if let present((ok_tid, err_tid)) = store.outcome_parts(tid) {
                let ok_v = ValueType.from_data(context.types.store, context.types.store.effect_value_type(out.ok))
                let err_v = ValueType.from_data(context.types.store, context.types.store.effect_value_type(out.err))
                return if store_is_expected {
                    store_unify(context, mut body, ok_v, ValueType.Store(ok_tid)) &&
                    store_unify(context, mut body, err_v, ValueType.Store(err_tid))
                } else {
                    store_unify(context, mut body, ValueType.Store(ok_tid), ok_v) &&
                    store_unify(context, mut body, ValueType.Store(err_tid), err_v)
                }
            }
            false
        },
        ValueType.Array(arr) => {
            let (inner, _, _) = store_unwrap_view(context, tid)
            if let present((el_tid, len)) = store.array_parts(inner) {
                return len == arr.count as u64 &&
                    store_matches_legacy(context, mut body, el_tid, ValueType.Concrete(arr.element), store_is_expected)
            }
            if store_is_expected, let present(el_tid) = store.slice_element(inner) {
                return store_matches_legacy(context, mut body, el_tid, ValueType.Concrete(arr.element), true)
            }
            false
        },
        ValueType.DoublePointer(acc, inner_ptr) => {
            if !store.is_pointer(tid) { return false }
            let vp = read store.pointer(tid)
            let acc_mut = if let PointerAccess.Mut = acc { true } else { false }
            if store_is_expected {
                if mode_is_mut(vp.mode) && !acc_mut { return false }
            } else {
                if acc_mut && !mode_is_mut(vp.mode) { return false }
            }
            if store_is_expected, let present(Scalar.Usize) = store_scalar(vp.payload) { return true }
            if !store.is_pointer(vp.payload) { return false }
            let inner_tid = context.types.store.thin_pointer(inner_ptr).id()
            if store_is_expected {
                store_types_storage_compatible(store, inner_tid, vp.payload)
            } else {
                store_types_storage_compatible(store, vp.payload, inner_tid)
            }
        },
        ValueType.ByteSlicePointer(acc) => {
            if !store.is_pointer(tid) { return false }
            let vp = read store.pointer(tid)
            if !store_is_bytes(context, vp.payload) { return false }
            let acc_mut = if let PointerAccess.Mut = acc { true } else { false }
            if store_is_expected { !mode_is_mut(vp.mode) || acc_mut } else { !acc_mut || mode_is_mut(vp.mode) }
        },
        ValueType.Text(_) => store_is_text(context, tid),
        ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.ByteArray(_) => store_is_bytes(context, tid),
        ValueType.MutableBytes(_) => {
            if !store_is_bytes(context, tid) { return false }
            if !store_is_expected && store.is_view(tid) && !mode_is_mut(store.view(tid).mode) { return false }
            true
        },
        ValueType.TrackedSlice(se, _) => {
            let (inner, _, _) = store_unwrap_view(context, tid)
            if let present(el_tid) = store.slice_element(inner) {
                let se_v = ValueType.from_data(context.types.store, context.types.store.slice_element_value_type(se))
                return if store_is_expected {
                    store_unify(context, mut body, se_v, ValueType.Store(el_tid))
                } else {
                    store_unify(context, mut body, ValueType.Store(el_tid), se_v)
                }
            }
            false
        },
        ValueType.Erased(expected_shape) => {
            let (inner, _, _) = store_unwrap_view(context, tid)
            if let present(shape) = super.erasure.store_erased_shape(context, inner) { shape == expected_shape } else { false }
        },
        ValueType.Callable(cid) => {
            if !store.is_callable(tid) { return false }
            let sc = read store.callable(tid)
            let sig = read context.declarations[0usize].callables[cid]
            if sc.parameters.len() != sig.parameters.len() { return false }
            let expected_res = if let present(out) = sig.outcome { ValueType.Outcome(out) } else { ValueType.from_data(context.types.store, sig.result) }
            if !store_unify(context, mut body, expected_res, ValueType.Store(sc.result)) { return false }
            for i in 0usize..sig.parameters.len() {
                if !store_unify(context, mut body, ValueType.from_data(context.types.store, sig.parameters[i]), ValueType.Store(sc.parameters[i].ty)) {
                    return false
                }
            }
            true
        },
        ValueType.ScalarView(sc, mutable) => {
            if let present((pointee, is_ptr, is_mut)) = store_deref_info(context, tid), !is_ptr,
                let present(pt_sc) = store_scalar(pointee), pt_sc.is(sc) {
                return if store_is_expected { !is_mut || mutable } else { !mutable || is_mut }
            }
            false
        },
        ValueType.RawBytePointer(_, _) => {
            if store.is_raw_byte_pointer(DataType.Store(tid)) { return true }
            if let present(pt) = store.thin_pointer_parts(tid) {
                let is_read = if let PointerAccess.Read = pt.access { true } else { false }
                return is_read && pt.is_scalar_pointee(Scalar.U8)
            }
            false
        },
        _ => false
    }
}

fn effect_is_store(e: nylon_types.EffectPayload): bool {
    match e {
        nylon_types.EffectPayload.Value(nylon_types.CopyPayload.Store(_)) | nylon_types.EffectPayload.Optional(nylon_types.CopyPayload.Store(_)) => true,
        _ => false
    }
}

internal fn store_unify<region r>(read context: Context<region r>, mut body: Body,
    actual: ValueType, expected: ValueType): bool {
    if body.integers.unify(actual, expected) { return true }
    if let ValueType.Store(a) = actual {
        if let ValueType.Store(e) = expected { return store_types_compatible(context.types.store, a, e) }
        return store_matches_legacy(context, mut body, a, expected, false)
    }
    if let ValueType.Store(e) = expected {
        return store_matches_legacy(context, mut body, e, actual, true)
    }
    if let ValueType.Optional(a_cp) = actual, let ValueType.Optional(e_cp) = expected {
        if let nylon_types.CopyPayload.Store(a) = a_cp {
            return store_unify(context, mut body, ValueType.Store(a), ValueType.from_data(context.types.store, context.types.store.copy_value_type(e_cp)))
        }
        if let nylon_types.CopyPayload.Store(e) = e_cp {
            return store_unify(context, mut body, ValueType.from_data(context.types.store, context.types.store.copy_value_type(a_cp)), ValueType.Store(e))
        }
    }
    if let ValueType.TrackedSlice(a_se, a_backing) = actual, let ValueType.TrackedSlice(e_se, e_backing) = expected {
        let a_norm = context.types.store.normalize_slice_element(a_se)
        let e_norm = context.types.store.normalize_slice_element(e_se)
        // An unspecified expected region accepts a slice of any region: it only forgets where the view lives.
        let backing_matches = a_backing.is(e_backing) || e_backing.is(SliceBacking.Anonymous)
        if !backing_matches { return false }
        if a_norm.is(e_norm) { return true }
        if let SliceElement.Store(a) = a_norm {
            return store_unify(context, mut body, ValueType.Store(a), ValueType.from_data(context.types.store, context.types.store.slice_element_value_type(e_norm)))
        }
        if let SliceElement.Store(e) = e_norm {
            return store_unify(context, mut body, ValueType.from_data(context.types.store, context.types.store.slice_element_value_type(a_norm)), ValueType.Store(e))
        }
    }
    false
}

fn involves_store(ty: ValueType): bool {
    match ty {
        ValueType.Store(_) => true,
        ValueType.Optional(nylon_types.CopyPayload.Store(_)) => true,
        ValueType.TrackedSlice(SliceElement.Store(_), _) => true,
        ValueType.Outcome(out) => effect_is_store(out.ok) || effect_is_store(out.err),
        _ => false
    }
}

internal fn require_value_type<region r>(read context: Context<region r>, mut body: Body,
    value: ValueType?, expected: ValueType, span: Span): Unit throws CheckError {
    let present(actual) = value else { return }
    if store_unify(context, mut body, actual, expected) { return }
    if involves_store(actual) || involves_store(expected) {
        throw CheckError(CheckPhase.Type, span, "value does not match the expected type")
    }
    try require_type(context.types.store, mut body, value, expected, span)
}

internal fn store_cast_allowed<region r>(read context: Context<region r>, source: TypeId, target: TypeId): bool {
    if source.same(target) { return true }
    let store = read context.types.store
    if let present(src_sc) = store_scalar(source), let present(dst_sc) = store_scalar(target) {
        let src_num = src_sc.integer_width() != 0u32 || src_sc.is_float()
        let dst_num = dst_sc.integer_width() != 0u32 || dst_sc.is_float()
        if src_num && dst_num { return true }
        if src_sc.is(Scalar.Bool) && dst_sc.integer_width() != 0u32 { return true }
        if src_sc.is(Scalar.Char) && dst_sc.integer_width() != 0u32 { return true }
        if src_sc.is(Scalar.U8) && dst_sc.is(Scalar.Char) { return true }
        return false
    }
    if store.is_pointer(source) {
        if store.is_pointer(target) { return true }
        if let present(dst_sc) = store_scalar(target), dst_sc.is(Scalar.Usize) || dst_sc.is(Scalar.Isize) { return true }
        return false
    }
    if store.is_pointer(target) {
        if let present(src_sc) = store_scalar(source), src_sc.is(Scalar.Usize) || src_sc.is(Scalar.Isize) { return true }
        return false
    }
    if store.is_sum(source) && !store.is_optional(source) && !store.is_outcome(source) {
        if let present(dst_sc) = store_scalar(target), dst_sc.integer_width() != 0u32 {
            let rec = read store.product(source)
            var fieldless = true
            for v in rec.variants.as_slice() {
                if !v.fields.is_empty() { fieldless = false; break }
            }
            return fieldless
        }
    }
    false
}

internal fn store_pointer_cast_allowed<region r>(read context: Context<region r>, source: TypeId, target: TypeId): bool {
    let store = read context.types.store
    if !store.is_pointer(source) || !store.is_pointer(target) { return false }
    let source_metadata = store.pointer_metadata(store.pointer(source).payload)
    let target_metadata = store.pointer_metadata(store.pointer(target).payload)
    let target_thin = if let nylon_types.store.records.PointerMetadata.None = target_metadata { true } else { false }
    target_thin || source_metadata as u32 == target_metadata as u32
}

internal fn store_generic_arg<region r>(read context: Context<region r>, tid: TypeId): GenericArgument {
    GenericArgument.Store(tid)
}

internal fn is_mutable_slice_value<region r>(read context: Context<region r>, read body: Body, expr_id: NodeId, actual: ValueType): bool {
    match actual {
        ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(PointerAccess.Mut) => true,
        ValueType.TrackedSlice(_, _) => {
            let parsed = read context.source.syntax
            let unwrapped = ungroup(parsed, expr_id)
            let un = node(parsed, unwrapped)
            let bytes = context.source.bytes.as_slice()
            // `mut base[a..b]` borrows the indexed slice mutably: look through the `mut`.
            let through_mut = if un.kind.is(NodeKind.Unary) && un.children.end > un.children.begin && un.span.end - un.span.begin >= 3u32 &&
                read bytes[un.span.begin as usize..un.span.begin as usize + 3usize] == b"mut" {
                body.mut_slice_nodes.contains(ungroup(parsed, child(parsed, un, 0u32)).index)
            } else { false }
            if through_mut || body.mut_slice_nodes.contains(unwrapped.index) { true }
            else if let present(rf) = checked_fact(body, unwrapped) {
                match rf.binding {
                    present(Binding.Ext(39u8, _, _, _, _)) => true,
                    present(Binding.Local(slot)) => body.mut_slice_locals.contains(slot),
                    // A `mut xs: [T]` parameter is typed as the tracked slice of `read xs: [T]`.
                    present(Binding.Parameter(slot)) => !body.required_constant && context.declared_mut_parameter(slot),
                    _ => false
                }
            } else { false }
        },
        ValueType.Store(tid) => {
            let dt = DataType.Store(tid)
            if context.types.store.mutable_bytes_of(dt).is_present() { true }
            else if let present(PointerAccess.Mut) = context.types.store.byte_slice_pointer_of(dt) { true }
            else {
                let (inner, is_view, is_mut_view) = store_unwrap_view(context, tid)
                if is_view && is_mut_view && context.types.store.is_slice(inner) { true }
                else if context.types.store.is_slice(inner) {
                    let parsed = read context.source.syntax
                    let unwrapped = ungroup(parsed, expr_id)
                    let un = node(parsed, unwrapped)
                    let bytes = context.source.bytes.as_slice()
                    let through_mut = if un.kind.is(NodeKind.Unary) && un.children.end > un.children.begin && un.span.end - un.span.begin >= 3u32 &&
                        read bytes[un.span.begin as usize..un.span.begin as usize + 3usize] == b"mut" {
                        body.mut_slice_nodes.contains(ungroup(parsed, child(parsed, un, 0u32)).index)
                    } else { false }
                    if through_mut || body.mut_slice_nodes.contains(unwrapped.index) { true }
                    else if let present(rf) = checked_fact(body, unwrapped) {
                        match rf.binding {
                            present(Binding.Ext(39u8, _, _, _, _)) => true,
                            present(Binding.Local(slot)) => body.mut_slice_locals.contains(slot),
                            _ => false
                        }
                    } else { false }
                } else { false }
            }
        },
        _ => false
    }
}
