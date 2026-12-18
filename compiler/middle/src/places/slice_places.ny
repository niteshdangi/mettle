import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_frontend.{ CheckedModule }
import nylon_ir.{ Arithmetic, Bitwise, Comparison, ExtOp, Operation, Terminator }
import nylon_types.{ DataType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.super.{ Builder, LoweringError, Value, owns_value, value_type }
import super.super.patterns.{ field_data_type }
import super.{ lower_read_slice_element, writable_slice_element }

pub parent fn place_work_slice_length<region r>(mut builder: Builder<region r>, span: Span, empty: bool): Unit throws LoweringError {
    let operand = try builder.pop_value(span)
    builder.emit(Operation.SliceLength(operand.slot), Scalar.Usize, span)
    if empty {
        let length = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let zero = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, length.slot, zero.slot), Scalar.Bool, span)
    }
}

pub parent fn place_work_slice_index<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, span: Span, writable: bool): Unit throws LoweringError {
    let index = try builder.pop_value(span)
    let base = try builder.pop_value(span)
    // A slice binding initialized by borrowing an array still holds the array place: index it in place.
    if !writable, let present((array, access)) = builder.types.array_place(base.value_type) {
        let place = builder.types.place(Pointee.Scalar(array.element), access)
        builder.emit_value(Operation.IndexArray(array, base.slot, index.slot, try index.scalar(span)), place, span)
        let address = try builder.pop_value(span)
        let value = try builder.load(address, span)
        builder.values.push(value)
        return
    }
    // Reading such a binding by name loads the array value: spill it and index the copy.
    if !writable, let present(array) = builder.types.array_of(base.value_type) {
        try builder.address(base, span)
        let spilled = try builder.pop_value(span)
        let place = builder.types.place(Pointee.Scalar(array.element), PointerAccess.Mut)
        builder.emit_value(Operation.IndexArray(array, spilled.slot, index.slot, try index.scalar(span)), place, span)
        let address = try builder.pop_value(span)
        let value = try builder.load(address, span)
        builder.values.push(value)
        return
    }
    let element = if let present(el) = builder.types.slice_element_of(base.value_type) { el }
        else if builder.types.byte_slice_pointer_of(base.value_type).is_present() { DataType.from_scalar(Scalar.U8) }
        else { throw LoweringError.Inconsistent(span) }
    if !writable {
        if owns_value(checked, builder.types, element),
            builder.types.product_of(element).is_none() && builder.types.enumeration_of(element).is_none(),
            (if let present(nylon_types.CopyPayload.Store(_)) = builder.types.optional_payload_of(element) { true }
             else if builder.types.array_of(element).is_none() && builder.types.optional_payload_of(element).is_none() && builder.types.outcome_of(element).is_none() &&
                 builder.types.text_backing_of(element).is_none() && builder.types.mutable_bytes_of(element).is_none() &&
                 builder.types.tracked_slice_of(element).is_none() && builder.types.region_product_of(element).is_none() &&
                 builder.types.exclusive_byte_descriptor_of(element).is_none(), let DataType.Store(_) = element { true }
             else { false }) {
            try lower_read_slice_element(mut builder, checked, base, index, element, span)
            return
        }
        let result = if owns_value(checked, builder.types, element) { builder.types.borrowed_field(element) } else { element }
        builder.emit_value(Operation.SliceIndex(base.slot, index.slot, try index.scalar(span), result, false), result, span)
        return
    }
    if !element.is_scalar(Scalar.U8) {
        if let present(checked_place) = try writable_slice_element(mut builder, checked, base, index, element, span) {
            builder.values.push(checked_place)
            return
        }
        let ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_ty, base.slot)), ptr_ty, span)
        let base_ptr = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, element, base_ptr.slot, index.slot)), ptr_ty, span)
        return
    }
    builder.emit_value(Operation.SliceIndex(base.slot, index.slot, try index.scalar(span), element, true), builder.types.place(Pointee.Scalar(Scalar.U8), PointerAccess.Mut), span)
}

pub parent fn place_work_slice_range<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, has_lower: bool, has_upper: bool, inclusive: bool, base_last: bool, span: Span): Unit throws LoweringError {
    let trailing_base = if base_last { present(try builder.pop_value(span)) } else { none }
    let upper = if has_upper { present((try builder.pop_value(span)).slot) } else { none }
    if !has_lower { builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span) }
    let lower = try builder.pop_value(span)
    var base = if let present(value) = trailing_base { value } else { try builder.pop_value(span) }
    let is_text_base = builder.types.is_text_data(base.value_type)
    if is_text_base {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        let static_text = builder.types.text_data(SliceBacking.Static)
        let anon_text = builder.types.text_data(SliceBacking.Anonymous)
        builder.emit_value(Operation.TextBytes(base.slot), anon_bytes, span)
        var bytes_v = try builder.pop_value(span)
        builder.emit(Operation.SliceLength(bytes_v.slot), Scalar.Usize, span)
        var len_v = try builder.pop_value(span)
        var lo_v = lower
        let end_v = if let present(up_slot) = upper {
            if inclusive {
                builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, up_slot, len_v.slot), Scalar.Bool, span)
                let in_b = try builder.pop_value(span)
                let base_vals = builder.values.len()
                builder.values.push(bytes_v)
                builder.values.push(len_v)
                builder.values.push(lo_v)
                builder.values.push(Value(up_slot, DataType.from_scalar(Scalar.Usize), none))
                let ok_b = builder.continuation(none, span)
                let bad_b = builder.continuation(none, span)
                let j_ok = builder.edge(ok_b)
                let j_bad = builder.edge(bad_b)
                builder.close(Terminator.Branch(in_b.slot, take j_ok, take j_bad))
                builder.enter(bad_b)
                builder.emit_value(Operation.StaticView(b"range index out of bounds".to_vec(), true), static_text, span)
                let msg = try builder.pop_value(span)
                builder.close(Terminator.Panic(msg.slot))
                builder.enter(ok_b)
                bytes_v = Value(builder.values[base_vals].slot, anon_bytes, none)
                len_v = Value(builder.values[base_vals + 1usize].slot, DataType.from_scalar(Scalar.Usize), none)
                lo_v = Value(builder.values[base_vals + 2usize].slot, DataType.from_scalar(Scalar.Usize), none)
                let s_up_slot = builder.values[base_vals + 3usize].slot
                builder.values.truncate(base_vals)
                builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
                let one_v = try builder.pop_value(span)
                builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_up_slot, one_v.slot), Scalar.Usize, span)
                try builder.pop_value(span)
            } else {
                Value(up_slot, DataType.from_scalar(Scalar.Usize), none)
            }
        } else {
            Value(len_v.slot, DataType.from_scalar(Scalar.Usize), none)
        }
        builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, end_v.slot, len_v.slot), Scalar.Bool, span)
        let hi_bad = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, lo_v.slot, end_v.slot), Scalar.Bool, span)
        let lo_bad = try builder.pop_value(span)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.Bool, hi_bad.slot, lo_bad.slot), Scalar.Bool, span)
        let oob = try builder.pop_value(span)
        let base_v1 = builder.values.len()
        builder.values.push(bytes_v)
        builder.values.push(len_v)
        builder.values.push(lo_v)
        builder.values.push(end_v)
        let b_bad1 = builder.continuation(none, span)
        let b_ok1 = builder.continuation(none, span)
        let j_b1 = builder.edge(b_bad1)
        let j_o1 = builder.edge(b_ok1)
        builder.close(Terminator.Branch(oob.slot, take j_b1, take j_o1))
        builder.enter(b_bad1)
        builder.emit_value(Operation.StaticView(b"range index out of bounds".to_vec(), true), static_text, span)
        let msg1 = try builder.pop_value(span)
        builder.close(Terminator.Panic(msg1.slot))
        builder.enter(b_ok1)
        let sb1 = Value(builder.values[base_v1].slot, anon_bytes, none)
        let sl1 = Value(builder.values[base_v1 + 1usize].slot, DataType.from_scalar(Scalar.Usize), none)
        let slo1 = Value(builder.values[base_v1 + 2usize].slot, DataType.from_scalar(Scalar.Usize), none)
        let send1 = Value(builder.values[base_v1 + 3usize].slot, DataType.from_scalar(Scalar.Usize), none)
        builder.values.truncate(base_v1)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, slo1.slot, sl1.slot), Scalar.Bool, span)
        let lo_lt = try builder.pop_value(span)
        let base_v2 = builder.values.len()
        builder.values.push(sb1)
        builder.values.push(sl1)
        builder.values.push(slo1)
        builder.values.push(send1)
        let chk_lo = builder.continuation(none, span)
        let after_lo = builder.continuation(none, span)
        let j_cl = builder.edge(chk_lo)
        let j_al = builder.edge(after_lo)
        builder.close(Terminator.Branch(lo_lt.slot, take j_cl, take j_al))
        builder.enter(chk_lo)
        let cb_lo_s = builder.values[base_v2].slot
        let clo_lo_s = builder.values[base_v2 + 2usize].slot
        builder.emit_value(Operation.SliceIndex(cb_lo_s, clo_lo_s, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
        let b_lo = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.U8, 0xC0u128), Scalar.U8, span)
        let m_lo = try builder.pop_value(span)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U8, b_lo.slot, m_lo.slot), Scalar.U8, span)
        let r_lo = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.U8, 0x80u128), Scalar.U8, span)
        let c_lo = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, r_lo.slot, c_lo.slot), Scalar.Bool, span)
        let is_cont_lo = try builder.pop_value(span)
        let bad_lo = builder.continuation(none, span)
        let j_bad_lo = builder.edge(bad_lo)
        let j_ok_lo = builder.edge(after_lo)
        builder.close(Terminator.Branch(is_cont_lo.slot, take j_bad_lo, take j_ok_lo))
        builder.enter(bad_lo)
        builder.emit_value(Operation.StaticView(b"byte index is not a char boundary".to_vec(), true), static_text, span)
        let msg2 = try builder.pop_value(span)
        builder.close(Terminator.Panic(msg2.slot))
        builder.enter(after_lo)
        let sb2 = Value(builder.values[base_v2].slot, anon_bytes, none)
        let sl2 = Value(builder.values[base_v2 + 1usize].slot, DataType.from_scalar(Scalar.Usize), none)
        let slo2 = Value(builder.values[base_v2 + 2usize].slot, DataType.from_scalar(Scalar.Usize), none)
        let send2 = Value(builder.values[base_v2 + 3usize].slot, DataType.from_scalar(Scalar.Usize), none)
        builder.values.truncate(base_v2)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, send2.slot, sl2.slot), Scalar.Bool, span)
        let end_lt = try builder.pop_value(span)
        let base_v3 = builder.values.len()
        builder.values.push(sb2)
        builder.values.push(sl2)
        builder.values.push(slo2)
        builder.values.push(send2)
        let chk_hi = builder.continuation(none, span)
        let after_hi = builder.continuation(none, span)
        let j_ch = builder.edge(chk_hi)
        let j_ah = builder.edge(after_hi)
        builder.close(Terminator.Branch(end_lt.slot, take j_ch, take j_ah))
        builder.enter(chk_hi)
        let cb_hi_s = builder.values[base_v3].slot
        let chi_hi_s = builder.values[base_v3 + 3usize].slot
        builder.emit_value(Operation.SliceIndex(cb_hi_s, chi_hi_s, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
        let b_hi = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.U8, 0xC0u128), Scalar.U8, span)
        let m_hi = try builder.pop_value(span)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U8, b_hi.slot, m_hi.slot), Scalar.U8, span)
        let r_hi = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.U8, 0x80u128), Scalar.U8, span)
        let c_hi = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, r_hi.slot, c_hi.slot), Scalar.Bool, span)
        let is_cont_hi = try builder.pop_value(span)
        let bad_hi = builder.continuation(none, span)
        let j_bad_hi = builder.edge(bad_hi)
        let j_ok_hi = builder.edge(after_hi)
        builder.close(Terminator.Branch(is_cont_hi.slot, take j_bad_hi, take j_ok_hi))
        builder.enter(bad_hi)
        builder.emit_value(Operation.StaticView(b"byte index is not a char boundary".to_vec(), true), static_text, span)
        let msg3 = try builder.pop_value(span)
        builder.close(Terminator.Panic(msg3.slot))
        builder.enter(after_hi)
        let sb3_s = builder.values[base_v3].slot
        let slo3_s = builder.values[base_v3 + 2usize].slot
        let send3_s = builder.values[base_v3 + 3usize].slot
        builder.values.truncate(base_v3)
        builder.emit_value(Operation.SliceRange(sb3_s, slo3_s, present(send3_s), false, DataType.from_scalar(Scalar.U8)), anon_bytes, span)
        let sub_bytes = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, anon_text, sub_bytes.slot)), anon_text, span)
        return
    }
    if builder.types.slice_element_of(base.value_type).is_none() {
        let array_opt = if let present((arr, place_access)) = builder.types.array_place(base.value_type), let PointerAccess.Mut = place_access { present((arr, true, true)) }
            else if let present((arr, place_access)) = builder.types.array_place(base.value_type), let PointerAccess.Read = place_access { present((arr, true, false)) }
            else if let present(arr) = builder.types.array_of(base.value_type) { present((arr, false, false)) }
            else { none }
        if let present((arr, is_place, writable)) = array_opt {
            let addr = if is_place { base } else {
                try builder.address(base, span)
                try builder.pop_value(span)
            }
            if arr.element.is(Scalar.U8) {
                let ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(if writable { nylon_types.PointerAccess.Mut } else { nylon_types.PointerAccess.Read }, Pointee.Scalar(Scalar.U8)))
                let view_ty = builder.types.backing_byte_view(SliceBacking.Anonymous, writable)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, ptr_ty, addr.slot)), ptr_ty, span)
                let p_v = try builder.pop_value(span)
                builder.emit(Operation.Integer(Scalar.Usize, arr.count as u128), Scalar.Usize, span)
                let l_v = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, view_ty, p_v.slot, l_v.slot)), view_ty, span)
                base = try builder.pop_value(span)
            } else {
                let ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(arr.element)))
                let slice_ty = builder.types.backing_view(SliceBacking.Anonymous, SliceElement.Scalar(arr.element))
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, ptr_ty, addr.slot)), ptr_ty, span)
                let p_v = try builder.pop_value(span)
                builder.emit(Operation.Integer(Scalar.Usize, arr.count as u128), Scalar.Usize, span)
                let l_v = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, p_v.slot, l_v.slot)), slice_ty, span)
                base = try builder.pop_value(span)
            }
        } else if let present(acc) = builder.types.byte_slice_pointer_of(base.value_type) {
            let writable_acc = if let nylon_types.PointerAccess.Mut = acc { true } else { false }
            let view_ty = builder.types.backing_byte_view(SliceBacking.Anonymous, writable_acc)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, view_ty, base.slot)), view_ty, span)
            base = try builder.pop_value(span)
        } else if let present(list_id) = builder.types.product_or_place(base.value_type) {
            let list_prod = read checked[list_id.module_index].products[list_id.index]
            let fields = read list_prod.fields
            if list_prod.name.as_slice() == b"List" && fields.len() == 4usize &&
                fields[0usize].name.as_slice() == b"ptr" && fields[1usize].name.as_slice() == b"len" &&
                fields[2usize].name.as_slice() == b"cap" && fields[3usize].name.as_slice() == b"a",
                let present(fpt) = builder.types.field_pointer_of(fields[0usize].field_type),
                let present(se) = SliceElement.from_pointee(fpt.pointee) {
                let ptr_dt = try field_data_type(mut builder.types, fields[0usize].field_type, span)
                let slice_ty = builder.types.backing_view(SliceBacking.Anonymous, se)
                if builder.types.stored_type(base.value_type).is_present() {
                    builder.emit_value(Operation.LoadField(list_id, 0usize, base.slot), ptr_dt, span)
                    let p_v = try builder.pop_value(span)
                    builder.emit_value(Operation.LoadField(list_id, 1usize, base.slot), DataType.from_scalar(Scalar.Usize), span)
                    let l_v = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, p_v.slot, l_v.slot)), slice_ty, span)
                    base = try builder.pop_value(span)
                } else if let present(r) = base.root {
                    let bp = try builder.read_value(base, span, false)
                    builder.emit_value(Operation.LoadField(list_id, 0usize, bp.slot), ptr_dt, span)
                    let p_v = try builder.pop_value(span)
                    builder.emit_value(Operation.LoadField(list_id, 1usize, bp.slot), DataType.from_scalar(Scalar.Usize), span)
                    let l_v = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, p_v.slot, l_v.slot)), slice_ty, span)
                    base = try builder.pop_value(span)
                }
            }
        }
    }
    let present(element) = builder.types.slice_element_of(base.value_type) else { throw LoweringError.Inconsistent(span) }
    builder.emit_value(Operation.SliceRange(base.slot, lower.slot, upper, inclusive, element), base.value_type, span)
}
