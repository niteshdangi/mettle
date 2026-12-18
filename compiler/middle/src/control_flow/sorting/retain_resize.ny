import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_frontend.{ CheckedModule }
import nylon_ir.{ Arithmetic, Comparison, ExtOp, FunctionId, Operation, Terminator }
import nylon_types.{ CopyPayload, DataType, Pointee, PointerAccess, Scalar }
import super.super.super.{ Builder, LoweringError, Work, owns_value }
import super.super.super.patterns.{ field_data_type }
import super.{ sort_elem_arg, sort_elem_ptr }
import nylon_syntax.{ NodeId }
import nylon_types.{ ProductId }

pub parent fn lower_partition_retain_collection<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, body_expr: NodeId, slot_a: usize, target_pt: Pointee, is_mut: bool, is_deque: bool, span: Span): Unit throws LoweringError {
    let input = try builder.pop_value(span)
    let Pointee.Product(coll_prod) = target_pt else { throw LoweringError.Inconsistent(span) }
    let place = try builder.read_value(input, span, true)
    let ptr_dt = try field_data_type(mut builder.types, checked[coll_prod.module_index].products[coll_prod.index].fields[0usize].field_type, span)
    let present(pointer) = builder.types.pointer_of(ptr_dt) else { throw LoweringError.Inconsistent(span) }
    let elem_pt = pointer.pointee
    builder.emit_value(Operation.LoadField(coll_prod, 0usize, place.slot), ptr_dt, span)
    let dp = try builder.pop_value(span)
    let (ln, cap, head) = if is_deque {
        builder.emit_value(Operation.LoadField(coll_prod, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), span)
        let c = try builder.pop_value(span)
        builder.emit_value(Operation.LoadField(coll_prod, 2usize, place.slot), DataType.from_scalar(Scalar.Usize), span)
        let h = try builder.pop_value(span)
        builder.emit_value(Operation.LoadField(coll_prod, 3usize, place.slot), DataType.from_scalar(Scalar.Usize), span)
        let l = try builder.pop_value(span)
        (l, c, h)
    } else {
        builder.emit_value(Operation.LoadField(coll_prod, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), span)
        let l = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
        let c = try builder.pop_value(span)
        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
        let h = try builder.pop_value(span)
        (l, c, h)
    }
    if input.root.is_present() { builder.drop_value(input, span) }
    let base = builder.values.len()
    let done = builder.continuation(none, span)
    builder.work.push(Work.Unit(span))
    builder.work.push(Work.Enter(done))
    builder.values.push(place)
    builder.values.push(dp)
    builder.values.push(ln)
    builder.values.push(cap)
    builder.values.push(head)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let loop_hdr = builder.continuation(none, span)
    let start_loop = builder.edge(loop_hdr)
    builder.close(Terminator.Jump(take start_loop))
    builder.enter(loop_hdr)
    let cur_r = builder.values[base + 5usize]
    let cur_len = builder.values[base + 2usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_r.slot, cur_len.slot), Scalar.Bool, span)
    let has_more = try builder.pop_value(span)
    let loop_body = builder.continuation(none, span)
    let finish_blk = builder.continuation(none, span)
    let go_body = builder.edge(loop_body)
    let go_finish = builder.edge(finish_blk)
    builder.values.truncate(base + 7usize)
    builder.close(Terminator.Branch(has_more.slot, take go_body, take go_finish))
    builder.enter(finish_blk)
    let len_field = if is_deque { 3usize } else { 1usize }
    let final_w = builder.values[base + 6usize]
    let pl = builder.values[base]
    builder.emit_value(Operation.ProjectStorage(coll_prod, len_field, pl.slot), builder.types.place(Pointee.Scalar(Scalar.Usize), PointerAccess.Mut), span)
    let len_pl = try builder.pop_value(span)
    builder.emit(Operation.StoreStorage(len_pl.slot, final_w.slot), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
    builder.values.truncate(base)
    let go_done = builder.edge(done)
    builder.close(Terminator.Jump(take go_done))
    builder.enter(loop_body)
    let dp_b = builder.values[base + 1usize]
    let r_b = builder.values[base + 5usize]
    let phys_r = if is_deque {
        let cap_b = builder.values[base + 3usize]
        let head_b = builder.values[base + 4usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, head_b.slot, r_b.slot), Scalar.Usize, span)
        let sum = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Remainder, Scalar.Usize, sum.slot, cap_b.slot), Scalar.Usize, span)
        try builder.pop_value(span)
    } else { r_b }
    let arg = if is_mut {
        let ep = try sort_elem_ptr(mut builder, dp_b, phys_r.slot, elem_pt, span)
        match elem_pt {
            Pointee.Product(p) => {
                let pp = builder.types.place(Pointee.Product(p), PointerAccess.Mut)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, pp, ep.slot)), pp, span)
                try builder.pop_value(span)
            },
            Pointee.Enumeration(e) => {
                let ety = builder.types.enumeration_data(e)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, ety, ep.slot)), ety, span)
                try builder.pop_value(span)
            },
            Pointee.Scalar(s) => {
                let sp = builder.types.place(Pointee.Scalar(s), PointerAccess.Mut)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, sp, ep.slot)), sp, span)
                try builder.pop_value(span)
            },
            Pointee.Store(id) => {
                let sty = DataType.Store(id)
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, sty, ep.slot)), sty, span)
                try builder.pop_value(span)
            },
            Pointee.Optional(CopyPayload.Store(id)) => {
                let oty = builder.types.optional_data(CopyPayload.Store(id))
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, oty, ep.slot)), oty, span)
                try builder.pop_value(span)
            },
            _ => throw LoweringError.Inconsistent(span)
        }
    } else {
        try sort_elem_arg(mut builder, checked, dp_b, phys_r.slot, elem_pt, span)
    }
    let locals = builder.locals.len()
    try builder.bind_raw(slot_a, arg, span, false)
    builder.values.truncate(base + 7usize)
    builder.work.push(Work.RetainStep(elem_pt, is_deque, base, locals, loop_hdr, span))
    builder.work.push(Work.Evaluate(body_expr))
}

pub parent fn lower_partition_retain_step<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, elem_pt: Pointee, is_deque: bool, base: usize, locals: usize, loop_hdr: usize, span: Span): Unit throws LoweringError {
    let keep_val = try builder.pop_value(span)
    builder.leave_scope(locals, span, true)
    let do_keep = builder.continuation(none, span)
    let do_drop = builder.continuation(none, span)
    let go_keep = builder.edge(do_keep)
    let go_drop = builder.edge(do_drop)
    let saved_r = builder.values[base + 5usize]
    let saved_w = builder.values[base + 6usize]
    builder.values.truncate(base + 7usize)
    builder.close(Terminator.Branch(keep_val.slot, take go_keep, take go_drop))
    builder.enter(do_keep)
    let dp_k = builder.values[base + 1usize]
    let r_k = builder.values[base + 5usize]
    let w_k = builder.values[base + 6usize]
    builder.emit(Operation.Compare(Comparison.NotEqual, Scalar.Usize, w_k.slot, r_k.slot), Scalar.Bool, span)
    let need_move = try builder.pop_value(span)
    let do_move = builder.continuation(none, span)
    let skip_move = builder.continuation(none, span)
    let go_move = builder.edge(do_move)
    let go_skip = builder.edge(skip_move)
    builder.values.truncate(base + 7usize)
    builder.close(Terminator.Branch(need_move.slot, take go_move, take go_skip))
    builder.enter(do_move)
    let phys_r_k = if is_deque {
        let cap_k = builder.values[base + 3usize]
        let head_k = builder.values[base + 4usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, head_k.slot, r_k.slot), Scalar.Usize, span)
        let sum = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Remainder, Scalar.Usize, sum.slot, cap_k.slot), Scalar.Usize, span)
        try builder.pop_value(span)
    } else { r_k }
    let phys_w_k = if is_deque {
        let cap_k = builder.values[base + 3usize]
        let head_k = builder.values[base + 4usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, head_k.slot, w_k.slot), Scalar.Usize, span)
        let sum = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Remainder, Scalar.Usize, sum.slot, cap_k.slot), Scalar.Usize, span)
        try builder.pop_value(span)
    } else { w_k }
    let elem_ty = builder.types.pointee_value_type(elem_pt)
    let p_r = try sort_elem_ptr(mut builder, dp_k, phys_r_k.slot, elem_pt, span)
    let p_w = try sort_elem_ptr(mut builder, dp_k, phys_w_k.slot, elem_pt, span)
    builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, p_r.slot)), elem_ty, span)
    let v_r = try builder.pop_value(span)
    builder.emit(Operation.Ext(ExtOp.make(6u8, elem_ty, p_w.slot, v_r.slot)), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
    builder.values.truncate(base + 7usize)
    let go_skip2 = builder.edge(skip_move)
    builder.close(Terminator.Jump(take go_skip2))
    builder.enter(skip_move)
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let one_k = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, w_k.slot, one_k.slot), Scalar.Usize, span)
    builder.values[base + 6usize] = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, r_k.slot, one_k.slot), Scalar.Usize, span)
    builder.values[base + 5usize] = try builder.pop_value(span)
    builder.values.truncate(base + 7usize)
    let back_keep = builder.edge(loop_hdr)
    builder.close(Terminator.Jump(take back_keep))
    builder.enter(do_drop)
    builder.values[base + 5usize] = saved_r
    builder.values[base + 6usize] = saved_w
    let dp_d = builder.values[base + 1usize]
    let r_d = builder.values[base + 5usize]
    let elem_ty_d = builder.types.pointee_value_type(elem_pt)
    if owns_value(checked, builder.types, elem_ty_d) {
        let phys_r_d = if is_deque {
            let cap_d = builder.values[base + 3usize]
            let head_d = builder.values[base + 4usize]
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, head_d.slot, r_d.slot), Scalar.Usize, span)
            let sum = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Remainder, Scalar.Usize, sum.slot, cap_d.slot), Scalar.Usize, span)
            try builder.pop_value(span)
        } else { r_d }
        let p_rd = try sort_elem_ptr(mut builder, dp_d, phys_r_d.slot, elem_pt, span)
        builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty_d, p_rd.slot)), elem_ty_d, span)
        let dead_val = try builder.pop_value(span)
        builder.values.push(dead_val)
        try builder.protect(elem_ty_d, span)
        let protected_dead = try builder.pop_value(span)
        builder.drop_value(protected_dead, span)
    }
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let one_d = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, r_d.slot, one_d.slot), Scalar.Usize, span)
    builder.values[base + 5usize] = try builder.pop_value(span)
    builder.values.truncate(base + 7usize)
    let back_drop = builder.edge(loop_hdr)
    builder.close(Terminator.Jump(take back_drop))
}

pub parent fn lower_partition_resize_with<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, body_expr: NodeId, prod: ProductId, elem_pt: Pointee, push_fn: FunctionId, span: Span): Unit throws LoweringError {
    let target_len = try builder.pop_value(span)
    let input = try builder.pop_value(span)
    let place = try builder.read_value(input, span, true)
    let ptr_dt = try field_data_type(mut builder.types, checked[prod.module_index].products[prod.index].fields[0usize].field_type, span)
    builder.emit_value(Operation.LoadField(prod, 0usize, place.slot), ptr_dt, span)
    let dp = try builder.pop_value(span)
    builder.emit_value(Operation.LoadField(prod, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), span)
    let cur_len = try builder.pop_value(span)
    if input.root.is_present() { builder.drop_value(input, span) }
    let base = builder.values.len()
    let done = builder.continuation(none, span)
    builder.work.push(Work.Unit(span))
    builder.work.push(Work.Enter(done))
    builder.values.push(place)
    builder.values.push(dp)
    builder.values.push(target_len)
    builder.values.push(cur_len)
    let shrink_hdr = builder.continuation(none, span)
    let start_shrink = builder.edge(shrink_hdr)
    builder.close(Terminator.Jump(take start_shrink))
    builder.enter(shrink_hdr)
    let s_idx = builder.values[base + 3usize]
    let s_target = builder.values[base + 2usize]
    builder.emit(Operation.Compare(Comparison.Greater, Scalar.Usize, s_idx.slot, s_target.slot), Scalar.Bool, span)
    let need_shrink = try builder.pop_value(span)
    let shrink_step = builder.continuation(none, span)
    let shrink_done = builder.continuation(none, span)
    let go_shrink_step = builder.edge(shrink_step)
    let go_shrink_done = builder.edge(shrink_done)
    builder.values.truncate(base + 4usize)
    builder.close(Terminator.Branch(need_shrink.slot, take go_shrink_step, take go_shrink_done))
    builder.enter(shrink_step)
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let one_s = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, s_idx.slot, one_s.slot), Scalar.Usize, span)
    let next_s_idx = try builder.pop_value(span)
    let elem_ty_s = builder.types.pointee_value_type(elem_pt)
    if owns_value(checked, builder.types, elem_ty_s) {
        let dp_s = builder.values[base + 1usize]
        let p_s = try sort_elem_ptr(mut builder, dp_s, next_s_idx.slot, elem_pt, span)
        builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty_s, p_s.slot)), elem_ty_s, span)
        let dead_val = try builder.pop_value(span)
        builder.values.push(dead_val)
        try builder.protect(elem_ty_s, span)
        let protected_dead = try builder.pop_value(span)
        builder.drop_value(protected_dead, span)
    }
    builder.values[base + 3usize] = next_s_idx
    builder.values.truncate(base + 4usize)
    let back_shrink = builder.edge(shrink_hdr)
    builder.close(Terminator.Jump(take back_shrink))
    builder.enter(shrink_done)
    let final_s_idx = builder.values[base + 3usize]
    let pl_s = builder.values[base]
    builder.emit_value(Operation.ProjectStorage(prod, 1usize, pl_s.slot), builder.types.place(Pointee.Scalar(Scalar.Usize), PointerAccess.Mut), span)
    let len_pl_s = try builder.pop_value(span)
    builder.emit(Operation.StoreStorage(len_pl_s.slot, final_s_idx.slot), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
    builder.values.truncate(base + 4usize)
    let grow_hdr = builder.continuation(none, span)
    let start_grow = builder.edge(grow_hdr)
    builder.close(Terminator.Jump(take start_grow))
    builder.enter(grow_hdr)
    let g_idx = builder.values[base + 3usize]
    let g_target = builder.values[base + 2usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, g_idx.slot, g_target.slot), Scalar.Bool, span)
    let need_grow = try builder.pop_value(span)
    let grow_step = builder.continuation(none, span)
    let grow_done = builder.continuation(none, span)
    let go_grow_step = builder.edge(grow_step)
    let go_grow_done = builder.edge(grow_done)
    builder.values.truncate(base + 4usize)
    builder.close(Terminator.Branch(need_grow.slot, take go_grow_step, take go_grow_done))
    builder.enter(grow_done)
    builder.values.truncate(base)
    let go_rw_done = builder.edge(done)
    builder.close(Terminator.Jump(take go_rw_done))
    builder.enter(grow_step)
    let locals = builder.locals.len()
    builder.values.truncate(base + 4usize)
    builder.work.push(Work.ResizeGrowStep(prod, push_fn, base, locals, grow_hdr, span))
    builder.work.push(Work.Evaluate(body_expr))
}

pub parent fn lower_partition_resize_grow_step<region r>(mut builder: Builder<region r>, push_fn: FunctionId, base: usize, locals: usize, grow_hdr: usize, span: Span): Unit throws LoweringError {
    let elem_val = try builder.pop_value(span)
    builder.leave_scope(locals, span, true)
    let raw_elem = if elem_val.root.is_present() { try builder.take_value(elem_val, span) } else { elem_val }
    let pl_g = builder.values[base]
    builder.emit(Operation.Call(push_fn, alloc.vec.from_array([pl_g.slot, raw_elem.slot])), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
    let g_idx = builder.values[base + 3usize]
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let one_g = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, g_idx.slot, one_g.slot), Scalar.Usize, span)
    builder.values[base + 3usize] = try builder.pop_value(span)
    builder.values.truncate(base + 4usize)
    let back_grow = builder.edge(grow_hdr)
    builder.close(Terminator.Jump(take back_grow))
}
