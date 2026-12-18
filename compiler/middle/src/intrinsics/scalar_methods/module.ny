import nylon_foundation.{ Span }
import nylon_ir.{ Comparison, Operation }
import nylon_types.{ DataType, Scalar }
import super.super.{ Builder, LoweringError, Value }
import nylon_ir.{ Arithmetic, Bitwise, ExtOp, Shift, Terminator }
import nylon_types.{ CopyPayload, SliceBacking }
import super.{ scalar_max_bits, scalar_min_bits, signed_counterpart, unsigned_counterpart }
import super.integer_math.{ emit_arithmetic_trap, emit_div_or_rem, emit_ilog2, emit_ilog_base, emit_pow, emit_set_bit_index, emit_u8_in_range, emit_u8_to_ascii_case, emit_wide_multiply, unwrap_scalar_or_panic }


pub parent fn lower_scalar_method<region r>(mut builder: Builder<region r>, op: u8, recv: Value, arg0_opt: Value?, arg1_opt: Value?, result_ty: DataType?, at: Span): Unit throws LoweringError {
    let sc = try recv.scalar(at)
    if op >= 130u8 && op <= 135u8 {
        // Unsafe unchecked arithmetic: the caller guarantees the result fits, so the wrapping form is exact.
        if op == 133u8 {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let zero = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(sc, zero.slot, recv.slot), sc, at)
            return
        }
        let present(operand) = arg0_opt else { throw LoweringError.Inconsistent(at) }
        if op == 130u8 { builder.emit(Operation.WrappingAdd(sc, recv.slot, operand.slot), sc, at); return }
        if op == 131u8 { builder.emit(Operation.WrappingSub(sc, recv.slot, operand.slot), sc, at); return }
        if op == 132u8 { builder.emit(Operation.WrappingMul(sc, recv.slot, operand.slot), sc, at); return }
        let amount_sc = try operand.scalar(at)
        let direction = if op == 134u8 { Shift.Left } else { Shift.Right }
        builder.emit(Operation.Shift(direction, sc, amount_sc, recv.slot, operand.slot), sc, at)
        return
    }
    if op == 112u8 || op == 113u8 {
        let int_sc: Scalar = if sc.is(Scalar.F32) { Scalar.U32 } else if sc.is(Scalar.F64) { Scalar.U64 } else { sc }
        let width = int_sc.integer_width()
        let byte_len = (width / 8u32) as usize
        let arr_ty = builder.types.array_data(nylon_types.ScalarArray(Scalar.U8, byte_len))
        var bits = recv
        if sc.is_float() {
            builder.emit(Operation.Ext(ExtOp.make(22u8, DataType.from_scalar(int_sc), recv.slot)), int_sc, at)
            bits = try builder.pop_value(at)
        }
        if op == 113u8 && width > 8u32 {
            builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(int_sc), bits.slot, 0usize, 0usize, 2u8)), int_sc, at)
            bits = try builder.pop_value(at)
        }
        builder.emit_value(Operation.IntegerBigEndianBytes(int_sc, bits.slot), arr_ty, at)
        return
    }
    if op == 50u8 {
        let present(min_v) = arg0_opt else { throw LoweringError.Inconsistent(at) }
        let present(max_v) = arg1_opt else { throw LoweringError.Inconsistent(at) }
        builder.emit(Operation.Compare(Comparison.Greater, sc, min_v.slot, max_v.slot), Scalar.Bool, at)
        let bad_bounds = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let bad_blk = builder.continuation(none, at)
        let go_bad = builder.edge(bad_blk)
        builder.values.push(recv)
        builder.values.push(min_v)
        builder.values.push(max_v)
        let ok_blk = builder.continuation(none, at)
        let go_ok = builder.edge(ok_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(bad_bounds.slot, take go_bad, take go_ok))
        builder.enter(bad_blk)
        let static_text = builder.types.text_data(SliceBacking.Static)
        builder.emit_value(Operation.StaticView(b"min > max in clamp".to_vec(), true), static_text, at)
        let msg = try builder.pop_value(at)
        builder.close(Terminator.Panic(msg.slot))
        builder.enter(ok_blk)
        let c_max = try builder.pop_value(at)
        let c_min = try builder.pop_value(at)
        let c_recv = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, sc, c_recv.slot, c_min.slot), Scalar.Bool, at)
        let lt_min = try builder.pop_value(at)
        builder.values.push(c_min)
        let ret_min = builder.continuation(none, at)
        let gm = builder.edge(ret_min)
        builder.values.truncate(base_vals)
        builder.values.push(c_recv)
        builder.values.push(c_max)
        let chk_max = builder.continuation(none, at)
        let gcm = builder.edge(chk_max)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(lt_min.slot, take gm, take gcm))
        builder.enter(ret_min)
        let jm = builder.edge(done)
        builder.close(Terminator.Jump(take jm))
        builder.enter(chk_max)
        let m_max = try builder.pop_value(at)
        let m_recv = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, sc, m_recv.slot, m_max.slot), Scalar.Bool, at)
        let gt_max = try builder.pop_value(at)
        builder.values.push(m_max)
        let ret_max = builder.continuation(none, at)
        let gx = builder.edge(ret_max)
        builder.values.truncate(base_vals)
        builder.values.push(m_recv)
        let ret_self = builder.continuation(none, at)
        let gs = builder.edge(ret_self)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(gt_max.slot, take gx, take gs))
        builder.enter(ret_max)
        let jx = builder.edge(done)
        builder.close(Terminator.Jump(take jx))
        builder.enter(ret_self)
        let js = builder.edge(done)
        builder.close(Terminator.Jump(take js))
        builder.enter(done)
        return
    }
    let width = sc.integer_width()
    if width == 0u32 { throw LoweringError.Inconsistent(at) }
    let signed = sc.is_signed()
    let full_mask = sc.integer_mask()
    let sign_bit = 1u128 << (width - 1u32)
    let signed_max = sign_bit - 1u128
    if op == 144u8 {
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), recv.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
        let leading = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, width as u128), Scalar.U32, at)
        let total = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.U32, total.slot, leading.slot), Scalar.U32, at)
        return
    }
    if op == 147u8 || op == 148u8 {
        try emit_set_bit_index(mut builder, sc, recv, op == 148u8, at)
        return
    }
    if op == 0u8 {
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), recv.slot, 0usize, 0usize, 0u8)), Scalar.U32, at)
        let ones = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, width as u128), Scalar.U32, at)
        let w32 = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.U32, w32.slot, ones.slot), Scalar.U32, at)
        return
    }
    if op == 1u8 || op == 2u8 {
        builder.emit(Operation.Integer(sc, sc.integer_mask()), sc, at)
        let mask = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.Xor, sc, recv.slot, mask.slot), sc, at)
        let inv = try builder.pop_value(at)
        if op == 1u8 {
            builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), inv.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
        } else {
            builder.emit(Operation.TrailingZeros(sc, inv.slot), Scalar.U32, at)
        }
        return
    }
    if op == 3u8 || op == 20u8 {
        try emit_ilog2(mut builder, sc, recv, op == 20u8, at)
        return
    }
    if op == 4u8 || op == 21u8 {
        builder.emit(Operation.Integer(sc, 10u128), sc, at)
        let ten = try builder.pop_value(at)
        try emit_ilog_base(mut builder, sc, recv, ten, op == 21u8, at)
        return
    }
    if op == 5u8 {
        if signed {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let zero = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, sc, recv.slot, zero.slot), Scalar.Bool, at)
        } else {
            builder.emit(Operation.Boolean(false), Scalar.Bool, at)
        }
        return
    }
    if op == 6u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let zero = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, sc, recv.slot, zero.slot), Scalar.Bool, at)
        return
    }
    if op == 7u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let zero = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let one = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, sc, recv.slot, zero.slot), Scalar.Bool, at)
        let gt0 = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, recv.slot, one.slot), sc, at)
        let xm1 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, sc, recv.slot, xm1.slot), sc, at)
        let masked = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, masked.slot, zero.slot), Scalar.Bool, at)
        let zero_bits = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, gt0.slot, zero_bits.slot), Scalar.Bool, at)
        return
    }
    if op == 8u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let zero = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, sc, recv.slot, zero.slot), Scalar.Bool, at)
        let is_pos = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let pos_b = builder.continuation(none, at)
        let gp = builder.edge(pos_b)
        builder.values.push(recv)
        let non_pos_b = builder.continuation(none, at)
        let gnp = builder.edge(non_pos_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_pos.slot, take gp, take gnp))
        builder.enter(pos_b)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let jp = builder.edge(done)
        builder.close(Terminator.Jump(take jp))
        builder.enter(non_pos_b)
        let np_r = try builder.pop_value(at)
        if signed {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z2 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, sc, np_r.slot, z2.slot), Scalar.Bool, at)
            let is_neg = try builder.pop_value(at)
            let neg_b = builder.continuation(none, at)
            let zero_b = builder.continuation(none, at)
            let gn = builder.edge(neg_b)
            let gz = builder.edge(zero_b)
            builder.close(Terminator.Branch(is_neg.slot, take gn, take gz))
            builder.enter(neg_b)
            builder.emit(Operation.Integer(sc, sc.integer_mask()), sc, at)
            let jn = builder.edge(done)
            builder.close(Terminator.Jump(take jn))
            builder.enter(zero_b)
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let jz = builder.edge(done)
            builder.close(Terminator.Jump(take jz))
        } else {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let jz = builder.edge(done)
            builder.close(Terminator.Jump(take jz))
        }
        builder.enter(done)
        return
    }
    if op == 9u8 || op == 10u8 || op == 11u8 || op == 14u8 {
        if !signed {
            if op == 14u8 {
                let u_sc = unsigned_counterpart(sc)
                if !u_sc.is(sc) { builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at) }
                else { builder.values.push(recv) }
            } else {
                builder.values.push(recv)
            }
            return
        }
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let zero = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, sc, recv.slot, zero.slot), Scalar.Bool, at)
        let is_neg = try builder.pop_value(at)
        let out_sc = if op == 14u8 { unsigned_counterpart(sc) } else { sc }
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(out_sc)), at)
        builder.values.push(recv)
        let neg_b = builder.continuation(none, at)
        let pos_b = builder.continuation(none, at)
        let gn = builder.edge(neg_b)
        let gp = builder.edge(pos_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_neg.slot, take gn, take gp))
        builder.enter(neg_b)
        let nr = try builder.pop_value(at)
        if op == 9u8 {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z_n = try builder.pop_value(at)
            builder.emit(Operation.Arithmetic(Arithmetic.Subtract, sc, z_n.slot, nr.slot), sc, at)
        } else if op == 10u8 {
            builder.emit(Operation.Integer(sc, scalar_min_bits(sc)), sc, at)
            let min_v = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, sc, nr.slot, min_v.slot), Scalar.Bool, at)
            let is_min = try builder.pop_value(at)
            let sat_b = builder.continuation(none, at)
            let gs = builder.edge(sat_b)
            builder.values.push(nr)
            let sub_b = builder.continuation(none, at)
            let gsub = builder.edge(sub_b)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(is_min.slot, take gs, take gsub))
            builder.enter(sat_b)
            builder.emit(Operation.Integer(sc, scalar_max_bits(sc)), sc, at)
            let js = builder.edge(done)
            builder.close(Terminator.Jump(take js))
            builder.enter(sub_b)
            let sr = try builder.pop_value(at)
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z_s = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(sc, z_s.slot, sr.slot), sc, at)
        } else {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z_w = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(sc, z_w.slot, nr.slot), sc, at)
            if op == 14u8 {
                let wr = try builder.pop_value(at)
                builder.emit(Operation.Cast(sc, out_sc, wr.slot), out_sc, at)
            }
        }
        let jn = builder.edge(done)
        builder.close(Terminator.Jump(take jn))
        builder.enter(pos_b)
        let pr = try builder.pop_value(at)
        if op == 14u8 {
            builder.emit(Operation.Cast(sc, out_sc, pr.slot), out_sc, at)
        } else {
            builder.values.push(pr)
        }
        let jp = builder.edge(done)
        builder.close(Terminator.Jump(take jp))
        builder.enter(done)
        return
    }
    if op == 12u8 {
        if !signed {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            return
        }
        builder.emit(Operation.Integer(sc, scalar_min_bits(sc)), sc, at)
        let min_v = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, recv.slot, min_v.slot), Scalar.Bool, at)
        let is_min = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let sat_b = builder.continuation(none, at)
        let gs = builder.edge(sat_b)
        builder.values.push(recv)
        let sub_b = builder.continuation(none, at)
        let gsub = builder.edge(sub_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_min.slot, take gs, take gsub))
        builder.enter(sat_b)
        builder.emit(Operation.Integer(sc, scalar_max_bits(sc)), sc, at)
        let js = builder.edge(done)
        builder.close(Terminator.Jump(take js))
        builder.enter(sub_b)
        let sr = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z_s = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, z_s.slot, sr.slot), sc, at)
        let jn = builder.edge(done)
        builder.close(Terminator.Jump(take jn))
        builder.enter(done)
        return
    }
    if op == 13u8 || op == 19u8 {
        let is_chk = op == 19u8
        let res_ty = if is_chk { builder.types.optional_data(CopyPayload.Scalar(sc)) } else { DataType.from_scalar(sc) }
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let one = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.LessEqual, sc, recv.slot, one.slot), Scalar.Bool, at)
        let le_one = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let one_blk = builder.continuation(none, at)
        let go_one = builder.edge(one_blk)
        builder.values.push(recv)
        let gt_blk = builder.continuation(none, at)
        let go_gt = builder.edge(gt_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(le_one.slot, take go_one, take go_gt))
        builder.enter(one_blk)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let o1 = try builder.pop_value(at)
        if is_chk { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(o1.slot)), res_ty, at) }
        else { builder.values.push(o1) }
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(gt_blk)
        let gr = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let one_g = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, gr.slot, one_g.slot), sc, at)
        let xm1 = try builder.pop_value(at)
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), xm1.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
        let lz = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 0u128), Scalar.U32, at)
        let z32 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U32, lz.slot, z32.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        let ovf_blk = builder.continuation(none, at)
        let go_ovf = builder.edge(ovf_blk)
        builder.values.push(lz)
        let ok_blk = builder.continuation(none, at)
        let go_ok = builder.edge(ok_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ovf.slot, take go_ovf, take go_ok))
        builder.enter(ovf_blk)
        if is_chk {
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
            let jo = builder.edge(done)
            builder.close(Terminator.Jump(take jo))
        } else {
            let static_text = builder.types.text_data(SliceBacking.Static)
            builder.emit_value(Operation.StaticView(b"next_power_of_two overflow".to_vec(), true), static_text, at)
            let msg = try builder.pop_value(at)
            builder.close(Terminator.Panic(msg.slot))
        }
        builder.enter(ok_blk)
        let ok_lz = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, width as u128), Scalar.U32, at)
        let w32 = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.U32, w32.slot, ok_lz.slot), Scalar.U32, at)
        let sh = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let one_s = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, sc, Scalar.U32, one_s.slot, sh.slot), sc, at)
        let p2 = try builder.pop_value(at)
        if is_chk { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(p2.slot)), res_ty, at) }
        else { builder.values.push(p2) }
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 15u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let zero = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, zero.slot, recv.slot), sc, at)
        let neg = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, sc, recv.slot, neg.slot), sc, at)
        return
    }
    if op == 16u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let zero = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, recv.slot, zero.slot), Scalar.Bool, at)
        let is_z = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let z_blk = builder.continuation(none, at)
        let gz = builder.edge(z_blk)
        builder.values.push(recv)
        let nz_blk = builder.continuation(none, at)
        let gnz = builder.edge(nz_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_z.slot, take gz, take gnz))
        builder.enter(z_blk)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let jz = builder.edge(done)
        builder.close(Terminator.Jump(take jz))
        builder.enter(nz_blk)
        let nzr = try builder.pop_value(at)
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(sc), nzr.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
        let lz = try builder.pop_value(at)
        let u_sc = unsigned_counterpart(sc)
        builder.emit(Operation.Integer(u_sc, 1u128 << (width - 1u32)), u_sc, at)
        let msb = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Right, u_sc, Scalar.U32, msb.slot, lz.slot), u_sc, at)
        let hi_u = try builder.pop_value(at)
        if !u_sc.is(sc) { builder.emit(Operation.Cast(u_sc, sc, hi_u.slot), sc, at) }
        else { builder.values.push(hi_u) }
        let jnz = builder.edge(done)
        builder.close(Terminator.Jump(take jnz))
        builder.enter(done)
        return
    }
    if op == 17u8 || op == 18u8 {
        let res_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        if !signed {
            if op == 18u8 {
                builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(recv.slot)), res_ty, at)
                return
            }
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let zero = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, sc, recv.slot, zero.slot), Scalar.Bool, at)
            let is_z = try builder.pop_value(at)
            let done = builder.continuation(present(res_ty), at)
            let ok_b = builder.continuation(none, at)
            let bad_b = builder.continuation(none, at)
            let go_ok = builder.edge(ok_b)
            let go_bad = builder.edge(bad_b)
            builder.close(Terminator.Branch(is_z.slot, take go_ok, take go_bad))
            builder.enter(ok_b)
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z2 = try builder.pop_value(at)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(z2.slot)), res_ty, at)
            let j1 = builder.edge(done)
            builder.close(Terminator.Jump(take j1))
            builder.enter(bad_b)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
            let j2 = builder.edge(done)
            builder.close(Terminator.Jump(take j2))
            builder.enter(done)
            return
        }
        builder.emit(Operation.Integer(sc, scalar_min_bits(sc)), sc, at)
        let min_v = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, recv.slot, min_v.slot), Scalar.Bool, at)
        let is_min = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let bad_b = builder.continuation(none, at)
        let go_bad = builder.edge(bad_b)
        builder.values.push(recv)
        let ok_b = builder.continuation(none, at)
        let go_ok = builder.edge(ok_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_min.slot, take go_bad, take go_ok))
        builder.enter(bad_b)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
        let j_bad = builder.edge(done)
        builder.close(Terminator.Jump(take j_bad))
        builder.enter(ok_b)
        let ok_r = try builder.pop_value(at)
        if op == 17u8 {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z_s = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(sc, z_s.slot, ok_r.slot), sc, at)
            let neg_v = try builder.pop_value(at)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(neg_v.slot)), res_ty, at)
            let j_ok = builder.edge(done)
            builder.close(Terminator.Jump(take j_ok))
        } else {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z_a = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, sc, ok_r.slot, z_a.slot), Scalar.Bool, at)
            let r_neg = try builder.pop_value(at)
            builder.values.push(ok_r)
            let neg_b = builder.continuation(none, at)
            let pos_b = builder.continuation(none, at)
            let gn = builder.edge(neg_b)
            let gp = builder.edge(pos_b)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(r_neg.slot, take gn, take gp))
            builder.enter(neg_b)
            let nr = try builder.pop_value(at)
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z_n = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(sc, z_n.slot, nr.slot), sc, at)
            let abs_n = try builder.pop_value(at)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(abs_n.slot)), res_ty, at)
            let jn = builder.edge(done)
            builder.close(Terminator.Jump(take jn))
            builder.enter(pos_b)
            let pr = try builder.pop_value(at)
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(pr.slot)), res_ty, at)
            let jp = builder.edge(done)
            builder.close(Terminator.Jump(take jp))
        }
        builder.enter(done)
        return
    }
    if op == 51u8 {
        builder.emit(Operation.Cast(sc, unsigned_counterpart(sc), recv.slot), unsigned_counterpart(sc), at)
        return
    }
    if op == 52u8 {
        builder.emit(Operation.Cast(sc, signed_counterpart(sc), recv.slot), signed_counterpart(sc), at)
        return
    }
    if op == 65u8 {
        try lower_scalar_method(mut builder, 17u8, recv, none, none, none, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op == 66u8 {
        try lower_scalar_method(mut builder, 18u8, recv, none, none, none, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op == 79u8 || op == 80u8 {
        let is_opt = op == 80u8
        let res_ty = if is_opt { builder.types.optional_data(CopyPayload.Scalar(sc)) } else { DataType.from_scalar(sc) }
        let u_sc = unsigned_counterpart(sc)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        var non_neg_val = recv
        if sc.is_signed() {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, sc, recv.slot, z.slot), Scalar.Bool, at)
            let is_neg = try builder.pop_value(at)
            let neg_b = builder.continuation(none, at)
            let go_neg = builder.edge(neg_b)
            builder.values.push(recv)
            let pos_b = builder.continuation(none, at)
            let go_pos = builder.edge(pos_b)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(is_neg.slot, take go_neg, take go_pos))
            builder.enter(neg_b)
            if is_opt {
                builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
                let jn = builder.edge(done)
                builder.close(Terminator.Jump(take jn))
            } else {
                let static_text = builder.types.text_data(SliceBacking.Static)
                builder.emit_value(Operation.StaticView(b"argument of integer square root cannot be negative".to_vec(), true), static_text, at)
                let msg = try builder.pop_value(at)
                builder.close(Terminator.Panic(msg.slot))
            }
            builder.enter(pos_b)
            non_neg_val = try builder.pop_value(at)
        }
        let u_val = if sc.is_signed() {
            builder.emit(Operation.Cast(sc, u_sc, non_neg_val.slot), u_sc, at)
            try builder.pop_value(at)
        } else { non_neg_val }
        let u_val_slot = u_val.slot
        builder.emit(Operation.Integer(u_sc, 1u128), u_sc, at)
        let one_u = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.LessEqual, u_sc, u_val_slot, one_u.slot), Scalar.Bool, at)
        let small = try builder.pop_value(at)
        builder.values.push(Value(u_val_slot, DataType.from_scalar(u_sc), none))
        let small_b = builder.continuation(none, at)
        let go_sm = builder.edge(small_b)
        builder.values.truncate(base_vals)
        builder.values.push(Value(u_val_slot, DataType.from_scalar(u_sc), none))
        let big_b = builder.continuation(none, at)
        let go_bg = builder.edge(big_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(small.slot, take go_sm, take go_bg))
        builder.enter(small_b)
        let su = try builder.pop_value(at)
        let s_ans = if sc.is_signed() {
            builder.emit(Operation.Cast(u_sc, sc, su.slot), sc, at)
            try builder.pop_value(at)
        } else { su }
        if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(s_ans.slot)), res_ty, at) }
        else { builder.values.push(s_ans) }
        let js = builder.edge(done)
        builder.close(Terminator.Jump(take js))
        builder.enter(big_b)
        let bu = try builder.pop_value(at)
        builder.emit(Operation.Ext(ExtOp.make(15u8, DataType.from_scalar(u_sc), bu.slot, 0usize, 0usize, 1u8)), Scalar.U32, at)
        let lz = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, (width + 1u32) as u128), Scalar.U32, at)
        let wp1 = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(Scalar.U32, wp1.slot, lz.slot), Scalar.U32, at)
        let bp1 = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, at)
        let sh1 = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Right, Scalar.U32, Scalar.U32, bp1.slot, sh1.slot), Scalar.U32, at)
        let init_sh = try builder.pop_value(at)
        builder.emit(Operation.Integer(u_sc, 1u128), u_sc, at)
        let u1 = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, u_sc, Scalar.U32, u1.slot, init_sh.slot), u_sc, at)
        let x0 = try builder.pop_value(at)
        builder.values.push(bu)
        builder.values.push(x0)
        let loop_hdr = builder.continuation(none, at)
        let enter_lp = builder.edge(loop_hdr)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Jump(take enter_lp))
        builder.enter(loop_hdr)
        let cur_x = try builder.pop_value(at)
        let cur_u = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Divide, u_sc, cur_u.slot, cur_x.slot), u_sc, at)
        let q = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(u_sc, cur_x.slot, q.slot), u_sc, at)
        let sum_xq = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, at)
        let shr1 = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Right, u_sc, Scalar.U32, sum_xq.slot, shr1.slot), u_sc, at)
        let nxt = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, u_sc, nxt.slot, cur_x.slot), Scalar.Bool, at)
        let cont = try builder.pop_value(at)
        builder.values.push(cur_u)
        builder.values.push(nxt)
        let step_e = builder.edge(loop_hdr)
        builder.values.truncate(base_vals)
        builder.values.push(cur_x)
        let fin_b = builder.continuation(none, at)
        let fin_e = builder.edge(fin_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(cont.slot, take step_e, take fin_e))
        builder.enter(fin_b)
        let fx = try builder.pop_value(at)
        let f_ans = if sc.is_signed() {
            builder.emit(Operation.Cast(u_sc, sc, fx.slot), sc, at)
            try builder.pop_value(at)
        } else { fx }
        if is_opt { builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(f_ans.slot)), res_ty, at) }
        else { builder.values.push(f_ans) }
        let jf = builder.edge(done)
        builder.close(Terminator.Jump(take jf))
        builder.enter(done)
        return
    }
    if op >= 81u8 && op <= 93u8 {
        if op == 81u8 {
            builder.emit(Operation.Integer(Scalar.U8, 127u128), Scalar.U8, at)
            let mx = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.U8, recv.slot, mx.slot), Scalar.Bool, at)
            return
        }
        if op == 82u8 {
            builder.emit(Operation.Integer(Scalar.U8, 9u128), Scalar.U8, at)
            let c9 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, recv.slot, c9.slot), Scalar.Bool, at)
            let r0 = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.U8, 10u128), Scalar.U8, at)
            let c10 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, recv.slot, c10.slot), Scalar.Bool, at)
            let r1 = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, r0.slot, r1.slot), Scalar.Bool, at)
            let a01 = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.U8, 12u128), Scalar.U8, at)
            let c12 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, recv.slot, c12.slot), Scalar.Bool, at)
            let r2 = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, a01.slot, r2.slot), Scalar.Bool, at)
            let a02 = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.U8, 13u128), Scalar.U8, at)
            let c13 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, recv.slot, c13.slot), Scalar.Bool, at)
            let r3 = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, a02.slot, r3.slot), Scalar.Bool, at)
            let a03 = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.U8, 32u128), Scalar.U8, at)
            let c32 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, recv.slot, c32.slot), Scalar.Bool, at)
            let r4 = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, a03.slot, r4.slot), Scalar.Bool, at)
            return
        }
        if op == 83u8 {
            let up = try emit_u8_in_range(mut builder, recv, 65u128, 90u128, at)
            let lo = try emit_u8_in_range(mut builder, recv, 97u128, 122u128, at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, up.slot, lo.slot), Scalar.Bool, at)
            return
        }
        if op == 84u8 {
            let r = try emit_u8_in_range(mut builder, recv, 65u128, 90u128, at)
            builder.values.push(r)
            return
        }
        if op == 85u8 {
            let r = try emit_u8_in_range(mut builder, recv, 97u128, 122u128, at)
            builder.values.push(r)
            return
        }
        if op == 86u8 {
            let r = try emit_u8_in_range(mut builder, recv, 48u128, 57u128, at)
            builder.values.push(r)
            return
        }
        if op == 87u8 {
            let d = try emit_u8_in_range(mut builder, recv, 48u128, 57u128, at)
            let up = try emit_u8_in_range(mut builder, recv, 65u128, 90u128, at)
            let lo = try emit_u8_in_range(mut builder, recv, 97u128, 122u128, at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, d.slot, up.slot), Scalar.Bool, at)
            let du = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, du.slot, lo.slot), Scalar.Bool, at)
            return
        }
        if op == 88u8 {
            let d = try emit_u8_in_range(mut builder, recv, 48u128, 57u128, at)
            let up = try emit_u8_in_range(mut builder, recv, 65u128, 70u128, at)
            let lo = try emit_u8_in_range(mut builder, recv, 97u128, 102u128, at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, d.slot, up.slot), Scalar.Bool, at)
            let du = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, du.slot, lo.slot), Scalar.Bool, at)
            return
        }
        if op == 89u8 {
            builder.emit(Operation.Integer(Scalar.U8, 31u128), Scalar.U8, at)
            let c31 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.U8, recv.slot, c31.slot), Scalar.Bool, at)
            let low = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.U8, 127u128), Scalar.U8, at)
            let c127 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, recv.slot, c127.slot), Scalar.Bool, at)
            let del = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, low.slot, del.slot), Scalar.Bool, at)
            return
        }
        if op == 90u8 {
            let r = try emit_u8_in_range(mut builder, recv, 33u128, 126u128, at)
            builder.values.push(r)
            return
        }
        if op == 91u8 {
            let r0 = try emit_u8_in_range(mut builder, recv, 33u128, 47u128, at)
            let r1 = try emit_u8_in_range(mut builder, recv, 58u128, 64u128, at)
            let r2 = try emit_u8_in_range(mut builder, recv, 91u128, 96u128, at)
            let r3 = try emit_u8_in_range(mut builder, recv, 123u128, 126u128, at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, r0.slot, r1.slot), Scalar.Bool, at)
            let a = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, r2.slot, r3.slot), Scalar.Bool, at)
            let b = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, a.slot, b.slot), Scalar.Bool, at)
            return
        }
        if op == 92u8 || op == 93u8 {
            let r = try emit_u8_to_ascii_case(mut builder, recv, op == 92u8, at)
            builder.values.push(r)
            return
        }
    }
    if op == 100u8 || op == 101u8 {
        let present(rt) = result_ty else { throw LoweringError.Inconsistent(at) }
        let present(tuple_id) = builder.types.product_of(rt) else { throw LoweringError.Inconsistent(at) }
        let tup_ty = builder.types.product_data(tuple_id)
        if op == 100u8 {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
            let z = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(sc, z.slot, recv.slot), sc, at)
            let neg_v = try builder.pop_value(at)
            let ovf = if sc.is_signed() {
                builder.emit(Operation.Integer(sc, sign_bit), sc, at)
                let mn = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Equal, sc, recv.slot, mn.slot), Scalar.Bool, at)
                try builder.pop_value(at)
            } else {
                builder.emit(Operation.Compare(Comparison.NotEqual, sc, recv.slot, z.slot), Scalar.Bool, at)
                try builder.pop_value(at)
            }
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([neg_v.slot, ovf.slot])), tup_ty, at)
            return
        }
        try lower_scalar_method(mut builder, 11u8, recv, none, none, none, at)
        let wabs = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, sign_bit), sc, at)
        let mn = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, recv.slot, mn.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([wabs.slot, ovf.slot])), tup_ty, at)
        return
    }
    let present(arg0) = arg0_opt else { throw LoweringError.Inconsistent(at) }
    if op == 141u8 {
        let arg_sc = try arg0.scalar(at)
        builder.emit(Operation.Cast(arg_sc, sc, arg0.slot), sc, at)
        let rhs = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, recv.slot, rhs.slot), sc, at)
        return
    }
    if op == 143u8 {
        try lower_scalar_method(mut builder, 140u8, recv, present(arg0), none, none, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op == 145u8 || op == 146u8 {
        let amount_sc = try arg0.scalar(at)
        builder.emit(Operation.Integer(amount_sc, width as u128), amount_sc, at)
        let limit = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, amount_sc, arg0.slot, limit.slot), Scalar.Bool, at)
        let too_big = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        builder.values.push(recv)
        builder.values.push(arg0)
        let small_blk = builder.continuation(none, at)
        let big_blk = builder.continuation(none, at)
        let go_small = builder.edge(small_blk)
        let go_big = builder.edge(big_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(too_big.slot, take go_big, take go_small))
        builder.enter(small_blk)
        let count = try builder.pop_value(at)
        let operand = try builder.pop_value(at)
        let direction = if op == 145u8 { Shift.Left } else { Shift.Right }
        builder.emit(Operation.Shift(direction, sc, amount_sc, operand.slot, count.slot), sc, at)
        let j_small = builder.edge(done)
        builder.close(Terminator.Jump(take j_small))
        builder.enter(big_blk)
        let _ = try builder.pop_value(at)
        let kept = try builder.pop_value(at)
        if op == 146u8 && signed {
            // Every bit shifts out; an arithmetic shift by width - 1 leaves the sign fill, 0 or -1.
            builder.emit(Operation.Integer(amount_sc, (width - 1u32) as u128), amount_sc, at)
            let top = try builder.pop_value(at)
            builder.emit(Operation.Shift(Shift.Right, sc, amount_sc, kept.slot, top.slot), sc, at)
        } else {
            builder.emit(Operation.Integer(sc, 0u128), sc, at)
        }
        let j_big = builder.edge(done)
        builder.close(Terminator.Jump(take j_big))
        builder.enter(done)
        return
    }
    if op == 149u8 {
        // The signed difference when it fits: it does exactly when (a >= b) agrees with the wrapped difference being nonnegative.
        let s_sc = signed_counterpart(sc)
        builder.emit(Operation.WrappingSub(sc, recv.slot, arg0.slot), sc, at)
        let wrapped = try builder.pop_value(at)
        builder.emit(Operation.Cast(sc, s_sc, wrapped.slot), s_sc, at)
        let diff = try builder.pop_value(at)
        builder.emit(Operation.Integer(s_sc, 0u128), s_sc, at)
        let zero_s = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, s_sc, diff.slot, zero_s.slot), Scalar.Bool, at)
        let nonneg = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, sc, recv.slot, arg0.slot), Scalar.Bool, at)
        let ordered = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.Xor, Scalar.Bool, ordered.slot, nonneg.slot), Scalar.Bool, at)
        let disagree = try builder.pop_value(at)
        let res_ty = builder.types.optional_data(CopyPayload.Scalar(s_sc))
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        builder.values.push(diff)
        let none_blk = builder.continuation(none, at)
        let some_blk = builder.continuation(none, at)
        let go_none = builder.edge(none_blk)
        let go_some = builder.edge(some_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(disagree.slot, take go_none, take go_some))
        builder.enter(none_blk)
        let _ = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(s_sc), none), res_ty, at)
        let j_none = builder.edge(done)
        builder.close(Terminator.Jump(take j_none))
        builder.enter(some_blk)
        let fits = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(s_sc), present(fits.slot)), res_ty, at)
        let j_some = builder.edge(done)
        builder.close(Terminator.Jump(take j_some))
        builder.enter(done)
        return
    }
    if op == 22u8 || op == 23u8 {
        let amt_sc = try arg0.scalar(at)
        builder.emit(Operation.Integer(amt_sc, (width - 1u32) as u128), amt_sc, at)
        let mask = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, amt_sc, arg0.slot, mask.slot), amt_sc, at)
        let masked = try builder.pop_value(at)
        let dir = if op == 22u8 { Shift.Left } else { Shift.Right }
        builder.emit(Operation.Shift(dir, sc, amt_sc, recv.slot, masked.slot), sc, at)
        return
    }
    if op == 24u8 { try emit_pow(mut builder, sc, recv, arg0, 0u8, at); return }
    if op == 25u8 { try emit_pow(mut builder, sc, recv, arg0, 2u8, at); return }
    if op == 26u8 { try emit_pow(mut builder, sc, recv, arg0, 1u8, at); return }
    if op == 45u8 { try emit_pow(mut builder, sc, recv, arg0, 3u8, at); return }
    if op == 27u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, false, false, 0u8, at); return }
    if op == 28u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, true, false, 0u8, at); return }
    if op == 29u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, false, true, 0u8, at); return }
    if op == 30u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, true, true, 0u8, at); return }
    if op == 31u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, false, false, 1u8, at); return }
    if op == 33u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, false, true, 3u8, at); return }
    if op == 34u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, true, true, 3u8, at); return }
    if op == 39u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, false, false, 2u8, at); return }
    if op == 40u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, true, false, 2u8, at); return }
    if op == 41u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, false, true, 2u8, at); return }
    if op == 42u8 { try emit_div_or_rem(mut builder, sc, recv, arg0, true, true, 2u8, at); return }
    if op == 32u8 {
        let u_sc = unsigned_counterpart(sc)
        let u_lhs = if !u_sc.is(sc) {
            builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at)
            try builder.pop_value(at)
        } else { recv }
        let u_rhs = if !u_sc.is(sc) {
            builder.emit(Operation.Cast(sc, u_sc, arg0.slot), u_sc, at)
            try builder.pop_value(at)
        } else { arg0 }
        builder.emit(Operation.Compare(Comparison.GreaterEqual, sc, recv.slot, arg0.slot), Scalar.Bool, at)
        let ge = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(u_sc)), at)
        builder.values.push(u_lhs)
        builder.values.push(u_rhs)
        let a_blk = builder.continuation(none, at)
        let b_blk = builder.continuation(none, at)
        let ga = builder.edge(a_blk)
        let gb = builder.edge(b_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ge.slot, take ga, take gb))
        builder.enter(a_blk)
        let ar = try builder.pop_value(at)
        let al = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, al.slot, ar.slot), u_sc, at)
        let ja = builder.edge(done)
        builder.close(Terminator.Jump(take ja))
        builder.enter(b_blk)
        let br = try builder.pop_value(at)
        let bl = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, br.slot, bl.slot), u_sc, at)
        let jb = builder.edge(done)
        builder.close(Terminator.Jump(take jb))
        builder.enter(done)
        return
    }
    if op == 35u8 || op == 36u8 {
        let arg_sc = try arg0.scalar(at)
        let rhs = if !arg_sc.is(sc) {
            builder.emit(Operation.Cast(arg_sc, sc, arg0.slot), sc, at)
            try builder.pop_value(at)
        } else { arg0 }
        builder.emit(Operation.WrappingAdd(sc, recv.slot, rhs.slot), sc, at)
        return
    }
    if op == 37u8 || op == 46u8 || op == 140u8 || op == 142u8 {
        let arg_sc = try arg0.scalar(at)
        let is_chk = op == 46u8 || op == 140u8
        // Subtracting a signed digit adds its magnitude when it is negative and subtracts it otherwise.
        let is_sub = op == 140u8 || op == 142u8
        let toward_neg_ext: u8 = if is_sub { if is_chk { 9u8 } else { 12u8 } } else { if is_chk { 10u8 } else { 13u8 } }
        let toward_pos_ext: u8 = if is_sub { if is_chk { 10u8 } else { 13u8 } } else { if is_chk { 9u8 } else { 12u8 } }
        let res_ty = if is_chk { builder.types.optional_data(CopyPayload.Scalar(sc)) } else { DataType.from_scalar(sc) }
        builder.emit(Operation.Integer(arg_sc, 0u128), arg_sc, at)
        let z_a = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, arg_sc, arg0.slot, z_a.slot), Scalar.Bool, at)
        let is_neg = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        builder.values.push(recv)
        builder.values.push(arg0)
        let neg_b = builder.continuation(none, at)
        let pos_b = builder.continuation(none, at)
        let gn = builder.edge(neg_b)
        let gp = builder.edge(pos_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_neg.slot, take gn, take gp))
        builder.enter(neg_b)
        let na = try builder.pop_value(at)
        let nr = try builder.pop_value(at)
        builder.emit(Operation.Integer(arg_sc, 0u128), arg_sc, at)
        let z_n = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(arg_sc, z_n.slot, na.slot), arg_sc, at)
        let abs_a = try builder.pop_value(at)
        builder.emit(Operation.Cast(arg_sc, sc, abs_a.slot), sc, at)
        let u_sub = try builder.pop_value(at)
        if is_chk {
            builder.emit_value(Operation.Ext(ExtOp.make(toward_neg_ext, DataType.from_scalar(sc), nr.slot, u_sub.slot)), res_ty, at)
        } else {
            builder.emit(Operation.Ext(ExtOp.make(toward_neg_ext, DataType.from_scalar(sc), nr.slot, u_sub.slot)), sc, at)
        }
        let jn = builder.edge(done)
        builder.close(Terminator.Jump(take jn))
        builder.enter(pos_b)
        let pa = try builder.pop_value(at)
        let pr = try builder.pop_value(at)
        builder.emit(Operation.Cast(arg_sc, sc, pa.slot), sc, at)
        let u_add = try builder.pop_value(at)
        if is_chk {
            builder.emit_value(Operation.Ext(ExtOp.make(toward_pos_ext, DataType.from_scalar(sc), pr.slot, u_add.slot)), res_ty, at)
        } else {
            builder.emit(Operation.Ext(ExtOp.make(toward_pos_ext, DataType.from_scalar(sc), pr.slot, u_add.slot)), sc, at)
        }
        let jp = builder.edge(done)
        builder.close(Terminator.Jump(take jp))
        builder.enter(done)
        return
    }
    if op == 38u8 || op == 47u8 {
        let u_sc = try arg0.scalar(at)
        let is_chk = op == 47u8
        let res_ty = if is_chk { builder.types.optional_data(CopyPayload.Scalar(sc)) } else { DataType.from_scalar(sc) }
        builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at)
        let recv_u = try builder.pop_value(at)
        builder.emit(Operation.Integer(u_sc, scalar_max_bits(sc)), u_sc, at)
        let max_u = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, max_u.slot, recv_u.slot), u_sc, at)
        let headroom = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, u_sc, arg0.slot, headroom.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let ovf_b = builder.continuation(none, at)
        let go_ovf = builder.edge(ovf_b)
        builder.values.push(recv_u)
        builder.values.push(arg0)
        let ok_b = builder.continuation(none, at)
        let go_ok = builder.edge(ok_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ovf.slot, take go_ovf, take go_ok))
        builder.enter(ovf_b)
        if is_chk {
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
        } else {
            builder.emit(Operation.Integer(sc, scalar_max_bits(sc)), sc, at)
        }
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(ok_b)
        let ok_a = try builder.pop_value(at)
        let ok_ru = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(u_sc, ok_ru.slot, ok_a.slot), u_sc, at)
        let sum_u = try builder.pop_value(at)
        builder.emit(Operation.Cast(u_sc, sc, sum_u.slot), sc, at)
        let sum_s = try builder.pop_value(at)
        if is_chk {
            builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(sum_s.slot)), res_ty, at)
        } else {
            builder.values.push(sum_s)
        }
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 48u8 {
        let u_sc = try arg0.scalar(at)
        let res_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at)
        let recv_u = try builder.pop_value(at)
        builder.emit(Operation.Integer(u_sc, scalar_min_bits(sc)), u_sc, at)
        let min_u = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, recv_u.slot, min_u.slot), u_sc, at)
        let headroom = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, u_sc, arg0.slot, headroom.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let ovf_b = builder.continuation(none, at)
        let go_ovf = builder.edge(ovf_b)
        builder.values.push(recv_u)
        builder.values.push(arg0)
        let ok_b = builder.continuation(none, at)
        let go_ok = builder.edge(ok_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ovf.slot, take go_ovf, take go_ok))
        builder.enter(ovf_b)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(ok_b)
        let ok_a = try builder.pop_value(at)
        let ok_ru = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, ok_ru.slot, ok_a.slot), u_sc, at)
        let diff_u = try builder.pop_value(at)
        builder.emit(Operation.Cast(u_sc, sc, diff_u.slot), sc, at)
        let diff_s = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(diff_s.slot)), res_ty, at)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 43u8 || op == 44u8 {
        let amt_sc = try arg0.scalar(at)
        let res_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        builder.emit(Operation.Integer(amt_sc, width as u128), amt_sc, at)
        let w_amt = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, amt_sc, arg0.slot, w_amt.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let ovf_b = builder.continuation(none, at)
        let go_ovf = builder.edge(ovf_b)
        builder.values.push(recv)
        builder.values.push(arg0)
        let ok_b = builder.continuation(none, at)
        let go_ok = builder.edge(ok_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ovf.slot, take go_ovf, take go_ok))
        builder.enter(ovf_b)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(ok_b)
        let ok_amt = try builder.pop_value(at)
        let ok_r = try builder.pop_value(at)
        let dir = if op == 43u8 { Shift.Left } else { Shift.Right }
        builder.emit(Operation.Shift(dir, sc, amt_sc, ok_r.slot, ok_amt.slot), sc, at)
        let shifted = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(shifted.slot)), res_ty, at)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 49u8 {
        try emit_ilog_base(mut builder, sc, recv, arg0, true, at)
        return
    }
    if op == 53u8 || op == 71u8 {
        try lower_scalar_method(mut builder, 47u8, recv, present(arg0), none, none, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op == 54u8 || op == 72u8 {
        try lower_scalar_method(mut builder, 48u8, recv, present(arg0), none, none, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op == 55u8 {
        let u_sc = unsigned_counterpart(sc)
        builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at)
        let ru = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, ru.slot, arg0.slot), u_sc, at)
        let diff_u = try builder.pop_value(at)
        builder.emit(Operation.Cast(u_sc, sc, diff_u.slot), sc, at)
        return
    }
    if op == 56u8 {
        let u_sc = unsigned_counterpart(sc)
        builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at)
        let ru = try builder.pop_value(at)
        builder.emit(Operation.Integer(u_sc, sign_bit), u_sc, at)
        let min_u = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, ru.slot, min_u.slot), u_sc, at)
        let dist = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, u_sc, arg0.slot, dist.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let sat_b = builder.continuation(none, at)
        let go_sat = builder.edge(sat_b)
        builder.values.push(ru)
        builder.values.push(arg0)
        let ok_b = builder.continuation(none, at)
        let go_ok = builder.edge(ok_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ovf.slot, take go_sat, take go_ok))
        builder.enter(sat_b)
        builder.emit(Operation.Integer(sc, sign_bit), sc, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(ok_b)
        let ok_a = try builder.pop_value(at)
        let ok_ru = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(u_sc, ok_ru.slot, ok_a.slot), u_sc, at)
        let diff_u = try builder.pop_value(at)
        builder.emit(Operation.Cast(u_sc, sc, diff_u.slot), sc, at)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 57u8 || op == 70u8 {
        try lower_scalar_method(mut builder, 46u8, recv, present(arg0), none, none, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op >= 58u8 && op <= 60u8 {
        let ext_k: u8 = if op == 58u8 { 9u8 } else if op == 59u8 { 10u8 } else { 11u8 }
        let opt_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        builder.emit_value(Operation.Ext(ExtOp.make(ext_k, DataType.from_scalar(sc), recv.slot, arg0.slot)), opt_ty, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op >= 61u8 && op <= 64u8 {
        let is_rem = op == 62u8 || op == 64u8
        let is_euclid = op == 63u8 || op == 64u8
        try emit_div_or_rem(mut builder, sc, recv, arg0, is_rem, is_euclid, 3u8, at)
        return
    }
    if op == 67u8 || op == 68u8 {
        let chk_op: u8 = if op == 67u8 { 43u8 } else { 44u8 }
        try lower_scalar_method(mut builder, chk_op, recv, present(arg0), none, none, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op == 69u8 {
        try emit_pow(mut builder, sc, recv, arg0, 3u8, at)
        let opt = try builder.pop_value(at)
        try unwrap_scalar_or_panic(mut builder, sc, opt, at)
        return
    }
    if op == 73u8 {
        try emit_ilog_base(mut builder, sc, recv, arg0, false, at)
        return
    }
    if op == 74u8 {
        builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Xor, sc, recv.slot, arg0.slot), sc, at)
        let x = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, sc, recv.slot, arg0.slot), sc, at)
        let a_and_b = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 1u128), Scalar.U32, at)
        let one_sh = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Right, sc, Scalar.U32, x.slot, one_sh.slot), sc, at)
        let half_x = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(sc, half_x.slot, a_and_b.slot), sc, at)
        if !sc.is_signed() { return }
        let u = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, sc, u.slot, z.slot), Scalar.Bool, at)
        let u_neg = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let one_sc = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, sc, x.slot, one_sc.slot), sc, at)
        let x_lsb = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.NotEqual, sc, x_lsb.slot, z.slot), Scalar.Bool, at)
        let x_odd = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, Scalar.Bool, u_neg.slot, x_odd.slot), Scalar.Bool, at)
        let adj = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let u_slot = u.slot
        builder.values.push(Value(u_slot, DataType.from_scalar(sc), none))
        let inc_b = builder.continuation(none, at)
        let go_inc = builder.edge(inc_b)
        builder.values.truncate(base_vals)
        builder.values.push(Value(u_slot, DataType.from_scalar(sc), none))
        let keep_b = builder.continuation(none, at)
        let go_keep = builder.edge(keep_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(adj.slot, take go_inc, take go_keep))
        builder.enter(inc_b)
        let iu = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let one2 = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(sc, iu.slot, one2.slot), sc, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(keep_b)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 75u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, arg0.slot, z.slot), Scalar.Bool, at)
        let is_z = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let bad_b = builder.continuation(none, at)
        let go_bad = builder.edge(bad_b)
        builder.values.push(recv)
        builder.values.push(arg0)
        let ok_b = builder.continuation(none, at)
        let go_ok = builder.edge(ok_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_z.slot, take go_bad, take go_ok))
        builder.enter(bad_b)
        let static_text = builder.types.text_data(SliceBacking.Static)
        builder.emit_value(Operation.StaticView(b"division by zero".to_vec(), true), static_text, at)
        let msg = try builder.pop_value(at)
        builder.close(Terminator.Panic(msg.slot))
        builder.enter(ok_b)
        let ob = try builder.pop_value(at)
        let oa = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Divide, sc, oa.slot, ob.slot), sc, at)
        let q = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Remainder, sc, oa.slot, ob.slot), sc, at)
        let r = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z2 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.NotEqual, sc, r.slot, z2.slot), Scalar.Bool, at)
        let has_r = try builder.pop_value(at)
        let q_slot = q.slot
        builder.values.push(Value(q_slot, DataType.from_scalar(sc), none))
        let add1 = builder.continuation(none, at)
        let ga1 = builder.edge(add1)
        builder.values.truncate(base_vals)
        builder.values.push(Value(q_slot, DataType.from_scalar(sc), none))
        let keep = builder.continuation(none, at)
        let gk = builder.edge(keep)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(has_r.slot, take ga1, take gk))
        builder.enter(add1)
        let aq = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 1u128), sc, at)
        let o1 = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(sc, aq.slot, o1.slot), sc, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(keep)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 76u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, arg0.slot, z.slot), Scalar.Bool, at)
        let is_z = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
        let recv_slot = recv.slot
        builder.values.push(Value(recv_slot, DataType.from_scalar(sc), none))
        let z_blk = builder.continuation(none, at)
        let go_z = builder.edge(z_blk)
        builder.values.truncate(base_vals)
        builder.values.push(Value(recv_slot, DataType.from_scalar(sc), none))
        builder.values.push(arg0)
        let nz_blk = builder.continuation(none, at)
        let go_nz = builder.edge(nz_blk)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_z.slot, take go_z, take go_nz))
        builder.enter(z_blk)
        let za = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z0 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, za.slot, z0.slot), Scalar.Bool, at)
        let j1 = builder.edge(done)
        builder.close(Terminator.Jump(take j1))
        builder.enter(nz_blk)
        let nb = try builder.pop_value(at)
        let na = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Remainder, sc, na.slot, nb.slot), sc, at)
        let r = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z1 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, r.slot, z1.slot), Scalar.Bool, at)
        let j2 = builder.edge(done)
        builder.close(Terminator.Jump(take j2))
        builder.enter(done)
        return
    }
    if op == 77u8 {
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, arg0.slot, z.slot), Scalar.Bool, at)
        let is_z = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(DataType.from_scalar(sc)), at)
        let z_b = builder.continuation(none, at)
        let go_z = builder.edge(z_b)
        builder.values.push(recv)
        builder.values.push(arg0)
        let nz_b = builder.continuation(none, at)
        let go_nz = builder.edge(nz_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_z.slot, take go_z, take go_nz))
        builder.enter(z_b)
        try emit_arithmetic_trap(mut builder, at)
        builder.enter(nz_b)
        let nb = try builder.pop_value(at)
        let na = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Remainder, sc, na.slot, nb.slot), sc, at)
        let r = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z2 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, r.slot, z2.slot), Scalar.Bool, at)
        let exact = try builder.pop_value(at)
        let na_slot = na.slot
        builder.values.push(Value(na_slot, DataType.from_scalar(sc), none))
        let exact_b = builder.continuation(none, at)
        let go_ex = builder.edge(exact_b)
        builder.values.truncate(base_vals)
        builder.values.push(Value(na_slot, DataType.from_scalar(sc), none))
        builder.values.push(nb)
        builder.values.push(r)
        let round_b = builder.continuation(none, at)
        let go_rd = builder.edge(round_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(exact.slot, take go_ex, take go_rd))
        builder.enter(exact_b)
        let jex = builder.edge(done)
        builder.close(Terminator.Jump(take jex))
        builder.enter(round_b)
        let rr = try builder.pop_value(at)
        let rb = try builder.pop_value(at)
        let ra = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, rb.slot, rr.slot), sc, at)
        let inc = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, sc, ra.slot, inc.slot), sc, at)
        let jrd = builder.edge(done)
        builder.close(Terminator.Jump(take jrd))
        builder.enter(done)
        return
    }
    if op == 78u8 {
        let res_ty = builder.types.optional_data(CopyPayload.Scalar(sc))
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, arg0.slot, z.slot), Scalar.Bool, at)
        let is_z = try builder.pop_value(at)
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let none_b = builder.continuation(none, at)
        let go_none = builder.edge(none_b)
        builder.values.push(recv)
        builder.values.push(arg0)
        let nz_b = builder.continuation(none, at)
        let go_nz = builder.edge(nz_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(is_z.slot, take go_none, take go_nz))
        builder.enter(none_b)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
        let jn = builder.edge(done)
        builder.close(Terminator.Jump(take jn))
        builder.enter(nz_b)
        let nb = try builder.pop_value(at)
        let na = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Remainder, sc, na.slot, nb.slot), sc, at)
        let r = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, 0u128), sc, at)
        let z2 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, sc, r.slot, z2.slot), Scalar.Bool, at)
        let exact = try builder.pop_value(at)
        let na_slot = na.slot
        builder.values.push(Value(na_slot, DataType.from_scalar(sc), none))
        let exact_b = builder.continuation(none, at)
        let go_ex = builder.edge(exact_b)
        builder.values.truncate(base_vals)
        builder.values.push(Value(na_slot, DataType.from_scalar(sc), none))
        builder.values.push(nb)
        builder.values.push(r)
        let round_b = builder.continuation(none, at)
        let go_rd = builder.edge(round_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(exact.slot, take go_ex, take go_rd))
        builder.enter(exact_b)
        let ea = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(ea.slot)), res_ty, at)
        let je = builder.edge(done)
        builder.close(Terminator.Jump(take je))
        builder.enter(round_b)
        let rr = try builder.pop_value(at)
        let rb = try builder.pop_value(at)
        let ra = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, rb.slot, rr.slot), sc, at)
        let addend = try builder.pop_value(at)
        builder.emit(Operation.Integer(sc, full_mask), sc, at)
        let max_v = try builder.pop_value(at)
        builder.emit(Operation.WrappingSub(sc, max_v.slot, ra.slot), sc, at)
        let room = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Greater, sc, addend.slot, room.slot), Scalar.Bool, at)
        let ovf = try builder.pop_value(at)
        let ovf_b = builder.continuation(none, at)
        let go_ovf = builder.edge(ovf_b)
        builder.values.push(ra)
        builder.values.push(addend)
        let ok_b = builder.continuation(none, at)
        let go_ok = builder.edge(ok_b)
        builder.values.truncate(base_vals)
        builder.close(Terminator.Branch(ovf.slot, take go_ovf, take go_ok))
        builder.enter(ovf_b)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), none), res_ty, at)
        let jo = builder.edge(done)
        builder.close(Terminator.Jump(take jo))
        builder.enter(ok_b)
        let oadd = try builder.pop_value(at)
        let oa = try builder.pop_value(at)
        builder.emit(Operation.WrappingAdd(sc, oa.slot, oadd.slot), sc, at)
        let ans = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(CopyPayload.Scalar(sc), present(ans.slot)), res_ty, at)
        let jok = builder.edge(done)
        builder.close(Terminator.Jump(take jok))
        builder.enter(done)
        return
    }
    if op == 94u8 {
        let la = try emit_u8_to_ascii_case(mut builder, recv, false, at)
        let lb = try emit_u8_to_ascii_case(mut builder, arg0, false, at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, la.slot, lb.slot), Scalar.Bool, at)
        return
    }
    if (op >= 102u8 && op <= 111u8) || (op >= 114u8 && op <= 117u8) {
        let present(rt) = result_ty else { throw LoweringError.Inconsistent(at) }
        let present(tuple_id) = builder.types.product_of(rt) else { throw LoweringError.Inconsistent(at) }
        let tup_ty = builder.types.product_data(tuple_id)
        if op >= 102u8 && op <= 105u8 {
            let is_rem = op == 103u8 || op == 105u8
            let is_euclid = op == 104u8 || op == 105u8
            let ovf = if sc.is_signed() {
                builder.emit(Operation.Integer(sc, sign_bit), sc, at)
                let mn = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Equal, sc, recv.slot, mn.slot), Scalar.Bool, at)
                let is_mn = try builder.pop_value(at)
                builder.emit(Operation.Integer(sc, full_mask), sc, at)
                let m1 = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Equal, sc, arg0.slot, m1.slot), Scalar.Bool, at)
                let is_m1 = try builder.pop_value(at)
                builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, Scalar.Bool, is_mn.slot, is_m1.slot), Scalar.Bool, at)
                try builder.pop_value(at)
            } else {
                builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                try builder.pop_value(at)
            }
            builder.values.push(ovf)
            try emit_div_or_rem(mut builder, sc, recv, arg0, is_rem, is_euclid, 0u8, at)
            let val = try builder.pop_value(at)
            let ovf_after = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([val.slot, ovf_after.slot])), tup_ty, at)
            return
        }
        if op == 106u8 || op == 107u8 {
            let amt_sc = try arg0.scalar(at)
            builder.emit(Operation.Integer(amt_sc, width as u128), amt_sc, at)
            let w_amt = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.GreaterEqual, amt_sc, arg0.slot, w_amt.slot), Scalar.Bool, at)
            let ovf = try builder.pop_value(at)
            builder.emit(Operation.Integer(amt_sc, (width - 1u32) as u128), amt_sc, at)
            let mask_amt = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, amt_sc, arg0.slot, mask_amt.slot), amt_sc, at)
            let m_amt = try builder.pop_value(at)
            let dir = if op == 106u8 { Shift.Left } else { Shift.Right }
            builder.emit(Operation.Shift(dir, sc, amt_sc, recv.slot, m_amt.slot), sc, at)
            let shifted = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([shifted.slot, ovf.slot])), tup_ty, at)
            return
        }
        if op == 108u8 {
            let exp_sc = try arg0.scalar(at)
            let base_vals = builder.values.len()
            builder.emit(Operation.Integer(sc, 1u128), sc, at)
            let init_acc = try builder.pop_value(at)
            builder.emit(Operation.Boolean(false), Scalar.Bool, at)
            let init_ovf = try builder.pop_value(at)
            builder.values.push(init_acc)
            builder.values.push(recv)
            builder.values.push(arg0)
            builder.values.push(init_ovf)
            let hdr = builder.continuation(none, at)
            let enter_h = builder.edge(hdr)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Jump(take enter_h))
            builder.enter(hdr)
            let c_ovf = try builder.pop_value(at)
            let c_exp = try builder.pop_value(at)
            let c_base = try builder.pop_value(at)
            let c_acc = try builder.pop_value(at)
            builder.emit(Operation.Integer(exp_sc, 0u128), exp_sc, at)
            let ze = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.NotEqual, exp_sc, c_exp.slot, ze.slot), Scalar.Bool, at)
            let more = try builder.pop_value(at)
            let c_acc_s = c_acc.slot
            let c_ovf_s = c_ovf.slot
            builder.values.push(Value(c_acc_s, DataType.from_scalar(sc), none))
            builder.values.push(c_base)
            builder.values.push(c_exp)
            builder.values.push(Value(c_ovf_s, DataType.from_scalar(Scalar.Bool), none))
            let body_b = builder.continuation(none, at)
            let go_body = builder.edge(body_b)
            builder.values.truncate(base_vals)
            builder.values.push(Value(c_acc_s, DataType.from_scalar(sc), none))
            builder.values.push(Value(c_ovf_s, DataType.from_scalar(Scalar.Bool), none))
            let exit_b = builder.continuation(none, at)
            let go_exit = builder.edge(exit_b)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(more.slot, take go_body, take go_exit))
            builder.enter(body_b)
            let b_ovf = try builder.pop_value(at)
            let b_exp = try builder.pop_value(at)
            let b_base = try builder.pop_value(at)
            let b_acc = try builder.pop_value(at)
            builder.emit(Operation.Integer(exp_sc, 1u128), exp_sc, at)
            let e1 = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, exp_sc, b_exp.slot, e1.slot), exp_sc, at)
            let odd_bit = try builder.pop_value(at)
            builder.emit(Operation.Integer(exp_sc, 0u128), exp_sc, at)
            let ez = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.NotEqual, exp_sc, odd_bit.slot, ez.slot), Scalar.Bool, at)
            let is_odd = try builder.pop_value(at)
            let b_acc_s = b_acc.slot
            let b_base_s = b_base.slot
            let b_exp_s = b_exp.slot
            let b_ovf_s = b_ovf.slot
            builder.values.push(Value(b_acc_s, DataType.from_scalar(sc), none))
            builder.values.push(Value(b_base_s, DataType.from_scalar(sc), none))
            builder.values.push(Value(b_exp_s, DataType.from_scalar(exp_sc), none))
            builder.values.push(Value(b_ovf_s, DataType.from_scalar(Scalar.Bool), none))
            let mul_b = builder.continuation(none, at)
            let go_mul = builder.edge(mul_b)
            builder.values.truncate(base_vals)
            builder.values.push(Value(b_acc_s, DataType.from_scalar(sc), none))
            builder.values.push(Value(b_base_s, DataType.from_scalar(sc), none))
            builder.values.push(Value(b_exp_s, DataType.from_scalar(exp_sc), none))
            builder.values.push(Value(b_ovf_s, DataType.from_scalar(Scalar.Bool), none))
            let after_m = builder.continuation(none, at)
            let skip_mul = builder.edge(after_m)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(is_odd.slot, take go_mul, take skip_mul))
            builder.enter(mul_b)
            let m_ovf = try builder.pop_value(at)
            let m_exp = try builder.pop_value(at)
            let m_base = try builder.pop_value(at)
            let m_acc = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(11u8, tup_ty, m_acc.slot, m_base.slot, 0usize, 1u8)), tup_ty, at)
            let mt = try builder.pop_value(at)
            builder.emit(Operation.Project(tuple_id, 0usize, mt.slot), sc, at)
            let new_acc = try builder.pop_value(at)
            builder.emit(Operation.Project(tuple_id, 1usize, mt.slot), Scalar.Bool, at)
            let mul_ovf = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, m_ovf.slot, mul_ovf.slot), Scalar.Bool, at)
            let acc_ovf = try builder.pop_value(at)
            builder.values.push(new_acc)
            builder.values.push(m_base)
            builder.values.push(m_exp)
            builder.values.push(acc_ovf)
            let jm = builder.edge(after_m)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Jump(take jm))
            builder.enter(after_m)
            let a_ovf = try builder.pop_value(at)
            let a_exp = try builder.pop_value(at)
            let a_base = try builder.pop_value(at)
            let a_acc = try builder.pop_value(at)
            builder.emit(Operation.Integer(exp_sc, 1u128), exp_sc, at)
            let sh1 = try builder.pop_value(at)
            builder.emit(Operation.Shift(Shift.Right, exp_sc, exp_sc, a_exp.slot, sh1.slot), exp_sc, at)
            let n_exp = try builder.pop_value(at)
            builder.emit(Operation.Integer(exp_sc, 0u128), exp_sc, at)
            let ez2 = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.NotEqual, exp_sc, n_exp.slot, ez2.slot), Scalar.Bool, at)
            let need_sq = try builder.pop_value(at)
            let a_acc_s = a_acc.slot
            let a_ovf_s = a_ovf.slot
            builder.values.push(Value(a_acc_s, DataType.from_scalar(sc), none))
            builder.values.push(a_base)
            builder.values.push(n_exp)
            builder.values.push(Value(a_ovf_s, DataType.from_scalar(Scalar.Bool), none))
            let sq_b = builder.continuation(none, at)
            let go_sq = builder.edge(sq_b)
            builder.values.truncate(base_vals)
            builder.values.push(Value(a_acc_s, DataType.from_scalar(sc), none))
            builder.values.push(Value(a_ovf_s, DataType.from_scalar(Scalar.Bool), none))
            let done_e = builder.edge(exit_b)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(need_sq.slot, take go_sq, take done_e))
            builder.enter(sq_b)
            let s_ovf = try builder.pop_value(at)
            let s_exp = try builder.pop_value(at)
            let s_base = try builder.pop_value(at)
            let s_acc = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(11u8, tup_ty, s_base.slot, s_base.slot, 0usize, 1u8)), tup_ty, at)
            let st = try builder.pop_value(at)
            builder.emit(Operation.Project(tuple_id, 0usize, st.slot), sc, at)
            let n_base = try builder.pop_value(at)
            builder.emit(Operation.Project(tuple_id, 1usize, st.slot), Scalar.Bool, at)
            let sq_ovf = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, s_ovf.slot, sq_ovf.slot), Scalar.Bool, at)
            let n_ovf = try builder.pop_value(at)
            builder.values.push(s_acc)
            builder.values.push(n_base)
            builder.values.push(s_exp)
            builder.values.push(n_ovf)
            let back = builder.edge(hdr)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Jump(take back))
            builder.enter(exit_b)
            let fin_ovf = try builder.pop_value(at)
            let fin_acc = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([fin_acc.slot, fin_ovf.slot])), tup_ty, at)
            return
        }
        if op == 115u8 || op == 116u8 {
            // a + b + carry or a - b - borrow as base-2^N digits: the result digit and the carry-out flag.
            let present(flag) = arg1_opt else { throw LoweringError.Inconsistent(at) }
            let is_add = op == 115u8
            builder.emit(Operation.Cast(Scalar.Bool, sc, flag.slot), sc, at)
            let digit = try builder.pop_value(at)
            if is_add { builder.emit(Operation.WrappingAdd(sc, recv.slot, arg0.slot), sc, at) }
            else { builder.emit(Operation.WrappingSub(sc, recv.slot, arg0.slot), sc, at) }
            let first = try builder.pop_value(at)
            if is_add { builder.emit(Operation.Compare(Comparison.Less, sc, first.slot, recv.slot), Scalar.Bool, at) }
            else { builder.emit(Operation.Compare(Comparison.Less, sc, recv.slot, arg0.slot), Scalar.Bool, at) }
            let out_first = try builder.pop_value(at)
            if is_add { builder.emit(Operation.WrappingAdd(sc, first.slot, digit.slot), sc, at) }
            else { builder.emit(Operation.WrappingSub(sc, first.slot, digit.slot), sc, at) }
            let result = try builder.pop_value(at)
            if is_add { builder.emit(Operation.Compare(Comparison.Less, sc, result.slot, first.slot), Scalar.Bool, at) }
            else { builder.emit(Operation.Compare(Comparison.Less, sc, first.slot, digit.slot), Scalar.Bool, at) }
            let out_second = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, out_first.slot, out_second.slot), Scalar.Bool, at)
            let carry_out = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([result.slot, carry_out.slot])), tup_ty, at)
            return
        }
        if op == 117u8 {
            let present(carry) = arg1_opt else { throw LoweringError.Inconsistent(at) }
            let (low, high) = try emit_wide_multiply(mut builder, sc, recv, arg0, at)
            builder.emit(Operation.WrappingAdd(sc, low.slot, carry.slot), sc, at)
            let low_sum = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, sc, low_sum.slot, low.slot), Scalar.Bool, at)
            let wrapped = try builder.pop_value(at)
            builder.emit(Operation.Cast(Scalar.Bool, sc, wrapped.slot), sc, at)
            let carried = try builder.pop_value(at)
            builder.emit(Operation.WrappingAdd(sc, high.slot, carried.slot), sc, at)
            let high_sum = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([low_sum.slot, high_sum.slot])), tup_ty, at)
            return
        }
        if op == 109u8 || op == 114u8 {
            let is_sub = op == 114u8
            let s_sc = signed_counterpart(sc)
            builder.emit(Operation.Cast(s_sc, sc, arg0.slot), sc, at)
            let rhs_u = try builder.pop_value(at)
            if is_sub { builder.emit(Operation.WrappingSub(sc, recv.slot, rhs_u.slot), sc, at) }
            else { builder.emit(Operation.WrappingAdd(sc, recv.slot, rhs_u.slot), sc, at) }
            let sum = try builder.pop_value(at)
            builder.emit(Operation.Integer(s_sc, 0u128), s_sc, at)
            let zs = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, s_sc, arg0.slot, zs.slot), Scalar.Bool, at)
            let neg = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Greater, sc, sum.slot, recv.slot), Scalar.Bool, at)
            let gt = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Less, sc, sum.slot, recv.slot), Scalar.Bool, at)
            let lt = try builder.pop_value(at)
            // Adding a negative digit wraps when the sum ends above the receiver; subtracting one wraps when it ends below.
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, Scalar.Bool, neg.slot, if is_sub { lt.slot } else { gt.slot }), Scalar.Bool, at)
            let ovf_n = try builder.pop_value(at)
            builder.emit(Operation.Boolean(true), Scalar.Bool, at)
            let t_b = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Xor, Scalar.Bool, neg.slot, t_b.slot), Scalar.Bool, at)
            let pos = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.And, Scalar.Bool, pos.slot, if is_sub { gt.slot } else { lt.slot }), Scalar.Bool, at)
            let ovf_p = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(nylon_ir.Bitwise.Or, Scalar.Bool, ovf_n.slot, ovf_p.slot), Scalar.Bool, at)
            let ovf = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([sum.slot, ovf.slot])), tup_ty, at)
            return
        }
        if op == 110u8 {
            let u_sc = unsigned_counterpart(sc)
            builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at)
            let ru = try builder.pop_value(at)
            builder.emit(Operation.WrappingAdd(u_sc, ru.slot, arg0.slot), u_sc, at)
            let sum_u = try builder.pop_value(at)
            builder.emit(Operation.Cast(u_sc, sc, sum_u.slot), sc, at)
            let val = try builder.pop_value(at)
            builder.emit(Operation.Integer(u_sc, signed_max), u_sc, at)
            let max_u = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(u_sc, max_u.slot, ru.slot), u_sc, at)
            let room = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Greater, u_sc, arg0.slot, room.slot), Scalar.Bool, at)
            let ovf = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([val.slot, ovf.slot])), tup_ty, at)
            return
        }
        if op == 111u8 {
            let u_sc = unsigned_counterpart(sc)
            builder.emit(Operation.Cast(sc, u_sc, recv.slot), u_sc, at)
            let ru = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(u_sc, ru.slot, arg0.slot), u_sc, at)
            let diff_u = try builder.pop_value(at)
            builder.emit(Operation.Cast(u_sc, sc, diff_u.slot), sc, at)
            let val = try builder.pop_value(at)
            builder.emit(Operation.Integer(u_sc, sign_bit), u_sc, at)
            let min_u = try builder.pop_value(at)
            builder.emit(Operation.WrappingSub(u_sc, ru.slot, min_u.slot), u_sc, at)
            let dist = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Greater, u_sc, arg0.slot, dist.slot), Scalar.Bool, at)
            let ovf = try builder.pop_value(at)
            builder.emit_value(Operation.Construct(tuple_id, alloc.vec.from_array([val.slot, ovf.slot])), tup_ty, at)
            return
        }
    }
    throw LoweringError.Inconsistent(at)
}
