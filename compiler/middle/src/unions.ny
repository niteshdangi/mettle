import alloc.vec.List
import nylon_foundation.Span
import nylon_frontend.CheckedModule
import nylon_ir.{ ExtOp, Operation }
import nylon_types.{ DataType, PointerAccess, Pointee, ProductId, Scalar, TypeStore }
import super.{ Builder, LoweringError, UnsupportedReason, Value, emit_zero_value, store_backing_array }
import super.patterns.{ field_data_type }

pub parent fn is_union(read types: TypeStore, id: ProductId): bool {
    if let present(tid) = types.product_id_type(id), types.is_product(tid) { types.product(tid).layout.union_type } else { false }
}

fn layout(read types: TypeStore, ty: DataType): (u64, u64)? {
    if let present(scalar) = ty.scalar() {
        let found = scalar.hosted_layout()
        return present((found.size, found.alignment))
    }
    if let present(array) = types.array_of(ty), let present(found) = array.hosted_layout() {
        return present((found.size, found.alignment))
    }
    if types.is_thin_pointer(ty) || types.byte_slice_pointer_of(ty).is_present() { return present((8u64, 8u64)) }
    if let present(found) = nylon_types.store.layout.object_layout(types, ty.id()) { present((found.size, found.alignment)) } else { none }
}

pub parent fn union_backing(mut types: TypeStore, read checked: List<CheckedModule>, id: ProductId, span: Span): DataType? throws LoweringError {
    if !is_union(types, id) { return none }
    let fields = read checked[id.module_index].products[id.index].fields
    if fields.is_empty() { throw LoweringError.Unsupported(span, UnsupportedReason.EmptyUnion) }
    var size = 0u64
    var alignment = 1u64
    for field in fields.as_slice() {
        let ty = try field_data_type(mut types, field.field_type, span)
        let present(storage) = layout(types, ty) else { throw LoweringError.Unsupported(span, UnsupportedReason.LayoutUnavailable) }
        if storage.0 > size { size = storage.0 }
        if storage.1 > alignment { alignment = storage.1 }
    }
    if size == 0u64 { return present(DataType.from_scalar(Scalar.Unit)) }
    let scalar = if size == 1u64 && alignment == 1u64 { present(Scalar.U8) }
        else if size == 2u64 && alignment == 2u64 { present(Scalar.U16) }
        else if size == 4u64 && alignment == 4u64 { present(Scalar.U32) }
        else if size == 8u64 && alignment == 8u64 { present(Scalar.U64) }
        else if size == 16u64 && alignment == 16u64 { present(Scalar.U128) }
        else { none }
    if let present(value) = scalar { present(DataType.from_scalar(value)) }
    else { present(types.array_data(store_backing_array(size, alignment))) }
}

pub parent fn union_field_type(mut types: TypeStore, read checked: List<CheckedModule>, id: ProductId, member: usize, span: Span): DataType throws LoweringError {
    let fields = read checked[id.module_index].products[id.index].fields
    if member >= fields.len() { throw LoweringError.Inconsistent(span) }
    try field_data_type(mut types, fields[member].field_type, span)
}

fn field_place(mut types: TypeStore, ty: DataType, writable: bool, span: Span): DataType throws LoweringError {
    let access = if writable { PointerAccess.Mut } else { PointerAccess.Read }
    if let present(scalar) = ty.scalar() {
        if scalar.has_scalar_storage() { return types.ensure_place(Pointee.Scalar(scalar), access) }
    }
    if let present(id) = types.product_of(ty) { return types.ensure_place(Pointee.Product(id), access) }
    if let present(array) = types.array_of(ty) { return types.ensure_place(Pointee.Array(array), access) }
    if let present(id) = types.enumeration_of(ty) { return types.ensure_place(Pointee.Enumeration(id), PointerAccess.Read) }
    if types.is_word_pointer(ty) {
        return types.ensure_place(Pointee.Store(ty.id()), access)
    }
    if types.is_place(ty) { return ty }
    throw LoweringError.Unsupported(span, UnsupportedReason.UnionFieldPlace)
}

pub parent fn union_place<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, id: ProductId, member: usize,
    base: Value, writable: bool, span: Span): Value throws LoweringError {
    let ty = try union_field_type(mut builder.types, checked, id, member, span)
    let present(backing) = try union_backing(mut builder.types, checked, id, span) else { throw LoweringError.Inconsistent(span) }
    if backing.is_scalar(Scalar.Unit) {
        let target = try field_place(mut builder.types, ty, writable, span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, target, base.slot)), target, span)
        return try builder.pop_value(span)
    }
    let place = try field_place(mut builder.types, backing, writable, span)
    builder.emit_value(Operation.ProjectStorage(id, 0usize, base.slot), place, span)
    let storage = try builder.pop_value(span)
    let target = try field_place(mut builder.types, ty, writable, span)
    if target.is(place) { return storage }
    builder.emit_value(Operation.Ext(ExtOp.make(3u8, target, storage.slot)), target, span)
    try builder.pop_value(span)
}

pub parent fn union_load<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, id: ProductId, member: usize,
    base: Value, span: Span): Value throws LoweringError {
    let ty = try union_field_type(mut builder.types, checked, id, member, span)
    if ty.is_scalar(Scalar.Unit) { builder.emit(Operation.Unit, Scalar.Unit, span); return try builder.pop_value(span) }
    if let present((0u64, _)) = layout(builder.types, ty) { return try emit_zero_value(mut builder, checked, ty, span) }
    let place = try union_place(mut builder, checked, id, member, base, false, span)
    builder.emit_value(Operation.Ext(ExtOp.make(5u8, ty, place.slot)), ty, span)
    try builder.pop_value(span)
}

pub parent fn union_store<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, id: ProductId, member: usize,
    base: Value, value: Value, span: Span): Unit throws LoweringError {
    let ty = try union_field_type(mut builder.types, checked, id, member, span)
    if ty.is_scalar(Scalar.Unit) { return }
    if let present((0u64, _)) = layout(builder.types, ty) { return }
    let place = try union_place(mut builder, checked, id, member, base, true, span)
    builder.emit(Operation.Ext(ExtOp.make(6u8, ty, place.slot, value.slot)), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
}

pub parent fn union_construct<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, id: ProductId, member: usize,
    value: Value, span: Span): Value throws LoweringError {
    let ty = try union_field_type(mut builder.types, checked, id, member, span)
    let present(backing) = try union_backing(mut builder.types, checked, id, span) else { throw LoweringError.Inconsistent(span) }
    if backing.is_scalar(Scalar.Unit) {
        builder.emit_value(Operation.Construct(id, List<usize>()), builder.types.product_data(id), span)
        return try builder.pop_value(span)
    }
    if ty.is(backing) {
        builder.emit_value(Operation.Construct(id, alloc.vec.from_array([value.slot])), builder.types.product_data(id), span)
        return try builder.pop_value(span)
    }
    let zero = try emit_zero_value(mut builder, checked, backing, span)
    if ty.is_scalar(Scalar.Unit) {
        builder.emit_value(Operation.Construct(id, alloc.vec.from_array([zero.slot])), builder.types.product_data(id), span)
        return try builder.pop_value(span)
    }
    let backing_place = try field_place(mut builder.types, backing, true, span)
    builder.emit_value(Operation.LocalStorage(backing, zero.slot), backing_place, span)
    let storage = try builder.pop_value(span)
    let target = try field_place(mut builder.types, ty, true, span)
    builder.emit_value(Operation.Ext(ExtOp.make(3u8, target, storage.slot)), target, span)
    let place = try builder.pop_value(span)
    builder.emit(Operation.Ext(ExtOp.make(6u8, ty, place.slot, value.slot)), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
    let raw = try builder.load(storage, span)
    builder.emit_value(Operation.Construct(id, alloc.vec.from_array([raw.slot])), builder.types.product_data(id), span)
    try builder.pop_value(span)
}
