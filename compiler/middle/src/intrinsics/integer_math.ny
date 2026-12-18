import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile }
import nylon_ir.{ Arithmetic, Bitwise, Comparison, ExtOp, Operation, Shift, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ CopyPayload, DataType, Scalar, SliceBacking }
import nylon_frontend as frontend
import super.super.{ Builder, LocalEvent, LoweringError, Value, child, value_type }
import super.super.places.{ storage_place }
import super.{ scalar_max_bits, scalar_min_bits }

pub parent fn emit_ilog2<region r>(mut builder: Builder<region r>, sc: Scalar, x: Value, checked_mode: bool, at: Span): Unit throws LoweringError {
    let width = sc.integer_width()
    builder.emit(Operation.Integer(sc, 0u128), sc, at)
    let zero = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.LessEqual, sc, x.slot, zero.slot), Scalar.Bool, at)
    let bad = try builder.pop_value(at)
    let res_ty = if checked_mode { builder.types.optional_data(CopyPayload.Scalar(Scalar.U32)) } else { DataType.from_scalar(Scalar.U32) }
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    builder.values.push(x)
    let bad_blk = builder.continuation(none, at)
    let ok_blk = builder.continuation(none, at)
    let go_bad = builder.edge(bad_blk)
    let go_ok = builder.edge(ok_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(bad.slot, take go_bad, take go_ok))
    builder.enter(bad_blk)
    let _ = try builder.pop_value(at)
    if checked_mode {
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.U32), none), res_ty, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
    } else {
        let static_text = builder.types.text_data(SliceBacking.Static)
        builder.emit_value(Operation.StaticView(b"argument of integer logarithm must be positive".to_vec(), true), static_text, at)
        let msg = try builder.pop_value(at)
        builder.close(Terminator.Panic(msg.slot))
    }
    builder.enter(ok_blk)
    let cur_x = try builder.pop_value(at)
    builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), cur_x.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
    let lz = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, (width - 1u32) as u128), Scalar.U32, at)
    let wm1 = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.U32, wm1.slot, lz.slot), Scalar.U32, at)
    let ans = try builder.pop_value(at)
    if checked_mode {
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.U32), present(ans.slot)), res_ty, at)
    } else {
        builder.values.push(ans)
    }
    let j2 = builder.edge(done)
    builder.close(Terminator.Jump(take j2))
    builder.enter(done)
}

pub parent fn emit_set_bit_index<region r>(mut builder: Builder<region r>, sc: Scalar, x: Value, highest: bool, at: Span): Unit throws LoweringError {
    let width = sc.integer_width()
    builder.emit(Operation.Integer(sc, 0u128), sc, at)
    let zero = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, sc, x.slot, zero.slot), Scalar.Bool, at)
    let is_zero = try builder.pop_value(at)
    let res_ty = builder.types.optional_data(CopyPayload.Scalar(Scalar.U32))
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    builder.values.push(x)
    let none_blk = builder.continuation(none, at)
    let some_blk = builder.continuation(none, at)
    let go_none = builder.edge(none_blk)
    let go_some = builder.edge(some_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(is_zero.slot, take go_none, take go_some))
    builder.enter(none_blk)
    let _ = try builder.pop_value(at)
    builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.U32), none), res_ty, at)
    let j_none = builder.edge(done)
    builder.close(Terminator.Jump(take j_none))
    builder.enter(some_blk)
    let cur = try builder.pop_value(at)
    if highest {
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), cur.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
        let lz = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, (width - 1u32) as u128), Scalar.U32, at)
        let top = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.U32, top.slot, lz.slot), Scalar.U32, at)
    } else {
        builder.emit(Operation.TrailingZeros(sc, cur.slot), Scalar.U32, at)
    }
    let index = try builder.pop_value(at)
    builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.U32), present(index.slot)), res_ty, at)
    let j_some = builder.edge(done)
    builder.close(Terminator.Jump(take j_some))
    builder.enter(done)
}

// The exact double-width product of two unsigned digits as (low, high), by schoolbook halves. Straight-line.
pub parent fn emit_wide_multiply<region r>(mut builder: Builder<region r>, sc: Scalar, a: Value, b: Value, at: Span): (Value, Value) throws LoweringError {
    let half = sc.integer_width() / 2u32
    builder.emit(Operation.Integer(Scalar.U32, half as u128), Scalar.U32, at)
    let shift = try builder.pop_value(at)
    builder.emit(Operation.Integer(sc, (1u128 << half) - 1u128), sc, at)
    let mask = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, sc, a.slot, mask.slot), sc, at)
    let a0 = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, sc, Scalar.U32, a.slot, shift.slot), sc, at)
    let a1 = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, sc, b.slot, mask.slot), sc, at)
    let b0 = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, sc, Scalar.U32, b.slot, shift.slot), sc, at)
    let b1 = try builder.pop_value(at)
    builder.emit(Operation.WrappingMul(sc, a0.slot, b0.slot), sc, at)
    let p00 = try builder.pop_value(at)
    builder.emit(Operation.WrappingMul(sc, a0.slot, b1.slot), sc, at)
    let p01 = try builder.pop_value(at)
    builder.emit(Operation.WrappingMul(sc, a1.slot, b0.slot), sc, at)
    let p10 = try builder.pop_value(at)
    builder.emit(Operation.WrappingMul(sc, a1.slot, b1.slot), sc, at)
    let p11 = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, sc, Scalar.U32, p00.slot, shift.slot), sc, at)
    let p00_high = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, sc, p01.slot, mask.slot), sc, at)
    let p01_low = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, sc, p10.slot, mask.slot), sc, at)
    let p10_low = try builder.pop_value(at)
    builder.emit(Operation.WrappingAdd(sc, p00_high.slot, p01_low.slot), sc, at)
    let mid_partial = try builder.pop_value(at)
    builder.emit(Operation.WrappingAdd(sc, mid_partial.slot, p10_low.slot), sc, at)
    let mid = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, sc, p00.slot, mask.slot), sc, at)
    let low_part = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, sc, mid.slot, mask.slot), sc, at)
    let mid_low = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Left, sc, Scalar.U32, mid_low.slot, shift.slot), sc, at)
    let mid_shifted = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.Or, sc, low_part.slot, mid_shifted.slot), sc, at)
    let low = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, sc, Scalar.U32, p01.slot, shift.slot), sc, at)
    let p01_high = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, sc, Scalar.U32, p10.slot, shift.slot), sc, at)
    let p10_high = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, sc, Scalar.U32, mid.slot, shift.slot), sc, at)
    let mid_high = try builder.pop_value(at)
    builder.emit(Operation.WrappingAdd(sc, p11.slot, p01_high.slot), sc, at)
    let high_a = try builder.pop_value(at)
    builder.emit(Operation.WrappingAdd(sc, high_a.slot, p10_high.slot), sc, at)
    let high_b = try builder.pop_value(at)
    builder.emit(Operation.WrappingAdd(sc, high_b.slot, mid_high.slot), sc, at)
    let high = try builder.pop_value(at)
    (low, high)
}

pub parent fn emit_ilog_base<region r>(mut builder: Builder<region r>, sc: Scalar, x: Value, base_v: Value, checked_mode: bool, at: Span): Unit throws LoweringError {
    builder.emit(Operation.Integer(sc, 0u128), sc, at)
    let zero = try builder.pop_value(at)
    builder.emit(Operation.Integer(sc, 1u128), sc, at)
    let one = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.LessEqual, sc, x.slot, zero.slot), Scalar.Bool, at)
    let bad_x = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.LessEqual, sc, base_v.slot, one.slot), Scalar.Bool, at)
    let bad_b = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.Bool, bad_x.slot, bad_b.slot), Scalar.Bool, at)
    let bad = try builder.pop_value(at)
    let res_ty = if checked_mode { builder.types.optional_data(CopyPayload.Scalar(Scalar.U32)) } else { DataType.from_scalar(Scalar.U32) }
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    builder.values.push(x)
    builder.values.push(base_v)
    let bad_blk = builder.continuation(none, at)
    let ok_blk = builder.continuation(none, at)
    let go_bad = builder.edge(bad_blk)
    let go_ok = builder.edge(ok_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(bad.slot, take go_bad, take go_ok))
    builder.enter(bad_blk)
    let _ = try builder.pop_value(at)
    let _ = try builder.pop_value(at)
    if checked_mode {
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.U32), none), res_ty, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
    } else {
        let static_text = builder.types.text_data(SliceBacking.Static)
        builder.emit_value(Operation.StaticView(b"argument of integer logarithm must be positive".to_vec(), true), static_text, at)
        let msg = try builder.pop_value(at)
        builder.close(Terminator.Panic(msg.slot))
    }
    builder.enter(ok_blk)
    let ok_b = try builder.pop_value(at)
    let ok_x = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 0u128), Scalar.U32, at)
    let cnt0 = try builder.pop_value(at)
    builder.values.push(ok_x)
    builder.values.push(ok_b)
    builder.values.push(cnt0)
    let hdr = builder.continuation(none, at)
    let go_hdr = builder.edge(hdr)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Jump(take go_hdr))
    builder.enter(hdr)
    let c_x = builder.values[base_vals]
    let c_b = builder.values[base_vals + 1usize]
    let c_cnt = builder.values[base_vals + 2usize]
    builder.emit(Operation.Compare(Comparison.GreaterEqual, sc, c_x.slot, c_b.slot), Scalar.Bool, at)
    let keep_going = try builder.pop_value(at)
    let step_blk = builder.continuation(none, at)
    let go_step = builder.edge(step_blk)
    builder.values.truncate(base_vals)
    builder.values.push(c_cnt)
    let fin_blk = builder.continuation(none, at)
    let go_fin = builder.edge(fin_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(keep_going.slot, take go_step, take go_fin))
    builder.enter(step_blk)
    let s_x = builder.values[base_vals]
    let s_b = builder.values[base_vals + 1usize]
    let s_cnt = builder.values[base_vals + 2usize]
    builder.emit(Operation.Arithmetic(Arithmetic.Divide, sc, s_x.slot, s_b.slot), sc, at)
    let next_x = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, at)
    let one32 = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.U32, s_cnt.slot, one32.slot), Scalar.U32, at)
    let next_cnt = try builder.pop_value(at)
    builder.values.truncate(base_vals)
    builder.values.push(next_x)
    builder.values.push(s_b)
    builder.values.push(next_cnt)
    let back_e = builder.edge(hdr)
    builder.close(Terminator.Jump(take back_e))
    builder.enter(fin_blk)
    let fin_cnt = try builder.pop_value(at)
    if checked_mode {
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(Scalar.U32), present(fin_cnt.slot)), res_ty, at)
    } else {
        builder.values.push(fin_cnt)
    }
    let j2 = builder.edge(done)
    builder.close(Terminator.Jump(take j2))
    builder.enter(done)
}

pub parent fn emit_pow<region r>(mut builder: Builder<region r>, sc: Scalar, base_in: Value, exp_in: Value, mode: u8, at: Span): Unit throws LoweringError {
    let exp_u32 = if let present(es) = exp_in.value_type.scalar(), !es.is(Scalar.U32) {
        builder.emit(Operation.Cast(es, Scalar.U32, exp_in.slot), Scalar.U32, at)
        try builder.pop_value(at)
    } else { exp_in }
    let signed = sc.is_signed()
    let is_opt = mode == 3u8
    let res_ty = if is_opt { builder.types.optional_data(CopyPayload.Scalar(sc)) } else { DataType.from_scalar(sc) }
    builder.emit(Operation.Integer(sc, 1u128), sc, at)
    let acc0 = try builder.pop_value(at)
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    let hit_blk = builder.continuation(present(DataType.from_scalar(sc)), at)
    let base_in_slot = base_in.slot
    let exp_u32_slot = exp_u32.slot
    if mode == 2u8 {
        builder.values.push(Value(base_in_slot, DataType.from_scalar(sc), none))
        builder.values.push(Value(exp_u32_slot, DataType.from_scalar(Scalar.U32), none))
    }
    let ovf_blk = builder.continuation(none, at)
    builder.values.truncate(base_vals)
    builder.values.push(acc0)
    builder.values.push(base_in)
    builder.values.push(exp_u32)
    if mode == 2u8 {
        builder.values.push(Value(base_in_slot, DataType.from_scalar(sc), none))
        builder.values.push(Value(exp_u32_slot, DataType.from_scalar(Scalar.U32), none))
    }
    let hdr = builder.continuation(none, at)
    let go_hdr = builder.edge(hdr)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Jump(take go_hdr))
    builder.enter(hdr)
    let c_acc = builder.values[base_vals]
    let c_b = builder.values[base_vals + 1usize]
    let c_e = builder.values[base_vals + 2usize]
    builder.emit(Operation.Integer(Scalar.U32, 0u128), Scalar.U32, at)
    let z32 = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.U32, c_e.slot, z32.slot), Scalar.Bool, at)
    let is_zero = try builder.pop_value(at)
    let loop_body = builder.continuation(none, at)
    let go_body = builder.edge(loop_body)
    builder.values.truncate(base_vals)
    builder.values.push(c_acc)
    let go_hit = builder.edge(hit_blk)
    builder.close(Terminator.Branch(is_zero.slot, take go_hit, take go_body))

    builder.enter(loop_body)
    let l_acc = builder.values[base_vals]
    let l_b = builder.values[base_vals + 1usize]
    let l_e = builder.values[base_vals + 2usize]
    let orig_extra = if mode == 2u8 { 2usize } else { 0usize }
    builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, at)
    let one32 = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, l_e.slot, one32.slot), Scalar.U32, at)
    let lsb = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 0u128), Scalar.U32, at)
    let z32_2 = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.NotEqual, Scalar.U32, lsb.slot, z32_2.slot), Scalar.Bool, at)
    let is_odd = try builder.pop_value(at)
    let mul_acc_blk = builder.continuation(none, at)
    let after_mul_blk = builder.continuation(none, at)
    let go_ma = builder.edge(mul_acc_blk)
    builder.values.truncate(base_vals + 3usize + orig_extra)
    let go_skip_ma = builder.edge(after_mul_blk)
    builder.close(Terminator.Branch(is_odd.slot, take go_ma, take go_skip_ma))

    builder.enter(mul_acc_blk)
    let m_acc = builder.values[base_vals]
    let m_b = builder.values[base_vals + 1usize]
    let m_e = builder.values[base_vals + 2usize]
    if mode == 0u8 || mode == 1u8 {
        if mode == 1u8 {
            builder.emit(Operation.WrappingMul(sc, m_acc.slot, m_b.slot), sc, at)
        } else {
            builder.emit(Operation.Arithmetic(Arithmetic.Multiply, sc, m_acc.slot, m_b.slot), sc, at)
        }
        builder.values[base_vals] = try builder.pop_value(at)
        let e_next = builder.edge(after_mul_blk)
        builder.close(Terminator.Jump(take e_next))
    } else {
        let chk_opt_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        builder.emit_value(Operation.Ext(ExtOp.make(11u8, DataType.from_scalar(sc), m_acc.slot, m_b.slot)), chk_opt_ty, at)
        let chk_m = try builder.pop_value(at)
        let m_ok = builder.continuation(present(DataType.from_scalar(sc)), at)
        let e_mok = builder.edge(m_ok)
        builder.values.truncate(base_vals + 3usize + orig_extra)
        if mode == 2u8 {
            let ob = builder.values[base_vals + 3usize]
            let oe = builder.values[base_vals + 4usize]
            builder.values.truncate(base_vals)
            builder.values.push(ob)
            builder.values.push(oe)
        } else {
            builder.values.truncate(base_vals)
        }
        let e_movf = builder.edge(ovf_blk)
        builder.close(Terminator.SwitchOptional(CopyPayload.Scalar(sc), chk_m.slot, take e_mok, take e_movf))
        builder.enter(m_ok)
        let new_acc = try builder.pop_value(at)
        builder.values[base_vals] = new_acc
        let e_next = builder.edge(after_mul_blk)
        builder.close(Terminator.Jump(take e_next))
    }

    builder.enter(after_mul_blk)
    let a_acc = builder.values[base_vals]
    let a_b = builder.values[base_vals + 1usize]
    let a_e = builder.values[base_vals + 2usize]
    builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, at)
    let sh1 = try builder.pop_value(at)
    builder.emit(Operation.Shift(Shift.Right, Scalar.U32, Scalar.U32, a_e.slot, sh1.slot), Scalar.U32, at)
    let next_e = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 0u128), Scalar.U32, at)
    let z32_3 = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Greater, Scalar.U32, next_e.slot, z32_3.slot), Scalar.Bool, at)
    let more_e = try builder.pop_value(at)
    let sq_blk = builder.continuation(none, at)
    builder.values[base_vals + 2usize] = next_e
    let go_sq = builder.edge(sq_blk)
    builder.values.truncate(base_vals)
    builder.values.push(a_acc)
    let go_fin = builder.edge(hit_blk)
    builder.close(Terminator.Branch(more_e.slot, take go_sq, take go_fin))

    builder.enter(sq_blk)
    let sq_b = builder.values[base_vals + 1usize]
    if mode == 0u8 || mode == 1u8 {
        if mode == 1u8 {
            builder.emit(Operation.WrappingMul(sc, sq_b.slot, sq_b.slot), sc, at)
        } else {
            builder.emit(Operation.Arithmetic(Arithmetic.Multiply, sc, sq_b.slot, sq_b.slot), sc, at)
        }
        builder.values[base_vals + 1usize] = try builder.pop_value(at)
        let back_e = builder.edge(hdr)
        builder.close(Terminator.Jump(take back_e))
    } else {
        let sq_opt_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        builder.emit_value(Operation.Ext(ExtOp.make(11u8, DataType.from_scalar(sc), sq_b.slot, sq_b.slot)), sq_opt_ty, at)
        let chk_sq = try builder.pop_value(at)
        let sq_ok = builder.continuation(present(DataType.from_scalar(sc)), at)
        let e_sqok = builder.edge(sq_ok)
        builder.values.truncate(base_vals + 3usize + orig_extra)
        if mode == 2u8 {
            let ob = builder.values[base_vals + 3usize]
            let oe = builder.values[base_vals + 4usize]
            builder.values.truncate(base_vals)
            builder.values.push(ob)
            builder.values.push(oe)
        } else {
            builder.values.truncate(base_vals)
        }
        let e_sqovf = builder.edge(ovf_blk)
        builder.close(Terminator.SwitchOptional(CopyPayload.Scalar(sc), chk_sq.slot, take e_sqok, take e_sqovf))
        builder.enter(sq_ok)
        let new_b = try builder.pop_value(at)
        builder.values[base_vals + 1usize] = new_b
        let back_e = builder.edge(hdr)
        builder.close(Terminator.Jump(take back_e))
    }

    builder.enter(hit_blk)
    let final_acc = try builder.pop_value(at)
    builder.values.truncate(base_vals)
    if is_opt {
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(final_acc.slot)), res_ty, at)
    } else {
        builder.values.push(final_acc)
    }
    let j_hit = builder.edge(done)
    builder.close(Terminator.Jump(take j_hit))

    builder.enter(ovf_blk)
    if mode == 3u8 {
        builder.values.truncate(base_vals)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
    } else if mode == 2u8 {
        let orig_e = try builder.pop_value(at)
        let orig_b = try builder.pop_value(at)
        builder.values.truncate(base_vals)
        if signed {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z_s = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, sc, orig_b.slot, z_s.slot), Scalar.Bool, at)
            let b_neg = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, at)
            let o32 = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, orig_e.slot, o32.slot), Scalar.U32, at)
            let e_bit = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.U32, 0u128), Scalar.U32, at)
            let z32_s = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.NotEqual, Scalar.U32, e_bit.slot, z32_s.slot), Scalar.Bool, at)
            let e_odd = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, b_neg.slot, e_odd.slot), Scalar.Bool, at)
            let is_neg_sat = try builder.pop_value(at)
            let sat_min = builder.continuation(none, at)
            let sat_max = builder.continuation(none, at)
            let gm = builder.edge(sat_min)
            let gx = builder.edge(sat_max)
            builder.close(Terminator.Branch(is_neg_sat.slot, take gm, take gx))
            builder.enter(sat_min)
            builder.emit(Operation.Integer(sc, scalar_min_bits(sc)), sc, at)
            let jm = builder.edge(done)
            builder.close(Terminator.Jump(take jm))
            builder.enter(sat_max)
            builder.emit(Operation.Integer(sc, scalar_max_bits(sc)), sc, at)
            let jx = builder.edge(done)
            builder.close(Terminator.Jump(take jx))
            builder.enter(done)
            return
        } else {
            builder.emit(Operation.Integer(sc, scalar_max_bits(sc)), sc, at)
        }
    } else {
        builder.values.truncate(base_vals)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
    }
    let j_ovf = builder.edge(done)
    builder.close(Terminator.Jump(take j_ovf))
    builder.enter(done)
}

pub parent fn emit_div_or_rem<region r>(mut builder: Builder<region r>, sc: Scalar, recv: Value, arg0: Value, is_rem: bool, is_euclid: bool, mode: u8, at: Span): Unit throws LoweringError {
    // mode: 0 = wrapping, 1 = saturating, 2 = checked (Optional), 3 = panicking euclid
    let signed = sc.is_signed()
    let is_opt = mode == 2u8
    let res_ty = if is_opt { builder.types.optional_data(CopyPayload.Scalar(sc)) } else { DataType.from_scalar(sc) }
    builder.emit(Operation.Integer(sc, 0u128), sc, at)
    let zero = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, sc, arg0.slot, zero.slot), Scalar.Bool, at)
    let is_zero = try builder.pop_value(at)
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    builder.values.push(recv)
    builder.values.push(arg0)
    let div_zero_blk = builder.continuation(none, at)
    let non_zero_blk = builder.continuation(none, at)
    let go_dz = builder.edge(div_zero_blk)
    let go_nz = builder.edge(non_zero_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(is_zero.slot, take go_dz, take go_nz))

    builder.enter(div_zero_blk)
    let _ = try builder.pop_value(at)
    let _ = try builder.pop_value(at)
    if is_opt {
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
        let j_dz = builder.edge(done)
        builder.close(Terminator.Jump(take j_dz))
    } else {
        try emit_arithmetic_trap(mut builder, at)
    }

    builder.enter(non_zero_blk)
    let nz_arg = try builder.pop_value(at)
    let nz_recv = try builder.pop_value(at)
    let nz_recv_slot = nz_recv.slot
    let nz_arg_slot = nz_arg.slot
    builder.values.push(Value(nz_recv_slot, DataType.from_scalar(sc), none))
    builder.values.push(Value(nz_arg_slot, DataType.from_scalar(sc), none))
    let compute_blk = builder.continuation(none, at)
    builder.values.truncate(base_vals)
    if signed {
        builder.emit(Operation.Integer(sc, scalar_min_bits(sc)), sc, at)
        let min_v = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, sc.integer_mask()), sc, at)
        let neg_one = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, nz_recv_slot, min_v.slot), Scalar.Bool, at)
        let eq_min = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, nz_arg_slot, neg_one.slot), Scalar.Bool, at)
        let eq_neg1 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, eq_min.slot, eq_neg1.slot), Scalar.Bool, at)
        let is_min_neg1 = try builder.pop_value(at)
        let min_neg1_blk = builder.continuation(none, at)
        builder.values.push(Value(nz_recv_slot, DataType.from_scalar(sc), none))
        builder.values.push(Value(nz_arg_slot, DataType.from_scalar(sc), none))
        let go_cmp = builder.edge(compute_blk)
        builder.values.truncate(base_vals)
        let go_ovf = builder.edge(min_neg1_blk)
        builder.close(Terminator.Branch(is_min_neg1.slot, take go_ovf, take go_cmp))

        builder.enter(min_neg1_blk)
        if is_opt {
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
            let j_o = builder.edge(done)
            builder.close(Terminator.Jump(take j_o))
        } else if mode == 3u8 {
            try emit_arithmetic_trap(mut builder, at)
        } else {
            let bits = if is_rem { 0u128 } else if mode == 1u8 { scalar_max_bits(sc) } else { scalar_min_bits(sc) }
            builder.emit(Operation.Integer(sc, bits), sc, at)
            let j_w = builder.edge(done)
            builder.close(Terminator.Jump(take j_w))
        }
    } else {
        builder.values.push(Value(nz_recv_slot, DataType.from_scalar(sc), none))
        builder.values.push(Value(nz_arg_slot, DataType.from_scalar(sc), none))
        let go_cmp = builder.edge(compute_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Jump(take go_cmp))
    }

    builder.enter(compute_blk)
    let c_arg = try builder.pop_value(at)
    let c_recv = try builder.pop_value(at)
    if !is_euclid || !signed {
        let arith = if is_rem { Arithmetic.Remainder } else { Arithmetic.Divide }
        builder.emit(Operation.Arithmetic(arith, sc, c_recv.slot, c_arg.slot), sc, at)
        let ans = try builder.pop_value(at)
        if is_opt {
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(ans.slot)), res_ty, at)
        } else {
            builder.values.push(ans)
        }
        let j_ok = builder.edge(done)
        builder.close(Terminator.Jump(take j_ok))
        builder.enter(done)
        return
    }
    builder.emit(Operation.Arithmetic(Arithmetic.Remainder, sc, c_recv.slot, c_arg.slot), sc, at)
    let rem_v = try builder.pop_value(at)
    builder.emit(Operation.Integer(sc, 0u128), sc, at)
    let z_e = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Less, sc, rem_v.slot, z_e.slot), Scalar.Bool, at)
    let rem_neg = try builder.pop_value(at)
    if is_rem {
        let rem_v2 = rem_v
        builder.values.push(rem_v)
        builder.values.push(c_arg)
        let adj_blk = builder.continuation(none, at)
        let go_adj = builder.edge(adj_blk)
        builder.values.truncate(base_vals)
        builder.values.push(rem_v2)
        let keep_blk = builder.continuation(none, at)
        let go_keep = builder.edge(keep_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(rem_neg.slot, take go_adj, take go_keep))
        builder.enter(adj_blk)
        let a_arg = try builder.pop_value(at)
        let a_rem = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z_a = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, sc, a_arg.slot, z_a.slot), Scalar.Bool, at)
        let arg_pos = try builder.pop_value(at)
        builder.values.push(a_rem)
        builder.values.push(a_arg)
        let pos_b = builder.continuation(none, at)
        let neg_b = builder.continuation(none, at)
        let gp = builder.edge(pos_b)
        let gn = builder.edge(neg_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(arg_pos.slot, take gp, take gn))
        builder.enter(pos_b)
        let pa = try builder.pop_value(at)
        let pr = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(sc, pr.slot, pa.slot), sc, at)
        let p_ans = try builder.pop_value(at)
        if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(p_ans.slot)), res_ty, at) }
        else { builder.values.push(p_ans) }
        let jp = builder.edge(done)
        builder.close(Terminator.Jump(take jp))
        builder.enter(neg_b)
        let na = try builder.pop_value(at)
        let nr = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, nr.slot, na.slot), sc, at)
        let n_ans = try builder.pop_value(at)
        if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(n_ans.slot)), res_ty, at) }
        else { builder.values.push(n_ans) }
        let jn = builder.edge(done)
        builder.close(Terminator.Jump(take jn))
        builder.enter(keep_blk)
        let kr = try builder.pop_value(at)
        if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(kr.slot)), res_ty, at) }
        else { builder.values.push(kr) }
        let jk = builder.edge(done)
        builder.close(Terminator.Jump(take jk))
        builder.enter(done)
        return
    }
    builder.emit(Operation.Arithmetic(Arithmetic.Divide, sc, c_recv.slot, c_arg.slot), sc, at)
    let q_v = try builder.pop_value(at)
    let q_v2 = q_v
    builder.values.push(q_v)
    builder.values.push(c_arg)
    let adj_q_blk = builder.continuation(none, at)
    let go_aq = builder.edge(adj_q_blk)
    builder.values.truncate(base_vals)
    builder.values.push(q_v2)
    let keep_q_blk = builder.continuation(none, at)
    let go_kq = builder.edge(keep_q_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(rem_neg.slot, take go_aq, take go_kq))
    builder.enter(adj_q_blk)
    let aq_arg = try builder.pop_value(at)
    let aq_q = try builder.pop_value(at)
    builder.emit(Operation.Integer(sc, 0u128), sc, at)
    let z_aq = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Greater, sc, aq_arg.slot, z_aq.slot), Scalar.Bool, at)
    let aq_pos = try builder.pop_value(at)
    builder.values.push(aq_q)
    let qp_b = builder.continuation(none, at)
    let qn_b = builder.continuation(none, at)
    let gqp = builder.edge(qp_b)
    let gqn = builder.edge(qn_b)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(aq_pos.slot, take gqp, take gqn))
    builder.enter(qp_b)
    let qp_q = try builder.pop_value(at)
    builder.emit(Operation.Integer(sc, 1u128), sc, at)
    let one_qp = try builder.pop_value(at)
    builder.emit(Operation.WrappingSub(sc, qp_q.slot, one_qp.slot), sc, at)
    let qp_ans = try builder.pop_value(at)
    if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(qp_ans.slot)), res_ty, at) }
    else { builder.values.push(qp_ans) }
    let jqp = builder.edge(done)
    builder.close(Terminator.Jump(take jqp))
    builder.enter(qn_b)
    let qn_q = try builder.pop_value(at)
    builder.emit(Operation.Integer(sc, 1u128), sc, at)
    let one_qn = try builder.pop_value(at)
    builder.emit(Operation.WrappingAdd(sc, qn_q.slot, one_qn.slot), sc, at)
    let qn_ans = try builder.pop_value(at)
    if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(qn_ans.slot)), res_ty, at) }
    else { builder.values.push(qn_ans) }
    let jqn = builder.edge(done)
    builder.close(Terminator.Jump(take jqn))
    builder.enter(keep_q_blk)
    let kq = try builder.pop_value(at)
    if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(kq.slot)), res_ty, at) }
    else { builder.values.push(kq) }
    let jkq = builder.edge(done)
    builder.close(Terminator.Jump(take jkq))
    builder.enter(done)
}

pub parent fn emit_arithmetic_trap<region r>(mut builder: Builder<region r>, at: Span): Unit throws LoweringError {
    builder.emit(Operation.Integer(Scalar.U8, 0u128), Scalar.U8, at)
    let z = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Divide, Scalar.U8, z.slot, z.slot), Scalar.U8, at)
    let _ = try builder.pop_value(at)
    builder.close(Terminator.Abort)
}

pub parent fn unwrap_scalar_or_panic<region r>(mut builder: Builder<region r>, sc: Scalar, opt: Value, at: Span): Unit throws LoweringError {
    let matched = builder.continuation(present(DataType.from_scalar(sc)), at)
    let missed = builder.continuation(none, at)
    let taken = builder.edge(matched)
    let skipped = builder.edge(missed)
    builder.close(Terminator.SwitchOptional(CopyPayload.Scalar(sc), opt.slot, take taken, take skipped))
    builder.enter(missed)
    try emit_arithmetic_trap(mut builder, at)
    builder.enter(matched)
}

pub parent fn emit_u8_in_range<region r>(mut builder: Builder<region r>, v: Value, lo: u128, hi: u128, at: Span): Value throws LoweringError {
    builder.emit(Operation.Integer(Scalar.U8, lo), Scalar.U8, at)
    let vlo = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.GreaterEqual, Scalar.U8, v.slot, vlo.slot), Scalar.Bool, at)
    let ge = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, hi), Scalar.U8, at)
    let vhi = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.U8, v.slot, vhi.slot), Scalar.Bool, at)
    let le = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, Scalar.Bool, ge.slot, le.slot), Scalar.Bool, at)
    try builder.pop_value(at)
}

pub parent fn emit_u8_to_ascii_case<region r>(mut builder: Builder<region r>, v: Value, to_upper: bool, at: Span): Value throws LoweringError {
    let lo: u128 = if to_upper { 97u128 } else { 65u128 }
    let hi: u128 = if to_upper { 122u128 } else { 90u128 }
    let v_slot = v.slot
    let cond = try emit_u8_in_range(mut builder, Value(v_slot, DataType.from_scalar(Scalar.U8), none), lo, hi, at)
    let base_vals = builder.values.len()
    let done = builder.continuation(present(DataType.from_scalar(Scalar.U8)), at)
    builder.values.push(Value(v_slot, DataType.from_scalar(Scalar.U8), none))
    let conv_blk = builder.continuation(none, at)
    let go_conv = builder.edge(conv_blk)
    builder.values.truncate(base_vals)
    builder.values.push(Value(v_slot, DataType.from_scalar(Scalar.U8), none))
    let keep_blk = builder.continuation(none, at)
    let go_keep = builder.edge(keep_blk)
    builder.values.truncate(base_vals)
    builder.close(Terminator.Branch(cond.slot, take go_conv, take go_keep))
    builder.enter(conv_blk)
    let cv = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, 32u128), Scalar.U8, at)
    let d32 = try builder.pop_value(at)
    if to_upper { builder.emit(Operation.WrappingSub(Scalar.U8, cv.slot, d32.slot), Scalar.U8, at) }
    else { builder.emit(Operation.WrappingAdd(Scalar.U8, cv.slot, d32.slot), Scalar.U8, at) }
    let j1 = builder.edge(done)
    builder.close(Terminator.Jump(take j1))
    builder.enter(keep_blk)
    let j2 = builder.edge(done)
    builder.close(Terminator.Jump(take j2))
    builder.enter(done)
    try builder.pop_value(at)
}

// recv * factor + addend + carry as a (low, high) digit pair; the sum always fits two digits.
pub parent fn lower_carrying_mul_add<region r>(mut builder: Builder<region r>, recv: Value, factor: Value,
    addend: Value, carry: Value, result_ty: DataType, at: Span): Unit throws LoweringError {
    let present(sc) = recv.value_type.scalar() else { throw LoweringError.Inconsistent(at) }
    let (wide_low, wide_high) = try emit_wide_multiply(mut builder, sc, recv, factor, at)
    var low = wide_low
    var high = wide_high
    for digit in [addend, carry] {
        builder.emit(Operation.WrappingAdd(sc, low.slot, digit.slot), sc, at)
        let sum = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, sc, sum.slot, low.slot), Scalar.Bool, at)
        let wrapped = try builder.pop_value(at)
        builder.emit(Operation.Cast(Scalar.Bool, sc, wrapped.slot), sc, at)
        let carried = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(sc, high.slot, carried.slot), sc, at)
        high = try builder.pop_value(at)
        low = sum
    }
    let present(tuple_id) = builder.types.product_of(result_ty) else { throw LoweringError.Inconsistent(at) }
    builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([low.slot, high.slot])), result_ty, at)
}

// Branch-free so the receiver's local value stays in the current block.
fn emit_u8_case_flip<region r>(mut builder: Builder<region r>, v: Value, to_upper: bool, at: Span): Value throws LoweringError {
    let lo: u128 = if to_upper { 97u128 } else { 65u128 }
    let hi: u128 = if to_upper { 122u128 } else { 90u128 }
    let inside = try emit_u8_in_range(mut builder, v, lo, hi, at)
    builder.emit(Operation.Cast(Scalar.Bool, Scalar.U8, inside.slot), Scalar.U8, at)
    let flag = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U8, 32u128), Scalar.U8, at)
    let width = try builder.pop_value(at)
    builder.emit(Operation.WrappingMul(Scalar.U8, flag.slot, width.slot), Scalar.U8, at)
    let delta = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Xor, Scalar.U8, v.slot, delta.slot), Scalar.U8, at)
    try builder.pop_value(at)
}

pub parent fn lower_ascii_case_in_place<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed,
    read checked: List<CheckedModule>, read expressions: BodyFacts, read signature: frontend.Function,
    target_id: NodeId, to_upper: bool, at: Span): Unit throws LoweringError {
    var target = target_id
    while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
        target = child(parsed, parsed.nodes[target.index as usize], 0usize)
    }
    var local_slot: usize? = none
    if parsed.nodes[target.index as usize].kind.is(NodeKind.Name), let present(fact) = expressions.expression(target) {
        match fact.binding {
            present(Binding.Local(slot)) => { local_slot = present(slot) },
            present(Binding.Parameter(index)) => {
                if builder.local_indices[signature.local_count + index].is_present() {
                    local_slot = present(signature.local_count + index)
                }
            },
            _ => {}
        }
    }
    if let present(slot) = local_slot {
        let position = try builder.local_position(slot, at)
        let current = builder.locals[position].value
        builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, at))
        if builder.types.stored_type(current.value_type).is_present() {
            let byte = try builder.load(current, at)
            let converted = try emit_u8_case_flip(mut builder, byte, to_upper, at)
            builder.emit(Operation.Ext(ExtOp.make(6u8, byte.value_type, current.slot, converted.slot)), Scalar.Unit, at)
            let _ = try builder.pop_value(at)
        } else {
            builder.locals[position].value = try emit_u8_case_flip(mut builder, current, to_upper, at)
        }
        builder.blocks[builder.current].locals.push(LocalEvent.Initialize(slot))
    } else {
        let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, target, true)
        let byte_type = builder.types.stored_type(place.value_type).or(place.value_type)
        builder.emit_value(Operation.Ext(ExtOp.make(5u8, byte_type, place.slot)), byte_type, at)
        let byte = try builder.pop_value(at)
        let converted = try emit_u8_case_flip(mut builder, byte, to_upper, at)
        builder.emit(Operation.Ext(ExtOp.make(6u8, byte_type, place.slot, converted.slot)), Scalar.Unit, at)
        let _ = try builder.pop_value(at)
    }
    builder.emit_value(Operation.Unit, DataType.from_scalar(Scalar.Unit), at)
}
