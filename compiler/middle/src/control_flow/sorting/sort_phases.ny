import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_frontend.{ CheckedModule }
import nylon_ir.{ Comparison, ExtOp, Operation, Terminator }
import nylon_types.{ DataType, Pointee, Scalar }
import super.super.super.{ Builder, LoweringError, Work, value_type }
import super.{ emit_uadd, emit_usize, sort_cache_element, sort_cache_ptr, sort_elem_arg, sort_elem_ptr }
import nylon_syntax.{ NodeId }

pub parent fn lower_partition_sort_key_first<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, body_expr: NodeId, slot_a: usize, elem_pt: Pointee, base: usize, locals: usize, inner_hdr: usize, next_outer: usize, span: Span): Unit throws LoweringError {
    let key_cur = try builder.pop_value(span)
    builder.leave_scope(locals, span, true)
    builder.values.push(key_cur)
    let dp_s = builder.values[base]
    let prev_s = builder.values[base + 5usize]
    let arg_prev = try sort_elem_arg(mut builder, checked, dp_s, prev_s.slot, elem_pt, span)
    let locals2 = builder.locals.len()
    try builder.bind_raw(slot_a, arg_prev, span, false)
    builder.work.push(Work.SortFinishCompare(elem_pt, true, base, locals2, inner_hdr, next_outer, span))
    builder.work.push(Work.Evaluate(body_expr))
}

pub parent fn lower_partition_sort_finish_compare<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, elem_pt: Pointee, by_key: bool, base: usize, locals: usize, inner_hdr: usize, next_outer: usize, span: Span): Unit throws LoweringError {
    let is_less = if by_key {
        let key_prev = try builder.pop_value(span)
        builder.leave_scope(locals, span, true)
        let key_cur = try builder.pop_value(span)
        let sc = try key_cur.scalar(span)
        builder.emit(Operation.Compare(Comparison.Less, sc, key_cur.slot, key_prev.slot), Scalar.Bool, span)
        try builder.pop_value(span)
    } else {
        let ord_val = try builder.pop_value(span)
        builder.leave_scope(locals, span, true)
        let present(ord_id) = builder.types.enumeration_of(ord_val.value_type) else { throw LoweringError.Inconsistent(span) }
        let ord_enum = read checked[ord_id.module_index].enumerations[ord_id.index]
        let present(less_idx) = ord_enum.variant_indices.get(b"Less".to_vec()) else { throw LoweringError.Inconsistent(span) }
        let less_bits = ord_enum.variants[*less_idx].discriminant_bits
        builder.emit(Operation.EnumTest(ord_id, less_bits, ord_val.slot), Scalar.Bool, span)
        try builder.pop_value(span)
    }
    let do_swap = builder.continuation(none, span)
    let go_swap = builder.edge(do_swap)
    builder.values.truncate(base + 4usize)
    let go_break = builder.edge(next_outer)
    builder.close(Terminator.Branch(is_less.slot, take go_swap, take go_break))
    builder.enter(do_swap)
    let dp = builder.values[base]
    let j_v = builder.values[base + 4usize]
    let prev_v = builder.values[base + 5usize]
    let elem_ty = builder.types.pointee_value_type(elem_pt)
    let p_prev = try sort_elem_ptr(mut builder, dp, prev_v.slot, elem_pt, span)
    let p_cur = try sort_elem_ptr(mut builder, dp, j_v.slot, elem_pt, span)
    builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, p_prev.slot)), elem_ty, span)
    let v_prev = try builder.pop_value(span)
    builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, p_cur.slot)), elem_ty, span)
    let v_cur = try builder.pop_value(span)
    builder.emit(Operation.Ext(ExtOp.make(6u8, elem_ty, p_prev.slot, v_cur.slot)), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
    builder.emit(Operation.Ext(ExtOp.make(6u8, elem_ty, p_cur.slot, v_prev.slot)), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
    builder.values[base + 4usize] = prev_v
    builder.values.truncate(base + 5usize)
    let back_inner = builder.edge(inner_hdr)
    builder.close(Terminator.Jump(take back_inner))
}

pub parent fn lower_partition_sort_cache_start<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, body_expr: NodeId, slot_a: usize, elem_pt: Pointee, scalar: Scalar, base: usize, header: usize, span: Span): Unit throws LoweringError {
    let data = builder.values[base]
    let index = builder.values[base + 3usize]
    let argument = try sort_elem_arg(mut builder, checked, data, index.slot, elem_pt, span)
    let locals = builder.locals.len()
    try builder.bind_raw(slot_a, argument, span, false)
    builder.work.push(Work.SortCacheKey(scalar, base, locals, header, span))
    builder.work.push(Work.Evaluate(body_expr))
}

pub parent fn lower_partition_sort_cache_key<region r>(mut builder: Builder<region r>, scalar: Scalar, base: usize, locals: usize, header: usize, span: Span): Unit throws LoweringError {
    let key = try builder.pop_value(span)
    builder.leave_scope(locals, span, true)
    let pointer = try sort_cache_ptr(mut builder, base, span)
    let index = builder.values[base + 3usize]
    let address = try sort_cache_element(mut builder, pointer, index.slot, scalar, span)
    builder.emit(Operation.Ext(ExtOp.make(6u8, DataType.from_scalar(scalar), address.slot, key.slot)), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
    let one = try emit_usize(mut builder, 1u128, span)
    builder.values[base + 3usize] = try emit_uadd(mut builder, index.slot, one.slot, span)
    let next = builder.edge(header)
    builder.close(Terminator.Jump(take next))
}
