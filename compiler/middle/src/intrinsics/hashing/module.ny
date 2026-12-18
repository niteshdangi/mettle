import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_frontend.{ CheckedModule }
import nylon_ir.{ Arithmetic, Comparison, ExtOp, FunctionId, Operation, Terminator }
import nylon_types.{ DataType, FieldType, Pointee, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement }
import super.super.{ Builder, LoweringError, UnsupportedReason, Value, owns_value, value_type }
import super.super.patterns.{ field_data_type }
import alloc.vec.{ with_capacity }
import nylon_types.{ CopyPayload, PointerAccess }
import super.super.{ spill_store_value, store_builtin_scalar }
import super.super.places.{ lower_read_slice_element }


// Structural hashing feeds the hasher exactly the bytes the library `Hash`
// impls in core.hash (and List, String) feed it, so native-built and seed-built
// code agree: scalars at their own width, little-endian, with usize/isize
// widened to 8 bytes (`write_usize`); bool as one byte; char as four.
// `wf` is normally the hasher's `write(bytes)`. A scalar `write_uN` writer is
// only chosen for a scalar receiver of that width, where calling it is exact.
// Never starts a block, so callers' values stay valid across it.
fn emit_hash_scalar<region r>(mut builder: Builder<region r>, wf: FunctionId, wf_param: DataType, state_place: Value, raw_val: Value, span: Span): Unit throws LoweringError {
    let present(raw_sc) = raw_val.value_type.scalar() else { throw LoweringError.Inconsistent(span) }
    var sc = raw_sc
    var v = raw_val
    if sc.is(Scalar.Unit) || sc.is(Scalar.Never) { return }
    if sc.is(Scalar.Bool) {
        builder.emit(Operation.Cast(Scalar.Bool, Scalar.U8, v.slot), Scalar.U8, span)
        v = try builder.pop_value(span)
        sc = Scalar.U8
    } else if sc.is(Scalar.Char) {
        builder.emit(Operation.Cast(Scalar.Char, Scalar.U32, v.slot), Scalar.U32, span)
        v = try builder.pop_value(span)
        sc = Scalar.U32
    } else if sc.is(Scalar.F32) || sc.is(Scalar.F64) {
        let bits = if sc.is(Scalar.F32) { Scalar.U32 } else { Scalar.U64 }
        builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.from_scalar(bits), v.slot)), bits, span)
        v = try builder.pop_value(span)
        sc = bits
    }
    if wf_param.is_scalar(sc) {
        builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, v.slot])), DataType.from_scalar(Scalar.Unit), span)
        let _ = try builder.pop_value(span)
        return
    }
    if !builder.types.is_byte_view_data(wf_param) {
        // A scalar writer of another width: the frontend only pairs these with
        // scalar receivers, so this is a last resort that converts the value.
        let present(wf_sc) = wf_param.scalar() else { throw LoweringError.Unsupported(span, UnsupportedReason.HashWriterScalar) }
        builder.emit(Operation.Cast(sc, wf_sc, v.slot), wf_sc, span)
        let arg = try builder.pop_value(span)
        builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, arg.slot])), DataType.from_scalar(Scalar.Unit), span)
        let _ = try builder.pop_value(span)
        return
    }
    if sc.is(Scalar.Usize) || sc.is(Scalar.Isize) {
        builder.emit(Operation.Cast(sc, Scalar.U64, v.slot), Scalar.U64, span)
        v = try builder.pop_value(span)
        sc = Scalar.U64
    }
    let width = sc.integer_width()
    if width == 0u32 { throw LoweringError.Unsupported(span, UnsupportedReason.HashZeroWidth) }
    // Byte-swapped big-endian bytes are the little-endian bytes.
    let ordered = if width == 8u32 { v } else {
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), v.slot, 0usize, 0usize, 2u8)), sc, span)
        try builder.pop_value(span)
    }
    let arr_ty = builder.types.array_data(ScalarArray(Scalar.U8, (width / 8u32) as usize))
    builder.emit_value(Operation.IntegerBigEndianBytes(sc, ordered.slot), arr_ty, span)
    let arr = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let z = try builder.pop_value(span)
    let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
    builder.emit_value(Operation.SliceRange(arr.slot, z.slot, none, false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
    let bytes = try builder.pop_value(span)
    builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, bytes.slot])), DataType.from_scalar(Scalar.Unit), span)
    let _ = try builder.pop_value(span)
}

// Writes a constant of scalar `sc` (a tag, a length or a terminator byte).
fn emit_hash_constant<region r>(mut builder: Builder<region r>, wf: FunctionId, wf_param: DataType, state_place: Value, sc: Scalar, bits: u128, span: Span): Unit throws LoweringError {
    builder.emit(Operation.Integer(sc, bits), sc, span)
    let v = try builder.pop_value(span)
    try emit_hash_scalar(mut builder, wf, wf_param, state_place, v, span)
}

// `[u8]` hashes as `write_usize(len)` followed by the bytes.
fn emit_hash_byte_slice<region r>(mut builder: Builder<region r>, wf: FunctionId, wf_param: DataType, state_place: Value, bytes_val: Value, span: Span): Unit throws LoweringError {
    builder.emit(Operation.SliceLength(bytes_val.slot), Scalar.Usize, span)
    let len_v = try builder.pop_value(span)
    try emit_hash_scalar(mut builder, wf, wf_param, state_place, len_v, span)
    try emit_hash_bytes(mut builder, wf, wf_param, state_place, bytes_val, span)
}

// `Text` hashes as its bytes followed by a 0xff terminator.
fn emit_hash_text_bytes<region r>(mut builder: Builder<region r>, wf: FunctionId, wf_param: DataType, state_place: Value, bytes_val: Value, span: Span): Unit throws LoweringError {
    let base_vals = builder.values.len()
    let st_save = state_place
    let st_call = state_place
    builder.values.push(st_save)
    try emit_hash_bytes(mut builder, wf, wf_param, st_call, bytes_val, span)
    let st = try builder.pop_value(span)
    if builder.values.len() != base_vals { throw LoweringError.Inconsistent(span) }
    try emit_hash_constant(mut builder, wf, wf_param, st, Scalar.U8, 0xffu128, span)
}

// Feeds the bytes themselves, with no length: one `write` call, or one
// single-byte write each when only a scalar writer is available (this loop
// starts blocks, so callers keep any later-needed values on the stack).
fn emit_hash_bytes<region r>(mut builder: Builder<region r>, wf: FunctionId, wf_param: DataType, state_place: Value, bytes_val: Value, span: Span): Unit throws LoweringError {
    if builder.types.is_byte_view_data(wf_param) {
        builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, bytes_val.slot])), DataType.from_scalar(Scalar.Unit), span)
        let _ = try builder.pop_value(span)
        return
    }
    builder.emit(Operation.SliceLength(bytes_val.slot), Scalar.Usize, span)
    let len_v = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let zero = try builder.pop_value(span)
    let base_vals = builder.values.len()
    let done = builder.continuation(none, span)
    builder.values.push(zero)
    builder.values.push(len_v)
    builder.values.push(bytes_val)
    builder.values.push(state_place)
    let hdr = builder.continuation(none, span)
    let go_hdr = builder.edge(hdr)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Jump(take go_hdr))
    builder.enter(hdr)
    let c_i = builder.values[base_vals]
    let c_len = builder.values[base_vals + 1usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, c_i.slot, c_len.slot), Scalar.Bool, span)
    let in_b = try builder.pop_value(span)
    let step_blk = builder.continuation(none, span)
    let go_step = builder.edge(step_blk)
    builder.values.truncate(base_vals)
    let go_done = builder.edge(done)
    builder.close(Terminator.Branch(in_b.slot, take go_step, take go_done))
    builder.enter(step_blk)
    let s_i = builder.values[base_vals]
    let s_len = builder.values[base_vals + 1usize]
    let s_b = builder.values[base_vals + 2usize]
    let s_st = builder.values[base_vals + 3usize]
    builder.emit_value(Operation.SliceIndex(s_b.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
    let bv = try builder.pop_value(span)
    try emit_hash_scalar(mut builder, wf, wf_param, s_st, bv, span)
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let one = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, span)
    let next_i = try builder.pop_value(span)
    builder.values.truncate(base_vals)
    builder.values.push(next_i)
    builder.values.push(s_len)
    builder.values.push(s_b)
    builder.values.push(s_st)
    let back = builder.edge(hdr)
    builder.close(Terminator.Jump(take back))
    builder.enter(done)
}

// The element pointee of an alloc.vec.List instance ({ ptr, len, cap, allocator }).
fn hash_list_element(read checked: List<CheckedModule>, read types: nylon_types.TypeStore, prod: ProductId): Pointee? {
    let def = read checked[prod.module_index].products[prod.index]
    if def.name.as_slice() == b"List" && def.fields.len() == 4usize,
        let present(fpt) = types.field_pointer_of(def.fields[0usize].field_type),
        let FieldType.Store(ft1) = def.fields[1usize].field_type, DataType.Store(ft1).is_scalar(Scalar.Usize),
        let FieldType.Store(ft2) = def.fields[2usize].field_type, DataType.Store(ft2).is_scalar(Scalar.Usize) {
        return present(fpt.pointee)
    }
    none
}

// The List<u8> inside an alloc.string.String instance.
fn hash_string_list(read checked: List<CheckedModule>, read types: nylon_types.TypeStore, prod: ProductId): ProductId? {
    let def = read checked[prod.module_index].products[prod.index]
    if def.name.as_slice() == b"String" && def.fields.len() == 1usize,
        let FieldType.Store(ft0) = def.fields[0usize].field_type,
        let present(inner) = types.product_of(DataType.Store(ft0)),
        let present(Pointee.Scalar(Scalar.U8)) = hash_list_element(checked, types, inner) {
        return present(inner)
    }
    none
}

fn hash_opaque_product(read checked: List<CheckedModule>, read types: nylon_types.TypeStore, prod: ProductId): bool {
    let def = read checked[prod.module_index].products[prod.index]
    if def.copyable { return false }
    for field in def.fields.as_slice() {
        if types.field_pointer_of(field.field_type).is_present() { return true }
        let ftid = field.field_type.id()
        if types.field_erased_pointer_of(field.field_type).is_present() ||
            types.byte_slice_pointer_of(DataType.Store(ftid)).is_present() ||
            types.field_erased_mut_write_of(field.field_type).is_present() { return true }
    }
    false
}

// A borrowed slice over a List place's live elements (BorrowedBytes for List<u8>).
fn hash_list_view<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, list: ProductId, place: Value, span: Span): Value throws LoweringError {
    let present(pointee) = hash_list_element(checked, builder.types, list) else { throw LoweringError.Inconsistent(span) }
    let present(element) = SliceElement.from_pointee(pointee) else { throw LoweringError.Unsupported(span, UnsupportedReason.HashListElement) }
    let ptr_dt = try field_data_type(mut builder.types, checked[list.module_index].products[list.index].fields[0usize].field_type, span)
    builder.emit_value(Operation.LoadField(list, 0usize, place.slot), ptr_dt, span)
    let data = try builder.pop_value(span)
    builder.emit_value(Operation.LoadField(list, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), span)
    let length = try builder.pop_value(span)
    let view_ty = builder.types.backing_view(SliceBacking.Anonymous, element)
    builder.emit_value(Operation.Ext(ExtOp.make(8u8, view_ty, data.slot, length.slot)), view_ty, span)
    try builder.pop_value(span)
}

pub parent fn lower_hash_write<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, wf: FunctionId, wf_param: DataType,
    state_place: Value, val_in: Value, span: Span): Unit throws LoweringError {
    var val = val_in
    if let present(st) = builder.types.stored_type(val.value_type), !owns_value(checked, builder.types, st) {
        if let present((_, _)) = builder.types.array_place(val.value_type) {}
        else { val = try builder.load(val, span) }
    }
    if builder.types.is_text_data(val.value_type) {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.TextBytes(val.slot), anon_bytes, span)
        let tb = try builder.pop_value(span)
        try emit_hash_text_bytes(mut builder, wf, wf_param, state_place, tb, span)
        return
    }
    if let present(prod) = builder.types.read_byte_product_of(val.value_type) {
        // Byte-tail products (OsStr, CStr) hash as their byte slice.
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.ProjectByteTail(prod, val.slot), anon_bytes, span)
        let pb = try builder.pop_value(span)
        try emit_hash_byte_slice(mut builder, wf, wf_param, state_place, pb, span)
        return
    }
    if builder.types.is_byte_view_data(val.value_type) || builder.types.mutable_bytes_of(val.value_type).is_present() {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        let bval = if val.value_type.is(anon_bytes) { val } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_bytes, val.slot)), anon_bytes, span)
            try builder.pop_value(span)
        }
        try emit_hash_byte_slice(mut builder, wf, wf_param, state_place, bval, span)
        return
    }
    if let present(elem_ty) = builder.types.slice_element_of(val.value_type) {
        builder.emit(Operation.SliceLength(val.slot), Scalar.Usize, span)
        let len_v = try builder.pop_value(span)
        try emit_hash_scalar(mut builder, wf, wf_param, state_place, len_v, span)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let zero = try builder.pop_value(span)
        let base_vals = builder.values.len()
        let done = builder.continuation(none, span)
        builder.values.push(zero)
        builder.values.push(len_v)
        builder.values.push(val)
        builder.values.push(state_place)
        let hdr = builder.continuation(none, span)
        let go_hdr = builder.edge(hdr)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Jump(take go_hdr))
        builder.enter(hdr)
        let c_i = builder.values[base_vals]
        let c_len = builder.values[base_vals + 1usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, c_i.slot, c_len.slot), Scalar.Bool, span)
        let in_b = try builder.pop_value(span)
        let step_blk = builder.continuation(none, span)
        let go_step = builder.edge(step_blk)
        builder.values.truncate(base_vals)
        let go_done = builder.edge(done)
        builder.close(Terminator.Branch(in_b.slot, take go_step, take go_done))
        builder.enter(step_blk)
        let s_i = builder.values[base_vals]
        let s_len = builder.values[base_vals + 1usize]
        let s_sl = builder.values[base_vals + 2usize]
        let s_st = builder.values[base_vals + 3usize]
        // Owned elements (enums, optionals of owned products) are viewed in
        // place rather than copied out of the slice.
        let el_val = if let present(ep) = builder.types.product_of(elem_ty) {
            builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, ep.module_index, ep.index, s_sl.slot, s_i.slot, 0usize)), builder.types.place(Pointee.Product(ep), PointerAccess.Read), span)
            try builder.pop_value(span)
        } else {
            try lower_read_slice_element(mut builder, checked, s_sl, s_i, elem_ty, span)
            try builder.pop_value(span)
        }
        // Keep the loop values across the call: hashing an element may start new blocks.
        builder.values.truncate(base_vals)
        builder.values.push(s_i)
        builder.values.push(s_len)
        builder.values.push(s_sl)
        let st_for_call = s_st
        builder.values.push(s_st)
        try lower_hash_write(mut builder, checked, wf, wf_param, st_for_call, el_val, span)
        let r_st = try builder.pop_value(span)
        let r_sl = try builder.pop_value(span)
        let r_len = try builder.pop_value(span)
        let r_i = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, r_i.slot, one.slot), Scalar.Usize, span)
        let next_i = try builder.pop_value(span)
        builder.values.truncate(base_vals)
        builder.values.push(next_i)
        builder.values.push(r_len)
        builder.values.push(r_sl)
        builder.values.push(r_st)
        let back = builder.edge(hdr)
        builder.close(Terminator.Jump(take back))
        builder.enter(done)
        return
    }
    if let present(arr) = builder.types.array_or_place(val.value_type) {
        if arr.element.is(Scalar.U8) {
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            let z = try builder.pop_value(span)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.SliceRange(val.slot, z.slot, none, false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
            let bs = try builder.pop_value(span)
            try emit_hash_byte_slice(mut builder, wf, wf_param, state_place, bs, span)
            return
        }
        // `[T; N]` hashes as its slice view: length first.
        builder.emit(Operation.Integer(Scalar.Usize, arr.count as u128), Scalar.Usize, span)
        let len_v = try builder.pop_value(span)
        try emit_hash_scalar(mut builder, wf, wf_param, state_place, len_v, span)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let zero = try builder.pop_value(span)
        let base_vals = builder.values.len()
        let done = builder.continuation(none, span)
        builder.values.push(zero)
        builder.values.push(len_v)
        builder.values.push(val)
        builder.values.push(state_place)
        let hdr = builder.continuation(none, span)
        let go_hdr = builder.edge(hdr)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Jump(take go_hdr))
        builder.enter(hdr)
        let c_i = builder.values[base_vals]
        let c_len = builder.values[base_vals + 1usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, c_i.slot, c_len.slot), Scalar.Bool, span)
        let in_b = try builder.pop_value(span)
        let step_blk = builder.continuation(none, span)
        let go_step = builder.edge(step_blk)
        builder.values.truncate(base_vals)
        let go_done = builder.edge(done)
        builder.close(Terminator.Branch(in_b.slot, take go_step, take go_done))
        builder.enter(step_blk)
        let s_i = builder.values[base_vals]
        let s_len = builder.values[base_vals + 1usize]
        let s_arr = builder.values[base_vals + 2usize]
        let s_st = builder.values[base_vals + 3usize]
        builder.emit_value(Operation.SliceIndex(s_arr.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(arr.element), false), DataType.from_scalar(arr.element), span)
        let el_val = try builder.pop_value(span)
        // Keep the loop values across the call: hashing an element may start new blocks.
        builder.values.truncate(base_vals)
        builder.values.push(s_i)
        builder.values.push(s_len)
        builder.values.push(s_arr)
        let st_for_call = s_st
        builder.values.push(s_st)
        try lower_hash_write(mut builder, checked, wf, wf_param, st_for_call, el_val, span)
        let r_st = try builder.pop_value(span)
        let r_arr = try builder.pop_value(span)
        let r_len = try builder.pop_value(span)
        let r_i = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, r_i.slot, one.slot), Scalar.Usize, span)
        let next_i = try builder.pop_value(span)
        builder.values.truncate(base_vals)
        builder.values.push(next_i)
        builder.values.push(r_len)
        builder.values.push(r_arr)
        builder.values.push(r_st)
        let back = builder.edge(hdr)
        builder.close(Terminator.Jump(take back))
        builder.enter(done)
        return
    }
    if let present(prod) = builder.types.product_or_place(val.value_type) {
        if prod.module_index >= checked.len() || prod.index >= checked[prod.module_index].products.len() { throw LoweringError.Unsupported(span, UnsupportedReason.ProductMissing) }
        var p_val = if val.root.is_present() { try builder.read_value(val, span, false) } else { val }
        if builder.types.stored_type(p_val.value_type).is_none() && !checked[prod.module_index].products[prod.index].copyable {
            try builder.address(p_val, span)
            p_val = try builder.pop_value(span)
        }
        let is_place = builder.types.stored_type(p_val.value_type).is_present()
        // List<T> hashes exactly like its slice view (length, then each element).
        if is_place && hash_list_element(checked, builder.types, prod).is_present() {
            let view = try hash_list_view(mut builder, checked, prod, p_val, span)
            try lower_hash_write(mut builder, checked, wf, wf_param, state_place, view, span)
            return
        }
        // String hashes as its Text: the bytes, then 0xff.
        if is_place, let present(inner) = hash_string_list(checked, builder.types, prod) {
            builder.emit_value(Operation.ProjectStorage(prod, 0usize, p_val.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), span)
            let list_place = try builder.pop_value(span)
            let bytes = try hash_list_view(mut builder, checked, inner, list_place, span)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            if !bytes.value_type.is(anon_bytes) { throw LoweringError.Inconsistent(span) }
            try emit_hash_text_bytes(mut builder, wf, wf_param, state_place, bytes, span)
            return
        }
        // Any other owned product that holds a raw pointer (Map, Heap, ...)
        // cannot be hashed by structure: its address would make equal values
        // hash differently. It contributes nothing, as it always has.
        if hash_opaque_product(checked, builder.types, prod) { return }
        // Plain products and tuples hash each field in turn; no fields, no bytes.
        let pfields = read checked[prod.module_index].products[prod.index].fields
        if pfields.is_empty() { return }
        var cur_p_val = p_val
        var cur_st = state_place
        for fi in 0usize..pfields.len() {
            let fdt = try field_data_type(mut builder.types, pfields[fi].field_type, span)
            let p_slot = cur_p_val.slot
            let p_save = cur_p_val
            let st_save = cur_st
            let st_for_call = cur_st
            let fv = if is_place {
                if let present(fp) = builder.types.product_of(fdt), !checked[fp.module_index].products[fp.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, p_slot), builder.types.place(Pointee.Product(fp), PointerAccess.Read), span)
                    try builder.pop_value(span)
                } else if let present(fe) = builder.types.enumeration_of(fdt), !checked[fe.module_index].enumerations[fe.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, p_slot), builder.types.place(Pointee.Enumeration(fe), PointerAccess.Read), span)
                    try builder.pop_value(span)
                } else if let present(arr) = builder.types.array_of(fdt) {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, p_slot), builder.types.place(Pointee.Array(arr), PointerAccess.Read), span)
                    try builder.pop_value(span)
                } else if let present(CopyPayload.Product(op)) = builder.types.optional_payload_of(fdt), !checked[op.module_index].products[op.index].copyable {
                    builder.emit_value(Operation.ProjectOptionalField(op, prod, fi, p_slot), builder.types.optional_cell(op, PointerAccess.Mut), span)
                    try builder.pop_value(span)
                } else {
                    builder.emit_value(Operation.LoadField(prod, fi, p_slot), fdt, span)
                    try builder.pop_value(span)
                }
            } else {
                builder.emit_value(Operation.Project(prod, fi, p_slot), fdt, span)
                try builder.pop_value(span)
            }
            let has_more = fi + 1usize < pfields.len()
            if has_more {
                builder.values.push(p_save)
                builder.values.push(st_save)
            }
            try lower_hash_write(mut builder, checked, wf, wf_param, st_for_call, fv, span)
            if has_more {
                cur_st = try builder.pop_value(span)
                cur_p_val = try builder.pop_value(span)
            }
        }
        return
    }
    if (builder.types.optional_payload_of(val.value_type).is_present() || (if let present((_, acc)) = builder.types.optional_cell_of(val.value_type), let PointerAccess.Mut = acc { true } else { false })) {
        var o_val = val
        if o_val.root.is_present(), let present(op) = builder.types.optional_payload_of(o_val.value_type) {
            if let CopyPayload.Product(_) = op {
                try builder.borrow_owned_optional(o_val, span)
                o_val = try builder.pop_value(span)
            } else if let CopyPayload.Enumeration(eid) = op, !checked[eid.module_index].enumerations[eid.index].copyable,
                let present(oroot) = o_val.root {
                builder.emit_value(Operation.BorrowOwned(oroot, false), o_val.value_type, span)
                let bv = try builder.pop_value(span)
                let re_ty = builder.types.optional_data(CopyPayload.ReadEnumeration(eid))
                builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, eid.module_index, eid.index, bv.slot, eid.module_index, eid.index)), re_ty, span)
                o_val = try builder.pop_value(span)
            } else if let present(oroot) = o_val.root {
                builder.emit_value(Operation.BorrowOwned(oroot, false), o_val.value_type, span)
                let bv = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, o_val.value_type, bv.slot)), o_val.value_type, span)
                o_val = try builder.pop_value(span)
            }
        }
        let base_vals = builder.values.len()
        let done = builder.continuation(none, span)
        builder.values.push(state_place)
        let some_blk = if let present((prod, acc)) = builder.types.optional_cell_of(o_val.value_type), let PointerAccess.Mut = acc {
            builder.continuation(none, span, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
        } else if let present(op) = builder.types.optional_payload_of(o_val.value_type) {
            builder.continuation(present(builder.types.copy_value_type(op)), span)
        } else { throw LoweringError.Inconsistent(span) }
        let none_blk = builder.continuation(none, span)
        let e_some = builder.edge(some_blk)
        let e_none = builder.edge(none_blk)
        builder.values.truncate(base_vals)
        if let present((prod, acc)) = builder.types.optional_cell_of(o_val.value_type), let PointerAccess.Mut = acc {
            builder.close(Terminator.BranchOptionalCell(prod, o_val.slot, take e_some, take e_none))
        } else if let present(op) = builder.types.optional_payload_of(o_val.value_type) {
            builder.close(Terminator.SwitchOptional(op, o_val.slot, take e_some, take e_none))
        } else { throw LoweringError.Inconsistent(span) }
        // `T?`: u8 0 for none; u8 1 then the payload for present.
        builder.enter(none_blk)
        let st_n = try builder.pop_value(span)
        try emit_hash_constant(mut builder, wf, wf_param, st_n, Scalar.U8, 0u128, span)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        if let present((_, acc)) = builder.types.optional_cell_of(o_val.value_type), let PointerAccess.Mut = acc { builder.enter(some_blk, 1usize) } else { builder.enter(some_blk) }
        let pay_v = try builder.pop_value(span)
        let st_s = try builder.pop_value(span)
        try emit_hash_constant(mut builder, wf, wf_param, st_s, Scalar.U8, 1u128, span)
        try lower_hash_write(mut builder, checked, wf, wf_param, st_s, pay_v, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if let present(out_ty) = builder.types.outcome_of(val.value_type) {
        var o_val = val
        if let present(oroot) = o_val.root {
            builder.emit_value(Operation.BorrowOwned(oroot, false), o_val.value_type, span)
            let bv = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, o_val.value_type, bv.slot)), o_val.value_type, span)
            o_val = try builder.pop_value(span)
        }
        let ok_ty = builder.types.effect_value_type(out_ty.ok)
        let err_ty = builder.types.effect_value_type(out_ty.err)
        let base_vals = builder.values.len()
        let done = builder.continuation(none, span)
        builder.values.push(state_place)
        let ok_blk = builder.continuation(present(ok_ty), span)
        let err_blk = builder.continuation(present(err_ty), span)
        let e_ok = builder.edge(ok_blk)
        let e_err = builder.edge(err_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.SwitchOutcome(out_ty, o_val.slot, take e_ok, take e_err))
        // Outcome: u8 0 then the value for success; u8 1 then the error.
        builder.enter(ok_blk)
        let ok_v = try builder.pop_value(span)
        let st_ok = try builder.pop_value(span)
        try emit_hash_constant(mut builder, wf, wf_param, st_ok, Scalar.U8, 0u128, span)
        try lower_hash_write(mut builder, checked, wf, wf_param, st_ok, ok_v, span)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(err_blk)
        let err_v = try builder.pop_value(span)
        let st_err = try builder.pop_value(span)
        try emit_hash_constant(mut builder, wf, wf_param, st_err, Scalar.U8, 1u128, span)
        try lower_hash_write(mut builder, checked, wf, wf_param, st_err, err_v, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if let present(owner) = builder.types.enumeration_or_read_place(val.value_type) {
        // Enums hash like a derived `Hash`: `write_usize(variant ordinal)`, then
        // each payload field in turn. Hand-written impls (Ordering, ...) differ.
        let enum_def = read checked[owner.module_index].enumerations[owner.index]
        if !enum_def.has_payloads {
            var ordinal_tags = true
            for ordinal in 0usize..enum_def.variants.len() {
                if enum_def.variants[ordinal].discriminant_bits != ordinal as u128 { ordinal_tags = false; break }
            }
            if enum_def.variants.len() <= 1usize {
                try emit_hash_constant(mut builder, wf, wf_param, state_place, Scalar.Usize, 0u128, span)
                return
            }
            if ordinal_tags, let present(tag) = enum_def.representation.tag() {
                builder.emit(Operation.Cast(tag, Scalar.U64, val.slot), Scalar.U64, span)
                let tv = try builder.pop_value(span)
                try emit_hash_scalar(mut builder, wf, wf_param, state_place, tv, span)
                return
            }
        }
        var ev = val
        if ev.root.is_present() { ev = try builder.read_value(ev, span, false) }
        var cur_state_place = state_place
        let state_place_ty = cur_state_place.value_type
        let is_read = if let present(_) = builder.types.read_enumeration_place(ev.value_type) { true } else { false }
        let base_vals = builder.values.len()
        let done = builder.continuation(none, span)
        for ordinal in 0usize..enum_def.variants.len() {
            let vtypes = read enum_def.variants[ordinal].types
            let ev_slot = ev.slot
            let ev_c = ev
            let st_c1 = cur_state_place
            let st_c2 = cur_state_place
            builder.values.push(st_c1)
            // A read branch passes the variant's fields as the target's leading
            // parameters; a by-value branch passes them after the carried values.
            var read_fields = List<DataType>()
            if is_read {
                for fty in vtypes.as_slice() {
                    read_fields.push(if owns_value(checked, builder.types, fty) { builder.types.borrowed_field(fty) } else { fty })
                }
            }
            let read_count = read_fields.len()
            let ok_blk = builder.continuation(none, span, false, take read_fields)
            if !is_read {
                for fty in vtypes.as_slice() { builder.blocks[ok_blk].parameters.push(fty) }
            }
            let e_yes = builder.edge(ok_blk)
            builder.values.truncate(base_vals)
            builder.values.push(ev_c)
            builder.values.push(st_c2)
            let next_blk = builder.continuation(none, span)
            let e_no = builder.edge(next_blk)
            builder.values.truncate(base_vals)
            if is_read {
                builder.close(Terminator.BranchReadVariant(owner, ordinal, ev_slot, take e_yes, take e_no))
            } else {
                builder.close(Terminator.BranchVariant(owner, ordinal, ev_slot, take e_yes, take e_no))
            }
            // `enter` puts leading (prefix) parameters on top of the value stack,
            // so both forms pop the fields first, then the carried state.
            if is_read { builder.enter(ok_blk, read_count) } else { builder.enter(ok_blk) }
            var vfields = with_capacity<Value>(vtypes.len())
            for _ in 0usize..vtypes.len() { vfields.push(try builder.pop_value(span)) }
            vfields.reverse()
            var cur_st = try builder.pop_value(span)
            let st_tag = cur_st
            try emit_hash_constant(mut builder, wf, wf_param, st_tag, Scalar.Usize, ordinal as u128, span)
            for fi in 0usize..vfields.len() {
                let fv = vfields[fi]
                let rem = vfields.len() - fi - 1usize
                let st_call = cur_st
                let st_save = cur_st
                if rem > 0usize {
                    builder.values.push(st_save)
                    for k in (fi + 1usize)..vfields.len() {
                        let vk = vfields[k]
                        builder.values.push(vk)
                    }
                }
                try lower_hash_write(mut builder, checked, wf, wf_param, st_call, fv, span)
                if rem > 0usize {
                    var rev_idx = vfields.len()
                    for _ in 0usize..rem {
                        rev_idx -= 1usize
                        vfields[rev_idx] = try builder.pop_value(span)
                    }
                    cur_st = try builder.pop_value(span)
                }
            }
            let j_done = builder.edge(done)
            builder.close(Terminator.Jump(take j_done))
            builder.enter(next_blk)
            cur_state_place = try builder.pop_value(span)
            ev = try builder.pop_value(span)
            if ordinal + 1usize == enum_def.variants.len() {
                let j_last = builder.edge(done)
                builder.close(Terminator.Jump(take j_last))
            }
        }
        builder.enter(done)
        return
    }
    // Raw pointers hash their address with `write_usize`, as `ptr<T>` does.
    if let present(_) = builder.types.pointer_of(val.value_type) {
        builder.emit(Operation.Ext(ExtOp.make(1u8, DataType.from_scalar(Scalar.Usize), val.slot)), Scalar.Usize, span)
        let pv = try builder.pop_value(span)
        try emit_hash_scalar(mut builder, wf, wf_param, state_place, pv, span)
        return
    }
    // A nullable byte-slice pointer is the representation of `[u8]?`: hash it
    // like `T?` over `[u8]` (u8 0 for none; u8 1, length, bytes for present).
    if let present(acc) = builder.types.byte_slice_pointer_of(val.value_type) {
        let ptr_ty = nylon_types.ThinPointer(acc, Pointee.Scalar(Scalar.U8))
        let ptr_dt = builder.types.thin_pointer(ptr_ty)
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, val.slot)), ptr_dt, span)
        let rp = try builder.pop_value(span)
        builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, span)
        let np = try builder.pop_value(span)
        builder.emit(Operation.PointerEqual(true, rp.slot, np.slot), Scalar.Bool, span)
        let is_null = try builder.pop_value(span)
        let base_vals = builder.values.len()
        let done = builder.continuation(none, span)
        let null_b = builder.continuation(none, span)
        let nonnull_b = builder.continuation(none, span)
        builder.values.push(val)
        builder.values.push(state_place)
        let gn = builder.edge(null_b)
        let gnn = builder.edge(nonnull_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_null.slot, take gn, take gnn))
        builder.enter(null_b)
        let st_n = try builder.pop_value(span)
        let _ = try builder.pop_value(span)
        try emit_hash_constant(mut builder, wf, wf_param, st_n, Scalar.U8, 0u128, span)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(nonnull_b)
        let st_nn = try builder.pop_value(span)
        let v_nn = try builder.pop_value(span)
        try emit_hash_constant(mut builder, wf, wf_param, st_nn, Scalar.U8, 1u128, span)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.RawToByteSlice(v_nn.slot), anon_bytes, span)
        let bs = try builder.pop_value(span)
        try emit_hash_byte_slice(mut builder, wf, wf_param, st_nn, bs, span)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if val.value_type.scalar().is_present() {
        // Unit and Never write nothing; u128/i128 write 16 bytes (low half first),
        // exactly `write_u128`; floats (no library impl) write their bits.
        try emit_hash_scalar(mut builder, wf, wf_param, state_place, val, span)
        return
    }
    if builder.types.product_of(val.value_type).is_none() && builder.types.enumeration_of(val.value_type).is_none() &&
        builder.types.read_atomic_of(val.value_type).is_none() && !builder.types.is_ordering(val.value_type) &&
        builder.types.callable_of(val.value_type).is_none() && builder.types.erased_of(val.value_type).is_none() &&
        builder.types.read_byte_product_of(val.value_type).is_none() && builder.types.optional_cell_of(val.value_type).is_none() &&
        !builder.types.is_raw_byte_pointer(val.value_type) &&
        builder.types.array_of(val.value_type).is_none() && builder.types.optional_payload_of(val.value_type).is_none() &&
        builder.types.outcome_of(val.value_type).is_none() &&
        builder.types.text_backing_of(val.value_type).is_none() && builder.types.mutable_bytes_of(val.value_type).is_none() &&
        builder.types.tracked_slice_of(val.value_type).is_none() && builder.types.region_product_of(val.value_type).is_none() &&
        builder.types.exclusive_byte_descriptor_of(val.value_type).is_none(),
        let DataType.Store(id) = val.value_type {
        if checked.is_empty() || !builder.types.contains(id) { throw LoweringError.Inconsistent(span) }
        if let present(sc) = store_builtin_scalar(id) {
            if sc.is(Scalar.Unit) || sc.is(Scalar.Never) { return }
            let st = DataType.from_scalar(sc)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, st, val.slot)), st, span)
            let sv = try builder.pop_value(span)
            try emit_hash_scalar(mut builder, wf, wf_param, state_place, sv, span)
            return
        }
        if builder.types.is_pointer(id) {
            let pty = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, val.slot)), pty, span)
            let pv = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(1u8, DataType.from_scalar(Scalar.Usize), pv.slot)), Scalar.Usize, span)
            let addr = try builder.pop_value(span)
            try emit_hash_scalar(mut builder, wf, wf_param, state_place, addr, span)
            return
        }
        if builder.types.is_slice(id), let present(elem_id) = builder.types.slice_element(id) {
            let sty = builder.types.tracked_slice(SliceElement.Store(elem_id), SliceBacking.Anonymous)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, sty, val.slot)), sty, span)
            let sv = try builder.pop_value(span)
            try lower_hash_write(mut builder, checked, wf, wf_param, state_place, sv, span)
            return
        }
        let present(lay) = nylon_types.store.layout.object_layout(builder.types, id) else { throw LoweringError.Unsupported(span, UnsupportedReason.LayoutUnavailable) }
        if lay.size == 0u64 { return }
        let (place, sz) = try spill_store_value(mut builder, checked, val, span)
        if builder.types.is_array(id), let present((elem_id, count)) = builder.types.array_parts(id) {
            let eptr_ty = builder.types.ensure_thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Store(elem_id)))
            let sty = builder.types.tracked_slice(SliceElement.Store(elem_id), SliceBacking.Anonymous)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, eptr_ty, place.slot)), eptr_ty, span)
            let ep = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, count as u128), Scalar.Usize, span)
            let len_v = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, sty, ep.slot, len_v.slot)), sty, span)
            let sv = try builder.pop_value(span)
            try lower_hash_write(mut builder, checked, wf, wf_param, state_place, sv, span)
            return
        }
        let u8_ptr = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, u8_ptr, place.slot)), u8_ptr, span)
        var cur_ptr = try builder.pop_value(span)
        var cur_st = state_place
        if builder.types.is_product(id) && !builder.types.is_sum(id) {
            var field_tys = List<nylon_types.TypeId>()
            for f in builder.types.product(id).fields.as_slice() { let copied = f.ty; field_tys.push(copied) }
            if !field_tys.is_empty() && lay.fields.len() == field_tys.len() {
                for fi in 0usize..field_tys.len() {
                    let fty = DataType.Store(field_tys[fi])
                    builder.emit(Operation.Integer(Scalar.Usize, lay.fields[fi] as u128), Scalar.Usize, span)
                    let off_v = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), cur_ptr.slot, off_v.slot)), u8_ptr, span)
                    let fp = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, fty, fp.slot)), fty, span)
                    let fv = try builder.pop_value(span)
                    builder.values.push(cur_ptr)
                    let st_arg = cur_st
                    builder.values.push(cur_st)
                    try lower_hash_write(mut builder, checked, wf, wf_param, st_arg, fv, span)
                    cur_st = try builder.pop_value(span)
                    cur_ptr = try builder.pop_value(span)
                }
                return
            }
        }
        builder.emit(Operation.Integer(Scalar.Usize, sz as u128), Scalar.Usize, span)
        let sz_v = try builder.pop_value(span)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, cur_ptr.slot, sz_v.slot)), anon_bytes, span)
        let bs = try builder.pop_value(span)
        try emit_hash_byte_slice(mut builder, wf, wf_param, cur_st, bs, span)
        return
    }
    throw LoweringError.Unsupported(span, UnsupportedReason.HashOperand)
}
