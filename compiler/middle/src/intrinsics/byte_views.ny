import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_frontend.{ CheckedModule }
import nylon_ir.{ Arithmetic, Comparison, ExtOp, FunctionId, Operation, Terminator }
import nylon_types.{ CopyPayload, DataType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.super.{ Builder, LoweringError, Value, value_type }
import super.utf8_encoding.{ encode_char_utf8_bytes }

pub parent fn lower_byte_view_op<region r>(mut builder: Builder<region r>, haystack: Value, needle_in: Value, flags: u8, fact_res: DataType?, at: Span): Unit throws LoweringError {
    let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
    let hay = if builder.types.is_text_data(haystack.value_type) {
        builder.emit_value(Operation.TextBytes(haystack.slot), anon_bytes, at)
        try builder.pop_value(at)
    } else { haystack }
    let needle = if needle_in.value_type.is_scalar(Scalar.Char) {
        try encode_char_utf8_bytes(mut builder, needle_in, at)
    } else { needle_in }
    if flags == 2u8 || flags == 3u8 || flags == 5u8 {
        if needle.value_type.is_scalar(Scalar.U8) {
            builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
            let hlen = try builder.pop_value(at)
            let res_ty = if flags == 2u8 { DataType.from_scalar(Scalar.Bool) } else { builder.types.optional_data(CopyPayload.Scalar(Scalar.Usize)) }
            let base_vals = builder.values.len()
            let done = builder.continuation(present(res_ty), at)
            if flags == 5u8 {
                builder.values.push(hlen)
                builder.values.push(hay)
                builder.values.push(needle)
                let header = builder.continuation(none, at)
                let enter_e = builder.edge(header)
                builder.close(Terminator.Jump(take enter_e))
                builder.enter(header)
                let cur_i = builder.values[base_vals]
                builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                let zero = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, cur_i.slot, zero.slot), Scalar.Bool, at)
                let has_more = try builder.pop_value(at)
                let step_blk = builder.continuation(none, at)
                let go_step = builder.edge(step_blk)
                builder.values.truncate(base_vals)
                let miss_blk = builder.continuation(none, at)
                let go_miss = builder.edge(miss_blk)
                builder.close(Terminator.Branch(has_more.slot, take go_step, take go_miss))
                builder.enter(step_blk)
                let s_i = builder.values[base_vals]
                let s_hay = builder.values[base_vals + 1usize]
                let s_ndl = builder.values[base_vals + 2usize]
                builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                let one = try builder.pop_value(at)
                builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
                let prev_i = try builder.pop_value(at)
                builder.emit_value(Operation.SliceIndex(s_hay.slot, prev_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
                let hb = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, hb.slot, s_ndl.slot), Scalar.Bool, at)
                let matched = try builder.pop_value(at)
                builder.values.truncate(base_vals)
                let prev_i2 = prev_i
                builder.values.push(prev_i)
                let hb2 = builder.continuation(none, at)
                let e_hit = builder.edge(hb2)
                builder.values.truncate(base_vals)
                builder.values.push(prev_i2)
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
                return
            }
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            let zero = try builder.pop_value(at)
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
            builder.emit_value(Operation.SliceIndex(s_hay.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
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
        let ndl = if builder.types.is_text_data(needle.value_type) {
            builder.emit_value(Operation.TextBytes(needle.slot), anon_bytes, at)
            try builder.pop_value(at)
        } else { needle }
        builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
        let hlen = try builder.pop_value(at)
        builder.emit(Operation.SliceLength(ndl.slot), Scalar.Usize, at)
        let nlen = try builder.pop_value(at)
        let res_ty = if flags == 2u8 { DataType.from_scalar(Scalar.Bool) } else { builder.types.optional_data(CopyPayload.Scalar(Scalar.Usize)) }
        let base_vals = builder.values.len()
        let done = builder.continuation(present(res_ty), at)
        let miss_blk = builder.continuation(none, at)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, hlen.slot, nlen.slot), Scalar.Bool, at)
        let too_short = try builder.pop_value(at)
        builder.values.push(hlen)
        builder.values.push(nlen)
        builder.values.push(hay)
        builder.values.push(ndl)
        let check_blk = builder.continuation(none, at)
        let go_check = builder.edge(check_blk)
        builder.values.truncate(base_vals)
        let go_short = builder.edge(miss_blk)
        builder.close(Terminator.Branch(too_short.slot, take go_short, take go_check))
        builder.enter(check_blk)
        let chk_hlen = builder.values[base_vals]
        let chk_nlen = builder.values[base_vals + 1usize]
        let chk_hay = builder.values[base_vals + 2usize]
        let chk_ndl = builder.values[base_vals + 3usize]
        builder.values.truncate(base_vals)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, chk_hlen.slot, chk_nlen.slot), Scalar.Usize, at)
        let max_pos = try builder.pop_value(at)
        if flags == 5u8 {
            let max_pos2 = max_pos
            builder.values.push(max_pos)
            builder.values.push(max_pos2)
        } else {
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            let zero = try builder.pop_value(at)
            builder.values.push(zero)
            builder.values.push(max_pos)
        }
        builder.values.push(chk_nlen)
        builder.values.push(chk_hay)
        builder.values.push(chk_ndl)
        let outer = builder.continuation(none, at)
        let go_outer = builder.edge(outer)
        builder.close(Terminator.Jump(take go_outer))
        builder.enter(outer)
        let o_pos = builder.values[base_vals]
        let o_max = builder.values[base_vals + 1usize]
        let o_nlen = builder.values[base_vals + 2usize]
        let o_hay = builder.values[base_vals + 3usize]
        let o_ndl = builder.values[base_vals + 4usize]
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        let j_zero = try builder.pop_value(at)
        let inner = if flags == 5u8 {
            builder.values.push(j_zero)
            let blk = builder.continuation(none, at)
            let go_inner = builder.edge(blk)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Jump(take go_inner))
            blk
        } else {
            builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.Usize, o_pos.slot, o_max.slot), Scalar.Bool, at)
            let outer_ok = try builder.pop_value(at)
            builder.values.push(j_zero)
            let blk = builder.continuation(none, at)
            let go_inner = builder.edge(blk)
            builder.values.truncate(base_vals)
            let go_end = builder.edge(miss_blk)
            builder.close(Terminator.Branch(outer_ok.slot, take go_inner, take go_end))
            blk
        }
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
        builder.emit_value(Operation.SliceIndex(c_hay.slot, h_idx.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
        let hb = try builder.pop_value(at)
        builder.emit_value(Operation.SliceIndex(c_ndl.slot, c_j.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
        let nb = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, hb.slot, nb.slot), Scalar.Bool, at)
        let b_eq = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
        let one = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, c_j.slot, one.slot), Scalar.Usize, at)
        let next_j = try builder.pop_value(at)
        builder.values.truncate(base_vals)
        let c_pos_slot = c_pos.slot
        let c_pos2 = c_pos
        let c_max2 = c_max
        let c_nlen2 = c_nlen
        let c_hay2 = c_hay
        let c_ndl2 = c_ndl
        builder.values.push(c_pos)
        builder.values.push(c_max)
        builder.values.push(c_nlen)
        builder.values.push(c_hay)
        builder.values.push(c_ndl)
        builder.values.push(next_j)
        let go_next_j = builder.edge(inner)
        builder.values.truncate(base_vals)
        if flags == 5u8 {
            builder.values.push(c_pos2)
            builder.values.push(c_max2)
            builder.values.push(c_nlen2)
            builder.values.push(c_hay2)
            builder.values.push(c_ndl2)
            let rev_step = builder.continuation(none, at)
            let go_rev_step = builder.edge(rev_step)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(b_eq.slot, take go_next_j, take go_rev_step))
            builder.enter(rev_step)
            let rs_pos = builder.values[base_vals]
            let rs_max = builder.values[base_vals + 1usize]
            let rs_nlen = builder.values[base_vals + 2usize]
            let rs_hay = builder.values[base_vals + 3usize]
            let rs_ndl = builder.values[base_vals + 4usize]
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            let z_r = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, rs_pos.slot, z_r.slot), Scalar.Bool, at)
            let at_zero = try builder.pop_value(at)
            builder.values.truncate(base_vals)
            let go_miss_r = builder.edge(miss_blk)
            builder.values.push(rs_pos)
            builder.values.push(rs_max)
            builder.values.push(rs_nlen)
            builder.values.push(rs_hay)
            builder.values.push(rs_ndl)
            let rev_dec = builder.continuation(none, at)
            let go_rev_dec = builder.edge(rev_dec)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(at_zero.slot, take go_miss_r, take go_rev_dec))
            builder.enter(rev_dec)
            let rd_pos = builder.values[base_vals]
            let rd_max = builder.values[base_vals + 1usize]
            let rd_nlen = builder.values[base_vals + 2usize]
            let rd_hay = builder.values[base_vals + 3usize]
            let rd_ndl = builder.values[base_vals + 4usize]
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
            let one_r = try builder.pop_value(at)
            builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, rd_pos.slot, one_r.slot), Scalar.Usize, at)
            let prev_pos = try builder.pop_value(at)
            builder.values.truncate(base_vals)
            builder.values.push(prev_pos)
            builder.values.push(rd_max)
            builder.values.push(rd_nlen)
            builder.values.push(rd_hay)
            builder.values.push(rd_ndl)
            let go_prev = builder.edge(outer)
            builder.close(Terminator.Jump(take go_prev))
        } else {
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, c_pos_slot, one.slot), Scalar.Usize, at)
            let next_pos = try builder.pop_value(at)
            builder.values.push(next_pos)
            builder.values.push(c_max2)
            builder.values.push(c_nlen2)
            builder.values.push(c_hay2)
            builder.values.push(c_ndl2)
            let go_next_pos = builder.edge(outer)
            builder.values.truncate(base_vals)
            builder.close(Terminator.Branch(b_eq.slot, take go_next_j, take go_next_pos))
        }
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
    let pat = if builder.types.is_text_data(needle.value_type) {
        builder.emit_value(Operation.TextBytes(needle.slot), anon_bytes, at)
        try builder.pop_value(at)
    } else { needle }
    builder.emit(Operation.SliceLength(hay.slot), Scalar.Usize, at)
    let hlen = try builder.pop_value(at)
    builder.emit(Operation.SliceLength(pat.slot), Scalar.Usize, at)
    let plen = try builder.pop_value(at)
    let is_strip = flags == 4u8
    let is_text_recv = builder.types.is_text_data(haystack.value_type)
    let res_ty = if !is_strip {
        DataType.from_scalar(Scalar.Bool)
    } else if is_text_recv {
        builder.types.optional_data(CopyPayload.Text)
    } else if let present(fr) = fact_res {
        if builder.types.byte_slice_pointer_of(fr).is_present() || builder.types.optional_payload_of(fr).is_present() { fr }
        else if builder.types.is_static_bytes_data(fr) { fr }
        else if let present((SliceElement.Byte, SliceBacking.Anonymous)) = builder.types.tracked_slice_of(fr) { fr }
        else { builder.types.byte_slice_pointer(PointerAccess.Read) }
    } else {
        builder.types.byte_slice_pointer(PointerAccess.Read)
    }
    let base_vals = builder.values.len()
    let done = builder.continuation(present(res_ty), at)
    let mismatch = builder.continuation(none, at)
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, hlen.slot, plen.slot), Scalar.Bool, at)
    let too_short = try builder.pop_value(at)
    builder.values.push(hlen)
    builder.values.push(plen)
    builder.values.push(hay)
    builder.values.push(pat)
    let start_blk = builder.continuation(none, at)
    let go_start = builder.edge(start_blk)
    builder.values.truncate(base_vals)
    let no_len = builder.edge(mismatch)
    builder.close(Terminator.Branch(too_short.slot, take no_len, take go_start))
    builder.enter(start_blk)
    let st_hlen = builder.values[base_vals]
    let st_plen = builder.values[base_vals + 1usize]
    let st_hay = builder.values[base_vals + 2usize]
    let st_pat = builder.values[base_vals + 3usize]
    builder.values.truncate(base_vals)
    let offset = if flags == 1u8 {
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, st_hlen.slot, st_plen.slot), Scalar.Usize, at)
        try builder.pop_value(at)
    } else {
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
        try builder.pop_value(at)
    }
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let zero = try builder.pop_value(at)
    builder.values.push(zero)
    builder.values.push(st_plen)
    builder.values.push(offset)
    builder.values.push(st_hay)
    builder.values.push(st_pat)
    let header = builder.continuation(none, at)
    let go_loop = builder.edge(header)
    builder.close(Terminator.Jump(take go_loop))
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
    builder.emit_value(Operation.SliceIndex(s_hay.slot, h_idx.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
    let hb = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(s_pat.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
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
        if let present(acc) = builder.types.byte_slice_pointer_of(res_ty) {
            let ptr_ty = nylon_types.ThinPointer(acc, Pointee.Scalar(Scalar.U8))
            builder.emit_value(Operation.NullPointer(ptr_ty), builder.types.thin_pointer(ptr_ty), at)
            let np = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            let z = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(8u8, res_ty, np.slot, z.slot, 0usize, 1u8)), res_ty, at)
        } else if let present(cp) = builder.types.optional_payload_of(res_ty) {
            builder.emit_value(Operation.ConstructOptional(cp, none), res_ty, at)
        } else if builder.types.is_static_bytes_data(res_ty) {
            let static_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Static)
            builder.emit_value(Operation.StaticView(List<u8>(), false), static_bytes, at)
        } else {
            let static_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Static)
            builder.emit_value(Operation.StaticView(List<u8>(), false), static_bytes, at)
            let sv = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, res_ty, sv.slot)), res_ty, at)
        }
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
        builder.emit_value(Operation.SliceRange(ok_hay.slot, ok_plen.slot, none, false, DataType.from_scalar(Scalar.U8)), anon_bytes, at)
        let tail_slice = try builder.pop_value(at)
        if let present(acc) = builder.types.byte_slice_pointer_of(res_ty) {
            builder.emit_value(Operation.ByteSliceToRaw(acc, tail_slice.slot), res_ty, at)
        } else if let present(cp) = builder.types.optional_payload_of(res_ty) {
            let pay_ty = builder.types.copy_value_type(cp)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, pay_ty, tail_slice.slot)), pay_ty, at)
            let pay_val = try builder.pop_value(at)
            builder.emit_value(Operation.ConstructOptional(cp, present(pay_val.slot)), res_ty, at)
        } else if res_ty.is(anon_bytes) {
            builder.values.push(tail_slice)
        } else {
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, res_ty, tail_slice.slot)), res_ty, at)
        }
    } else {
        builder.emit(Operation.Boolean(true), Scalar.Bool, at)
    }
    let e2 = builder.edge(done)
    builder.close(Terminator.Jump(take e2))
    builder.enter(done)
}

internal fn lower_bytes_eq<region r>(mut builder: Builder<region r>, left: Value, right: Value, want_eq: bool, at: Span): Unit throws LoweringError {
    let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
    let lhs = if builder.types.is_text_data(left.value_type) {
        builder.emit_value(Operation.TextBytes(left.slot), anon_bytes, at)
        try builder.pop_value(at)
    } else { left }
    let rhs = if builder.types.is_text_data(right.value_type) {
        builder.emit_value(Operation.TextBytes(right.slot), anon_bytes, at)
        try builder.pop_value(at)
    } else { right }
    builder.emit(Operation.SliceLength(lhs.slot), Scalar.Usize, at)
    let llen = try builder.pop_value(at)
    builder.emit(Operation.SliceLength(rhs.slot), Scalar.Usize, at)
    let rlen = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, llen.slot, rlen.slot), Scalar.Bool, at)
    let same_len = try builder.pop_value(at)
    let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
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
    builder.emit_value(Operation.SliceIndex(s_lhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
    let lb = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(s_rhs.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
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

fn find_c_allocator(read checked: List<CheckedModule>): FunctionId? {
    for mi in 0usize..checked.len() {
        let fns = read checked[mi].functions
        for fi in 0usize..fns.len() {
            if let present(sym) = fns[fi].c_symbol.as_view(), sym.name.as_slice() == b"nylon_rt_alloc" {
                return present(FunctionId(mi, fi))
            }
        }
    }
    for mi in 0usize..checked.len() {
        let fns = read checked[mi].functions
        for fi in 0usize..fns.len() {
            if let present(sym) = fns[fi].c_symbol.as_view(), sym.name.as_slice() == b"malloc" {
                return present(FunctionId(mi, fi))
            }
        }
    }
    none
}
