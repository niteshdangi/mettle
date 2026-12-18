import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_frontend.{ CheckedModule }
import nylon_ir.{ Arithmetic, Comparison, ExtOp, Operation, Terminator }
import nylon_types.{ DataType, Pointee, PointerAccess, Scalar, ScalarArray, SliceBacking }
import super.super.super.{ Builder, LoweringError, SortTargets, Work, value_type }
import super.super.super.patterns.{ field_data_type }
import super.{ emit_uadd, emit_ucmp, emit_udiv, emit_umul, emit_usize, emit_usub, sort_cache_free, sort_cache_swap, sort_elem_arg, sort_runtime_function, sort_stk_load, sort_stk_store, sort_swap_elements }
import nylon_syntax.{ NodeId }

pub parent fn lower_partition_sort_slice<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, body_expr: NodeId, slot_a: usize, target_pt: Pointee, by_key: bool, is_list: bool, stable: bool, cached: Scalar?, span: Span): Unit throws LoweringError {
    let input = try builder.pop_value(span)
    let (data_ptr, length, elem_pt) = if is_list {
        let Pointee.Product(list_prod) = target_pt else { throw LoweringError.Inconsistent(span) }
        let place = try builder.read_value(input, span, true)
        let ptr_dt = try field_data_type(mut builder.types, checked[list_prod.module_index].products[list_prod.index].fields[0usize].field_type, span)
        let present(pointer) = builder.types.pointer_of(ptr_dt) else { throw LoweringError.Inconsistent(span) }
        builder.emit_value(Operation.LoadField(list_prod, 0usize, place.slot), ptr_dt, span)
        let dp = try builder.pop_value(span)
        builder.emit_value(Operation.LoadField(list_prod, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), span)
        let ln = try builder.pop_value(span)
        (dp, ln, pointer.pointee)
    } else {
        let slice_val = if builder.types.stored_type(input.value_type).is_present() { try builder.load(input, span) } else { input }
        let ptr_dt = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, target_pt))
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, slice_val.slot)), ptr_dt, span)
        let dp = try builder.pop_value(span)
        builder.emit(Operation.SliceLength(slice_val.slot), Scalar.Usize, span)
        let ln = try builder.pop_value(span)
        (dp, ln, target_pt)
    }
    if input.root.is_present() { builder.drop_value(input, span) }
    let base = builder.values.len()
    let done = builder.continuation(none, span)
    builder.work.push(Work.Unit(span))
    builder.work.push(Work.Enter(done))
    if stable {
        let two_init = try emit_usize(mut builder, 2u128, span)
        let need_sort = try emit_ucmp(mut builder, Comparison.GreaterEqual, length.slot, two_init.slot, span)
        builder.values.push(data_ptr)
        builder.values.push(length)
        let init_blk = builder.continuation(none, span)
        let go_init = builder.edge(init_blk)
        builder.values.truncate(base)
        let go_skip = builder.edge(done)
        builder.close(Terminator.Branch(need_sort.slot, take go_init, take go_skip))
        builder.enter(init_blk)
        let stk_arr = ScalarArray(Scalar.Usize, 192usize)
        let stk_ty = builder.types.array_data(stk_arr)
        let stk_place_ty = builder.types.place(Pointee.Array(stk_arr), PointerAccess.Mut)
        let stk_ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.Usize)))
        let z0 = try emit_usize(mut builder, 0u128, span)
        builder.emit_value(Operation.Ext(ExtOp.make(0u8, stk_ptr_ty, z0.slot)), stk_ptr_ty, span)
        let null_stk = try builder.pop_value(span)
        builder.values.push(null_stk)
        for _ in 0usize..14usize {
            let zv = try emit_usize(mut builder, 0u128, span)
            builder.values.push(zv)
        }
        if let present(key_scalar) = cached {
            let present(function) = sort_runtime_function(checked, b"nylon_rt_alloc") else { throw LoweringError.Inconsistent(span) }
            let layout = key_scalar.hosted_layout()
            let size = try emit_usize(mut builder, layout.size as u128, span)
            let alignment = try emit_usize(mut builder, layout.alignment as u128, span)
            let length = builder.values[base + 1usize]
            let bytes = try emit_umul(mut builder, length.slot, size.slot, span)
            let raw_type = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
            builder.emit_value(Operation.Call(function, alloc.vec.from_array([bytes.slot, alignment.slot])), raw_type, span)
            let raw = try builder.pop_value(span)
            builder.emit(Operation.Ext(ExtOp.make(2u8, DataType.from_scalar(Scalar.Bool), raw.slot)), Scalar.Bool, span)
            let failed = try builder.pop_value(span)
            let bad = builder.continuation(none, span)
            let go_bad = builder.edge(bad)
            builder.values.push(raw)
            let good = builder.continuation(none, span)
            let go_good = builder.edge(good)
            builder.close(Terminator.Branch(failed.slot, take go_bad, take go_good))
            builder.enter(bad)
            let text = builder.types.text_data(SliceBacking.Static)
            builder.emit_value(Operation.StaticView(b"allocation failed".to_vec(), true), text, span)
            let message = try builder.pop_value(span)
            builder.close(Terminator.Panic(message.slot))
            builder.enter(good)
            let raw = try builder.pop_value(span)
            let key_type = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(key_scalar)))
            builder.emit_value(Operation.PointerCast(key_scalar, raw.slot), key_type, span)
            let pointer = try builder.pop_value(span)
            builder.values.push(pointer)
        }
        let run_hdr = builder.continuation(none, span)
        let ins_outer_hdr = builder.continuation(none, span)
        let ins_inner_hdr = builder.continuation(none, span)
        let ins_swap = builder.continuation(none, span)
        let ins_next_i = builder.continuation(none, span)
        let merge_pass_hdr = builder.continuation(none, span)
        let merge_run_hdr = builder.continuation(none, span)
        let next_width_blk = builder.continuation(none, span)
        let sym_pop_hdr = builder.continuation(none, span)
        let quick_need_merge = builder.continuation(none, span)
        let bsearch_hdr = builder.continuation(none, span)
        let bs_is_less = builder.continuation(none, span)
        let bs_not_less = builder.continuation(none, span)
        let sym_rotate_start = builder.continuation(none, span)
        let rev_dispatch = builder.continuation(none, span)
        let rev_loop = builder.continuation(none, span)
        let sym_push_sub = builder.continuation(none, span)
        let cmp_hdr = builder.continuation(none, span)
        let start_runs = builder.edge(run_hdr)
        var cache_work: (usize, usize)? = none
        if cached.is_present() {
            let cache_hdr = builder.continuation(none, span)
            let go_cache = builder.edge(cache_hdr)
            builder.close(Terminator.Jump(take go_cache))
            builder.enter(cache_hdr)
            let index = builder.values[base + 3usize]
            let length = builder.values[base + 1usize]
            let more = try emit_ucmp(mut builder, Comparison.Less, index.slot, length.slot, span)
            let cache_body = builder.continuation(none, span)
            let cache_done = builder.continuation(none, span)
            let go_body = builder.edge(cache_body)
            let go_done = builder.edge(cache_done)
            builder.close(Terminator.Branch(more.slot, take go_body, take go_done))
            builder.enter(cache_done)
            builder.values[base + 3usize] = try emit_usize(mut builder, 0u128, span)
            let go_run = builder.edge(run_hdr)
            builder.close(Terminator.Jump(take go_run))
            cache_work = present((cache_body, cache_hdr))
        } else {
            builder.close(Terminator.Jump(take start_runs))
        }

        // Phase 1: insertion sort runs of size 16.
        builder.enter(run_hdr)
        let r_n = builder.values[base + 1usize]
        let r_start = builder.values[base + 3usize]
        let r_has = try emit_ucmp(mut builder, Comparison.Less, r_start.slot, r_n.slot, span)
        let r_setup = builder.continuation(none, span)
        let r_to_merge = builder.continuation(none, span)
        let go_r_setup = builder.edge(r_setup)
        let go_r_merge = builder.edge(r_to_merge)
        builder.close(Terminator.Branch(r_has.slot, take go_r_setup, take go_r_merge))
        builder.enter(r_to_merge)
        let rtm_n = builder.values[base + 1usize]
        let c16_m = try emit_usize(mut builder, 16u128, span)
        let need_merge = try emit_ucmp(mut builder, Comparison.Less, c16_m.slot, rtm_n.slot, span)
        let merge_alloc_blk = builder.continuation(none, span)
        let go_alloc = builder.edge(merge_alloc_blk)
        let small_done = builder.continuation(none, span)
        let go_small_done = builder.edge(small_done)
        builder.close(Terminator.Branch(need_merge.slot, take go_alloc, take go_small_done))
        builder.enter(small_done)
        if let present(key_scalar) = cached {
            let cache_value = builder.values[base + 1usize]
            try sort_cache_free(mut builder, checked, base, key_scalar, cache_value, span)
        }
        builder.values.truncate(base)
        let go_small_exit = builder.edge(done)
        builder.close(Terminator.Jump(take go_small_exit))
        // Delay scratch-stack initialization until merging is actually required (len > 16).
        builder.enter(merge_alloc_blk)
        let z_alloc = try emit_usize(mut builder, 0u128, span)
        builder.emit_value(Operation.RepeatArray(stk_arr, z_alloc.slot), stk_ty, span)
        let stk_val = try builder.pop_value(span)
        builder.emit_value(Operation.LocalStorage(stk_ty, stk_val.slot), stk_place_ty, span)
        let stk_place = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, stk_ptr_ty, stk_place.slot)), stk_ptr_ty, span)
        let stk_ptr = try builder.pop_value(span)
        builder.values[base + 2usize] = stk_ptr
        builder.values[base + 3usize] = try emit_usize(mut builder, 16u128, span)
        let go_mp = builder.edge(merge_pass_hdr)
        builder.close(Terminator.Jump(take go_mp))
        builder.enter(r_setup)
        let rs_n = builder.values[base + 1usize]
        let rs_start = builder.values[base + 3usize]
        let rs_rem = try emit_usub(mut builder, rs_n.slot, rs_start.slot, span)
        let c16 = try emit_usize(mut builder, 16u128, span)
        let rs_clamp = try emit_ucmp(mut builder, Comparison.Less, rs_rem.slot, c16.slot, span)
        let rs_use_n = builder.continuation(none, span)
        let rs_use_add = builder.continuation(none, span)
        let go_use_n = builder.edge(rs_use_n)
        let go_use_add = builder.edge(rs_use_add)
        builder.close(Terminator.Branch(rs_clamp.slot, take go_use_n, take go_use_add))
        builder.enter(rs_use_n)
        let one_rn = try emit_usize(mut builder, 1u128, span)
        let rn_rs = builder.values[base + 3usize]
        builder.values[base + 4usize] = builder.values[base + 1usize]
        builder.values[base + 6usize] = try emit_uadd(mut builder, rn_rs.slot, one_rn.slot, span)
        let go_io1 = builder.edge(ins_outer_hdr)
        builder.close(Terminator.Jump(take go_io1))
        builder.enter(rs_use_add)
        let c16_a = try emit_usize(mut builder, 16u128, span)
        let one_ra = try emit_usize(mut builder, 1u128, span)
        let ra_rs = builder.values[base + 3usize]
        builder.values[base + 4usize] = try emit_uadd(mut builder, ra_rs.slot, c16_a.slot, span)
        builder.values[base + 6usize] = try emit_uadd(mut builder, ra_rs.slot, one_ra.slot, span)
        let go_io2 = builder.edge(ins_outer_hdr)
        builder.close(Terminator.Jump(take go_io2))

        builder.enter(ins_outer_hdr)
        let io_end = builder.values[base + 4usize]
        let io_i = builder.values[base + 6usize]
        let io_more = try emit_ucmp(mut builder, Comparison.Less, io_i.slot, io_end.slot, span)
        let io_body = builder.continuation(none, span)
        let io_next_run = builder.continuation(none, span)
        let go_io_body = builder.edge(io_body)
        let go_io_next = builder.edge(io_next_run)
        builder.close(Terminator.Branch(io_more.slot, take go_io_body, take go_io_next))
        builder.enter(io_next_run)
        builder.values[base + 3usize] = builder.values[base + 4usize]
        let back_run = builder.edge(run_hdr)
        builder.close(Terminator.Jump(take back_run))
        builder.enter(io_body)
        builder.values[base + 7usize] = builder.values[base + 6usize]
        let go_ii = builder.edge(ins_inner_hdr)
        builder.close(Terminator.Jump(take go_ii))

        builder.enter(ins_inner_hdr)
        let ii_rs = builder.values[base + 3usize]
        let ii_j = builder.values[base + 7usize]
        let ii_can = try emit_ucmp(mut builder, Comparison.Greater, ii_j.slot, ii_rs.slot, span)
        let ii_cmp = builder.continuation(none, span)
        let go_ii_cmp = builder.edge(ii_cmp)
        let go_ii_done = builder.edge(ins_next_i)
        builder.close(Terminator.Branch(ii_can.slot, take go_ii_cmp, take go_ii_done))
        builder.enter(ii_cmp)
        let ii_j2 = builder.values[base + 7usize]
        let one_ii = try emit_usize(mut builder, 1u128, span)
        let ii_jm1 = try emit_usub(mut builder, ii_j2.slot, one_ii.slot, span)
        builder.values[base + 14usize] = ii_j2
        builder.values[base + 15usize] = ii_jm1
        builder.values[base + 16usize] = try emit_usize(mut builder, 0u128, span)
        let go_cmp0 = builder.edge(cmp_hdr)
        builder.close(Terminator.Jump(take go_cmp0))

        builder.enter(ins_swap)
        let is_dp = builder.values[base]
        let is_j = builder.values[base + 14usize]
        let is_jm1 = builder.values[base + 15usize]
        try sort_swap_elements(mut builder, is_dp, is_jm1.slot, is_j.slot, elem_pt, span)
        if let present(key_scalar) = cached {
            try sort_cache_swap(mut builder, base, key_scalar, is_jm1.slot, is_j.slot, span)
        }
        builder.values[base + 7usize] = is_jm1
        let back_ii = builder.edge(ins_inner_hdr)
        builder.close(Terminator.Jump(take back_ii))

        builder.enter(ins_next_i)
        let one_ni = try emit_usize(mut builder, 1u128, span)
        let ni_i = builder.values[base + 6usize]
        builder.values[base + 6usize] = try emit_uadd(mut builder, ni_i.slot, one_ni.slot, span)
        let back_io = builder.edge(ins_outer_hdr)
        builder.close(Terminator.Jump(take back_io))

        // Phase 2: bottom-up merge passes (width = 16, 32, 64, ...).
        builder.enter(merge_pass_hdr)
        let mp_n = builder.values[base + 1usize]
        let mp_w = builder.values[base + 3usize]
        let mp_more = try emit_ucmp(mut builder, Comparison.Less, mp_w.slot, mp_n.slot, span)
        let mp_body = builder.continuation(none, span)
        let go_mp_body = builder.edge(mp_body)
        let mp_done = builder.continuation(none, span)
        let go_mp_done = builder.edge(mp_done)
        builder.close(Terminator.Branch(mp_more.slot, take go_mp_body, take go_mp_done))
        builder.enter(mp_done)
        if let present(key_scalar) = cached {
            let cache_value = builder.values[base + 1usize]
            try sort_cache_free(mut builder, checked, base, key_scalar, cache_value, span)
        }
        builder.values.truncate(base)
        let go_mp_exit = builder.edge(done)
        builder.close(Terminator.Jump(take go_mp_exit))
        builder.enter(mp_body)
        builder.values[base + 4usize] = try emit_usize(mut builder, 0u128, span)
        let go_mr = builder.edge(merge_run_hdr)
        builder.close(Terminator.Jump(take go_mr))

        builder.enter(merge_run_hdr)
        let mr_n = builder.values[base + 1usize]
        let mr_ms = builder.values[base + 4usize]
        let mr_lt = try emit_ucmp(mut builder, Comparison.Less, mr_ms.slot, mr_n.slot, span)
        let mr_chk = builder.continuation(none, span)
        let go_mr_chk = builder.edge(mr_chk)
        let go_mr_nw1 = builder.edge(next_width_blk)
        builder.close(Terminator.Branch(mr_lt.slot, take go_mr_chk, take go_mr_nw1))
        builder.enter(mr_chk)
        let mrc_n = builder.values[base + 1usize]
        let mrc_w = builder.values[base + 3usize]
        let mrc_ms = builder.values[base + 4usize]
        let mrc_rem = try emit_usub(mut builder, mrc_n.slot, mrc_ms.slot, span)
        let mrc_pair = try emit_ucmp(mut builder, Comparison.Greater, mrc_rem.slot, mrc_w.slot, span)
        let mr_push = builder.continuation(none, span)
        let go_mr_push = builder.edge(mr_push)
        let go_mr_nw2 = builder.edge(next_width_blk)
        builder.close(Terminator.Branch(mrc_pair.slot, take go_mr_push, take go_mr_nw2))
        builder.enter(mr_push)
        let mrp_n = builder.values[base + 1usize]
        let mrp_w = builder.values[base + 3usize]
        let mrp_ms = builder.values[base + 4usize]
        let mrp_mid = try emit_uadd(mut builder, mrp_ms.slot, mrp_w.slot, span)
        let mrp_rem = try emit_usub(mut builder, mrp_n.slot, mrp_mid.slot, span)
        let mrp_clamp = try emit_ucmp(mut builder, Comparison.Less, mrp_rem.slot, mrp_w.slot, span)
        let mrp_use_n = builder.continuation(none, span)
        let mrp_use_add = builder.continuation(none, span)
        let go_mrp_n = builder.edge(mrp_use_n)
        let go_mrp_a = builder.edge(mrp_use_add)
        builder.close(Terminator.Branch(mrp_clamp.slot, take go_mrp_n, take go_mrp_a))
        builder.enter(mrp_use_n)
        let pn_n = builder.values[base + 1usize]
        let pn_stk = builder.values[base + 2usize]
        let pn_w = builder.values[base + 3usize]
        let pn_ms = builder.values[base + 4usize]
        let pn_mid = try emit_uadd(mut builder, pn_ms.slot, pn_w.slot, span)
        let i0_n = try emit_usize(mut builder, 0u128, span)
        let i1_n = try emit_usize(mut builder, 1u128, span)
        let i2_n = try emit_usize(mut builder, 2u128, span)
        try sort_stk_store(mut builder, pn_stk, i0_n.slot, pn_ms, span)
        try sort_stk_store(mut builder, pn_stk, i1_n.slot, pn_mid, span)
        try sort_stk_store(mut builder, pn_stk, i2_n.slot, pn_n, span)
        builder.values[base + 4usize] = pn_n
        builder.values[base + 5usize] = i1_n
        let go_sp1 = builder.edge(sym_pop_hdr)
        builder.close(Terminator.Jump(take go_sp1))
        builder.enter(mrp_use_add)
        let pa_stk = builder.values[base + 2usize]
        let pa_w = builder.values[base + 3usize]
        let pa_ms = builder.values[base + 4usize]
        let pa_mid = try emit_uadd(mut builder, pa_ms.slot, pa_w.slot, span)
        let pa_end = try emit_uadd(mut builder, pa_mid.slot, pa_w.slot, span)
        let i0_a = try emit_usize(mut builder, 0u128, span)
        let i1_a = try emit_usize(mut builder, 1u128, span)
        let i2_a = try emit_usize(mut builder, 2u128, span)
        try sort_stk_store(mut builder, pa_stk, i0_a.slot, pa_ms, span)
        try sort_stk_store(mut builder, pa_stk, i1_a.slot, pa_mid, span)
        try sort_stk_store(mut builder, pa_stk, i2_a.slot, pa_end, span)
        builder.values[base + 4usize] = pa_end
        builder.values[base + 5usize] = i1_a
        let go_sp2 = builder.edge(sym_pop_hdr)
        builder.close(Terminator.Jump(take go_sp2))

        builder.enter(next_width_blk)
        let nw_n = builder.values[base + 1usize]
        let nw_w = builder.values[base + 3usize]
        let nw_lim = try emit_usub(mut builder, nw_n.slot, nw_w.slot, span)
        let nw_ok = try emit_ucmp(mut builder, Comparison.Less, nw_w.slot, nw_lim.slot, span)
        let nw_dbl = builder.continuation(none, span)
        let go_nw_dbl = builder.edge(nw_dbl)
        let nw_done = builder.continuation(none, span)
        let go_nw_done = builder.edge(nw_done)
        builder.close(Terminator.Branch(nw_ok.slot, take go_nw_dbl, take go_nw_done))
        builder.enter(nw_done)
        if let present(key_scalar) = cached {
            let cache_value = builder.values[base + 1usize]
            try sort_cache_free(mut builder, checked, base, key_scalar, cache_value, span)
        }
        builder.values.truncate(base)
        let go_nw_exit = builder.edge(done)
        builder.close(Terminator.Jump(take go_nw_exit))
        builder.enter(nw_dbl)
        let nwd_w = builder.values[base + 3usize]
        builder.values[base + 3usize] = try emit_uadd(mut builder, nwd_w.slot, nwd_w.slot, span)
        let back_mp = builder.edge(merge_pass_hdr)
        builder.close(Terminator.Jump(take back_mp))

        // Iterative SymMerge pop loop.
        builder.enter(sym_pop_hdr)
        let sp_cur = builder.values[base + 5usize]
        let zero_sp = try emit_usize(mut builder, 0u128, span)
        let sp_has = try emit_ucmp(mut builder, Comparison.Greater, sp_cur.slot, zero_sp.slot, span)
        let sp_body = builder.continuation(none, span)
        let go_sp_body = builder.edge(sp_body)
        let go_sp_mr = builder.edge(merge_run_hdr)
        builder.close(Terminator.Branch(sp_has.slot, take go_sp_body, take go_sp_mr))
        builder.enter(sp_body)
        let sb_stk = builder.values[base + 2usize]
        let sb_sp = builder.values[base + 5usize]
        let one_sb = try emit_usize(mut builder, 1u128, span)
        let three_sb = try emit_usize(mut builder, 3u128, span)
        let new_sp = try emit_usub(mut builder, sb_sp.slot, one_sb.slot, span)
        let off0 = try emit_umul(mut builder, new_sp.slot, three_sb.slot, span)
        let off1 = try emit_uadd(mut builder, off0.slot, one_sb.slot, span)
        let off2 = try emit_uadd(mut builder, off1.slot, one_sb.slot, span)
        let pop_first = try sort_stk_load(mut builder, sb_stk, off0.slot, span)
        let pop_mid = try sort_stk_load(mut builder, sb_stk, off1.slot, span)
        let pop_last = try sort_stk_load(mut builder, sb_stk, off2.slot, span)
        builder.values[base + 5usize] = new_sp
        builder.values[base + 6usize] = pop_first
        builder.values[base + 7usize] = pop_mid
        builder.values[base + 8usize] = pop_last
        let ok_l = try emit_ucmp(mut builder, Comparison.Less, pop_first.slot, pop_mid.slot, span)
        let sp_chk2 = builder.continuation(none, span)
        let go_chk2 = builder.edge(sp_chk2)
        let go_skip1 = builder.edge(sym_pop_hdr)
        builder.close(Terminator.Branch(ok_l.slot, take go_chk2, take go_skip1))
        builder.enter(sp_chk2)
        let sc2_mid = builder.values[base + 7usize]
        let sc2_last = builder.values[base + 8usize]
        let ok_r = try emit_ucmp(mut builder, Comparison.Less, sc2_mid.slot, sc2_last.slot, span)
        let sp_quick = builder.continuation(none, span)
        let go_quick = builder.edge(sp_quick)
        let go_skip2 = builder.edge(sym_pop_hdr)
        builder.close(Terminator.Branch(ok_r.slot, take go_quick, take go_skip2))
        builder.enter(sp_quick)
        let q_mid = builder.values[base + 7usize]
        let one_q = try emit_usize(mut builder, 1u128, span)
        let q_mm1 = try emit_usub(mut builder, q_mid.slot, one_q.slot, span)
        builder.values[base + 14usize] = q_mid
        builder.values[base + 15usize] = q_mm1
        builder.values[base + 16usize] = try emit_usize(mut builder, 1u128, span)
        let go_cmp1 = builder.edge(cmp_hdr)
        builder.close(Terminator.Jump(take go_cmp1))

        // Quick check found a[middle] < a[middle - 1].
        builder.enter(quick_need_merge)
        let qn_first = builder.values[base + 6usize]
        let qn_last = builder.values[base + 8usize]
        let qn_len = try emit_usub(mut builder, qn_last.slot, qn_first.slot, span)
        let two_qn = try emit_usize(mut builder, 2u128, span)
        let is_two = try emit_ucmp(mut builder, Comparison.Equal, qn_len.slot, two_qn.slot, span)
        let qn_swap2 = builder.continuation(none, span)
        let qn_split = builder.continuation(none, span)
        let go_swap2 = builder.edge(qn_swap2)
        let go_split = builder.edge(qn_split)
        builder.close(Terminator.Branch(is_two.slot, take go_swap2, take go_split))
        builder.enter(qn_swap2)
        let qn_dp = builder.values[base]
        let qn_f2 = builder.values[base + 6usize]
        let qn_m2 = builder.values[base + 7usize]
        try sort_swap_elements(mut builder, qn_dp, qn_f2.slot, qn_m2.slot, elem_pt, span)
        if let present(key_scalar) = cached {
            try sort_cache_swap(mut builder, base, key_scalar, qn_f2.slot, qn_m2.slot, span)
        }
        let back_sp2 = builder.edge(sym_pop_hdr)
        builder.close(Terminator.Jump(take back_sp2))
        builder.enter(qn_split)
        let qs_first = builder.values[base + 6usize]
        let qs_middle = builder.values[base + 7usize]
        let qs_last = builder.values[base + 8usize]
        let qs_len = try emit_usub(mut builder, qs_last.slot, qs_first.slot, span)
        let two_qs = try emit_usize(mut builder, 2u128, span)
        let qs_half = try emit_udiv(mut builder, qs_len.slot, two_qs.slot, span)
        let qs_mid = try emit_uadd(mut builder, qs_first.slot, qs_half.slot, span)
        builder.values[base + 9usize] = qs_mid
        let mid_gt = try emit_ucmp(mut builder, Comparison.Greater, qs_middle.slot, qs_mid.slot, span)
        let qs_gt = builder.continuation(none, span)
        let qs_le = builder.continuation(none, span)
        let go_qs_gt = builder.edge(qs_gt)
        let go_qs_le = builder.edge(qs_le)
        builder.close(Terminator.Branch(mid_gt.slot, take go_qs_gt, take go_qs_le))
        builder.enter(qs_gt)
        let gt_mid = builder.values[base + 7usize]
        let gt_last = builder.values[base + 8usize]
        let gt_smid = builder.values[base + 9usize]
        let gt_tail = try emit_usub(mut builder, gt_last.slot, gt_smid.slot, span)
        builder.values[base + 10usize] = try emit_usub(mut builder, gt_mid.slot, gt_tail.slot, span)
        builder.values[base + 11usize] = gt_smid
        let go_bs1 = builder.edge(bsearch_hdr)
        builder.close(Terminator.Jump(take go_bs1))
        builder.enter(qs_le)
        builder.values[base + 10usize] = builder.values[base + 6usize]
        builder.values[base + 11usize] = builder.values[base + 7usize]
        let go_bs2 = builder.edge(bsearch_hdr)
        builder.close(Terminator.Jump(take go_bs2))

        // SymMerge binary search for split point.
        builder.enter(bsearch_hdr)
        let bs_lo_v = builder.values[base + 10usize]
        let bs_hi_v = builder.values[base + 11usize]
        let bs_more = try emit_ucmp(mut builder, Comparison.Less, bs_lo_v.slot, bs_hi_v.slot, span)
        let bs_step = builder.continuation(none, span)
        let go_bs_step = builder.edge(bs_step)
        let go_rot = builder.edge(sym_rotate_start)
        builder.close(Terminator.Branch(bs_more.slot, take go_bs_step, take go_rot))
        builder.enter(bs_step)
        let b_mid_v = builder.values[base + 7usize]
        let b_smid_v = builder.values[base + 9usize]
        let b_lo = builder.values[base + 10usize]
        let b_hi = builder.values[base + 11usize]
        let b_diff = try emit_usub(mut builder, b_hi.slot, b_lo.slot, span)
        let two_bs = try emit_usize(mut builder, 2u128, span)
        let one_bs = try emit_usize(mut builder, 1u128, span)
        let b_half = try emit_udiv(mut builder, b_diff.slot, two_bs.slot, span)
        let b_p = try emit_uadd(mut builder, b_lo.slot, b_half.slot, span)
        let b_mp = try emit_usub(mut builder, b_mid_v.slot, b_p.slot, span)
        let b_sm1 = try emit_usub(mut builder, b_smid_v.slot, one_bs.slot, span)
        let b_q = try emit_uadd(mut builder, b_mp.slot, b_sm1.slot, span)
        builder.values[base + 12usize] = b_p
        builder.values[base + 14usize] = b_q
        builder.values[base + 15usize] = b_p
        builder.values[base + 16usize] = try emit_usize(mut builder, 2u128, span)
        let go_cmp2 = builder.edge(cmp_hdr)
        builder.close(Terminator.Jump(take go_cmp2))

        builder.enter(bs_is_less)
        builder.values[base + 11usize] = builder.values[base + 12usize]
        let back_bs1 = builder.edge(bsearch_hdr)
        builder.close(Terminator.Jump(take back_bs1))

        builder.enter(bs_not_less)
        let one_bn = try emit_usize(mut builder, 1u128, span)
        let bn_p = builder.values[base + 12usize]
        builder.values[base + 10usize] = try emit_uadd(mut builder, bn_p.slot, one_bn.slot, span)
        let back_bs2 = builder.edge(bsearch_hdr)
        builder.close(Terminator.Jump(take back_bs2))

        // Three-reversal block rotation of [start .. s_middle .. end).
        builder.enter(sym_rotate_start)
        let rt_middle = builder.values[base + 7usize]
        let rt_mid = builder.values[base + 9usize]
        let rt_start = builder.values[base + 10usize]
        let rt_diff = try emit_usub(mut builder, rt_middle.slot, rt_start.slot, span)
        let rt_end = try emit_uadd(mut builder, rt_diff.slot, rt_mid.slot, span)
        builder.values[base + 11usize] = rt_end
        let rt_l = try emit_ucmp(mut builder, Comparison.Less, rt_start.slot, rt_middle.slot, span)
        let rt_chk2 = builder.continuation(none, span)
        let go_rt2 = builder.edge(rt_chk2)
        let go_push1 = builder.edge(sym_push_sub)
        builder.close(Terminator.Branch(rt_l.slot, take go_rt2, take go_push1))
        builder.enter(rt_chk2)
        let rt2_mid = builder.values[base + 7usize]
        let rt2_end = builder.values[base + 11usize]
        let rt_r = try emit_ucmp(mut builder, Comparison.Less, rt2_mid.slot, rt2_end.slot, span)
        let rt_go = builder.continuation(none, span)
        let go_rt_go = builder.edge(rt_go)
        let go_push2 = builder.edge(sym_push_sub)
        builder.close(Terminator.Branch(rt_r.slot, take go_rt_go, take go_push2))
        builder.enter(rt_go)
        builder.values[base + 14usize] = try emit_usize(mut builder, 0u128, span)
        let go_rd = builder.edge(rev_dispatch)
        builder.close(Terminator.Jump(take go_rd))

        builder.enter(rev_dispatch)
        let rd_ph = builder.values[base + 14usize]
        let z_rd = try emit_usize(mut builder, 0u128, span)
        let is_p0 = try emit_ucmp(mut builder, Comparison.Equal, rd_ph.slot, z_rd.slot, span)
        let rd_p0 = builder.continuation(none, span)
        let rd_chk1 = builder.continuation(none, span)
        let go_p0 = builder.edge(rd_p0)
        let go_c1 = builder.edge(rd_chk1)
        builder.close(Terminator.Branch(is_p0.slot, take go_p0, take go_c1))
        builder.enter(rd_p0)
        let one_p0 = try emit_usize(mut builder, 1u128, span)
        let p0_mid = builder.values[base + 7usize]
        builder.values[base + 12usize] = builder.values[base + 10usize]
        builder.values[base + 13usize] = try emit_usub(mut builder, p0_mid.slot, one_p0.slot, span)
        builder.values[base + 14usize] = one_p0
        let go_rl0 = builder.edge(rev_loop)
        builder.close(Terminator.Jump(take go_rl0))
        builder.enter(rd_chk1)
        let one_c1 = try emit_usize(mut builder, 1u128, span)
        let c1_ph = builder.values[base + 14usize]
        let is_p1 = try emit_ucmp(mut builder, Comparison.Equal, c1_ph.slot, one_c1.slot, span)
        let rd_p1 = builder.continuation(none, span)
        let rd_chk2 = builder.continuation(none, span)
        let go_p1 = builder.edge(rd_p1)
        let go_c2 = builder.edge(rd_chk2)
        builder.close(Terminator.Branch(is_p1.slot, take go_p1, take go_c2))
        builder.enter(rd_p1)
        let one_p1 = try emit_usize(mut builder, 1u128, span)
        let p1_end = builder.values[base + 11usize]
        builder.values[base + 12usize] = builder.values[base + 7usize]
        builder.values[base + 13usize] = try emit_usub(mut builder, p1_end.slot, one_p1.slot, span)
        builder.values[base + 14usize] = try emit_usize(mut builder, 2u128, span)
        let go_rl1 = builder.edge(rev_loop)
        builder.close(Terminator.Jump(take go_rl1))
        builder.enter(rd_chk2)
        let two_c2 = try emit_usize(mut builder, 2u128, span)
        let c2_ph = builder.values[base + 14usize]
        let is_p2 = try emit_ucmp(mut builder, Comparison.Equal, c2_ph.slot, two_c2.slot, span)
        let rd_p2 = builder.continuation(none, span)
        let go_p2 = builder.edge(rd_p2)
        let go_push3 = builder.edge(sym_push_sub)
        builder.close(Terminator.Branch(is_p2.slot, take go_p2, take go_push3))
        builder.enter(rd_p2)
        let one_p2 = try emit_usize(mut builder, 1u128, span)
        let p2_end = builder.values[base + 11usize]
        builder.values[base + 12usize] = builder.values[base + 10usize]
        builder.values[base + 13usize] = try emit_usub(mut builder, p2_end.slot, one_p2.slot, span)
        builder.values[base + 14usize] = try emit_usize(mut builder, 3u128, span)
        let go_rl2 = builder.edge(rev_loop)
        builder.close(Terminator.Jump(take go_rl2))

        builder.enter(rev_loop)
        let rl_a = builder.values[base + 12usize]
        let rl_b = builder.values[base + 13usize]
        let rl_go = try emit_ucmp(mut builder, Comparison.Less, rl_a.slot, rl_b.slot, span)
        let rl_body = builder.continuation(none, span)
        let go_rl_body = builder.edge(rl_body)
        let go_rd_back = builder.edge(rev_dispatch)
        builder.close(Terminator.Branch(rl_go.slot, take go_rl_body, take go_rd_back))
        builder.enter(rl_body)
        let rlb_dp = builder.values[base]
        let rlb_a = builder.values[base + 12usize]
        let rlb_b = builder.values[base + 13usize]
        try sort_swap_elements(mut builder, rlb_dp, rlb_a.slot, rlb_b.slot, elem_pt, span)
        if let present(key_scalar) = cached {
            try sort_cache_swap(mut builder, base, key_scalar, rlb_a.slot, rlb_b.slot, span)
        }
        let one_rl = try emit_usize(mut builder, 1u128, span)
        builder.values[base + 12usize] = try emit_uadd(mut builder, rlb_a.slot, one_rl.slot, span)
        builder.values[base + 13usize] = try emit_usub(mut builder, rlb_b.slot, one_rl.slot, span)
        let back_rl = builder.edge(rev_loop)
        builder.close(Terminator.Jump(take back_rl))

        // Push non-empty right (mid, end, last) then left (first, start, mid) subproblems.
        builder.enter(sym_push_sub)
        let ps_mid = builder.values[base + 9usize]
        let ps_end = builder.values[base + 11usize]
        let r_ok1 = try emit_ucmp(mut builder, Comparison.Less, ps_mid.slot, ps_end.slot, span)
        let push_r_chk2 = builder.continuation(none, span)
        let push_left_blk = builder.continuation(none, span)
        let go_pr2 = builder.edge(push_r_chk2)
        let go_pl1 = builder.edge(push_left_blk)
        builder.close(Terminator.Branch(r_ok1.slot, take go_pr2, take go_pl1))
        builder.enter(push_r_chk2)
        let pr2_end = builder.values[base + 11usize]
        let pr2_last = builder.values[base + 8usize]
        let r_ok2 = try emit_ucmp(mut builder, Comparison.Less, pr2_end.slot, pr2_last.slot, span)
        let push_r_do = builder.continuation(none, span)
        let go_prd = builder.edge(push_r_do)
        let go_pl2 = builder.edge(push_left_blk)
        builder.close(Terminator.Branch(r_ok2.slot, take go_prd, take go_pl2))
        builder.enter(push_r_do)
        let pr_stk = builder.values[base + 2usize]
        let pr_sp = builder.values[base + 5usize]
        let pr_mid = builder.values[base + 9usize]
        let pr_end = builder.values[base + 11usize]
        let pr_last = builder.values[base + 8usize]
        let one_pr = try emit_usize(mut builder, 1u128, span)
        let three_pr = try emit_usize(mut builder, 3u128, span)
        let pro0 = try emit_umul(mut builder, pr_sp.slot, three_pr.slot, span)
        let pro1 = try emit_uadd(mut builder, pro0.slot, one_pr.slot, span)
        let pro2 = try emit_uadd(mut builder, pro1.slot, one_pr.slot, span)
        try sort_stk_store(mut builder, pr_stk, pro0.slot, pr_mid, span)
        try sort_stk_store(mut builder, pr_stk, pro1.slot, pr_end, span)
        try sort_stk_store(mut builder, pr_stk, pro2.slot, pr_last, span)
        builder.values[base + 5usize] = try emit_uadd(mut builder, pr_sp.slot, one_pr.slot, span)
        let go_pl3 = builder.edge(push_left_blk)
        builder.close(Terminator.Jump(take go_pl3))

        builder.enter(push_left_blk)
        let pl1_first = builder.values[base + 6usize]
        let pl1_start = builder.values[base + 10usize]
        let l_ok1 = try emit_ucmp(mut builder, Comparison.Less, pl1_first.slot, pl1_start.slot, span)
        let push_l_chk2 = builder.continuation(none, span)
        let go_pl_c2 = builder.edge(push_l_chk2)
        let go_pop1 = builder.edge(sym_pop_hdr)
        builder.close(Terminator.Branch(l_ok1.slot, take go_pl_c2, take go_pop1))
        builder.enter(push_l_chk2)
        let pl2_start = builder.values[base + 10usize]
        let pl2_mid = builder.values[base + 9usize]
        let l_ok2 = try emit_ucmp(mut builder, Comparison.Less, pl2_start.slot, pl2_mid.slot, span)
        let push_l_do = builder.continuation(none, span)
        let go_pld = builder.edge(push_l_do)
        let go_pop2 = builder.edge(sym_pop_hdr)
        builder.close(Terminator.Branch(l_ok2.slot, take go_pld, take go_pop2))
        builder.enter(push_l_do)
        let pl_stk = builder.values[base + 2usize]
        let pl_sp = builder.values[base + 5usize]
        let pl_first = builder.values[base + 6usize]
        let pl_start = builder.values[base + 10usize]
        let pl_mid = builder.values[base + 9usize]
        let one_pl = try emit_usize(mut builder, 1u128, span)
        let three_pl = try emit_usize(mut builder, 3u128, span)
        let plo0 = try emit_umul(mut builder, pl_sp.slot, three_pl.slot, span)
        let plo1 = try emit_uadd(mut builder, plo0.slot, one_pl.slot, span)
        let plo2 = try emit_uadd(mut builder, plo1.slot, one_pl.slot, span)
        try sort_stk_store(mut builder, pl_stk, plo0.slot, pl_first, span)
        try sort_stk_store(mut builder, pl_stk, plo1.slot, pl_start, span)
        try sort_stk_store(mut builder, pl_stk, plo2.slot, pl_mid, span)
        builder.values[base + 5usize] = try emit_uadd(mut builder, pl_sp.slot, one_pl.slot, span)
        let go_pop3 = builder.edge(sym_pop_hdr)
        builder.close(Terminator.Jump(take go_pop3))

        // Single shared comparator block (lowers body_expr once).
        builder.enter(cmp_hdr)
        let c_dp = builder.values[base]
        let c_lhs = builder.values[base + 14usize]
        let c_rhs = builder.values[base + 15usize]
        let targets = SortTargets(ins_swap, ins_next_i, quick_need_merge, sym_pop_hdr, bs_is_less, bs_not_less)
        if let present(key_scalar) = cached {
            builder.work.push(Work.SortStableCached(base, key_scalar, builder.locals.len(), targets, span))
            builder.work.push(Work.Enter(cmp_hdr))
        } else if by_key {
            let arg_l = try sort_elem_arg(mut builder, checked, c_dp, c_lhs.slot, elem_pt, span)
            let locals = builder.locals.len()
            try builder.bind_raw(slot_a, arg_l, span, false)
            builder.work.push(Work.SortStableKeyFirst(body_expr, slot_a, elem_pt, base, locals, targets, span))
            builder.work.push(Work.Evaluate(body_expr))
        } else {
            let arg_l = try sort_elem_arg(mut builder, checked, c_dp, c_lhs.slot, elem_pt, span)
            let arg_r = try sort_elem_arg(mut builder, checked, c_dp, c_rhs.slot, elem_pt, span)
            let locals = builder.locals.len()
            try builder.bind_raw(slot_a, arg_l, span, false)
            try builder.bind_raw(slot_a + 1usize, arg_r, span, false)
            builder.work.push(Work.SortStableFinish(false, base, locals, targets, span))
            builder.work.push(Work.Evaluate(body_expr))
        }
        if let present((body, header)) = cache_work, let present(key_scalar) = cached {
            builder.work.push(Work.SortCacheStart(body_expr, slot_a, elem_pt, key_scalar, base, header, span))
            builder.work.push(Work.Enter(body))
        }
        return
    }
    builder.values.push(data_ptr)
    builder.values.push(length)
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let gap_hdr = {
        let gap_init_hdr = builder.continuation(none, span)
        let start_gap_init = builder.edge(gap_init_hdr)
        builder.close(Terminator.Jump(take start_gap_init))
        builder.enter(gap_init_hdr)
        let init_len = builder.values[base + 1usize]
        let init_gap = builder.values[base + 2usize]
        builder.emit(Operation.Integer(Scalar.Usize, 3u128), Scalar.Usize, span)
        let three_i = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Multiply, Scalar.Usize, init_gap.slot, three_i.slot), Scalar.Usize, span)
        let gap3 = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_g = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, gap3.slot, one_g.slot), Scalar.Usize, span)
        let next_init_gap = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, next_init_gap.slot, init_len.slot), Scalar.Bool, span)
        let grow_gap = try builder.pop_value(span)
        let gap_grow_blk = builder.continuation(none, span)
        let hdr = builder.continuation(none, span)
        let go_grow = builder.edge(gap_grow_blk)
        let go_gap_hdr = builder.edge(hdr)
        builder.close(Terminator.Branch(grow_gap.slot, take go_grow, take go_gap_hdr))
        builder.enter(gap_grow_blk)
        let grow_cur_gap = builder.values[base + 2usize]
        builder.emit(Operation.Integer(Scalar.Usize, 3u128), Scalar.Usize, span)
        let three_g = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Multiply, Scalar.Usize, grow_cur_gap.slot, three_g.slot), Scalar.Usize, span)
        let grow_gap3 = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let one_gg = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, grow_gap3.slot, one_gg.slot), Scalar.Usize, span)
        builder.values[base + 2usize] = try builder.pop_value(span)
        let back_gap_init = builder.edge(gap_init_hdr)
        builder.close(Terminator.Jump(take back_gap_init))
        hdr
    }
    builder.enter(gap_hdr)
    let cur_gap = builder.values[base + 2usize]
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let zero_g = try builder.pop_value(span)
    builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, cur_gap.slot, zero_g.slot), Scalar.Bool, span)
    let has_gap = try builder.pop_value(span)
    let gap_body = builder.continuation(none, span)
    let go_gap_body = builder.edge(gap_body)
    builder.values.truncate(base)
    let go_done = builder.edge(done)
    builder.close(Terminator.Branch(has_gap.slot, take go_gap_body, take go_done))
    builder.enter(gap_body)
    let start_i = builder.values[base + 2usize]
    builder.values.push(start_i)
    let outer_hdr = builder.continuation(none, span)
    let start_outer = builder.edge(outer_hdr)
    builder.close(Terminator.Jump(take start_outer))
    builder.enter(outer_hdr)
    let cur_len = builder.values[base + 1usize]
    let cur_i = builder.values[base + 3usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_len.slot), Scalar.Bool, span)
    let has_more = try builder.pop_value(span)
    let outer_body = builder.continuation(none, span)
    let go_body = builder.edge(outer_body)
    builder.values.truncate(base + 3usize)
    let next_gap_blk = builder.continuation(none, span)
    let go_next_gap = builder.edge(next_gap_blk)
    builder.close(Terminator.Branch(has_more.slot, take go_body, take go_next_gap))
    builder.enter(next_gap_blk)
    let shrink_gap = builder.values[base + 2usize]
    builder.emit(Operation.Integer(Scalar.Usize, 3u128), Scalar.Usize, span)
    let three_d = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Divide, Scalar.Usize, shrink_gap.slot, three_d.slot), Scalar.Usize, span)
    builder.values[base + 2usize] = try builder.pop_value(span)
    let back_gap = builder.edge(gap_hdr)
    builder.close(Terminator.Jump(take back_gap))
    builder.enter(outer_body)
    let init_j = builder.values[base + 3usize]
    builder.values.push(init_j)
    let inner_hdr = builder.continuation(none, span)
    let start_inner = builder.edge(inner_hdr)
    builder.close(Terminator.Jump(take start_inner))
    builder.enter(inner_hdr)
    let cur_gap_i = builder.values[base + 2usize]
    let cur_j = builder.values[base + 4usize]
    builder.emit(Operation.Compare(Comparison.GreaterEqual, Scalar.Usize, cur_j.slot, cur_gap_i.slot), Scalar.Bool, span)
    let can_step = try builder.pop_value(span)
    let inner_step = builder.continuation(none, span)
    let go_inner = builder.edge(inner_step)
    builder.values.truncate(base + 4usize)
    let next_outer = builder.continuation(none, span)
    let go_next_outer = builder.edge(next_outer)
    builder.close(Terminator.Branch(can_step.slot, take go_inner, take go_next_outer))
    builder.enter(next_outer)
    let adv_i = builder.values[base + 3usize]
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let one_o = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, adv_i.slot, one_o.slot), Scalar.Usize, span)
    builder.values[base + 3usize] = try builder.pop_value(span)
    let back_outer = builder.edge(outer_hdr)
    builder.close(Terminator.Jump(take back_outer))
    builder.enter(inner_step)
    let dp_s = builder.values[base]
    let gap_s = builder.values[base + 2usize]
    let j_s = builder.values[base + 4usize]
    builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, j_s.slot, gap_s.slot), Scalar.Usize, span)
    let prev_s = builder.values[base + 5usize]
    if by_key {
        let arg_cur = try sort_elem_arg(mut builder, checked, dp_s, j_s.slot, elem_pt, span)
        let locals = builder.locals.len()
        try builder.bind_raw(slot_a, arg_cur, span, false)
        builder.work.push(Work.SortKeyFirst(body_expr, slot_a, elem_pt, base, locals, inner_hdr, next_outer, span))
        builder.work.push(Work.Evaluate(body_expr))
    } else {
        let arg_cur = try sort_elem_arg(mut builder, checked, dp_s, j_s.slot, elem_pt, span)
        let arg_prev = try sort_elem_arg(mut builder, checked, dp_s, prev_s.slot, elem_pt, span)
        let locals = builder.locals.len()
        try builder.bind_raw(slot_a, arg_cur, span, false)
        try builder.bind_raw(slot_a + 1usize, arg_prev, span, false)
        builder.work.push(Work.SortFinishCompare(elem_pt, false, base, locals, inner_hdr, next_outer, span))
        builder.work.push(Work.Evaluate(body_expr))
    }
}
