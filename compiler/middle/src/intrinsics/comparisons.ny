import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_frontend.{ CheckedModule }
import nylon_ir.{ Arithmetic, Bitwise, Comparison, ExtOp, Operation, Terminator }
import nylon_types.{ CopyPayload, DataType, EnumId, Pointee, PointerAccess, Scalar, ScalarArray, SliceBacking, SliceElement, TypeId }
import super.super.{ Builder, LoweringError, Operator, UnsupportedReason, Value, owns_value, spill_store_value, store_builtin_scalar, unwrap_byte_list_chain, value_type }
import super.super.patterns.{ field_data_type }
import super.super.values.equality.{ lower_value_eq }

pub parent fn is_bound_root<region r>(read builder: Builder<region r>, root: usize): bool {
    for binding in builder.locals.as_slice() {
        if let present(other) = binding.value.root, other == root { return true }
    }
    false
}

fn lower_bytes_cmp<region r>(mut builder: Builder<region r>, lhs_b: Value, rhs_b: Value, ord_id: EnumId,
    less_bits: u128, eq_bits: u128, gt_bits: u128, span: Span): Unit throws LoweringError {
    let ord_ty = builder.types.enumeration_data(ord_id)
    builder.emit(Operation.SliceLength(lhs_b.slot), Scalar.Usize, span)
    let llen = try builder.pop_value(span)
    builder.emit(Operation.SliceLength(rhs_b.slot), Scalar.Usize, span)
    let rlen = try builder.pop_value(span)
    let base_v = builder.values.len()
    let done = builder.continuation(present(ord_ty), span)
    builder.values.push(lhs_b)
    builder.values.push(rhs_b)
    builder.values.push(llen)
    builder.values.push(rlen)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let hdr = builder.continuation(none, span)
    let go_hdr = builder.edge(hdr)
    builder.close(Terminator.Jump(take go_hdr))
    builder.enter(hdr)
    let c_l = builder.values[base_v]
    let c_r = builder.values[base_v + 1usize]
    let c_ll = builder.values[base_v + 2usize]
    let c_rl = builder.values[base_v + 3usize]
    let c_i = builder.values[base_v + 4usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, c_i.slot, c_ll.slot), Scalar.Bool, span)
    let i_lt_l = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, c_i.slot, c_rl.slot), Scalar.Bool, span)
    let i_lt_r = try builder.pop_value(span)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, i_lt_l.slot, i_lt_r.slot), Scalar.Bool, span)
    let both_in = try builder.pop_value(span)
    let step_blk = builder.continuation(none, span)
    let fin_blk = builder.continuation(none, span)
    let go_step = builder.edge(step_blk)
    let go_fin = builder.edge(fin_blk)
    builder.close(Terminator.Branch(both_in.slot, take go_step, take go_fin))
    builder.enter(step_blk)
    let s_l = builder.values[base_v]
    let s_r = builder.values[base_v + 1usize]
    let s_ll = builder.values[base_v + 2usize]
    let s_rl = builder.values[base_v + 3usize]
    let s_i = builder.values[base_v + 4usize]
    builder.emit_value(Operation.SliceIndex(s_l.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
    let lb = try builder.pop_value(span)
    builder.emit_value(Operation.SliceIndex(s_r.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), span)
    let rb = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Less, Scalar.U8, lb.slot, rb.slot), Scalar.Bool, span)
    let b_lt = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Greater, Scalar.U8, lb.slot, rb.slot), Scalar.Bool, span)
    let b_gt = try builder.pop_value(span)
    builder.values.truncate(base_v)
    let lt_hit = builder.continuation(none, span)
    let e_lt1 = builder.edge(lt_hit)
    builder.values.push(s_l)
    builder.values.push(s_r)
    builder.values.push(s_ll)
    builder.values.push(s_rl)
    builder.values.push(s_i)
    builder.values.push(b_gt)
    let not_lt2 = builder.continuation(none, span)
    let e_nlt = builder.edge(not_lt2)
    builder.close(Terminator.Branch(b_lt.slot, take e_lt1, take e_nlt))
    builder.enter(lt_hit)
    builder.emit_value(Operation.EnumVariant(ord_id, less_bits), ord_ty, span)
    let d1 = builder.edge(done)
    builder.close(Terminator.Jump(take d1))
    builder.enter(not_lt2)
    let nl_gt = try builder.pop_value(span)
    let nl_l = builder.values[base_v]
    let nl_r = builder.values[base_v + 1usize]
    let nl_ll = builder.values[base_v + 2usize]
    let nl_rl = builder.values[base_v + 3usize]
    let nl_i = builder.values[base_v + 4usize]
    builder.values.truncate(base_v)
    let gt_hit = builder.continuation(none, span)
    let e_gt1 = builder.edge(gt_hit)
    builder.values.push(nl_l)
    builder.values.push(nl_r)
    builder.values.push(nl_ll)
    builder.values.push(nl_rl)
    builder.values.push(nl_i)
    let adv_blk = builder.continuation(none, span)
    let e_adv = builder.edge(adv_blk)
    builder.close(Terminator.Branch(nl_gt.slot, take e_gt1, take e_adv))
    builder.enter(gt_hit)
    builder.emit_value(Operation.EnumVariant(ord_id, gt_bits), ord_ty, span)
    let d2 = builder.edge(done)
    builder.close(Terminator.Jump(take d2))
    builder.enter(adv_blk)
    let a_i = builder.values[base_v + 4usize]
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let one_i = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, a_i.slot, one_i.slot), Scalar.Usize, span)
    builder.values[base_v + 4usize] = try builder.pop_value(span)
    let back_hdr = builder.edge(hdr)
    builder.close(Terminator.Jump(take back_hdr))
    builder.enter(fin_blk)
    let fin_ll = builder.values[base_v + 2usize]
    let fin_rl = builder.values[base_v + 3usize]
    builder.values.truncate(base_v)
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, fin_ll.slot, fin_rl.slot), Scalar.Bool, span)
    let llt = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, fin_ll.slot, fin_rl.slot), Scalar.Bool, span)
    let lgt = try builder.pop_value(span)
    let llt_y = builder.continuation(none, span)
    let gly = builder.edge(llt_y)
    builder.values.push(lgt)
    let llt_n = builder.continuation(none, span)
    let gln = builder.edge(llt_n)
    let _ = try builder.pop_value(span)
    builder.close(Terminator.Branch(llt.slot, take gly, take gln))
    builder.enter(llt_y)
    builder.emit_value(Operation.EnumVariant(ord_id, less_bits), ord_ty, span)
    let d3 = builder.edge(done)
    builder.close(Terminator.Jump(take d3))
    builder.enter(llt_n)
    let lgt_in = try builder.pop_value(span)
    let lgt_y = builder.continuation(none, span)
    let lgt_n = builder.continuation(none, span)
    let ggy = builder.edge(lgt_y)
    let ggn = builder.edge(lgt_n)
    builder.close(Terminator.Branch(lgt_in.slot, take ggy, take ggn))
    builder.enter(lgt_y)
    builder.emit_value(Operation.EnumVariant(ord_id, gt_bits), ord_ty, span)
    let d4 = builder.edge(done)
    builder.close(Terminator.Jump(take d4))
    builder.enter(lgt_n)
    builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
    let d5 = builder.edge(done)
    builder.close(Terminator.Jump(take d5))
    builder.enter(done)
}

// The view of a scalar array's elements, or none for any other value.
fn array_as_slice<region r>(mut builder: Builder<region r>, value: Value, span: Span): Value? throws LoweringError {
    var array: ScalarArray? = builder.types.array_of(value.value_type)
    var is_place = false
    if let present((found, _)) = builder.types.array_place(value.value_type) {
        array = present(found)
        is_place = true
    }
    let present(found) = array else { return none }
    let address = if is_place { value } else {
        try builder.address(value, span)
        try builder.pop_value(span)
    }
    let pointer_ty = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(found.element)))
    let element = if found.element.is(Scalar.U8) { SliceElement.Byte } else { SliceElement.Scalar(found.element) }
    let slice_ty = builder.types.backing_view(SliceBacking.Anonymous, element)
    builder.emit_value(Operation.Ext(ExtOp.make(3u8, pointer_ty, address.slot)), pointer_ty, span)
    let pointer = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, found.count as u128), Scalar.Usize, span)
    let length = try builder.pop_value(span)
    builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, pointer.slot, length.slot)), slice_ty, span)
    present(try builder.pop_value(span))
}

// Lexicographic order: the first unequal element decides, otherwise the lengths do.
fn lower_sequence_cmp<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, left: Value, right: Value,
    ord_id: EnumId, less_bits: u128, eq_bits: u128, gt_bits: u128, span: Span): Unit throws LoweringError {
    let present(element_ty) = builder.types.slice_element_of(left.value_type) else { throw LoweringError.Inconsistent(span) }
    let ord_ty = builder.types.enumeration_data(ord_id)
    builder.emit(Operation.SliceLength(left.slot), Scalar.Usize, span)
    let left_length = try builder.pop_value(span)
    builder.emit(Operation.SliceLength(right.slot), Scalar.Usize, span)
    let right_length = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let zero = try builder.pop_value(span)
    let done = builder.continuation(present(ord_ty), span)
    let base = builder.values.len()
    builder.values.push(zero)
    builder.values.push(left_length)
    builder.values.push(right_length)
    builder.values.push(left)
    builder.values.push(right)
    let header = builder.continuation(none, span)
    let enter_loop = builder.edge(header)
    builder.close(Terminator.Jump(take enter_loop))
    builder.enter(header)
    let index = builder.values[base]
    let in_left = builder.values[base + 1usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, index.slot, in_left.slot), Scalar.Bool, span)
    let below_left = try builder.pop_value(span)
    let index_again = builder.values[base]
    let in_right = builder.values[base + 2usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, index_again.slot, in_right.slot), Scalar.Bool, span)
    let below_right = try builder.pop_value(span)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, below_left.slot, below_right.slot), Scalar.Bool, span)
    let in_both = try builder.pop_value(span)
    let step = builder.continuation(none, span)
    let go_step = builder.edge(step)
    let tail_left = builder.values[base + 1usize]
    let tail_right = builder.values[base + 2usize]
    builder.values.truncate(base)
    builder.values.push(tail_left)
    builder.values.push(tail_right)
    let tail = builder.continuation(none, span)
    let go_tail = builder.edge(tail)
    builder.values.truncate(base)
    builder.close(Terminator.Branch(in_both.slot, take go_step, take go_tail))
    builder.enter(step)
    let at_index = builder.values[base]
    let from_left = builder.values[base + 3usize]
    let from_right = builder.values[base + 4usize]
    let (first, second) = if let present(product) = builder.types.product_of(element_ty) {
        let place_ty = builder.types.place(Pointee.Product(product), PointerAccess.Read)
        builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, product.module_index, product.index, from_left.slot, at_index.slot, 0usize)), place_ty, span)
        let found = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, product.module_index, product.index, from_right.slot, at_index.slot, 0usize)), place_ty, span)
        (found, try builder.pop_value(span))
    } else {
        let read_ty = if owns_value(checked, builder.types, element_ty) { builder.types.borrowed_field(element_ty) } else { element_ty }
        builder.emit_value(Operation.SliceIndex(from_left.slot, at_index.slot, Scalar.Usize, read_ty, false), read_ty, span)
        let found = try builder.pop_value(span)
        builder.emit_value(Operation.SliceIndex(from_right.slot, at_index.slot, Scalar.Usize, read_ty, false), read_ty, span)
        (found, try builder.pop_value(span))
    }
    try lower_value_cmp(mut builder, checked, first, second, ord_id, less_bits, eq_bits, gt_bits, span)
    let order = try builder.pop_value(span)
    // The nested comparison may have opened blocks, so the loop state is read again.
    let current = builder.values[base]
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let one = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, current.slot, one.slot), Scalar.Usize, span)
    let next = try builder.pop_value(span)
    builder.emit(Operation.EnumTest(ord_id, eq_bits, order.slot), Scalar.Bool, span)
    let same = try builder.pop_value(span)
    let keep_left = builder.values[base + 1usize]
    let keep_right = builder.values[base + 2usize]
    let keep_first = builder.values[base + 3usize]
    let keep_second = builder.values[base + 4usize]
    builder.values.truncate(base)
    builder.values.push(next)
    builder.values.push(keep_left)
    builder.values.push(keep_right)
    builder.values.push(keep_first)
    builder.values.push(keep_second)
    let again = builder.edge(header)
    builder.values.truncate(base)
    builder.values.push(order)
    let decided = builder.edge(done)
    builder.values.truncate(base)
    builder.close(Terminator.Branch(same.slot, take again, take decided))
    builder.enter(tail)
    let length_left = builder.values[base]
    let length_right = builder.values[base + 1usize]
    builder.values.truncate(base)
    try lower_value_cmp(mut builder, checked, length_left, length_right, ord_id, less_bits, eq_bits, gt_bits, span)
    let by_length = builder.edge(done)
    builder.close(Terminator.Jump(take by_length))
    builder.enter(done)
}

// `none` orders before every present value; two present values order by their payloads.
fn lower_optional_cmp<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, left_in: Value, right_in: Value,
    ord_id: EnumId, less_bits: u128, eq_bits: u128, gt_bits: u128, span: Span): Unit throws LoweringError {
    var left = left_in
    var right = right_in
    if left.root.is_present(), let present(payload) = builder.types.optional_payload_of(left.value_type),
        let CopyPayload.Product(_) = payload {
        try builder.borrow_owned_optional(left, span)
        left = try builder.pop_value(span)
    }
    if right.root.is_present(), let present(payload) = builder.types.optional_payload_of(right.value_type),
        let CopyPayload.Product(_) = payload {
        try builder.borrow_owned_optional(right, span)
        right = try builder.pop_value(span)
    }
    let present(left_payload) = builder.types.optional_payload_of(left.value_type) else { throw LoweringError.Inconsistent(span) }
    let present(right_payload) = builder.types.optional_payload_of(right.value_type) else { throw LoweringError.Inconsistent(span) }
    let ord_ty = builder.types.enumeration_data(ord_id)
    let done = builder.continuation(present(ord_ty), span)
    let base = builder.values.len()
    builder.values.push(right)
    let left_some = builder.continuation(present(builder.types.copy_value_type(left_payload)), span)
    let left_none = builder.continuation(none, span)
    let to_some = builder.edge(left_some)
    let to_none = builder.edge(left_none)
    builder.values.truncate(base)
    builder.close(Terminator.SwitchOptional(left_payload, left.slot, take to_some, take to_none))
    builder.enter(left_none)
    let other = builder.values[base]
    builder.values.truncate(base)
    let none_some = builder.continuation(present(builder.types.copy_value_type(right_payload)), span)
    let none_none = builder.continuation(none, span)
    let to_none_some = builder.edge(none_some)
    let to_none_none = builder.edge(none_none)
    builder.close(Terminator.SwitchOptional(right_payload, other.slot, take to_none_some, take to_none_none))
    builder.enter(none_some)
    let _ = try builder.pop_value(span)
    builder.emit_value(Operation.EnumVariant(ord_id, less_bits), ord_ty, span)
    let first = builder.edge(done)
    builder.close(Terminator.Jump(take first))
    builder.enter(none_none)
    builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
    let second = builder.edge(done)
    builder.close(Terminator.Jump(take second))
    builder.enter(left_some)
    let left_value = try builder.pop_value(span)
    let pending = builder.values[base]
    builder.values.truncate(base)
    let some_none = builder.continuation(none, span)
    builder.values.push(left_value)
    let some_some = builder.continuation(present(builder.types.copy_value_type(right_payload)), span)
    let to_some_some = builder.edge(some_some)
    builder.values.truncate(base)
    let to_some_none = builder.edge(some_none)
    builder.close(Terminator.SwitchOptional(right_payload, pending.slot, take to_some_some, take to_some_none))
    builder.enter(some_none)
    builder.emit_value(Operation.EnumVariant(ord_id, gt_bits), ord_ty, span)
    let third = builder.edge(done)
    builder.close(Terminator.Jump(take third))
    builder.enter(some_some)
    let right_value = try builder.pop_value(span)
    let held = builder.values[base]
    builder.values.truncate(base)
    try lower_value_cmp(mut builder, checked, held, right_value, ord_id, less_bits, eq_bits, gt_bits, span)
    let fourth = builder.edge(done)
    builder.close(Terminator.Jump(take fourth))
    builder.enter(done)
}

// The element view of a `List<T>`, or none for any other value.
fn list_as_slice<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value,
    span: Span): Value? throws LoweringError {
    let present(id) = builder.types.product_or_place(value.value_type) else { return none }
    let product = read checked[id.module_index].products[id.index]
    if product.name.as_slice() != b"List" || product.fields.len() != 4usize { return none }
    let present(field_pointer) = builder.types.field_pointer_of(product.fields[0usize].field_type) else { return none }
    let present(element) = SliceElement.from_pointee(field_pointer.pointee) else { return none }
    var place = if value.root.is_present() { try builder.read_value(value, span, false) } else { value }
    if builder.types.stored_type(place.value_type).is_none() {
        try builder.address(place, span)
        place = try builder.pop_value(span)
    }
    let pointer_ty = try field_data_type(mut builder.types, product.fields[0usize].field_type, span)
    let slice_ty = builder.types.backing_view(SliceBacking.Anonymous, element)
    builder.emit_value(Operation.LoadField(id, 0usize, place.slot), pointer_ty, span)
    let pointer = try builder.pop_value(span)
    builder.emit(Operation.LoadField(id, 1usize, place.slot), Scalar.Usize, span)
    let length = try builder.pop_value(span)
    builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_ty, pointer.slot, length.slot)), slice_ty, span)
    present(try builder.pop_value(span))
}

fn sequence_view<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value,
    span: Span): Value? throws LoweringError {
    if builder.types.slice_element_of(value.value_type).is_present() { return present(value) }
    if let present(view) = try array_as_slice(mut builder, value, span) { return present(view) }
    try list_as_slice(mut builder, checked, value, span)
}

// Equality between two different sequence shapes, such as a list and an array, compares their elements.
// Returns false when the operands are not such a pair.
internal fn lower_mixed_sequence_eq<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>,
    left: Value, right: Value, want_eq: bool, span: Span): bool throws LoweringError {
    let left_list = if let present(id) = builder.types.product_or_place(left.value_type) {
        checked[id.module_index].products[id.index].name.as_slice() == b"List"
    } else { false }
    let right_list = if let present(id) = builder.types.product_or_place(right.value_type) {
        checked[id.module_index].products[id.index].name.as_slice() == b"List"
    } else { false }
    let left_sequence = left_list || builder.types.slice_element_of(left.value_type).is_present() ||
        builder.types.array_of(left.value_type).is_present() || builder.types.array_place(left.value_type).is_present()
    let right_sequence = right_list || builder.types.slice_element_of(right.value_type).is_present() ||
        builder.types.array_of(right.value_type).is_present() || builder.types.array_place(right.value_type).is_present()
    // Two lists, two arrays and two slices already compare in `lower_value_eq`.
    if !left_sequence || !right_sequence || left_list == right_list { return false }
    let present(first) = try sequence_view(mut builder, checked, left, span) else { return false }
    builder.values.push(first)
    let present(second) = try sequence_view(mut builder, checked, right, span) else { throw LoweringError.Inconsistent(span) }
    let held = try builder.pop_value(span)
    try lower_value_eq(mut builder, checked, held, second, want_eq, span)
    true
}

// `<`, `<=`, `>` and `>=` on arrays, slices and optionals, through the structural `Ordering`.
internal fn lower_structural_order<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>,
    op: Operator, left: Value, right: Value, span: Span): Unit throws LoweringError {
    var found: EnumId? = none
    var less_bits = 0u128
    var eq_bits = 0u128
    var gt_bits = 0u128
    for module_index in 0usize..checked.len() {
        for index in 0usize..checked[module_index].enumerations.len() {
            let candidate = read checked[module_index].enumerations[index]
            if candidate.name.as_slice() != b"Ordering" || candidate.has_payloads || candidate.variants.len() != 3usize { continue }
            if let present(less) = candidate.variant_indices.get(b"Less".to_vec()),
                let present(equal) = candidate.variant_indices.get(b"Equal".to_vec()),
                let present(greater) = candidate.variant_indices.get(b"Greater".to_vec()) {
                found = present(EnumId(module_index, index))
                less_bits = candidate.variants[*less].discriminant_bits
                eq_bits = candidate.variants[*equal].discriminant_bits
                gt_bits = candidate.variants[*greater].discriminant_bits
            }
        }
        if found.is_present() { break }
    }
    let present(ord_id) = found else { throw LoweringError.Unsupported(span, UnsupportedReason.OrderingEnumMissing) }
    try lower_value_cmp(mut builder, checked, left, right, ord_id, less_bits, eq_bits, gt_bits, span)
    let order = try builder.pop_value(span)
    // `<` and `>` test for their variant; `<=` and `>=` exclude the opposite one.
    let wanted = if op.is(Operator.Less) || op.is(Operator.GreaterEqual) { less_bits } else { gt_bits }
    builder.emit(Operation.EnumTest(ord_id, wanted, order.slot), Scalar.Bool, span)
    if op.is(Operator.LessEqual) || op.is(Operator.GreaterEqual) {
        let test = try builder.pop_value(span)
        builder.emit(Operation.Boolean(false), Scalar.Bool, span)
        let no = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, test.slot, no.slot), Scalar.Bool, span)
    }
}

pub parent fn lower_value_cmp<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, left: Value, right: Value,
    ord_id: EnumId, less_bits: u128, eq_bits: u128, gt_bits: u128, span: Span): Unit throws LoweringError {
    let ord_ty = builder.types.enumeration_data(ord_id)
    if let present(sc) = left.value_type.scalar() {
        if sc.is(Scalar.Unit) {
            builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
            return
        }
        let done = builder.continuation(present(ord_ty), span)
        builder.emit(Operation.Compare(Comparison.Less, sc, left.slot, right.slot), Scalar.Bool, span)
        let is_lt = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Greater, sc, left.slot, right.slot), Scalar.Bool, span)
        let is_gt = try builder.pop_value(span)
        let lt_blk = builder.continuation(none, span)
        let go_lt = builder.edge(lt_blk)
        builder.values.push(is_gt)
        let ge_blk = builder.continuation(none, span)
        let go_ge = builder.edge(ge_blk)
        let _ = try builder.pop_value(span)
        builder.close(Terminator.Branch(is_lt.slot, take go_lt, take go_ge))
        builder.enter(lt_blk)
        builder.emit_value(Operation.EnumVariant(ord_id, less_bits), ord_ty, span)
        let e_lt = builder.edge(done)
        builder.close(Terminator.Jump(take e_lt))
        builder.enter(ge_blk)
        let is_gt_in = try builder.pop_value(span)
        let gt_blk = builder.continuation(none, span)
        let eq_blk = builder.continuation(none, span)
        let go_gt = builder.edge(gt_blk)
        let go_eq = builder.edge(eq_blk)
        builder.close(Terminator.Branch(is_gt_in.slot, take go_gt, take go_eq))
        builder.enter(gt_blk)
        builder.emit_value(Operation.EnumVariant(ord_id, gt_bits), ord_ty, span)
        let e_gt = builder.edge(done)
        builder.close(Terminator.Jump(take e_gt))
        builder.enter(eq_blk)
        builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
        let e_eq = builder.edge(done)
        builder.close(Terminator.Jump(take e_eq))
        builder.enter(done)
        return
    }
    if builder.types.is_text_data(left.value_type) || builder.types.is_byte_view_data(left.value_type) {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        let lb = if builder.types.is_text_data(left.value_type) {
            builder.emit_value(Operation.TextBytes(left.slot), anon_bytes, span)
            try builder.pop_value(span)
        } else { left }
        let rb = if builder.types.is_text_data(right.value_type) {
            builder.emit_value(Operation.TextBytes(right.slot), anon_bytes, span)
            try builder.pop_value(span)
        } else { right }
        try lower_bytes_cmp(mut builder, lb, rb, ord_id, less_bits, eq_bits, gt_bits, span)
        return
    }
    if let present(bp) = builder.types.read_byte_product_of(left.value_type) {
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.ProjectByteTail(bp, left.slot), anon_bytes, span)
        let lb = try builder.pop_value(span)
        builder.emit_value(Operation.ProjectByteTail(bp, right.slot), anon_bytes, span)
        let rb = try builder.pop_value(span)
        try lower_bytes_cmp(mut builder, lb, rb, ord_id, less_bits, eq_bits, gt_bits, span)
        return
    }
    if builder.types.optional_payload_of(left.value_type).is_present() {
        try lower_optional_cmp(mut builder, checked, left, right, ord_id, less_bits, eq_bits, gt_bits, span)
        return
    }
    if let present(as_slice) = try array_as_slice(mut builder, left, span) {
        builder.values.push(as_slice)
        let present(other) = try array_as_slice(mut builder, right, span) else { throw LoweringError.Inconsistent(span) }
        let first = try builder.pop_value(span)
        try lower_value_cmp(mut builder, checked, first, other, ord_id, less_bits, eq_bits, gt_bits, span)
        return
    }
    if builder.types.slice_element_of(left.value_type).is_present() {
        try lower_sequence_cmp(mut builder, checked, left, right, ord_id, less_bits, eq_bits, gt_bits, span)
        return
    }
    if let present(prod) = builder.types.product_or_place(left.value_type) {
        var cur_l = if left.root.is_present() { try builder.read_value(left, span, false) } else { left }
        var cur_r = if right.root.is_present() { try builder.read_value(right, span, false) } else { right }
        let l_is_place = builder.types.stored_type(cur_l.value_type).is_present()
        let r_is_place = builder.types.stored_type(cur_r.value_type).is_present()
        if let present(chain) = take unwrap_byte_list_chain(checked, builder.types, prod) {
            var l_place = cur_l
            if builder.types.stored_type(l_place.value_type).is_none() {
                try builder.address(l_place, span)
                l_place = try builder.pop_value(span)
            }
            var r_place = cur_r
            if builder.types.stored_type(r_place.value_type).is_none() {
                try builder.address(r_place, span)
                r_place = try builder.pop_value(span)
            }
            for ci in 1usize..chain.len() {
                let outer = chain[ci - 1usize]
                let inner = chain[ci]
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, l_place.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), span)
                l_place = try builder.pop_value(span)
                builder.emit_value(Operation.ProjectStorage(outer, 0usize, r_place.slot), builder.types.place(Pointee.Product(inner), PointerAccess.Read), span)
                r_place = try builder.pop_value(span)
            }
            let list_p = chain[chain.len() - 1usize]
            let ptr_dt = try field_data_type(mut builder.types, checked[list_p.module_index].products[list_p.index].fields[0usize].field_type, span)
            let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.LoadField(list_p, 0usize, l_place.slot), ptr_dt, span)
            let lb_ptr = try builder.pop_value(span)
            builder.emit(Operation.LoadField(list_p, 1usize, l_place.slot), Scalar.Usize, span)
            let lb_len = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, lb_ptr.slot, lb_len.slot)), anon_bytes, span)
            let lp = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list_p, 0usize, r_place.slot), ptr_dt, span)
            let rb_ptr = try builder.pop_value(span)
            builder.emit(Operation.LoadField(list_p, 1usize, r_place.slot), Scalar.Usize, span)
            let rb_len = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, rb_ptr.slot, rb_len.slot)), anon_bytes, span)
            let rp = try builder.pop_value(span)
            try lower_bytes_cmp(mut builder, lp, rp, ord_id, less_bits, eq_bits, gt_bits, span)
            return
        }
        if prod.module_index >= checked.len() || prod.index >= checked[prod.module_index].products.len() { throw LoweringError.Unsupported(span, UnsupportedReason.ProductMissing) }
        let fields = read checked[prod.module_index].products[prod.index].fields
        if fields.is_empty() {
            builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
            return
        }
        let base_vals = builder.values.len()
        let done = builder.continuation(present(ord_ty), span)
        for fi in 0usize..fields.len() {
            let fdt = try field_data_type(mut builder.types, fields[fi].field_type, span)
            let l_slot = cur_l.slot
            let r_slot = cur_r.slot
            let l_save = cur_l
            let r_save = cur_r
            let lf = if l_is_place {
                if let present(fp) = builder.types.product_of(fdt), !checked[fp.module_index].products[fp.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, l_slot), builder.types.place(Pointee.Product(fp), PointerAccess.Read), span)
                    try builder.pop_value(span)
                } else {
                    builder.emit_value(Operation.LoadField(prod, fi, l_slot), fdt, span)
                    try builder.pop_value(span)
                }
            } else {
                builder.emit_value(Operation.Project(prod, fi, l_slot), fdt, span)
                try builder.pop_value(span)
            }
            let rf = if r_is_place {
                if let present(fp) = builder.types.product_of(fdt), !checked[fp.module_index].products[fp.index].copyable {
                    builder.emit_value(Operation.ProjectStorage(prod, fi, r_slot), builder.types.place(Pointee.Product(fp), PointerAccess.Read), span)
                    try builder.pop_value(span)
                } else {
                    builder.emit_value(Operation.LoadField(prod, fi, r_slot), fdt, span)
                    try builder.pop_value(span)
                }
            } else {
                builder.emit_value(Operation.Project(prod, fi, r_slot), fdt, span)
                try builder.pop_value(span)
            }
            let has_more = fi + 1usize < fields.len()
            if has_more {
                builder.values.push(l_save)
                builder.values.push(r_save)
            }
            try lower_value_cmp(mut builder, checked, lf, rf, ord_id, less_bits, eq_bits, gt_bits, span)
            let f_ord = try builder.pop_value(span)
            if has_more {
                let r_next = try builder.pop_value(span)
                let l_next = try builder.pop_value(span)
                builder.emit(Operation.EnumTest(ord_id, eq_bits, f_ord.slot), Scalar.Bool, span)
                let is_eq = try builder.pop_value(span)
                let f_ord_c = f_ord
                builder.values.push(l_next)
                builder.values.push(r_next)
                let next_blk = builder.continuation(none, span)
                let go_next = builder.edge(next_blk)
                builder.values.truncate(base_vals)
                builder.values.push(f_ord_c)
                let go_done = builder.edge(done)
                builder.values.truncate(base_vals)
                builder.close(Terminator.Branch(is_eq.slot, take go_next, take go_done))
                builder.enter(next_blk)
                cur_r = try builder.pop_value(span)
                cur_l = try builder.pop_value(span)
            } else {
                builder.values.push(f_ord)
                let go_done = builder.edge(done)
                builder.close(Terminator.Jump(take go_done))
            }
        }
        builder.enter(done)
        return
    }
    if let present(eid) = builder.types.enumeration_of(left.value_type) {
        let edef = read checked[eid.module_index].enumerations[eid.index]
        if !edef.has_payloads, let present(tag) = edef.representation.tag() {
            builder.emit(Operation.Cast(tag, Scalar.U64, left.slot), Scalar.U64, span)
            let lt = try builder.pop_value(span)
            builder.emit(Operation.Cast(tag, Scalar.U64, right.slot), Scalar.U64, span)
            let rt = try builder.pop_value(span)
            try lower_value_cmp(mut builder, checked, lt, rt, ord_id, less_bits, eq_bits, gt_bits, span)
            return
        }
    }
    if builder.types.product_of(left.value_type).is_none() && builder.types.enumeration_of(left.value_type).is_none() &&
        builder.types.byte_slice_pointer_of(left.value_type).is_none() && builder.types.read_atomic_of(left.value_type).is_none() &&
        !builder.types.is_ordering(left.value_type) && builder.types.callable_of(left.value_type).is_none() &&
        builder.types.erased_of(left.value_type).is_none() && builder.types.read_byte_product_of(left.value_type).is_none() &&
        builder.types.optional_cell_of(left.value_type).is_none() && !builder.types.is_raw_byte_pointer(left.value_type) &&
        builder.types.array_of(left.value_type).is_none() && builder.types.optional_payload_of(left.value_type).is_none() &&
        builder.types.outcome_of(left.value_type).is_none() &&
        builder.types.text_backing_of(left.value_type).is_none() && builder.types.mutable_bytes_of(left.value_type).is_none() &&
        builder.types.tracked_slice_of(left.value_type).is_none() && builder.types.region_product_of(left.value_type).is_none() &&
        builder.types.exclusive_byte_descriptor_of(left.value_type).is_none(),
        let DataType.Store(id) = left.value_type {
        if checked.is_empty() || !builder.types.contains(id) { throw LoweringError.Inconsistent(span) }
        let ord_ty = builder.types.enumeration_data(ord_id)
        if let present(sc) = store_builtin_scalar(id) {
            if sc.is(Scalar.Unit) || sc.is(Scalar.Never) {
                builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
                return
            }
            let st = DataType.from_scalar(sc)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, st, left.slot)), st, span)
            let ls = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, st, right.slot)), st, span)
            let rs = try builder.pop_value(span)
            try lower_value_cmp(mut builder, checked, ls, rs, ord_id, less_bits, eq_bits, gt_bits, span)
            return
        }
        if builder.types.is_pointer(id) {
            let pty = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, left.slot)), pty, span)
            let lp = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, right.slot)), pty, span)
            let rp = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(1u8, DataType.from_scalar(Scalar.Usize), lp.slot)), Scalar.Usize, span)
            let la = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(1u8, DataType.from_scalar(Scalar.Usize), rp.slot)), Scalar.Usize, span)
            let ra = try builder.pop_value(span)
            try lower_value_cmp(mut builder, checked, la, ra, ord_id, less_bits, eq_bits, gt_bits, span)
            return
        }
        let present(lay) = nylon_types.store.layout.object_layout(builder.types, id) else { throw LoweringError.Unsupported(span, UnsupportedReason.LayoutUnavailable) }
        if lay.size == 0u64 {
            builder.emit_value(Operation.EnumVariant(ord_id, eq_bits), ord_ty, span)
            return
        }
        let (l_place, sz) = try spill_store_value(mut builder, checked, left, span)
        let (r_place, _) = try spill_store_value(mut builder, checked, right, span)
        let u8_ptr = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, u8_ptr, l_place.slot)), u8_ptr, span)
        var cur_l = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, u8_ptr, r_place.slot)), u8_ptr, span)
        var cur_r = try builder.pop_value(span)
        if builder.types.is_product(id) && !builder.types.is_sum(id) {
            var field_tys = List<nylon_types.TypeId>()
            for f in builder.types.product(id).fields.as_slice() { let copied = f.ty; field_tys.push(copied) }
            if !field_tys.is_empty() && lay.fields.len() == field_tys.len() {
                let base_vals = builder.values.len()
                let done = builder.continuation(present(ord_ty), span)
                for fi in 0usize..field_tys.len() {
                    let fty = DataType.Store(field_tys[fi])
                    let l_save = cur_l
                    let r_save = cur_r
                    builder.emit(Operation.Integer(Scalar.Usize, lay.fields[fi] as u128), Scalar.Usize, span)
                    let off_v = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), cur_l.slot, off_v.slot)), u8_ptr, span)
                    let lfp = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, fty, lfp.slot)), fty, span)
                    let lfv = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), cur_r.slot, off_v.slot)), u8_ptr, span)
                    let rfp = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, fty, rfp.slot)), fty, span)
                    let rfv = try builder.pop_value(span)
                    let has_more = fi + 1usize < field_tys.len()
                    if has_more {
                        builder.values.push(l_save)
                        builder.values.push(r_save)
                    }
                    try lower_value_cmp(mut builder, checked, lfv, rfv, ord_id, less_bits, eq_bits, gt_bits, span)
                    let f_ord = try builder.pop_value(span)
                    if has_more {
                        let r_next = try builder.pop_value(span)
                        let l_next = try builder.pop_value(span)
                        builder.emit(Operation.EnumTest(ord_id, eq_bits, f_ord.slot), Scalar.Bool, span)
                        let is_eq = try builder.pop_value(span)
                        let f_ord_c = f_ord
                        builder.values.push(l_next)
                        builder.values.push(r_next)
                        let next_blk = builder.continuation(none, span)
                        let go_next = builder.edge(next_blk)
                        builder.values.truncate(base_vals)
                        builder.values.push(f_ord_c)
                        let go_done = builder.edge(done)
                        builder.values.truncate(base_vals)
                        builder.close(Terminator.Branch(is_eq.slot, take go_next, take go_done))
                        builder.enter(next_blk)
                        cur_r = try builder.pop_value(span)
                        cur_l = try builder.pop_value(span)
                    } else {
                        builder.values.push(f_ord)
                        let go_done = builder.edge(done)
                        builder.close(Terminator.Jump(take go_done))
                    }
                }
                builder.enter(done)
                return
            }
        }
        builder.emit(Operation.Integer(Scalar.Usize, sz as u128), Scalar.Usize, span)
        let sz_v = try builder.pop_value(span)
        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, cur_l.slot, sz_v.slot)), anon_bytes, span)
        let l_bs = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, anon_bytes, cur_r.slot, sz_v.slot)), anon_bytes, span)
        let r_bs = try builder.pop_value(span)
        try lower_bytes_cmp(mut builder, l_bs, r_bs, ord_id, less_bits, eq_bits, gt_bits, span)
        return
    }
    throw LoweringError.Unsupported(span, UnsupportedReason.ComparisonOperand)
}
