import alloc.vec.{ List, with_capacity }
import mettle_foundation.{ Span }
import mettle_frontend.{ Binding, BodyFacts, CheckedModule, MutArgument, SourceFile }
import mettle_ir.{ Arithmetic, Comparison, ExtOp, FunctionId, Instruction, Operation, Terminator }
import mettle_syntax.{ NodeId, NodeKind, Parsed }
import mettle_types.{ CopyPayload, DataType, FieldType, Pointee, Scalar }
import mettle_frontend as frontend
import super.{ Builder, LocalEvent, LoweringError, Value, Work, child, emit_zero_value, owns_value, parameter_value, value_type }
import super.places.storage_place
import super.coercions.{ coerce_call_arg, coerce_value_to }
import super.patterns.{ field_data_type, split_owned_product }
import super.values.lower_value_eq

pub parent fn lower_pointer_method(mut builder: Builder, read parsed: Parsed,
    read expressions: BodyFacts, id: NodeId): Unit throws LoweringError {
    let span = parsed.nodes[id.index as usize].span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    match fact.binding {
        present(Binding.AtomicLoad(_)) => {
            let order = try builder.pop_value(span)
            let address = try builder.pop_value(span)
            let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.AtomicLoad(address.slot, order.slot), DataType.Pointer(pointer), span)
        },
        present(Binding.AtomicCompareExchange(_)) => {
            let failure_order = try builder.pop_value(span)
            let success_order = try builder.pop_value(span)
            let desired = try builder.pop_value(span)
            let expected = try builder.pop_value(span)
            let address = try builder.pop_value(span)
            let present(outcome) = fact.outcome else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.AtomicCompareExchange(address.slot, expected.slot, desired.slot, success_order.slot, failure_order.slot),
                DataType.Outcome(outcome), span)
        },
        present(Binding.PointerAdd) => {
            let offset = try builder.pop_value(span)
            let base = try builder.pop_value(span)
            let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
            if let present(scalar) = pointer.scalar() {
                builder.emit_value(Operation.PointerAdd(scalar, base.slot, offset.slot), DataType.Pointer(pointer), span)
            } else {
                let elem_ty = pointer.pointee.value_type()
                builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, base.slot, offset.slot)), DataType.Pointer(pointer), span)
            }
        },
        present(Binding.PointerCast) => {
            let operand = try builder.pop_value(span)
            let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
            if let present(scalar) = pointer.scalar() {
                builder.emit_value(Operation.PointerCast(scalar, operand.slot), DataType.Pointer(pointer), span)
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.Pointer(pointer), operand.slot)), DataType.Pointer(pointer), span)
            }
        },
        present(Binding.PointerReadUnaligned) => {
            let operand = try builder.pop_value(span)
            let present(scalar) = fact.scalar else { throw LoweringError.Inconsistent(span) }
            builder.emit(Operation.PointerReadUnaligned(scalar, operand.slot), scalar, span)
        },
        _ => { throw LoweringError.Inconsistent(span) }
    }
}

pub parent fn schedule_ptr_intrinsic(mut builder: Builder, read parsed: Parsed, id: NodeId, binding: Binding?, span: Span): bool {
    let present(Binding.Ext(k, flags, a, b, c)) = binding else { return false }
    if k == 20u8 {
        if flags == 1u8 || flags == 2u8 {
            builder.work.push(Work.PtrIntrinsic(id))
            builder.work.push(Work.Evaluate(a))
            return true
        }
        builder.emit(Operation.Unit, Scalar.Unit, span)
        return true
    }
    if k == 21u8 {
        builder.emit(Operation.Boolean(flags != 0u8), Scalar.Bool, span)
        return true
    }
    if k == 25u8 || k == 27u8 || k == 28u8 || k == 39u8 {
        builder.work.push(Work.PtrIntrinsic(id))
        return true
    }
    if k == 15u8 && flags == 6u8 {
        builder.work.push(Work.PtrIntrinsic(id))
        var target_a = a
        while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
            target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
        }
        let an = parsed.nodes[target_a.index as usize]
        if an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field) || an.kind.is(NodeKind.Index) {
            return true
        }
        if an.kind.is(NodeKind.Unary) {
            builder.work.push(Work.Evaluate(child(parsed, an, 0usize)))
            return true
        }
        builder.work.push(Work.Evaluate(a))
        return true
    }
    builder.work.push(Work.PtrIntrinsic(id))
    if k == 18u8 && flags == 1u8 {
        var target_a = a
        while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
            target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
        }
        let an = parsed.nodes[target_a.index as usize]
        if an.kind.is(NodeKind.Unary) {
            let inner = child(parsed, an, 0usize)
            let in_n = parsed.nodes[inner.index as usize]
            if in_n.kind.is(NodeKind.Name) || in_n.kind.is(NodeKind.Field) { return true }
        }
        if an.kind.is(NodeKind.Name) { return true }
        if an.kind.is(NodeKind.Field) {
            var base_id = child(parsed, an, 0usize)
            while parsed.nodes[base_id.index as usize].kind.is(NodeKind.Group) {
                base_id = child(parsed, parsed.nodes[base_id.index as usize], 0usize)
            }
            let bn = parsed.nodes[base_id.index as usize]
            if bn.kind.is(NodeKind.Unary) {
                builder.work.push(Work.Evaluate(child(parsed, bn, 0usize)))
                return true
            }
            return true
        }
    }
    if k == 30u8 && flags == 1u8 {
        builder.work.push(Work.Evaluate(b))
        return true
    }
    if k == 31u8 {
        builder.work.push(Work.Evaluate(b))
        return true
    }
    if k == 35u8 {
        let an = parsed.nodes[a.index as usize]
        builder.work.push(Work.Evaluate(b))
        if !(an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field) || an.kind.is(NodeKind.Index)) {
            builder.work.push(Work.Evaluate(a))
        }
        return true
    }
    if k == 36u8 {
        builder.work.push(Work.Evaluate(a))
        return true
    }
    if k == 7u8 {
        builder.work.push(Work.Evaluate(c))
        builder.work.push(Work.Evaluate(b))
        builder.work.push(Work.Evaluate(a))
    } else if k == 33u8 && flags == 2u8 {
        builder.work.push(Work.Evaluate(b))
    } else if k == 4u8 || k == 6u8 || k == 8u8 || (k >= 9u8 && k <= 14u8) || k == 16u8 || k == 23u8 || k == 24u8 || k == 30u8 || k == 33u8 || k == 34u8 || k == 37u8 || k == 38u8 || k == 40u8 {
        builder.work.push(Work.Evaluate(b))
        builder.work.push(Work.Evaluate(a))
    } else {
        builder.work.push(Work.Evaluate(a))
    }
    true
}

fn lower_byte_view_op(mut builder: Builder, haystack: Value, needle: Value, flags: u8, at: Span): Unit throws LoweringError {
    let hay = if haystack.value_type.is_text() {
        builder.emit_value(Operation.TextBytes(haystack.slot), DataType.BorrowedBytes, at)
        try builder.pop_value(at)
    } else { haystack }
    if flags == 2u8 || flags == 3u8 || flags == 5u8 {
        if let DataType.Scalar(Scalar.U8) = needle.value_type {
            builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
            let hlen = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            let zero = try builder.pop_value(at)
            let res_ty = if flags == 2u8 { DataType.Scalar(Scalar.Bool) } else { DataType.Optional(CopyPayload.Scalar(Scalar.Usize)) }
            let base_vals = builder.values.len()
            let done = builder.continuation(present(res_ty), at)
            builder.values.push(zero)
            builder.values.push(hlen)
            builder.values.push(hay)
            builder.values.push(needle)
            let header = builder.continuation(none, at)
            let enter_e = builder.edge(header)
            builder.close(Terminator.Jump(take enter_e))
            builder.enter(header)
            let cur_i = builder.values[base_vals]
            let cur_len = builder.values[base_vals + 1usize]
            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_len.slot), Scalar.Bool, at)
            let in_bounds = try builder.pop_value(at)
            let step_blk = builder.continuation(none, at)
            let go_step = builder.edge(step_blk)
            builder.values.truncate(base_vals)
            let miss_blk = builder.continuation(none, at)
            let go_miss = builder.edge(miss_blk)
            builder.close(Terminator.Branch(in_bounds.slot, take go_step, take go_miss))
            builder.enter(step_blk)
            let s_i = builder.values[base_vals]
            let s_len = builder.values[base_vals + 1usize]
            let s_hay = builder.values[base_vals + 2usize]
            let s_ndl = builder.values[base_vals + 3usize]
            builder.emit_value(Operation.SliceIndex(s_hay.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
            let hb = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, hb.slot, s_ndl.slot), Scalar.Bool, at)
            let matched = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
            let one = try builder.pop_value(at)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
            let next_i = try builder.pop_value(at)
            builder.values.truncate(base_vals)
            if flags == 2u8 {
                let hit_blk = builder.continuation(none, at)
                let go_hit = builder.edge(hit_blk)
                builder.values.push(next_i)
                builder.values.push(s_len)
                builder.values.push(s_hay)
                builder.values.push(s_ndl)
                let go_next = builder.edge(header)
                builder.close(Terminator.Branch(matched.slot, take go_hit, take go_next))
                builder.enter(hit_blk)
                builder.emit(Operation.Boolean(true), Scalar.Bool, at)
                let e_h = builder.edge(done)
                builder.close(Terminator.Jump(take e_h))
                builder.enter(miss_blk)
                builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                let e_m = builder.edge(done)
                builder.close(Terminator.Jump(take e_m))
                builder.enter(done)
            } else {
                builder.values.push(s_i)
                let hb2 = builder.continuation(none, at)
                let e_hit = builder.edge(hb2)
                builder.values.truncate(base_vals)
                builder.values.push(next_i)
                builder.values.push(s_len)
                builder.values.push(s_hay)
                builder.values.push(s_ndl)
                let go_next = builder.edge(header)
                builder.close(Terminator.Branch(matched.slot, take e_hit, take go_next))
                builder.enter(hb2)
                let found_i = builder.values[base_vals]
                builder.values.truncate(base_vals)
                builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.Usize), present(found_i.slot)), res_ty, at)
                let j_hit = builder.edge(done)
                builder.close(Terminator.Jump(take j_hit))
                builder.enter(miss_blk)
                builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.Usize), none), res_ty, at)
                let j_miss = builder.edge(done)
                builder.close(Terminator.Jump(take j_miss))
                builder.enter(done)
            }
            return
        }
        let ndl = if needle.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(needle.slot), DataType.BorrowedBytes, at)
            try builder.pop_value(at)
        } else { needle }
        builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
        let hlen = try builder.pop_value(at)
        builder.emit(Operation.SliceLength(ndl.slot), Scalar.Usize, at)
        let nlen = try builder.pop_value(at)
        let res_ty = if flags == 2u8 { DataType.Scalar(Scalar.Bool) } else { DataType.Optional(CopyPayload.Scalar(Scalar.Usize)) }
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let miss_blk = builder.continuation(none, at)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, hlen.slot, nlen.slot), Scalar.Bool, at)
        let too_short = try builder.pop_value(at)
        let go_short = builder.edge(miss_blk)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, hlen.slot, nlen.slot), Scalar.Usize, at)
        let max_pos = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        let zero = try builder.pop_value(at)
        builder.values.push(zero)
        builder.values.push(max_pos)
        builder.values.push(nlen)
        builder.values.push(hay)
        builder.values.push(ndl)
        let outer = builder.continuation(none, at)
        let go_outer = builder.edge(outer)
        builder.close(Terminator.Branch(too_short.slot, take go_short, take go_outer))
        builder.enter(outer)
        let o_pos = builder.values[base_vals]
        let o_max = builder.values[base_vals + 1usize]
        let o_nlen = builder.values[base_vals + 2usize]
        let o_hay = builder.values[base_vals + 3usize]
        let o_ndl = builder.values[base_vals + 4usize]
        builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.Usize, o_pos.slot, o_max.slot), Scalar.Bool, at)
        let outer_ok = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        let j_zero = try builder.pop_value(at)
        builder.values.push(j_zero)
        let inner = builder.continuation(none, at)
        let go_inner = builder.edge(inner)
        builder.values.truncate(base_vals)
        let go_end = builder.edge(miss_blk)
        builder.close(Terminator.Branch(outer_ok.slot, take go_inner, take go_end))
        builder.enter(inner)
        let i_pos = builder.values[base_vals]
        let i_max = builder.values[base_vals + 1usize]
        let i_nlen = builder.values[base_vals + 2usize]
        let i_hay = builder.values[base_vals + 3usize]
        let i_ndl = builder.values[base_vals + 4usize]
        let i_j = builder.values[base_vals + 5usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, i_j.slot, i_nlen.slot), Scalar.Bool, at)
        let inner_ok = try builder.pop_value(at)
        let cmp_blk = builder.continuation(none, at)
        let go_cmp = builder.edge(cmp_blk)
        builder.values.truncate(base_vals)
        if flags == 3u8 || flags == 5u8 { builder.values.push(i_pos) }
        let hit_blk = builder.continuation(none, at)
        let go_hit = builder.edge(hit_blk)
        builder.close(Terminator.Branch(inner_ok.slot, take go_cmp, take go_hit))
        builder.enter(cmp_blk)
        let c_pos = builder.values[base_vals]
        let c_max = builder.values[base_vals + 1usize]
        let c_nlen = builder.values[base_vals + 2usize]
        let c_hay = builder.values[base_vals + 3usize]
        let c_ndl = builder.values[base_vals + 4usize]
        let c_j = builder.values[base_vals + 5usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, c_pos.slot, c_j.slot), Scalar.Usize, at)
        let h_idx = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(c_hay.slot, h_idx.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
        let hb = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(c_ndl.slot, c_j.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
        let nb = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, hb.slot, nb.slot), Scalar.Bool, at)
        let b_eq = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
        let one = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, c_j.slot, one.slot), Scalar.Usize, at)
        let next_j = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, c_pos.slot, one.slot), Scalar.Usize, at)
        let next_pos = try builder.pop_value(at)
        let c_max2 = c_max
        let c_nlen2 = c_nlen
        let c_hay2 = c_hay
        let c_ndl2 = c_ndl
        builder.values.truncate(base_vals)
        builder.values.push(c_pos)
        builder.values.push(c_max)
        builder.values.push(c_nlen)
        builder.values.push(c_hay)
        builder.values.push(c_ndl)
        builder.values.push(next_j)
        let go_next_j = builder.edge(inner)
        builder.values.truncate(base_vals)
        builder.values.push(next_pos)
        builder.values.push(c_max2)
        builder.values.push(c_nlen2)
        builder.values.push(c_hay2)
        builder.values.push(c_ndl2)
        let go_next_pos = builder.edge(outer)
        builder.close(Terminator.Branch(b_eq.slot, take go_next_j, take go_next_pos))
        builder.enter(hit_blk)
        if flags == 2u8 {
            builder.emit(Operation.Boolean(true), Scalar.Bool, at)
        } else {
            let found_pos = builder.values[base_vals]
            builder.values.truncate(base_vals)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.Usize), present(found_pos.slot)), res_ty, at)
        }
        let j_hit = builder.edge(done)
        builder.close(Terminator.Jump(take j_hit))
        builder.enter(miss_blk)
        if flags == 2u8 {
            builder.emit(Operation.Boolean(false), Scalar.Bool, at)
        } else {
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.Usize), none), res_ty, at)
        }
        let j_miss = builder.edge(done)
        builder.close(Terminator.Jump(take j_miss))
        builder.enter(done)
        return
    }
    let pat = if needle.value_type.is_text() {
        builder.emit_value(Operation.TextBytes(needle.slot), DataType.BorrowedBytes, at)
        try builder.pop_value(at)
    } else { needle }
    builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
    let hlen = try builder.pop_value(at)
    builder.emit(Operation.SliceLength(pat.slot), Scalar.Usize, at)
    let plen = try builder.pop_value(at)
    let is_strip = flags == 4u8
    let res_ty = if is_strip { DataType.Optional(CopyPayload.Text) } else { DataType.Scalar(Scalar.Bool) }
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    let mismatch = builder.continuation(none, at)
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, hlen.slot, plen.slot), Scalar.Bool, at)
    let too_short = try builder.pop_value(at)
    let no_len = builder.edge(mismatch)
    let offset = if flags == 1u8 {
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, hlen.slot, plen.slot), Scalar.Usize, at)
        try builder.pop_value(at)
    } else {
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        try builder.pop_value(at)
    }
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let zero = try builder.pop_value(at)
    builder.values.push(zero)
    builder.values.push(plen)
    builder.values.push(offset)
    builder.values.push(hay)
    builder.values.push(pat)
    let header = builder.continuation(none, at)
    let go_loop = builder.edge(header)
    builder.close(Terminator.Branch(too_short.slot, take no_len, take go_loop))
    builder.enter(header)
    let cur_i = builder.values[base_vals]
    let cur_plen = builder.values[base_vals + 1usize]
    let cur_off = builder.values[base_vals + 2usize]
    let cur_hay = builder.values[base_vals + 3usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_plen.slot), Scalar.Bool, at)
    let in_bounds = try builder.pop_value(at)
    let step_blk = builder.continuation(none, at)
    let go_step = builder.edge(step_blk)
    builder.values.truncate(base_vals)
    if is_strip {
        builder.values.push(cur_hay)
        builder.values.push(cur_plen)
    }
    let ok_blk = builder.continuation(none, at)
    let go_ok = builder.edge(ok_blk)
    builder.close(Terminator.Branch(in_bounds.slot, take go_step, take go_ok))
    builder.enter(step_blk)
    let s_i = builder.values[base_vals]
    let s_plen = builder.values[base_vals + 1usize]
    let s_off = builder.values[base_vals + 2usize]
    let s_hay = builder.values[base_vals + 3usize]
    let s_pat = builder.values[base_vals + 4usize]
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_off.slot, s_i.slot), Scalar.Usize, at)
    let h_idx = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(s_hay.slot, h_idx.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
    let hb = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(s_pat.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
    let pb = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, hb.slot, pb.slot), Scalar.Bool, at)
    let b_eq = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
    let one = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
    let next_i = try builder.pop_value(at)
    builder.values.truncate(base_vals)
    let go_bad = builder.edge(mismatch)
    builder.values.push(next_i)
    builder.values.push(s_plen)
    builder.values.push(s_off)
    builder.values.push(s_hay)
    builder.values.push(s_pat)
    let go_next = builder.edge(header)
    builder.close(Terminator.Branch(b_eq.slot, take go_next, take go_bad))
    builder.enter(mismatch)
    if is_strip {
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, none), res_ty, at)
    } else {
        builder.emit(Operation.Boolean(false), Scalar.Bool, at)
    }
    let e1 = builder.edge(done)
    builder.close(Terminator.Jump(take e1))
    builder.enter(ok_blk)
    if is_strip {
        let ok_hay = builder.values[base_vals]
        let ok_plen = builder.values[base_vals + 1usize]
        builder.values.truncate(base_vals)
        builder.emit_value(Operation.SliceRange(ok_hay.slot, ok_plen.slot, none, false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, at)
        let tail_slice = try builder.pop_value(at)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedText, tail_slice.slot)), DataType.BorrowedText, at)
        let text_val = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Text, present(text_val.slot)), res_ty, at)
    } else {
        builder.emit(Operation.Boolean(true), Scalar.Bool, at)
    }
    let e2 = builder.edge(done)
    builder.close(Terminator.Jump(take e2))
    builder.enter(done)
}

pub parent fn lower_bytes_eq(mut builder: Builder, left: Value, right: Value, want_eq: bool, at: Span): Unit throws LoweringError {
    let lhs = if left.value_type.is_text() {
        builder.emit_value(Operation.TextBytes(left.slot), DataType.BorrowedBytes, at)
        try builder.pop_value(at)
    } else { left }
    let rhs = if right.value_type.is_text() {
        builder.emit_value(Operation.TextBytes(right.slot), DataType.BorrowedBytes, at)
        try builder.pop_value(at)
    } else { right }
    builder.emit(Operation.SliceLength(lhs.slot), Scalar.Usize, at)
    let llen = try builder.pop_value(at)
    builder.emit(Operation.SliceLength(rhs.slot), Scalar.Usize, at)
    let rlen = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, llen.slot, rlen.slot), Scalar.Bool, at)
    let same_len = try builder.pop_value(at)
    let done = builder.continuation(present(DataType.Scalar(Scalar.Bool)), at)
    let mismatch = builder.continuation(none, at)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let zero = try builder.pop_value(at)
    let base_vals = builder.values.len()
    let no_len = builder.edge(mismatch)
    builder.values.push(zero)
    builder.values.push(llen)
    builder.values.push(lhs)
    builder.values.push(rhs)
    let header = builder.continuation(none, at)
    let go_loop = builder.edge(header)
    builder.close(Terminator.Branch(same_len.slot, take go_loop, take no_len))
    builder.enter(header)
    let cur_i = builder.values[base_vals]
    let cur_len = builder.values[base_vals + 1usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_len.slot), Scalar.Bool, at)
    let in_bounds = try builder.pop_value(at)
    let step_blk = builder.continuation(none, at)
    let go_step = builder.edge(step_blk)
    builder.values.truncate(base_vals)
    let eq_blk = builder.continuation(none, at)
    let go_eq = builder.edge(eq_blk)
    builder.close(Terminator.Branch(in_bounds.slot, take go_step, take go_eq))
    builder.enter(step_blk)
    let s_i = builder.values[base_vals]
    let s_len = builder.values[base_vals + 1usize]
    let s_lhs = builder.values[base_vals + 2usize]
    let s_rhs = builder.values[base_vals + 3usize]
    builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
    let lb = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), at)
    let rb = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, lb.slot, rb.slot), Scalar.Bool, at)
    let b_eq = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
    let one = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
    let next_i = try builder.pop_value(at)
    builder.values.truncate(base_vals)
    let go_bad = builder.edge(mismatch)
    builder.values.push(next_i)
    builder.values.push(s_len)
    builder.values.push(s_lhs)
    builder.values.push(s_rhs)
    let go_next = builder.edge(header)
    builder.close(Terminator.Branch(b_eq.slot, take go_next, take go_bad))
    builder.enter(mismatch)
    builder.emit(Operation.Boolean(!want_eq), Scalar.Bool, at)
    let e1 = builder.edge(done)
    builder.close(Terminator.Jump(take e1))
    builder.enter(eq_blk)
    builder.emit(Operation.Boolean(want_eq), Scalar.Bool, at)
    let e2 = builder.edge(done)
    builder.close(Terminator.Jump(take e2))
    builder.enter(done)
}

pub parent fn lower_ptr_intrinsic(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts, read signature: frontend.Function, id: NodeId): Unit throws LoweringError {
    let span = parsed.nodes[id.index as usize].span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let present(Binding.Ext(k, flags, a, b, c)) = fact.binding else { throw LoweringError.Inconsistent(span) }
    if k == 0u8 {
        let operand = try builder.pop_value(span)
        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Ext(ExtOp.make(0u8, DataType.Pointer(pointer), operand.slot)), DataType.Pointer(pointer), span)
        return
    }
    if k == 1u8 {
        let operand = try builder.pop_value(span)
        builder.emit(Operation.Ext(ExtOp.make(1u8, DataType.Scalar(Scalar.Usize), operand.slot)), Scalar.Usize, span)
        return
    }
    if k == 2u8 {
        let operand = try builder.pop_value(span)
        builder.emit(Operation.Ext(ExtOp.make(2u8, DataType.Scalar(Scalar.Bool), operand.slot)), Scalar.Bool, span)
        return
    }
    if k == 3u8 {
        let operand = try builder.pop_value(span)
        if let present(pointer) = fact.pointer {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.Pointer(pointer), operand.slot)), DataType.Pointer(pointer), span)
        } else if let present(DataType.ByteSlicePointer(access)) = value_type(fact), let DataType.Product(id) = operand.value_type {
            let fields = read checked[id.module_index].products[id.index].fields
            if fields.len() != 2usize { throw LoweringError.Unsupported(span) }
            let FieldType.ThinPointer(source_access, Pointee.Scalar(Scalar.U8)) = fields[0usize].field_type else {
                throw LoweringError.Unsupported(span)
            }
            let FieldType.Scalar(Scalar.Usize) = fields[1usize].field_type else { throw LoweringError.Unsupported(span) }
            let (address, count) = if let present(root) = operand.root {
                if checked[id.module_index].products[id.index].destructor.is_present() { throw LoweringError.Unsupported(span) }
                let parts = try split_owned_product(mut builder, checked, id, root, span)
                (parts[0usize], parts[1usize])
            } else {
                let data = DataType.Pointer(mettle_types.ThinPointer(source_access, Pointee.Scalar(Scalar.U8)))
                builder.emit_value(Operation.Project(id, 0usize, operand.slot), data, span)
                let address = try builder.pop_value(span)
                let length = DataType.Scalar(Scalar.Usize)
                builder.emit_value(Operation.Project(id, 1usize, operand.slot), length, span)
                (address, try builder.pop_value(span))
            }
            let target = DataType.ByteSlicePointer(access)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, target, address.slot, count.slot, flags: 1u8)), target, span)
        } else if let present(DataType.Scalar(dst)) = value_type(fact), let DataType.Scalar(src) = operand.value_type, !src.is(dst) {
            if src.casts_to(dst) {
                builder.emit(Operation.Cast(src, dst, operand.slot), dst, span)
            } else {
                builder.emit(Operation.Ext(ExtOp.make(3u8, DataType.Scalar(dst), operand.slot)), dst, span)
            }
        } else {
            builder.values.push(operand)
        }
        return
    }
    if k == 4u8 {
        let offset = try builder.pop_value(span)
        let base = try builder.pop_value(span)
        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
        let elem_ty = pointer.pointee.value_type()
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, base.slot, offset.slot)), DataType.Pointer(pointer), span)
        return
    }
    if k == 5u8 {
        let ptr_val = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Ext(ExtOp.make(5u8, res_ty, ptr_val.slot)), res_ty, span)
        return
    }
    if k == 6u8 {
        let val_op = try builder.pop_value(span)
        let ptr_op = try builder.pop_value(span)
        let raw_val = try builder.take_value(val_op, span)
        builder.emit(Operation.Ext(ExtOp.make(6u8, raw_val.value_type, ptr_op.slot, raw_val.slot)), Scalar.Unit, span)
        return
    }
    if k == 7u8 {
        let count = try builder.pop_value(span)
        let dst = try builder.pop_value(span)
        let src = try builder.pop_value(span)
        let elem_ty = if let DataType.Pointer(pt) = src.value_type {
            pt.pointee.value_type()
        } else { DataType.Scalar(Scalar.U8) }
        builder.emit(Operation.Ext(ExtOp.make(7u8, elem_ty, src.slot, dst.slot, count.slot, flags)), Scalar.Unit, span)
        return
    }
    if k == 8u8 {
        let len_op = try builder.pop_value(span)
        let ptr_op = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, res_ty, ptr_op.slot, len_op.slot)), res_ty, span)
        return
    }
    if k >= 9u8 && k <= 11u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        let sc = try left.scalar(span)
        builder.emit_value(Operation.Ext(ExtOp.make(k, DataType.Scalar(sc), left.slot, right.slot)),
            DataType.Optional(CopyPayload.Scalar(sc)), span)
        return
    }
    if k >= 12u8 && k <= 14u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        let sc = try left.scalar(span)
        builder.emit(Operation.Ext(ExtOp.make(k, DataType.Scalar(sc), left.slot, right.slot)), sc, span)
        return
    }
    if k == 15u8 {
        if flags == 6u8 {
            let present(val_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
            var target_a = a
            while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
                target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
            }
            let an = parsed.nodes[target_a.index as usize]
            if an.kind.is(NodeKind.Name), let present(tf) = expressions.expression(target_a) {
                let resolved_slot: usize? = match tf.binding {
                    present(Binding.Local(slot)) => present(slot),
                    present(Binding.Parameter(p_idx)) =>
                        if builder.local_indices[signature.local_count + p_idx].is_present() { present(signature.local_count + p_idx) } else { none },
                    _ => none
                }
                if let present(slot) = resolved_slot {
                    let pos = try builder.local_position(slot, span)
                    let cur = builder.locals[pos].value
                    builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, an.span))
                    builder.blocks[builder.current].locals.push(LocalEvent.Initialize(slot))
                    if let present(dest_root) = cur.root {
                        builder.emit_value(Operation.MoveOwned(dest_root), val_ty, span)
                        try builder.protect(val_ty, span)
                        let old_val = try builder.pop_value(span)
                        let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(dest_root, none_val.slot), span))
                        builder.values.push(old_val)
                    } else if cur.value_type.stored_type().is_present() {
                        let old_val = try builder.load(cur, span)
                        let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                        try builder.store(cur, none_val, span)
                        builder.values.push(old_val)
                    } else {
                        let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                        builder.locals[pos].value = none_val
                        builder.values.push(cur)
                    }
                    return
                }
                if let present(Binding.Parameter(p_idx)) = tf.binding {
                    let pv = try parameter_value(mut builder, expressions, signature, p_idx, span)
                    if pv.value_type.stored_type().is_present() || (if let DataType.Pointer(_) = pv.value_type { true } else { false }) {
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, pv.slot)), val_ty, span)
                        if owns_value(checked, val_ty) { try builder.protect(val_ty, span) }
                        let old_val = try builder.pop_value(span)
                        let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                        builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, pv.slot, none_val.slot)), Scalar.Unit, span)
                        let _ = try builder.pop_value(span)
                        builder.values.push(old_val)
                    } else {
                        builder.values.push(pv)
                    }
                    return
                }
            }
            if an.kind.is(NodeKind.Field),
                let present(tf) = expressions.expression(target_a),
                let present(Binding.Project(owner, member) | Binding.ProjectPlace(owner, member) | Binding.LoadField(owner, member)) = tf.binding {
                let base = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, an, 0usize), true)
                if owns_value(checked, val_ty), let DataType.Optional(CopyPayload.Product(payload)) = val_ty {
                    builder.emit_value(Operation.ProjectStorage(owner, member, base.slot), DataType.RawOptionalCell(payload), span)
                    let cell = try builder.pop_value(span)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, cell.slot)), val_ty, span)
                    try builder.protect(val_ty, span)
                    let old_val = try builder.pop_value(span)
                    let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                    builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, cell.slot, none_val.slot)), Scalar.Unit, span)
                    let _ = try builder.pop_value(span)
                    builder.values.push(old_val)
                } else {
                    builder.emit_value(Operation.LoadField(owner, member, base.slot), val_ty, span)
                    if owns_value(checked, val_ty) { try builder.protect(val_ty, span) }
                    let old_val = try builder.pop_value(span)
                    let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                    builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit, owner.module_index, owner.index, base.slot, none_val.slot, member)), Scalar.Unit, span)
                    let _ = try builder.pop_value(span)
                    builder.values.push(old_val)
                }
                return
            }
            if an.kind.is(NodeKind.Index) {
                let cell = try storage_place(mut builder, source, parsed, checked, expressions, signature, target_a, true)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, cell.slot)), val_ty, span)
                if owns_value(checked, val_ty) { try builder.protect(val_ty, span) }
                let old_val = try builder.pop_value(span)
                let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, cell.slot, none_val.slot)), Scalar.Unit, span)
                let _ = try builder.pop_value(span)
                builder.values.push(old_val)
                return
            }
            if an.kind.is(NodeKind.Unary) {
                let ptr_val = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, ptr_val.slot)), val_ty, span)
                if owns_value(checked, val_ty) { try builder.protect(val_ty, span) }
                let old_val = try builder.pop_value(span)
                let none_val = try emit_zero_value(mut builder, checked, val_ty, span)
                builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, ptr_val.slot, none_val.slot)), Scalar.Unit, span)
                let _ = try builder.pop_value(span)
                builder.values.push(old_val)
                return
            }
            let operand = try builder.pop_value(span)
            builder.values.push(operand)
            return
        }
        let operand = try builder.pop_value(span)
        if flags == 7u8 {
            let present(root) = operand.root else { throw LoweringError.Inconsistent(span) }
            let DataType.Optional(CopyPayload.Enumeration(eid)) = operand.value_type else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.BorrowOwned(root, false), operand.value_type, span)
            let bv = try builder.pop_value(span)
            let opt_ty = DataType.Optional(CopyPayload.ReadEnumeration(eid))
            builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, eid.module_index, eid.index, bv.slot, eid.module_index, eid.index)), opt_ty, span)
            return
        }
        if flags == 5u8 {
            try builder.borrow_owned_optional(operand, span)
            return
        }
        if flags == 4u8 {
            builder.values.push(operand)
            return
        }
        let sc = try operand.scalar(span)
        let res_sc = if flags == 0u8 || flags == 1u8 { Scalar.U32 } else { sc }
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.Scalar(sc), operand.slot, 0usize, 0usize, flags)), res_sc, span)
        return
    }
    if k == 16u8 {
        let amount = try builder.pop_value(span)
        let operand = try builder.pop_value(span)
        let sc = try operand.scalar(span)
        builder.emit(Operation.Ext(ExtOp.make(16u8, DataType.Scalar(sc), operand.slot, amount.slot)), sc, span)
        return
    }
    if k == 18u8 {
        if fact.pointer.is_none(), let present(DataType.ByteSlicePointer(acc)) = value_type(fact) {
            let operand = if flags == 1u8 {
                var target_a = a
                while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
                    target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
                }
                if parsed.nodes[target_a.index as usize].kind.is(NodeKind.Unary) {
                    target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
                }
                let present(af) = expressions.expression(target_a) else { throw LoweringError.Inconsistent(span) }
                match af.binding {
                    present(Binding.Local(slot)) => {
                        let pos = try builder.local_position(slot, span)
                        try builder.load(builder.locals[pos].value, span)
                    },
                    present(Binding.Parameter(index)) => try parameter_value(mut builder, expressions, signature, index, span),
                    _ => try storage_place(mut builder, source, parsed, checked, expressions, signature, target_a, true)
                }
            } else { try builder.pop_value(span) }
            builder.emit_value(Operation.ByteSliceToRaw(acc, operand.slot), DataType.ByteSlicePointer(acc), span)
            return
        }
        let present(pointer) = fact.pointer else { throw LoweringError.Inconsistent(span) }
        if flags == 2u8 {
            let slice_val = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, DataType.Pointer(pointer), slice_val.slot)), DataType.Pointer(pointer), span)
            return
        }
        var target_a = a
        while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
            target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
        }
        var an = parsed.nodes[target_a.index as usize]
        if flags == 1u8 && an.kind.is(NodeKind.Unary) {
            let inner = child(parsed, an, 0usize)
            let in_n = parsed.nodes[inner.index as usize]
            if in_n.kind.is(NodeKind.Name) || in_n.kind.is(NodeKind.Field) {
                target_a = inner
                an = in_n
            }
        }
        var deref_field = false
        if flags == 1u8 && an.kind.is(NodeKind.Field) {
            var base_id = child(parsed, an, 0usize)
            while parsed.nodes[base_id.index as usize].kind.is(NodeKind.Group) {
                base_id = child(parsed, parsed.nodes[base_id.index as usize], 0usize)
            }
            if parsed.nodes[base_id.index as usize].kind.is(NodeKind.Unary) { deref_field = true }
        }
        let addr = if deref_field {
            let ptr_val = try builder.pop_value(span)
            let present(af) = expressions.expression(target_a) else { throw LoweringError.Inconsistent(span) }
            let present(Binding.Project(owner_p, member) | Binding.ProjectPlace(owner_p, member) | Binding.LoadField(owner_p, member)) = af.binding else {
                throw LoweringError.Inconsistent(span)
            }
            let owner_place = DataType.ProductPlace(owner_p)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, owner_place, ptr_val.slot)), owner_place, span)
            let base_p = try builder.pop_value(span)
            let field_ty = try field_data_type(checked[owner_p.module_index].products[owner_p.index].fields[member].field_type, span)
            let present(f_place) = field_ty.as_place() else {
                builder.emit_value(Operation.Ext(ExtOp(20u8, member as u8, 1u8, Scalar.Unit, owner_p.module_index, owner_p.index, base_p.slot, owner_p.module_index, owner_p.index)), DataType.RawOptionalCell(owner_p), span)
                let fp = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.Pointer(pointer), fp.slot)), DataType.Pointer(pointer), span)
                return
            }
            builder.emit_value(Operation.ProjectStorage(owner_p, member, base_p.slot), f_place, span)
            try builder.pop_value(span)
        } else if flags == 1u8 && (an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field)) {
            if let present(ma) = expressions.mutable_argument(a) {
                match ma {
                    MutArgument.Parameter(index) => {
                        let pv = try parameter_value(mut builder, expressions, signature, index, span)
                        try builder.read_value(pv, span, true)
                    },
                    MutArgument.Local(slot, operand) => {
                        let pos = try builder.local_position(slot, span)
                        let place = builder.locals[pos].value
                        if expressions.local_is_taken(slot) || place.root.is_present() {
                            builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, operand))
                        }
                        let addr_v = try builder.read_value(place, span, true)
                        if addr_v.root.is_none() && addr_v.value_type.stored_type().is_none() && addr_v.value_type.as_place().is_present() {
                            try builder.address(addr_v, span)
                            try builder.pop_value(span)
                        } else { addr_v }
                    },
                    MutArgument.Projected(proj_id) => try storage_place(mut builder, source, parsed, checked, expressions, signature, proj_id, true),
                    _ => try storage_place(mut builder, source, parsed, checked, expressions, signature, target_a, true)
                }
            } else if expressions.expression(target_a).is_none() {
                builder.emit_value(Operation.NullPointer(pointer), DataType.Pointer(pointer), span)
                return
            } else {
                try storage_place(mut builder, source, parsed, checked, expressions, signature, target_a, true)
            }
        } else {
            let operand = try builder.pop_value(span)
            try builder.address(operand, span)
            try builder.pop_value(span)
        }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.Pointer(pointer), addr.slot)), DataType.Pointer(pointer), span)
        return
    }
    if k == 19u8 {
        let ptr_val = try builder.pop_value(span)
        if let DataType.Pointer(pt) = ptr_val.value_type, owns_value(checked, pt.pointee.value_type()) {
            builder.emit(Operation.Ext(ExtOp.make(19u8, pt.pointee.value_type(), ptr_val.slot)), Scalar.Unit, span)
        } else {
            builder.emit(Operation.Unit, Scalar.Unit, span)
        }
        return
    }
    if k == 20u8 {
        let arg = try builder.pop_value(span)
        if flags == 2u8 {
            builder.drop_value(arg, span)
            builder.emit(Operation.Unit, Scalar.Unit, span)
            return
        }
        let taken = try builder.take_value(arg, span)
        builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), taken.slot)), Scalar.Unit, span)
        return
    }
    if k == 23u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        let sc = try left.scalar(span)
        let cmp = if flags == 0u8 { Comparison.Less } else { Comparison.Greater }
        builder.emit(Operation.Compare(cmp, sc, left.slot, right.slot), Scalar.Bool, span)
        let cond = try builder.pop_value(span)
        let done = builder.continuation(present(DataType.Scalar(sc)), span)
        let take_l = builder.continuation(present(DataType.Scalar(sc)), span)
        let take_r = builder.continuation(present(DataType.Scalar(sc)), span)
        builder.values.push(left)
        let yes = builder.edge(take_l)
        let _ = try builder.pop_value(span)
        builder.values.push(right)
        let no = builder.edge(take_r)
        let _ = try builder.pop_value(span)
        builder.close(Terminator.Branch(cond.slot, take yes, take no))
        builder.enter(take_l)
        let el = builder.edge(done)
        builder.close(Terminator.Jump(take el))
        builder.enter(take_r)
        let er = builder.edge(done)
        builder.close(Terminator.Jump(take er))
        builder.enter(done)
        return
    }
    if k == 24u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        try lower_value_eq(mut builder, checked, left, right, flags != 0u8, span)
        return
    }
    if k == 25u8 {
        let present(DataType.Optional(CopyPayload.Product(payload) | CopyPayload.ReadProduct(payload))) = value_type(fact) else {
            throw LoweringError.Inconsistent(span)
        }
        let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        let present(DataType.Product(owner_prod)) = base_place.value_type.stored_type() else {
            throw LoweringError.Inconsistent(span)
        }
        builder.emit_value(Operation.Ext(ExtOp(20u8, flags, 1u8, Scalar.Unit, payload.module_index, payload.index,
            base_place.slot, owner_prod.module_index, owner_prod.index)), DataType.RawOptionalCell(payload), span)
        return
    }
    if k == 26u8 {
        let ptr_val = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        if flags == 1u8, let DataType.Product(p) = res_ty {
            let pp = DataType.ProductPlace(p)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pp, ptr_val.slot)), pp, span)
        } else if let DataType.ReadProductPlace(_) | DataType.ProductPlace(_) = res_ty {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, res_ty, ptr_val.slot)), res_ty, span)
        } else if let DataType.Product(p) = res_ty, owns_value(checked, res_ty) {
            let rp = DataType.ReadProductPlace(p)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, rp, ptr_val.slot)), rp, span)
        } else if let DataType.Enumeration(e) = res_ty, owns_value(checked, res_ty) {
            let re = DataType.ReadEnumPlace(e)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, re, ptr_val.slot)), re, span)
        } else {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, res_ty, ptr_val.slot)), res_ty, span)
        }
        return
    }
    if k == 27u8 {
        let present(DataType.Optional(CopyPayload.Product(payload) | CopyPayload.ReadProduct(payload))) = value_type(fact) else {
            throw LoweringError.Inconsistent(span)
        }
        let elem_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.RawOptionalCell(payload), elem_place.slot)), DataType.RawOptionalCell(payload), span)
        return
    }
    if k == 28u8 {
        let want_present = flags != 0u8
        let member = c.index as usize
        let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        let present(DataType.Product(owner_prod)) = base_place.value_type.stored_type() else {
            throw LoweringError.Inconsistent(span)
        }
        let present(bf) = expressions.expression(b) else { throw LoweringError.Inconsistent(span) }
        let present(DataType.Optional(mettle_types.CopyPayload.Product(payload))) = value_type(bf) else {
            throw LoweringError.Inconsistent(span)
        }
        builder.emit_value(Operation.Ext(ExtOp(20u8, member as u8, 1u8, Scalar.Unit, payload.module_index, payload.index,
            base_place.slot, owner_prod.module_index, owner_prod.index)), DataType.RawOptionalCell(payload), span)
        let cell = try builder.pop_value(span)
        let yes_blk = builder.continuation(none, span, false, alloc.vec.from_array([DataType.ReadProductPlace(payload)]))
        let no_blk = builder.continuation(none, span)
        let joined = builder.continuation(present(DataType.Scalar(Scalar.Bool)), span)
        let yes_edge = builder.edge(yes_blk)
        let no_edge = builder.edge(no_blk)
        builder.close(Terminator.BranchOptionalCell(payload, cell.slot, take yes_edge, take no_edge))
        builder.enter(yes_blk, 1usize)
        let _ = try builder.pop_value(span)
        builder.emit(Operation.Boolean(want_present), Scalar.Bool, span)
        let j1 = builder.edge(joined)
        builder.close(Terminator.Jump(take j1))
        builder.enter(no_blk)
        builder.emit(Operation.Boolean(!want_present), Scalar.Bool, span)
        let j2 = builder.edge(joined)
        builder.close(Terminator.Jump(take j2))
        builder.enter(joined)
        return
    }
    if k == 29u8 {
        let operand = try builder.pop_value(span)
        let present(sc) = fact.scalar else { throw LoweringError.Inconsistent(span) }
        builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.Scalar(sc), operand.slot)), sc, span)
        return
    }
    if k == 30u8 {
        let new_val = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let val_ty = if let present(st) = res_ty.stored_type() { st } else { res_ty }
        if flags == 0u8 {
            let ptr_val = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, ptr_val.slot)), val_ty, span)
            if owns_value(checked, val_ty) { try builder.protect(val_ty, span) }
            let old_val = try builder.pop_value(span)
            let raw_new = try builder.take_value(new_val, span)
            builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, ptr_val.slot, raw_new.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
            builder.values.push(old_val)
        } else {
            let dest_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a, true)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, val_ty, dest_place.slot)), val_ty, span)
            if owns_value(checked, val_ty) { try builder.protect(val_ty, span) }
            let old_val = try builder.pop_value(span)
            let raw_new = try builder.take_value(new_val, span)
            builder.emit(Operation.Ext(ExtOp.make(6u8, val_ty, dest_place.slot, raw_new.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
            builder.values.push(old_val)
        }
        return
    }
    if k == 31u8 {
        var idx_val = try builder.pop_value(span)
        if let DataType.Scalar(sc) = idx_val.value_type, !sc.is(Scalar.Usize) {
            builder.emit(Operation.Cast(sc, Scalar.Usize, idx_val.slot), Scalar.Usize, span)
            idx_val = try builder.pop_value(span)
        }
        var iter_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a)
        let present(DataType.Product(first_prod)) = iter_place.value_type.stored_type() else { throw LoweringError.Inconsistent(span) }
        var iter_prod = first_prod
        while checked[iter_prod.module_index].products[iter_prod.index].fields.len() == 1usize {
            let FieldType.Product(next_prod) = checked[iter_prod.module_index].products[iter_prod.index].fields[0usize].field_type else {
                throw LoweringError.Inconsistent(span)
            }
            builder.emit_value(Operation.ProjectStorage(iter_prod, 0usize, iter_place.slot), DataType.ReadProductPlace(next_prod), span)
            iter_place = try builder.pop_value(span)
            iter_prod = next_prod
        }
        let ptr_ft = checked[iter_prod.module_index].products[iter_prod.index].fields[0usize].field_type
        let ptr_dt = try field_data_type(ptr_ft, span)
        builder.emit_value(Operation.LoadField(iter_prod, 0usize, iter_place.slot), ptr_dt, span)
        let ptr_val = try builder.pop_value(span)
        builder.emit_value(Operation.LoadField(iter_prod, 2usize, iter_place.slot), DataType.Scalar(Scalar.Usize), span)
        let head_val = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, head_val.slot, idx_val.slot), Scalar.Usize, span)
        let real_idx = try builder.pop_value(span)
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let elem_ty = if let present(st) = res_ty.stored_type() { st } else { res_ty }
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, ptr_val.slot, real_idx.slot)), ptr_dt, span)
        let elem_ptr = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, res_ty, elem_ptr.slot)), res_ty, span)
        return
    }
    if k == 32u8 {
        var val = try builder.pop_value(span)
        let state_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, b, true)
        let wf = FunctionId(flags as usize, c.index as usize)
        if val.value_type.is_text() {
            builder.emit_value(Operation.TextBytes(val.slot), DataType.BorrowedBytes, span)
            val = try builder.pop_value(span)
        } else if let DataType.ReadByteProduct(prod) = val.value_type {
            builder.emit_value(Operation.ProjectByteTail(prod, val.slot), DataType.BorrowedBytes, span)
            val = try builder.pop_value(span)
        } else if val.value_type.slice().is_present() && !val.value_type.is(DataType.BorrowedBytes) {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, val.slot)), DataType.BorrowedBytes, span)
            val = try builder.pop_value(span)
        } else if let DataType.Product(prod) | DataType.ReadProductPlace(prod) | DataType.ProductPlace(prod) = val.value_type {
            let pfields = read checked[prod.module_index].products[prod.index].fields
            let is_place = val.value_type.stored_type().is_present()
            var hashed = false
            for fi in 0usize..pfields.len() {
                let fdt = try field_data_type(pfields[fi].field_type, span)
                if let DataType.Scalar(sc) = fdt {
                    if is_place {
                        builder.emit_value(Operation.LoadField(prod, fi, val.slot), fdt, span)
                    } else {
                        builder.emit_value(Operation.Project(prod, fi, val.slot), fdt, span)
                    }
                    let fv = try builder.pop_value(span)
                    let u64v = if sc.is(Scalar.U64) { fv } else if sc.is(Scalar.Bool) {
                        builder.emit(Operation.Cast(Scalar.Bool, Scalar.U64, fv.slot), Scalar.U64, span)
                        try builder.pop_value(span)
                    } else if sc.integer_width() != 0u32 || sc.is(Scalar.Char) {
                        builder.emit(Operation.Cast(sc, Scalar.U64, fv.slot), Scalar.U64, span)
                        try builder.pop_value(span)
                    } else {
                        builder.emit(Operation.Integer(Scalar.U64, 0u128), Scalar.U64, span)
                        try builder.pop_value(span)
                    }
                    builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, u64v.slot])), DataType.Scalar(Scalar.Unit), span)
                    let _ = try builder.pop_value(span)
                    hashed = true
                }
            }
            if !hashed {
                builder.emit(Operation.Integer(Scalar.U64, 0u128), Scalar.U64, span)
                let zv = try builder.pop_value(span)
                builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, zv.slot])), DataType.Scalar(Scalar.Unit), span)
                let _ = try builder.pop_value(span)
            }
            builder.emit(Operation.Unit, Scalar.Unit, span)
            return
        } else if let DataType.Scalar(Scalar.Bool) = val.value_type {
            builder.emit(Operation.Cast(Scalar.Bool, Scalar.U8, val.slot), Scalar.U8, span)
            val = try builder.pop_value(span)
        } else if let DataType.Scalar(Scalar.Char) = val.value_type {
            builder.emit(Operation.Cast(Scalar.Char, Scalar.U32, val.slot), Scalar.U32, span)
            val = try builder.pop_value(span)
        } else if let DataType.Enumeration(owner) = val.value_type {
            let enum_def = read checked[owner.module_index].enumerations[owner.index]
            if let present(tag) = enum_def.representation.tag() {
                builder.emit(Operation.Cast(tag, Scalar.U64, val.slot), Scalar.U64, span)
                val = try builder.pop_value(span)
            } else {
                builder.emit(Operation.Integer(Scalar.U64, 0u128), Scalar.U64, span)
                val = try builder.pop_value(span)
            }
        }
        builder.emit_value(Operation.Call(wf, alloc.vec.from_array([state_place.slot, val.slot])), DataType.Scalar(Scalar.Unit), span)
        return
    }
    if k == 33u8 {
        let mid = try builder.pop_value(span)
        let slice = if flags == 2u8 {
            try storage_place(mut builder, source, parsed, checked, expressions, signature, a, true)
        } else {
            try builder.pop_value(span)
        }
        let present(DataType.Product(tuple_id)) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let base_slot = if slice.value_type.is(DataType.BorrowedBytes) || slice.value_type.is(DataType.StaticBytes) ||
            (if let DataType.Array(_) | DataType.ArrayPlace(_) | DataType.ReadArrayPlace(_) = slice.value_type { true } else { false }) {
            slice.slot
        } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, slice.slot)), DataType.BorrowedBytes, span)
            (try builder.pop_value(span)).slot
        }
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let zero = try builder.pop_value(span)
        builder.emit_value(Operation.SliceRange(base_slot, zero.slot, present(mid.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
        let left_raw = try builder.pop_value(span)
        builder.emit_value(Operation.SliceRange(base_slot, mid.slot, none, false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
        let right_raw = try builder.pop_value(span)
        let target_ty = if flags != 0u8 { DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) } else { DataType.StaticBytes }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, target_ty, left_raw.slot)), target_ty, span)
        let left = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, target_ty, right_raw.slot)), target_ty, span)
        let right = try builder.pop_value(span)
        builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([left.slot, right.slot])), DataType.Product(tuple_id), span)
        return
    }
    if k == 34u8 {
        let needle = try builder.pop_value(span)
        let haystack = try builder.pop_value(span)
        try lower_byte_view_op(mut builder, haystack, needle, flags, span)
        return
    }
    if k == 35u8 {
        let key_raw = try builder.pop_value(span)
        let an = parsed.nodes[a.index as usize]
        var base_v = if an.kind.is(NodeKind.Name) || an.kind.is(NodeKind.Field) || an.kind.is(NodeKind.Index) {
            try storage_place(mut builder, source, parsed, checked, expressions, signature, a, false)
        } else {
            let bv = try builder.pop_value(span)
            if bv.root.is_present() { try builder.read_value(bv, span, false) }
            else if bv.value_type.stored_type().is_none() && bv.value_type.as_place().is_present() {
                try builder.address(bv, span)
                try builder.pop_value(span)
            } else { bv }
        }
        let callee_id = FunctionId(flags as usize, c.index as usize)
        let callee = read checked[callee_id.module_index].functions[callee_id.index]
        var temp_forget = List<usize>()
        var temp_borrow = List<usize>()
        if !callee.parameters.is_empty() && !base_v.value_type.is(callee.parameters[0usize]) {
            if let present(c0) = try coerce_call_arg(mut builder, checked, base_v, callee.parameters[0usize], id.index, span, mut temp_forget) {
                base_v = c0
            }
        }
        var key_v = key_raw
        if callee.parameters.len() >= 2usize {
            let p1 = callee.parameters[1usize]
            if key_v.root.is_present() {
                if p1.stored_type().is_present() {
                    let borrowed = try builder.read_value(key_v, span, !p1.is_read_place())
                    if let present(r) = key_v.root {
                        var owned_by_local = false
                        for lb in builder.locals.as_slice() {
                            if lb.value.root == present(r) { owned_by_local = true; break }
                        }
                        if !owned_by_local { temp_borrow.push(r) }
                    }
                    key_v = borrowed
                } else {
                    key_v = try builder.take_value(key_v, span)
                }
            } else if !key_v.value_type.is(p1) {
                if let present(c1) = try coerce_call_arg(mut builder, checked, key_v, p1, id.index, span, mut temp_forget) {
                    key_v = c1
                } else if p1.stored_type().is_present() && key_v.value_type.stored_type().is_none() && key_v.value_type.as_place().is_present() {
                    try builder.address(key_v, span)
                    key_v = try builder.pop_value(span)
                } else if p1.stored_type().is_none(), let present(st) = key_v.value_type.stored_type(), !owns_value(checked, st) {
                    key_v = try builder.load(key_v, span)
                }
            }
        }
        builder.emit_value(Operation.Call(callee_id, alloc.vec.from_array([base_v.slot, key_v.slot])), callee.result, span)
        let opt_v = try builder.pop_value(span)
        for tr in temp_borrow.as_slice() {
            builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), span))
        }
        for fr in temp_forget.as_slice() {
            builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, span)
            let mv = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.Scalar(Scalar.Unit), mv.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
        }
        let DataType.Optional(payload) = opt_v.value_type else { throw LoweringError.Inconsistent(span) }
        let matched = builder.continuation(present(payload.value_type()), span)
        let missed = builder.continuation(none, span)
        let taken = builder.edge(matched)
        let skipped = builder.edge(missed)
        builder.close(Terminator.SwitchOptional(payload, opt_v.slot, take taken, take skipped))
        builder.enter(missed)
        builder.close(Terminator.Abort)
        builder.enter(matched)
        var elem = try builder.pop_value(span)
        if let present(rt) = value_type(fact), !elem.value_type.is(rt) {
            if let DataType.Pointer(_) = elem.value_type {
                if rt.stored_type().is_present() {
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, rt, elem.slot)), rt, span)
                    elem = try builder.pop_value(span)
                } else if !owns_value(checked, rt) {
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, rt, elem.slot)), rt, span)
                    elem = try builder.pop_value(span)
                }
            } else {
                elem = try coerce_value_to(mut builder, checked, elem, rt, span)
            }
        }
        builder.values.push(elem)
        return
    }
    if k == 36u8 {
        let raw_recv = try builder.pop_value(span)
        let recv_v = if raw_recv.root.is_present() { try builder.read_value(raw_recv, span, true) } else { raw_recv }
        let present(DataType.Outcome(out_ty)) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let ok_ty = out_ty.ok.value_type()
        let ok_val = if recv_v.value_type.is(ok_ty) {
            recv_v
        } else if let DataType.Product(gp) = ok_ty {
            let gfields = read checked[gp.module_index].products[gp.index].fields
            let rs = recv_v.slot
            let rty = recv_v.value_type
            var gargs = with_capacity<usize>(gfields.len())
            for fi in 0usize..gfields.len() {
                let fdt = try field_data_type(gfields[fi].field_type, span)
                if fi == 0usize {
                    let s = rs
                    if rty.is(fdt) {
                        gargs.push(s)
                    } else if let DataType.Pointer(_) | DataType.ReadProductPlace(_) | DataType.ProductPlace(_) = fdt {
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, fdt, s)), fdt, span)
                        gargs.push((try builder.pop_value(span)).slot)
                    } else {
                        let zv = try emit_zero_value(mut builder, checked, fdt, span)
                        gargs.push(zv.slot)
                    }
                } else {
                    let zv = try emit_zero_value(mut builder, checked, fdt, span)
                    gargs.push(zv.slot)
                }
            }
            builder.emit_value(Operation.Construct(gp, take gargs), ok_ty, span)
            try builder.pop_value(span)
        } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, ok_ty, recv_v.slot)), ok_ty, span)
            try builder.pop_value(span)
        }
        let res_ty = DataType.Outcome(out_ty)
        builder.emit_value(Operation.ConstructOutcome(out_ty, false, ok_val.slot), res_ty, span)
        if owns_value(checked, res_ty) { try builder.protect(res_ty, span) }
        return
    }
    if k == 37u8 {
        let right = try builder.pop_value(span)
        let left = try builder.pop_value(span)
        let present(DataType.Enumeration(ord_id)) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let ord_enum = read checked[ord_id.module_index].enumerations[ord_id.index]
        let present(less_idx) = ord_enum.variant_indices.get(b"Less".to_vec()) else { throw LoweringError.Inconsistent(span) }
        let present(eq_idx) = ord_enum.variant_indices.get(b"Equal".to_vec()) else { throw LoweringError.Inconsistent(span) }
        let present(gt_idx) = ord_enum.variant_indices.get(b"Greater".to_vec()) else { throw LoweringError.Inconsistent(span) }
        let less_bits = ord_enum.variants[*less_idx].discriminant_bits
        let eq_bits = ord_enum.variants[*eq_idx].discriminant_bits
        let gt_bits = ord_enum.variants[*gt_idx].discriminant_bits
        let ord_ty = DataType.Enumeration(ord_id)
        if flags == 1u8 {
            let lhs_b = if left.value_type.is_text() {
                builder.emit_value(Operation.TextBytes(left.slot), DataType.BorrowedBytes, span)
                let tb = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, tb.slot)), DataType.BorrowedBytes, span)
                try builder.pop_value(span)
            } else if let DataType.ReadByteProduct(bp) = left.value_type {
                builder.emit_value(Operation.ProjectByteTail(bp, left.slot), DataType.BorrowedBytes, span)
                try builder.pop_value(span)
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, left.slot)), DataType.BorrowedBytes, span)
                try builder.pop_value(span)
            }
            let rhs_b = if right.value_type.is_text() {
                builder.emit_value(Operation.TextBytes(right.slot), DataType.BorrowedBytes, span)
                let tb = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, tb.slot)), DataType.BorrowedBytes, span)
                try builder.pop_value(span)
            } else if let DataType.ReadByteProduct(bp) = right.value_type {
                builder.emit_value(Operation.ProjectByteTail(bp, right.slot), DataType.BorrowedBytes, span)
                try builder.pop_value(span)
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, right.slot)), DataType.BorrowedBytes, span)
                try builder.pop_value(span)
            }
            builder.emit(Operation.SliceLength(lhs_b.slot), Scalar.Usize, span)
            let llen = try builder.pop_value(span)
            builder.emit(Operation.SliceLength(rhs_b.slot), Scalar.Usize, span)
            let rlen = try builder.pop_value(span)
            let done = builder.continuation(present(ord_ty), span)
            let base_v = builder.values.len()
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
            builder.emit(Operation.Bitwise(mettle_ir.Bitwise.And, Scalar.Bool, i_lt_l.slot, i_lt_r.slot), Scalar.Bool, span)
            let both_in = try builder.pop_value(span)
            let cmp_byte = builder.continuation(none, span)
            let cmp_len = builder.continuation(none, span)
            let go_b = builder.edge(cmp_byte)
            let go_l = builder.edge(cmp_len)
            builder.close(Terminator.Branch(both_in.slot, take go_b, take go_l))
            builder.enter(cmp_byte)
            let cb_l = builder.values[base_v]
            let cb_r = builder.values[base_v + 1usize]
            let cb_i = builder.values[base_v + 4usize]
            builder.emit_value(Operation.SliceIndex(cb_l.slot, cb_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
            let lb = try builder.pop_value(span)
            builder.emit_value(Operation.SliceIndex(cb_r.slot, cb_i.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
            let rb = try builder.pop_value(span)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, lb.slot, rb.slot), Scalar.Bool, span)
            let beq = try builder.pop_value(span)
            let adv_blk = builder.continuation(none, span)
            let go_adv = builder.edge(adv_blk)
            builder.values.push(lb)
            builder.values.push(rb)
            let diff_hdr = builder.continuation(none, span)
            let go_diff = builder.edge(diff_hdr)
            let _ = try builder.pop_value(span)
            let _ = try builder.pop_value(span)
            builder.close(Terminator.Branch(beq.slot, take go_adv, take go_diff))
            builder.enter(adv_blk)
            let ai = builder.values[base_v + 4usize]
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let one = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ai.slot, one.slot), Scalar.Usize, span)
            builder.values[base_v + 4usize] = try builder.pop_value(span)
            let back = builder.edge(hdr)
            builder.close(Terminator.Jump(take back))
            builder.enter(diff_hdr)
            let dr_b = try builder.pop_value(span)
            let dl_b = try builder.pop_value(span)
            builder.values.truncate(base_v)
            builder.emit(Operation.Compare(Comparison.Less, Scalar.U8, dl_b.slot, dr_b.slot), Scalar.Bool, span)
            let blt = try builder.pop_value(span)
            let blt_y = builder.continuation(none, span)
            let blt_n = builder.continuation(none, span)
            let gy = builder.edge(blt_y)
            let gn = builder.edge(blt_n)
            builder.close(Terminator.Branch(blt.slot, take gy, take gn))
            builder.enter(blt_y)
            builder.emit_value(Operation.EnumVariant(ord_id, less_bits), ord_ty, span)
            let d1 = builder.edge(done)
            builder.close(Terminator.Jump(take d1))
            builder.enter(blt_n)
            builder.emit_value(Operation.EnumVariant(ord_id, gt_bits), ord_ty, span)
            let d2 = builder.edge(done)
            builder.close(Terminator.Jump(take d2))
            builder.enter(cmp_len)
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
            return
        }
        let sc = try left.scalar(span)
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
    if k == 38u8 {
        let pat_val = try builder.pop_value(span)
        let recv_val = try builder.pop_value(span)
        builder.emit(Operation.Cast(Scalar.Char, Scalar.U8, pat_val.slot), Scalar.U8, span)
        let pat_b = try builder.pop_value(span)
        builder.emit_value(Operation.TextBytes(recv_val.slot), DataType.BorrowedBytes, span)
        let raw_tb = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedBytes, raw_tb.slot)), DataType.BorrowedBytes, span)
        let bytes = try builder.pop_value(span)
        builder.emit(Operation.SliceLength(bytes.slot), Scalar.Usize, span)
        let len_v = try builder.pop_value(span)
        let base_vals = builder.values.len()
        builder.values.push(bytes)
        builder.values.push(pat_b)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        builder.values.push(len_v)
        let fwd_hdr = builder.continuation(none, span)
        let start_fwd = builder.edge(fwd_hdr)
        builder.close(Terminator.Jump(take start_fwd))
        builder.enter(fwd_hdr)
        let f_bytes = builder.values[base_vals]
        let f_pat = builder.values[base_vals + 1usize]
        let f_lo = builder.values[base_vals + 2usize]
        let f_hi = builder.values[base_vals + 3usize]
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, f_lo.slot, f_hi.slot), Scalar.Bool, span)
        let f_in = try builder.pop_value(span)
        let fwd_chk = builder.continuation(none, span)
        let bwd_hdr = builder.continuation(none, span)
        let go_fchk = builder.edge(fwd_chk)
        let go_bwd1 = builder.edge(bwd_hdr)
        builder.close(Terminator.Branch(f_in.slot, take go_fchk, take go_bwd1))
        builder.enter(fwd_chk)
        let fc_bytes = builder.values[base_vals]
        let fc_pat = builder.values[base_vals + 1usize]
        let fc_lo = builder.values[base_vals + 2usize]
        builder.emit_value(Operation.SliceIndex(fc_bytes.slot, fc_lo.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let fc_b = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, fc_b.slot, fc_pat.slot), Scalar.Bool, span)
        let fc_eq = try builder.pop_value(span)
        let fwd_adv = builder.continuation(none, span)
        let go_fadv = builder.edge(fwd_adv)
        let go_bwd2 = builder.edge(bwd_hdr)
        builder.close(Terminator.Branch(fc_eq.slot, take go_fadv, take go_bwd2))
        builder.enter(fwd_adv)
        let fa_lo = builder.values[base_vals + 2usize]
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_f = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, fa_lo.slot, one_f.slot), Scalar.Usize, span)
        builder.values[base_vals + 2usize] = try builder.pop_value(span)
        let back_fwd = builder.edge(fwd_hdr)
        builder.close(Terminator.Jump(take back_fwd))
        builder.enter(bwd_hdr)
        let b_lo = builder.values[base_vals + 2usize]
        let b_hi = builder.values[base_vals + 3usize]
        builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, b_hi.slot, b_lo.slot), Scalar.Bool, span)
        let b_in = try builder.pop_value(span)
        let bwd_chk = builder.continuation(none, span)
        let finish_blk = builder.continuation(none, span)
        let go_bchk = builder.edge(bwd_chk)
        let go_fin1 = builder.edge(finish_blk)
        builder.close(Terminator.Branch(b_in.slot, take go_bchk, take go_fin1))
        builder.enter(bwd_chk)
        let bc_bytes = builder.values[base_vals]
        let bc_pat = builder.values[base_vals + 1usize]
        let bc_hi = builder.values[base_vals + 3usize]
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_b = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, bc_hi.slot, one_b.slot), Scalar.Usize, span)
        let prev_hi = try builder.pop_value(span)
        builder.emit_value(Operation.SliceIndex(bc_bytes.slot, prev_hi.slot, Scalar.Usize, DataType.Scalar(Scalar.U8), false), DataType.Scalar(Scalar.U8), span)
        let bc_b = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, bc_b.slot, bc_pat.slot), Scalar.Bool, span)
        let bc_eq = try builder.pop_value(span)
        builder.values.push(prev_hi)
        let bwd_adv = builder.continuation(none, span)
        let go_badv = builder.edge(bwd_adv)
        let _ = try builder.pop_value(span)
        let go_fin2 = builder.edge(finish_blk)
        builder.close(Terminator.Branch(bc_eq.slot, take go_badv, take go_fin2))
        builder.enter(bwd_adv)
        let next_hi = try builder.pop_value(span)
        builder.values[base_vals + 3usize] = next_hi
        let back_bwd = builder.edge(bwd_hdr)
        builder.close(Terminator.Jump(take back_bwd))
        builder.enter(finish_blk)
        let fin_bytes = builder.values[base_vals]
        let fin_lo = builder.values[base_vals + 2usize]
        let fin_hi = builder.values[base_vals + 3usize]
        builder.values.truncate(base_vals)
        builder.emit_value(Operation.SliceRange(fin_bytes.slot, fin_lo.slot, present(fin_hi.slot), false, DataType.Scalar(Scalar.U8)), DataType.BorrowedBytes, span)
        let sub_s = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.BorrowedText, sub_s.slot)), DataType.BorrowedText, span)
        return
    }
    if k == 39u8 {
        let present(res_ty) = value_type(fact) else { throw LoweringError.Inconsistent(span) }
        let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, a, true)
        let present(DataType.Product(list_prod)) = place.value_type.stored_type() else { throw LoweringError.Inconsistent(span) }
        let ptr_dt = try field_data_type(checked[list_prod.module_index].products[list_prod.index].fields[0usize].field_type, span)
        builder.emit_value(Operation.LoadField(list_prod, 0usize, place.slot), ptr_dt, span)
        let data_v = try builder.pop_value(span)
        builder.emit_value(Operation.LoadField(list_prod, 1usize, place.slot), DataType.Scalar(Scalar.Usize), span)
        let len_v = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, res_ty, data_v.slot, len_v.slot)), res_ty, span)
        return
    }
    if k == 40u8 {
        let pb = try builder.pop_value(span)
        let pa = try builder.pop_value(span)
        let DataType.Pointer(pt) = pa.value_type else { throw LoweringError.Inconsistent(span) }
        let elem_ty = pt.pointee.value_type()
        if !elem_ty.is_scalar(Scalar.Unit) {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, pa.slot)), elem_ty, span)
            let va = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, pb.slot)), elem_ty, span)
            let vb = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(6u8, elem_ty, pa.slot, vb.slot)), Scalar.Unit, span)
            let _ = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(6u8, elem_ty, pb.slot, va.slot)), Scalar.Unit, span)
            return
        }
        builder.emit(Operation.Unit, Scalar.Unit, span)
        return
    }
    throw LoweringError.Inconsistent(span)
}
