import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_frontend.{ CheckedModule }
import nylon_ir.{ Comparison, Operation, Terminator }
import nylon_types.{ Pointee, Scalar }
import super.super.super.{ Builder, LoweringError, SortTargets, Work, value_type }
import super.{ emit_ucmp, emit_usize, sort_cache_load, sort_cache_ptr, sort_elem_arg }
import nylon_syntax.{ NodeId }

pub parent fn lower_partition_sort_stable_cached<region r>(mut builder: Builder<region r>, base: usize, scalar: Scalar, locals: usize, targets: SortTargets, span: Span): Unit throws LoweringError {
    let pointer = try sort_cache_ptr(mut builder, base, span)
    let lhs = builder.values[base + 14usize]
    let rhs = builder.values[base + 15usize]
    let key_l = try sort_cache_load(mut builder, pointer, lhs.slot, scalar, span)
    let key_r = try sort_cache_load(mut builder, pointer, rhs.slot, scalar, span)
    builder.values.push(key_l)
    builder.values.push(key_r)
    builder.work.push(Work.SortStableFinish(true, base, locals, targets, span))
}

pub parent fn lower_partition_sort_stable_key_first<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, body_expr: NodeId, slot_a: usize, elem_pt: Pointee, base: usize, locals: usize, targets: SortTargets, span: Span): Unit throws LoweringError {
    let key_l = try builder.pop_value(span)
    builder.leave_scope(locals, span, true)
    builder.values.push(key_l)
    let dp_s = builder.values[base]
    let rhs_s = builder.values[base + 15usize]
    let arg_r = try sort_elem_arg(mut builder, checked, dp_s, rhs_s.slot, elem_pt, span)
    let locals2 = builder.locals.len()
    try builder.bind_raw(slot_a, arg_r, span, false)
    builder.work.push(Work.SortStableFinish(true, base, locals2, targets, span))
    builder.work.push(Work.Evaluate(body_expr))
}

pub parent fn lower_partition_sort_stable_finish<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, by_key: bool, base: usize, locals: usize, targets: SortTargets, span: Span): Unit throws LoweringError {
    let is_less = if by_key {
        let key_r = try builder.pop_value(span)
        builder.leave_scope(locals, span, true)
        let key_l = try builder.pop_value(span)
        let sc = try key_l.scalar(span)
        builder.emit(Operation.Compare(Comparison.Less, sc, key_l.slot, key_r.slot), Scalar.Bool, span)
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
    let caller = builder.values[base + 16usize]
    let zero_c = try emit_usize(mut builder, 0u128, span)
    let is_c0 = try emit_ucmp(mut builder, Comparison.Equal, caller.slot, zero_c.slot, span)
    builder.values.push(is_less)
    let c0_blk = builder.continuation(none, span)
    let c12_blk = builder.continuation(none, span)
    let go_c0 = builder.edge(c0_blk)
    let go_c12 = builder.edge(c12_blk)
    builder.close(Terminator.Branch(is_c0.slot, take go_c0, take go_c12))
    builder.enter(c0_blk)
    let less_0 = try builder.pop_value(span)
    let e_ins_swap = builder.edge(targets.ins_swap)
    let e_ins_next = builder.edge(targets.ins_next)
    builder.close(Terminator.Branch(less_0.slot, take e_ins_swap, take e_ins_next))
    builder.enter(c12_blk)
    let one_c = try emit_usize(mut builder, 1u128, span)
    let c1_caller = builder.values[base + 16usize]
    let is_c1 = try emit_ucmp(mut builder, Comparison.Equal, c1_caller.slot, one_c.slot, span)
    let c1_blk = builder.continuation(none, span)
    let c2_blk = builder.continuation(none, span)
    let go_c1 = builder.edge(c1_blk)
    let go_c2 = builder.edge(c2_blk)
    builder.close(Terminator.Branch(is_c1.slot, take go_c1, take go_c2))
    builder.enter(c1_blk)
    let less_1 = try builder.pop_value(span)
    let e_q_need = builder.edge(targets.quick_need)
    let e_q_skip = builder.edge(targets.sym_pop)
    builder.close(Terminator.Branch(less_1.slot, take e_q_need, take e_q_skip))
    builder.enter(c2_blk)
    let less_2 = try builder.pop_value(span)
    let e_bs_lt = builder.edge(targets.bs_lt)
    let e_bs_ge = builder.edge(targets.bs_ge)
    builder.close(Terminator.Branch(less_2.slot, take e_bs_lt, take e_bs_ge))
}
