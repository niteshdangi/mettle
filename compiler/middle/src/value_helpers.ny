import alloc.vec.{ List }
import core.text.Text
import nylon_foundation.{ Span }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, Expression }
import nylon_ir.{ Block, ExtOp, Operation, Product }
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ CopyPayload, DataType, Pointee, PointerAccess, Scalar, ScalarArray, TypeId }
import nylon_ir.borrow_check.LoanViolation
import super.{ Builder, LoweringError, UnsupportedReason, Value }

pub fn borrow_message(violation: LoanViolation): read Text from static {
    match violation {
        LoanViolation.EscapingStore => "cannot store a view of local storage into caller-owned storage",
        LoanViolation.EscapingResult => "returned view escapes local storage or its declared input sources",
        LoanViolation.ReservationNotActivated => "receiver reservation was not activated on every incoming path",
        LoanViolation.InvalidActivation => "invalid receiver reservation activation",
        LoanViolation.ExclusiveConflict => "access or storage conflicts with a live exclusive loan",
        LoanViolation.ReadConflict => "access or storage conflicts with a live read loan",
        LoanViolation.Limit => "borrow analysis limit exceeded"
    }
}

internal fn child(read parsed: Parsed, parent: SyntaxNode, index: usize): NodeId {
    parsed.children[parent.children.begin as usize + index]
}

internal fn owns_value(read checked: List<CheckedModule>, read types: nylon_types.TypeStore, ty: DataType): bool {
    if let present(id) = types.product_of(ty) {
        let p = read checked[id.module_index].products[id.index]
        return !p.copyable && !(p.layout.is_none() && p.fields.len() == 1usize)
    }
    if let present(id) = types.enumeration_of(ty) {
        return !checked[id.module_index].enumerations[id.index].copyable
    }
    if types.callable_of(ty).is_present() || types.erased_of(ty).is_present() ||
        types.read_byte_product_of(ty).is_present() || types.optional_cell_of(ty).is_present() ||
        types.is_raw_byte_pointer(ty) || types.array_of(ty).is_present() ||
        types.text_backing_of(ty).is_present() || types.mutable_bytes_of(ty).is_present() ||
        types.tracked_slice_of(ty).is_present() || types.exclusive_byte_descriptor_of(ty).is_present() {
        return false
    }
    if let present(payload) = types.optional_payload_of(ty) {
        return owns_value(checked, types, types.copy_value_type(payload))
    }
    if let present(outcome) = types.outcome_of(ty) {
        return owns_value(checked, types, types.effect_value_type(outcome.ok)) || owns_value(checked, types, types.effect_value_type(outcome.err))
    }
    if let present((id, _)) = types.region_product_of(ty) {
        let p = read checked[id.module_index].products[id.index]
        return !p.copyable && !(p.layout.is_none() && p.fields.len() == 1usize)
    }
    let id = ty.id()
    !checked.is_empty() && types.contains(id) && types.needs_drop(id)
}

internal fn store_builtin_scalar(id: TypeId): Scalar? {
    if id.same(TypeId.i32()) { return present(Scalar.I32) }
    if id.same(TypeId.bool()) { return present(Scalar.Bool) }
    if id.same(TypeId.unit()) { return present(Scalar.Unit) }
    if id.same(TypeId.never()) { return present(Scalar.Never) }
    if id.same(TypeId.char()) { return present(Scalar.Char) }
    if id.same(TypeId.u8()) { return present(Scalar.U8) }
    if id.same(TypeId.i8()) { return present(Scalar.I8) }
    if id.same(TypeId.i16()) { return present(Scalar.I16) }
    if id.same(TypeId.i64()) { return present(Scalar.I64) }
    if id.same(TypeId.i128()) { return present(Scalar.I128) }
    if id.same(TypeId.isize()) { return present(Scalar.Isize) }
    if id.same(TypeId.u16()) { return present(Scalar.U16) }
    if id.same(TypeId.u32()) { return present(Scalar.U32) }
    if id.same(TypeId.u64()) { return present(Scalar.U64) }
    if id.same(TypeId.u128()) { return present(Scalar.U128) }
    if id.same(TypeId.usize()) { return present(Scalar.Usize) }
    if id.same(TypeId.f32()) { return present(Scalar.F32) }
    if id.same(TypeId.f64()) { return present(Scalar.F64) }
    none
}

internal fn store_backing_array(size: u64, align: u64): ScalarArray {
    if size == 0u64 { return ScalarArray(Scalar.U8, 1usize) }
    if align >= 16u64 { return ScalarArray(Scalar.U128, ((size + 15u64) / 16u64) as usize) }
    if align >= 8u64 { return ScalarArray(Scalar.U64, ((size + 7u64) / 8u64) as usize) }
    if align >= 4u64 { return ScalarArray(Scalar.U32, ((size + 3u64) / 4u64) as usize) }
    if align >= 2u64 { return ScalarArray(Scalar.U16, ((size + 1u64) / 2u64) as usize) }
    ScalarArray(Scalar.U8, size as usize)
}

internal fn emit_zero_array_place<region r>(mut builder: Builder<region r>, arr: ScalarArray, span: Span): Value throws LoweringError {
    builder.emit(Operation.Integer(arr.element, 0u128), arr.element, span)
    let zero = try builder.pop_value(span)
    let arr_ty = builder.types.array_data(arr)
    builder.emit_value(Operation.RepeatArray(arr, zero.slot), arr_ty, span)
    let rep = try builder.pop_value(span)
    builder.emit_value(Operation.LocalStorage(arr_ty, rep.slot), builder.types.place(Pointee.Array(arr), PointerAccess.Mut), span)
    try builder.pop_value(span)
}

internal fn spill_store_value<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value, span: Span): (Value, u64) throws LoweringError {
    let DataType.Store(id) = value.value_type else { throw LoweringError.Inconsistent(span) }
    if checked.is_empty() || !builder.types.contains(id) { throw LoweringError.Inconsistent(span) }
    let present(lay) = nylon_types.store.layout.object_layout(builder.types, id) else { throw LoweringError.Unsupported(span, UnsupportedReason.LayoutUnavailable) }
    let arr = store_backing_array(lay.size, lay.alignment)
    let place = try emit_zero_array_place(mut builder, arr, span)
    if lay.size > 0u64 {
        builder.emit(Operation.Ext(ExtOp.make(6u8, value.value_type, place.slot, value.slot, 0usize, 2u8)), Scalar.Unit, span)
        let _ = try builder.pop_value(span)
    }
    (place, lay.size)
}

internal fn address_value<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value, span: Span): Value throws LoweringError {
    if builder.types.stored_type(value.value_type).is_present() { return value }
    if builder.types.product_of(value.value_type).is_none() && builder.types.enumeration_of(value.value_type).is_none() &&
        builder.types.byte_slice_pointer_of(value.value_type).is_none() && builder.types.read_atomic_of(value.value_type).is_none() &&
        !builder.types.is_ordering(value.value_type) && builder.types.callable_of(value.value_type).is_none() &&
        builder.types.erased_of(value.value_type).is_none() && builder.types.read_byte_product_of(value.value_type).is_none() &&
        builder.types.optional_cell_of(value.value_type).is_none() && !builder.types.is_raw_byte_pointer(value.value_type) &&
        builder.types.array_of(value.value_type).is_none() && builder.types.optional_payload_of(value.value_type).is_none() &&
        builder.types.outcome_of(value.value_type).is_none() &&
        builder.types.text_backing_of(value.value_type).is_none() && builder.types.mutable_bytes_of(value.value_type).is_none() &&
        builder.types.tracked_slice_of(value.value_type).is_none() && builder.types.region_product_of(value.value_type).is_none() &&
        builder.types.exclusive_byte_descriptor_of(value.value_type).is_none(),
        let DataType.Store(id) = value.value_type {
        let (place, _) = try spill_store_value(mut builder, checked, value, span)
        let ptr_ty = builder.types.ensure_thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Store(id)))
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, ptr_ty, place.slot)), ptr_ty, span)
        return try builder.pop_value(span)
    }
    try builder.address(value, span)
    try builder.pop_value(span)
}

// The borrowed view a branch yields: its own fact's view, or that of a block's tail.
internal fn branch_view(read types: nylon_types.TypeStore, read parsed: Parsed, read expressions: BodyFacts, start: NodeId): DataType? {
    var node = start
    loop {
        if let present(fact) = expressions.expression(node) {
            if let present(view) = fact.view { return present(view) }
            // `optional.or_panic()` on an optional borrow yields the borrow.
            if let present(Binding.OptionalUnwrap(source_id)) = fact.binding,
                let present(source_fact) = expressions.expression(source_id),
                let present(CopyPayload.ReadProduct(product)) = source_fact.optional {
                return present(types.place(Pointee.Product(product), PointerAccess.Read))
            }
        }
        let item = parsed.nodes[node.index as usize]
        if !item.kind.is(NodeKind.Block) || item.children.begin == item.children.end { return none }
        node = parsed.children[(item.children.end - 1u32) as usize]
    }
}

internal fn value_type(mut types: nylon_types.TypeStore, fact: Expression): DataType? {
    if fact.view.is_present() { fact.view }
    else if let present(id) = fact.product { present(types.product_data(id)) }
    else if let present(id) = fact.enumeration { present(types.enumeration_data(id)) }
    else if let present(callable) = fact.callable { present(types.callable_data(callable)) }
    else if let present(pointer) = fact.pointer { present(types.ensure_thin_pointer(pointer)) }
    else if let present(outcome) = fact.outcome { present(types.outcome_data(outcome)) }
    else if let present(payload) = fact.optional { present(types.optional_data(payload)) }
    else if let present(scalar) = fact.scalar { present(DataType.from_scalar(scalar)) }
    else { none }
}
