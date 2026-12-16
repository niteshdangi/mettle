import alloc.vec.{ List, with_capacity }
import mettle_foundation.Span
import mettle_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile, SourceModule, source_file }
import mettle_frontend as frontend
import mettle_ir.{ Arithmetic, Bitwise, Comparison, Edge, ExtOp, FunctionId, Instruction, Operation, Shift, Terminator }
import mettle_syntax.{ NodeId, NodeKind, Parsed }
import mettle_types.{ CopyPayload, DataType, EffectPayload, FieldType, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement }
import super.{ Builder, LocalValue, LoopFrame, LoweringError, SortTargets, Value, Work, child, find_iterator_next, find_local_slot_in_subtree, find_local_type_in_subtree, find_product_by_name, lower, operator, owns_value, value_type }
import super.patterns.{ field_data_type, lower_nested_pattern, lower_tuple_pattern, nested_miss_edge, pattern_alternative, pattern_count }
import super.places.lower_read_slice_element

fn sort_elem_ptr<region r>(mut builder: Builder<region r>, data_ptr: Value, idx_slot: usize, elem_pt: Pointee, span: Span): Value throws LoweringError {
    if let Pointee.Scalar(sc) = elem_pt {
        builder.emit_value(Operation.PointerAdd(sc, data_ptr.slot, idx_slot), data_ptr.value_type, span)
    } else {
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, builder.types.pointee_value_type(elem_pt), data_ptr.slot, idx_slot)), data_ptr.value_type, span)
    }
    try builder.pop_value(span)
}

fn sort_elem_arg<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, data_ptr: Value, idx_slot: usize, elem_pt: Pointee, span: Span): Value throws LoweringError {
    let ep = try sort_elem_ptr(mut builder, data_ptr, idx_slot, elem_pt, span)
    match elem_pt {
        Pointee.Product(p) => {
            let rp = builder.types.place(Pointee.Product(p), PointerAccess.Read)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, rp, ep.slot)), rp, span)
            try builder.pop_value(span)
        },
        Pointee.Enumeration(e) => {
            let ety = builder.types.enumeration_data(e)
            if owns_value(checked, builder.types, ety) {
                let re = builder.types.place(Pointee.Enumeration(e), PointerAccess.Read)
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, re, ep.slot)), re, span)
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, ety, ep.slot)), ety, span)
            }
            try builder.pop_value(span)
        },
        Pointee.Scalar(s) => {
            let sty = DataType.from_scalar(s)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, sty, ep.slot)), sty, span)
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
}

fn sort_swap_elements<region r>(mut builder: Builder<region r>, data_ptr: Value, a_slot: usize, b_slot: usize, elem_pt: Pointee, span: Span): Unit throws LoweringError {
    let elem_ty = builder.types.pointee_value_type(elem_pt)
    let p_a = try sort_elem_ptr(mut builder, data_ptr, a_slot, elem_pt, span)
    let p_b = try sort_elem_ptr(mut builder, data_ptr, b_slot, elem_pt, span)
    builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, p_a.slot)), elem_ty, span)
    let v_a = try builder.pop_value(span)
    builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, p_b.slot)), elem_ty, span)
    let v_b = try builder.pop_value(span)
    builder.emit(Operation.Ext(ExtOp.make(6u8, elem_ty, p_a.slot, v_b.slot)), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
    builder.emit(Operation.Ext(ExtOp.make(6u8, elem_ty, p_b.slot, v_a.slot)), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
}

fn sort_runtime_function(read checked: List<CheckedModule>, name: [u8]): FunctionId? {
    for mi in 0usize..checked.len() {
        let functions = read checked[mi].functions
        for fi in 0usize..functions.len() {
            if let present(symbol) = functions[fi].c_symbol.as_view(), symbol.name.as_slice() == name {
                return present(FunctionId(mi, fi))
            }
        }
    }
    none
}

fn sort_cache_ptr<region r>(mut builder: Builder<region r>, base: usize, span: Span): Value throws LoweringError {
    if base + 17usize >= builder.values.len() { throw LoweringError.Inconsistent(span) }
    builder.values[base + 17usize]
}

fn sort_cache_element<region r>(mut builder: Builder<region r>, pointer: Value, index: usize, scalar: Scalar,
    span: Span): Value throws LoweringError {
    builder.emit_value(Operation.PointerAdd(scalar, pointer.slot, index), pointer.value_type, span)
    try builder.pop_value(span)
}

fn sort_cache_load<region r>(mut builder: Builder<region r>, pointer: Value, index: usize, scalar: Scalar,
    span: Span): Value throws LoweringError {
    let address = try sort_cache_element(mut builder, pointer, index, scalar, span)
    builder.emit_value(Operation.Ext(ExtOp.make(5u8, DataType.from_scalar(scalar), address.slot)), DataType.from_scalar(scalar), span)
    try builder.pop_value(span)
}

fn sort_cache_swap<region r>(mut builder: Builder<region r>, base: usize, scalar: Scalar, a: usize, b: usize,
    span: Span): Unit throws LoweringError {
    let pointer = try sort_cache_ptr(mut builder, base, span)
    let pa = try sort_cache_element(mut builder, pointer, a, scalar, span)
    let pb = try sort_cache_element(mut builder, pointer, b, scalar, span)
    let va = try sort_cache_load(mut builder, pointer, a, scalar, span)
    let vb = try sort_cache_load(mut builder, pointer, b, scalar, span)
    builder.emit(Operation.Ext(ExtOp.make(6u8, DataType.from_scalar(scalar), pa.slot, vb.slot)), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
    builder.emit(Operation.Ext(ExtOp.make(6u8, DataType.from_scalar(scalar), pb.slot, va.slot)), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
}

fn sort_cache_free<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, base: usize,
    scalar: Scalar, length: Value, span: Span): Unit throws LoweringError {
    let present(function) = sort_runtime_function(checked, b"mettle_rt_dealloc") else { throw LoweringError.Inconsistent(span) }
    let pointer = try sort_cache_ptr(mut builder, base, span)
    let raw_type = builder.types.thin_pointer(mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
    builder.emit_value(Operation.PointerCast(Scalar.U8, pointer.slot), raw_type, span)
    let raw = try builder.pop_value(span)
    let layout = scalar.hosted_layout()
    let size = try emit_usize(mut builder, layout.size as u128, span)
    let alignment = try emit_usize(mut builder, layout.alignment as u128, span)
    let bytes = try emit_umul(mut builder, length.slot, size.slot, span)
    builder.emit(Operation.Call(function, alloc.vec.from_array([raw.slot, bytes.slot, alignment.slot])), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
}

fn sort_stk_store<region r>(mut builder: Builder<region r>, stk_ptr: Value, idx_slot: usize, val: Value, span: Span): Unit throws LoweringError {
    let usize_ty = DataType.from_scalar(Scalar.Usize)
    let ptr_ty = builder.types.thin_pointer(mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.Usize)))
    builder.emit_value(Operation.Ext(ExtOp.make(4u8, usize_ty, stk_ptr.slot, idx_slot)), ptr_ty, span)
    let slot_ptr = try builder.pop_value(span)
    builder.emit(Operation.Ext(ExtOp.make(6u8, usize_ty, slot_ptr.slot, val.slot)), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
}

fn sort_stk_load<region r>(mut builder: Builder<region r>, stk_ptr: Value, idx_slot: usize, span: Span): Value throws LoweringError {
    let usize_ty = DataType.from_scalar(Scalar.Usize)
    let ptr_ty = builder.types.thin_pointer(mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.Usize)))
    builder.emit_value(Operation.Ext(ExtOp.make(4u8, usize_ty, stk_ptr.slot, idx_slot)), ptr_ty, span)
    let slot_ptr = try builder.pop_value(span)
    builder.emit_value(Operation.Ext(ExtOp.make(5u8, usize_ty, slot_ptr.slot)), usize_ty, span)
    try builder.pop_value(span)
}

fn emit_usize<region r>(mut builder: Builder<region r>, n: u128, span: Span): Value throws LoweringError {
    builder.emit(Operation.Integer(Scalar.Usize, n), Scalar.Usize, span)
    try builder.pop_value(span)
}

fn emit_uadd<region r>(mut builder: Builder<region r>, a: usize, b: usize, span: Span): Value throws LoweringError {
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, a, b), Scalar.Usize, span)
    try builder.pop_value(span)
}

fn emit_usub<region r>(mut builder: Builder<region r>, a: usize, b: usize, span: Span): Value throws LoweringError {
    builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, a, b), Scalar.Usize, span)
    try builder.pop_value(span)
}

fn emit_umul<region r>(mut builder: Builder<region r>, a: usize, b: usize, span: Span): Value throws LoweringError {
    builder.emit(Operation.Arithmetic(Arithmetic.Multiply, Scalar.Usize, a, b), Scalar.Usize, span)
    try builder.pop_value(span)
}

fn emit_udiv<region r>(mut builder: Builder<region r>, a: usize, b: usize, span: Span): Value throws LoweringError {
    builder.emit(Operation.Arithmetic(Arithmetic.Divide, Scalar.Usize, a, b), Scalar.Usize, span)
    try builder.pop_value(span)
}

fn emit_ucmp<region r>(mut builder: Builder<region r>, op: Comparison, a: usize, b: usize, span: Span): Value throws LoweringError {
    builder.emit(Operation.Compare(op, Scalar.Usize, a, b), Scalar.Bool, span)
    try builder.pop_value(span)
}

pub parent fn lower_partition<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, task: Work): Unit throws LoweringError {
    match task {
        Work.ArrayTryFrom(list, array, length, span) => {
            let input = try builder.pop_value(span)
            let place = try builder.read_value(input, span, true)
            let fields = read checked[list.module_index].products[list.index].fields
            let pointer_type = try field_data_type(mut builder.types, fields[0usize].field_type, span)
            builder.emit_value(Operation.LoadField(list, 0usize, place.slot), pointer_type, span)
            let pointer = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(list, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), span)
            let actual = try builder.pop_value(span)
            let expected = try emit_usize(mut builder, length as u128, span)
            let matches = try emit_ucmp(mut builder, Comparison.Equal, actual.slot, expected.slot, span)
            let outcome = OutcomeType(EffectPayload.Value(CopyPayload.Store(array)),
                EffectPayload.Value(CopyPayload.Product(list)))
            let outcome_type = builder.types.outcome_data(outcome)
            let owned = owns_value(checked, builder.types, outcome_type)
            let done = builder.continuation(present(outcome_type), span, owned)
            let succeeded = builder.continuation(none, span)
            let failed = builder.continuation(none, span)
            let go_success = builder.edge(succeeded)
            let go_failure = builder.edge(failed)
            builder.close(Terminator.Branch(matches.slot, take go_success, take go_failure))
            builder.enter(succeeded)
            let array_type = DataType.Store(array)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, array_type, pointer.slot)), array_type, span)
            let values = try builder.pop_value(span)
            let length_place = builder.types.place(Pointee.Scalar(Scalar.Usize), PointerAccess.Mut)
            builder.emit_value(Operation.ProjectStorage(list, 1usize, place.slot), length_place, span)
            let length_address = try builder.pop_value(span)
            let zero = try emit_usize(mut builder, 0u128, span)
            try builder.store(length_address, zero, span)
            builder.drop_value(input, span)
            builder.emit_value(Operation.ConstructOutcome(outcome, false, values.slot), outcome_type, span)
            let result = try builder.pop_value(span)
            var init_root: usize? = none
            if let present(root) = builder.blocks[done].result_root, let present(index) = root.root { init_root = present(index) }
            if let present(index) = init_root {
                let current = builder.current
                builder.blocks[current].instructions.push(Instruction(Operation.InitOwned(index, result.slot), span))
            } else { builder.values.push(result) }
            let go_done = builder.edge(done)
            builder.close(Terminator.Jump(take go_done))
            builder.enter(failed)
            let returned = try builder.take_value(input, span)
            builder.emit_value(Operation.ConstructOutcome(outcome, true, returned.slot), outcome_type, span)
            let result = try builder.pop_value(span)
            var init_root: usize? = none
            if let present(root) = builder.blocks[done].result_root, let present(index) = root.root { init_root = present(index) }
            if let present(index) = init_root {
                let current = builder.current
                builder.blocks[current].instructions.push(Instruction(Operation.InitOwned(index, result.slot), span))
            } else { builder.values.push(result) }
            let go_done = builder.edge(done)
            builder.close(Terminator.Jump(take go_done))
            builder.enter(done)
        },
        Work.SortSlice(body_expr, slot_a, target_pt, by_key, is_list, stable, cached, span) => {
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
                let ptr_dt = builder.types.thin_pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, target_pt))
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
                let stk_ptr_ty = builder.types.thin_pointer(mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.Usize)))
                let z0 = try emit_usize(mut builder, 0u128, span)
                builder.emit_value(Operation.Ext(ExtOp.make(0u8, stk_ptr_ty, z0.slot)), stk_ptr_ty, span)
                let null_stk = try builder.pop_value(span)
                builder.values.push(null_stk)
                for _ in 0usize..14usize {
                    let zv = try emit_usize(mut builder, 0u128, span)
                    builder.values.push(zv)
                }
                if let present(key_scalar) = cached {
                    let present(function) = sort_runtime_function(checked, b"mettle_rt_alloc") else { throw LoweringError.Inconsistent(span) }
                    let layout = key_scalar.hosted_layout()
                    let size = try emit_usize(mut builder, layout.size as u128, span)
                    let alignment = try emit_usize(mut builder, layout.alignment as u128, span)
                    let length = builder.values[base + 1usize]
                    let bytes = try emit_umul(mut builder, length.slot, size.slot, span)
                    let raw_type = builder.types.thin_pointer(mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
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
                    let key_type = builder.types.thin_pointer(mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(key_scalar)))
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
        },
        Work.SortKeyFirst(body_expr, slot_a, elem_pt, base, locals, inner_hdr, next_outer, span) => {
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
        },
        Work.SortFinishCompare(elem_pt, by_key, base, locals, inner_hdr, next_outer, span) => {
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
        },
        Work.SortCacheStart(body_expr, slot_a, elem_pt, scalar, base, header, span) => {
            let data = builder.values[base]
            let index = builder.values[base + 3usize]
            let argument = try sort_elem_arg(mut builder, checked, data, index.slot, elem_pt, span)
            let locals = builder.locals.len()
            try builder.bind_raw(slot_a, argument, span, false)
            builder.work.push(Work.SortCacheKey(scalar, base, locals, header, span))
            builder.work.push(Work.Evaluate(body_expr))
        },
        Work.SortCacheKey(scalar, base, locals, header, span) => {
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
        },
        Work.SortStableCached(base, scalar, locals, targets, span) => {
            let pointer = try sort_cache_ptr(mut builder, base, span)
            let lhs = builder.values[base + 14usize]
            let rhs = builder.values[base + 15usize]
            let key_l = try sort_cache_load(mut builder, pointer, lhs.slot, scalar, span)
            let key_r = try sort_cache_load(mut builder, pointer, rhs.slot, scalar, span)
            builder.values.push(key_l)
            builder.values.push(key_r)
            builder.work.push(Work.SortStableFinish(true, base, locals, targets, span))
        },
        Work.SortStableKeyFirst(body_expr, slot_a, elem_pt, base, locals, targets, span) => {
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
        },
        Work.SortStableFinish(by_key, base, locals, targets, span) => {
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
        },
        Work.RetainCollection(body_expr, slot_a, target_pt, is_mut, is_deque, span) => {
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
        },
        Work.RetainStep(elem_pt, is_deque, base, locals, loop_hdr, span) => {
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
        },
        Work.ResizeWith(body_expr, prod, elem_pt, push_fn, span) => {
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
        },
        Work.ResizeGrowStep(prod, push_fn, base, locals, grow_hdr, span) => {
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
        },
        Work.PartitionPoint(predicate, slot, list, span) => {
            let input = try builder.pop_value(span)
            let slice = if let present(product) = list {
                let place = try builder.read_value(input, span)
                let pointer_type = try field_data_type(mut builder.types, checked[product.module_index].products[product.index].fields[0usize].field_type, span)
                let present(pointer) = builder.types.pointer_of(pointer_type) else { throw LoweringError.Inconsistent(span) }
                let present(element) = SliceElement.from_pointee(pointer.pointee) else { throw LoweringError.Inconsistent(span) }
                let slice_type = builder.types.backing_view(SliceBacking.Anonymous, element)
                builder.emit_value(Operation.LoadField(product, 0usize, place.slot), pointer_type, span)
                let data = try builder.pop_value(span)
                builder.emit_value(Operation.LoadField(product, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), span)
                let length = try builder.pop_value(span)
                builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_type, data.slot, length.slot)), slice_type, span)
                try builder.pop_value(span)
            } else { input }
            let present(element) = builder.types.slice_element_of(slice.value_type) else { throw LoweringError.Inconsistent(span) }
            let base = builder.values.len()
            let done = builder.continuation(present(DataType.from_scalar(Scalar.Usize)), span)
            let slice_slot = slice.slot
            builder.values.push(slice)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
            builder.emit(Operation.SliceLength(slice_slot), Scalar.Usize, span)
            let header = builder.continuation(none, span)
            let start = builder.edge(header)
            builder.close(Terminator.Jump(take start))
            builder.enter(header)
            let low = builder.values[base + 1usize]
            let high = builder.values[base + 2usize]
            builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, low.slot, high.slot), Scalar.Bool, span)
            let ordered = try builder.pop_value(span)
            let step = builder.continuation(none, span)
            let search = builder.edge(step)
            builder.values.truncate(base)
            builder.values.push(low)
            let found = builder.edge(done)
            builder.close(Terminator.Branch(ordered.slot, take search, take found))
            builder.enter(step)
            let slice = builder.values[base]
            let low = builder.values[base + 1usize]
            let high = builder.values[base + 2usize]
            builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, high.slot, low.slot), Scalar.Usize, span)
            let width = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 2u128), Scalar.Usize, span)
            let two = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Divide, Scalar.Usize, width.slot, two.slot), Scalar.Usize, span)
            let half = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, low.slot, half.slot), Scalar.Usize, span)
            let mid = builder.values[base + 3usize]
            if let present(product) = builder.types.product_of(element) {
                let place = builder.types.place(Pointee.Product(product), PointerAccess.Read)
                builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit,
                    product.module_index, product.index, slice.slot, mid.slot, 0usize)), place, span)
            } else {
                builder.emit_value(Operation.SliceIndex(slice.slot, mid.slot, Scalar.Usize, element, false), element, span)
            }
            let argument = try builder.pop_value(span)
            let locals = builder.locals.len()
            try builder.bind_raw(slot, argument, span, false)
            builder.work.push(Work.PartitionStep(base, locals, header, done, span))
            builder.work.push(Work.Evaluate(predicate))
        },
        Work.PartitionStep(base, locals, header, done, span) => {
            let before = try builder.pop_value(span)
            builder.leave_scope(locals, span, true)
            let high = builder.values[base + 2usize]
            let mid = try builder.pop_value(span)
            let mid_slot = mid.slot
            let _ = try builder.pop_value(span)
            builder.values.push(mid)
            let shrink = builder.continuation(none, span)
            let left = builder.edge(shrink)
            let _ = try builder.pop_value(span)
            let _ = try builder.pop_value(span)
            builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
            let one = try builder.pop_value(span)
            builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, mid_slot, one.slot), Scalar.Usize, span)
            builder.values.push(high)
            let right = builder.edge(header)
            builder.close(Terminator.Branch(before.slot, take right, take left))
            builder.enter(shrink)
            let resume = builder.edge(header)
            builder.close(Terminator.Jump(take resume))
            builder.enter(done)
        },
        _ => { panic("unexpected partition work") }
    }
}

pub parent fn lower_if_optional<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed,
    read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, binding_index: usize?): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let input = try builder.pop_value(at)
    let result = value_type(mut builder.types, fact)
    let owned = if let present(ty) = result { owns_value(checked, builder.types, ty) } else { false }
    let cond_node = parsed.nodes[child(parsed, item, 0usize).index as usize]
    let pat_node = parsed.nodes[child(parsed, cond_node, 0usize).index as usize]
    let sub_id = if pat_node.children.end - pat_node.children.begin >= 2u32 { present(child(parsed, pat_node, 1usize)) } else { none }
    let sub_tuple = if let present(sub) = sub_id, let present(sf) = expressions.expression(sub),
        let present(Binding.TuplePattern) = sf.binding { present(sub) } else { none }
    let sub_payload = if let present(sub) = sub_id, let present(sf) = expressions.expression(sub),
        let present(Binding.PayloadPattern(ordinal, first)) = sf.binding,
        let present(owner) = sf.enumeration { present((sub, owner, ordinal, first)) } else { none }
    let alternative = builder.continuation(none, at)
    var owned_dest: Value? = none
    let consequent = if let present((prod, acc)) = builder.types.optional_cell_of(input.value_type), let PointerAccess.Mut = acc {
        let block = builder.continuation(none, at, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
        let taken = builder.edge(block)
        let skipped = builder.edge(alternative)
        builder.close(Terminator.BranchOptionalCell(prod, input.slot, take taken, take skipped))
        block
    } else if let present(payload) = builder.types.optional_payload_of(input.value_type) {
        if let present(src_root) = input.root {
            let dest = builder.new_root(builder.types.copy_value_type(payload))
            let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
            owned_dest = present(dest)
            let block = builder.continuation(none, at)
            let taken = builder.edge(block)
            let skipped = builder.edge(alternative)
            builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take skipped))
            block
        } else {
            let block = builder.continuation(present(builder.types.copy_value_type(payload)), at)
            let taken = builder.edge(block)
            let skipped = builder.edge(alternative)
            builder.close(Terminator.SwitchOptional(payload, input.slot, take taken, take skipped))
            block
        }
    } else if let present(access) = builder.types.byte_slice_pointer_of(input.value_type) {
        let ptr_ty = mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
        let ptr_dt = builder.types.thin_pointer(ptr_ty)
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, input.slot)), ptr_dt, at)
        let raw_ptr = try builder.pop_value(at)
        builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, at)
        let null_ptr = try builder.pop_value(at)
        builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, at)
        let is_non_null = try builder.pop_value(at)
        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        let block = builder.continuation(none, at, false, alloc.vec.from_array([slice_ty]))
        builder.emit_value(Operation.RawToByteSlice(input.slot), slice_ty, at)
        let view_v = try builder.pop_value(at)
        let base_e = builder.edge(block)
        var full = alloc.vec.from_array([view_v.slot])
        for ex in base_e.arguments.as_slice() { full.push(ex) }
        let skipped = builder.edge(alternative)
        builder.close(Terminator.Branch(is_non_null.slot, Edge(block, take full), take skipped))
        block
    } else { throw LoweringError.Inconsistent(at) }
    let mark = builder.locals.len()
    let joined = if result.is_present() {
        let block = builder.continuation(result, at, owned)
        builder.work.push(Work.Enter(block))
        builder.work.push(Work.Jump(block))
        present(block)
    } else { none }
    let no = if item.children.end - item.children.begin == 3u32 {
        Work.Evaluate(child(parsed, item, 2))
    } else { Work.Unit(at) }
    builder.work.push(no)
    builder.work.push(Work.Enter(alternative))
    if let present(block) = joined { builder.work.push(Work.Jump(block)) }
    builder.work.push(Work.LeaveScope(mark, at))
    builder.work.push(Work.Evaluate(child(parsed, item, 1)))
    if (if let present((_, acc)) = builder.types.optional_cell_of(input.value_type), let PointerAccess.Mut = acc { true } else { false }) ||
        builder.types.byte_slice_pointer_of(input.value_type).is_present() { builder.enter(consequent, 1usize) }
    else { builder.enter(consequent) }
    let data = if let present(od) = owned_dest { od } else { try builder.pop_value(at) }
    if let present(sub) = sub_tuple {
        try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
    } else if let present((sub, _, _, _)) = sub_payload {
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
    } else if let present(index) = binding_index {
        let stored = if data.root.is_none() && expressions.local_is_addressed(index) && builder.types.stored_type(data.value_type).is_none() && builder.types.as_place(data.value_type).is_present() {
            try builder.address(data, at)
            try builder.pop_value(at)
        } else { data }
        try builder.bind(expressions, index, stored, at)
    } else if parsed.nodes[child(parsed, parsed.nodes[child(parsed, item, 0).index as usize], 0usize).index as usize].children.end - parsed.nodes[child(parsed, parsed.nodes[child(parsed, item, 0).index as usize], 0usize).index as usize].children.begin >= 2u32 {
        let pnode = parsed.nodes[child(parsed, parsed.nodes[child(parsed, item, 0).index as usize], 0usize).index as usize]
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), data, present(alternative), mark, present(id))
    } else if owned_dest.is_present() { builder.drop_value(data, at) }
}

pub parent fn lower_loop_body<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed,
    id: NodeId, condition_id: NodeId?): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    if builder.loops.is_empty() { throw LoweringError.Inconsistent(at) }
    let frame = builder.loops[builder.loops.len() - 1usize]
    if let present(condition_node) = condition_id {
        let condition = try builder.pop_value(at)
        let literal = frontend.literal_condition(source, condition_node)
        if literal != present(true) {
            let present(exit) = frame.exit else { throw LoweringError.Inconsistent(at) }
            if literal == present(false) {
                let edge = builder.edge(exit)
                builder.close(Terminator.Jump(take edge))
                return
            }
            let body_block = builder.continuation(none, at)
            builder.branch(condition.slot, body_block, exit)
            builder.enter(body_block)
        }
    }
    builder.work.push(Work.ContinueLoop(at))
    builder.work.push(Work.Discard(at))
    builder.work.push(Work.Evaluate(parsed.children[(item.children.end - 1u32) as usize]))
}

pub parent fn lower_while_single<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed,
    read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, clause: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let cnode = parsed.nodes[clause.index as usize]
    let at = cnode.span
    let present(fact) = expressions.expression(clause) else { throw LoweringError.Inconsistent(at) }
    let value = try builder.pop_value(at)
    let frame = builder.loops[builder.loops.len() - 1usize]
    let present(exit) = frame.exit else { throw LoweringError.Inconsistent(at) }
    let missed = try builder.loop_edge(exit, frame, frame.pending, none, at)
    let present(Binding.OptionalPattern(binding_index)) = fact.binding else { throw LoweringError.Inconsistent(at) }
    let present(payload) = builder.types.optional_payload_of(value.value_type) else { throw LoweringError.Inconsistent(at) }
    let pat_node = parsed.nodes[child(parsed, cnode, 0usize).index as usize]
    let sub_opt = if pat_node.children.end - pat_node.children.begin >= 2u32 {
        let sub = child(parsed, pat_node, 1usize)
        if let present(sf) = expressions.expression(sub), let present(Binding.TuplePattern) = sf.binding { present(sub) } else { none }
    } else { none }
    let data = if let present(src_root) = value.root {
        let dest = builder.new_root(builder.types.copy_value_type(payload))
        let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
        let matched = builder.continuation(none, at)
        let taken = builder.edge(matched)
        builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take missed))
        builder.enter(matched)
        dest
    } else {
        let matched = builder.continuation(present(builder.types.copy_value_type(payload)), at)
        let taken = builder.edge(matched)
        builder.close(Terminator.SwitchOptional(payload, value.slot, take taken, take missed))
        builder.enter(matched)
        try builder.pop_value(at)
    }
    if let present(sub) = sub_opt {
        try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(exit), frame.locals, present(id))
    } else if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
    else if pat_node.children.end - pat_node.children.begin >= 2u32 {
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(exit), frame.locals, present(id))
    } else if data.root.is_present() { builder.drop_value(data, at) }
    builder.work.push(Work.Discard(item.span))
    builder.work.push(Work.Evaluate(parsed.children[(item.children.end - 1u32) as usize]))
}

pub parent fn lower_while_clause<region r>(mut builder: Builder<region r>, read parsed: Parsed, read expressions: BodyFacts,
    id: NodeId, position: u32, end: u32): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    if position == end {
        builder.work.push(Work.Discard(item.span))
        builder.work.push(Work.Evaluate(parsed.children[(item.children.end - 1u32) as usize]))
    } else {
        let clause = parsed.children[position as usize]
        let is_opt = if let present(fact) = expressions.expression(clause),
            let present(Binding.OptionalPattern(_)) = fact.binding { true } else { false }
        builder.work.push(Work.WhileGuard(id, position, end))
        if is_opt || parsed.nodes[clause.index as usize].kind.is(NodeKind.Condition) {
            builder.work.push(Work.Evaluate(child(parsed, parsed.nodes[clause.index as usize], 1usize)))
        } else { builder.work.push(Work.Evaluate(clause)) }
    }
}

pub parent fn lower_while_guard<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed,
    read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, position: u32, end: u32): Unit throws LoweringError {
    let clause = parsed.children[position as usize]
    let at = parsed.nodes[clause.index as usize].span
    let fact_opt = expressions.expression(clause)
    let value = try builder.pop_value(at)
    let literal = frontend.literal_condition(source, clause)
    if literal != present(true) {
        let frame = builder.loops[builder.loops.len() - 1usize]
        let present(exit) = frame.exit else { throw LoweringError.Inconsistent(at) }
        let raw_missed = try builder.loop_edge(exit, frame, frame.pending, none, at)
        var has_clause_owned = false
        for li in frame.locals..builder.locals.len() {
            if builder.locals[li].value.root.is_present() { has_clause_owned = true; break }
        }
        let missed = if has_clause_owned {
            let drop_blk = builder.continuation(none, at)
            let to_drop = builder.edge(drop_blk)
            let prev = builder.current
            var saved_vals = List<Value>()
            for v in builder.values.as_slice() { saved_vals.push(v) }
            var saved_slots = List<usize>()
            for lb in builder.locals.as_slice() { saved_slots.push(lb.value.slot) }
            builder.enter(drop_blk)
            for li in frame.locals..builder.locals.len() {
                builder.drop_value(builder.locals[li].value, at)
            }
            let to_exit = try builder.loop_edge(exit, frame, frame.pending, none, at)
            builder.close(Terminator.Jump(take to_exit))
            for li in 0usize..saved_slots.len() { builder.locals[li].value.slot = saved_slots[li] }
            builder.values = take saved_vals
            builder.current = prev
            take to_drop
        } else { take raw_missed }
        if literal == present(false) {
            builder.close(Terminator.Jump(take missed))
            return
        }
        if let present(fact) = fact_opt, let present(Binding.OptionalPattern(binding_index)) = fact.binding {
            let cnode = parsed.nodes[clause.index as usize]
            let present(payload) = builder.types.optional_payload_of(value.value_type) else { throw LoweringError.Inconsistent(at) }
            let pat_node = parsed.nodes[child(parsed, cnode, 0usize).index as usize]
            let sub_opt = if pat_node.children.end - pat_node.children.begin >= 2u32 {
                let sub = child(parsed, pat_node, 1usize)
                if let present(sf) = expressions.expression(sub), let present(Binding.TuplePattern) = sf.binding { present(sub) } else { none }
            } else { none }
            let data = if let present(src_root) = value.root {
                let dest = builder.new_root(builder.types.copy_value_type(payload))
                let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                let matched = builder.continuation(none, at)
                let taken = builder.edge(matched)
                builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take missed))
                builder.enter(matched)
                dest
            } else {
                let matched = builder.continuation(present(builder.types.copy_value_type(payload)), at)
                let taken = builder.edge(matched)
                builder.close(Terminator.SwitchOptional(payload, value.slot, take taken, take missed))
                builder.enter(matched)
                try builder.pop_value(at)
            }
            if let present(sub) = sub_opt {
                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(exit), frame.locals, present(id))
            } else if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
            else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(exit), frame.locals, present(id))
            } else if data.root.is_present() { builder.drop_value(data, at) }
        } else if parsed.nodes[clause.index as usize].kind.is(NodeKind.Condition) {
            let cnode = parsed.nodes[clause.index as usize]
            let pat = child(parsed, cnode, 0usize)
            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pat, value, present(missed.block), frame.locals, present(id))
        } else {
            let next = builder.continuation(none, at)
            let taken = builder.edge(next)
            builder.close(Terminator.Branch(value.slot, take taken, take missed))
            builder.enter(next)
        }
    }
    builder.work.push(Work.WhileClause(id, position + 1u32, end))
}

pub parent fn lower_transfer<region r>(mut builder: Builder<region r>, read parsed: Parsed, read expressions: BodyFacts, id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let present(Binding.Loop(target)) = fact.binding else { throw LoweringError.Inconsistent(at) }
    var index = builder.loops.len()
    while index > 0usize && builder.loops[index - 1usize].id != target.index { index -= 1usize }
    if index == 0usize { throw LoweringError.Inconsistent(at) }
    let frame = builder.loops[index - 1usize]
    if item.kind.is(NodeKind.Break) {
        let value = try builder.pop_value(at)
        let present(exit) = frame.exit else { throw LoweringError.Inconsistent(at) }
        if value.root.is_present() {
            let exit_root = builder.blocks[exit].result_root
            if frame.value_exit, let present(owner) = exit_root, let present(dest_root) = owner.root {
                let raw = try builder.take_value(value, at)
                builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(dest_root, raw.slot), at))
                builder.drop_roots(frame.first_root, at)
                let edge = try builder.loop_edge(exit, frame, frame.pending, none, at)
                builder.close(Terminator.Jump(take edge))
                return
            }
            if !frame.value_exit {
                builder.drop_value(value, at)
                builder.drop_roots(frame.first_root, at)
                let edge = try builder.loop_edge(exit, frame, frame.pending, none, at)
                builder.close(Terminator.Jump(take edge))
                return
            }
            throw LoweringError.Unsupported(at)
        }
        builder.drop_roots(frame.first_root, at)
        let edge = try builder.loop_edge(exit, frame, frame.pending,
            if frame.value_exit { present(value.slot) } else { none }, at)
        builder.close(Terminator.Jump(take edge))
    } else { try builder.continue_loop(index - 1usize, at) }
}

pub parent fn lower_if_guard<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, cond_id: NodeId, position: u32, end: u32, alternative: usize, joined: usize?, mark: usize): Unit throws LoweringError {
    let clause = parsed.children[position as usize]
    let cnode = parsed.nodes[clause.index as usize]
    let at = cnode.span
    if cnode.kind.is(NodeKind.Binding) {
        let _ = try builder.pop_value(at)
        builder.work.push(Work.IfClause(id, cond_id, position + 1u32, end, alternative, joined, mark))
        return
    }
    if cnode.kind.is(NodeKind.Condition) {
        let pat = child(parsed, cnode, 0usize)
        let rhs = child(parsed, cnode, 1usize)
        let rnode = parsed.nodes[rhs.index as usize]
        if rnode.kind.is(NodeKind.Tuple) && expressions.expression(rhs).is_none() {
            let arity = (rnode.children.end - rnode.children.begin) as usize
            var comps = with_capacity<Value>(arity)
            for _ in 0usize..arity { comps.push(try builder.pop_value(at)) }
            comps.reverse()
            let pnode = parsed.nodes[pat.index as usize]
            let alt_count = pattern_count(pnode)
            let cont = builder.continuation(none, at)
            let base_vals = builder.values.len()
            for v in comps.as_slice() { builder.values.push(v) }
            let fail_wrap = builder.continuation(none, at)
            for ai in 0u32..alt_count {
                let alt_id = pattern_alternative(parsed, pat, pnode, ai)
                let anode = parsed.nodes[alt_id.index as usize]
                let alt_last = ai + 1u32 == alt_count
                let alt_miss = if alt_last { fail_wrap } else { builder.continuation(none, anode.span) }
                if anode.kind.is(NodeKind.PatternTuple) && (anode.children.end - anode.children.begin) as usize == arity {
                    for ci in 0usize..arity {
                        let sp_id = child(parsed, anode, ci)
                        let comp = builder.values[base_vals + ci]
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sp_id, comp, present(alt_miss), mark, present(id))
                    }
                    builder.values.truncate(base_vals)
                    let je = builder.edge(cont)
                    builder.close(Terminator.Jump(take je))
                    if !alt_last { builder.enter(alt_miss) }
                } else {
                    builder.values.truncate(base_vals)
                    let je = builder.edge(cont)
                    builder.close(Terminator.Jump(take je))
                    break
                }
            }
            builder.enter(fail_wrap)
            builder.values.truncate(base_vals)
            var sv = List<LocalValue>()
            while builder.locals.len() > mark { sv.push(builder.locals.pop().or_panic()) }
            let to_alt = builder.edge(alternative)
            while let present(lb) = sv.pop() { builder.locals.push(take lb) }
            builder.close(Terminator.Jump(take to_alt))
            builder.enter(cont)
            builder.work.push(Work.IfClause(id, cond_id, position + 1u32, end, alternative, joined, mark))
            return
        }
    }
    let fact_opt = expressions.expression(clause)
    let value = try builder.pop_value(at)
    let missed = nested_miss_edge(mut builder, present(alternative), mark, at)
    let alt_target = missed.block
    if let present(fact) = fact_opt, let present(Binding.OptionalPattern(binding_index)) = fact.binding {
        let pat_node = parsed.nodes[child(parsed, cnode, 0usize).index as usize]
        let sub_opt = if pat_node.children.end - pat_node.children.begin >= 2u32 {
            let sub = child(parsed, pat_node, 1usize)
            if parsed.nodes[sub.index as usize].kind.is(NodeKind.PatternTuple) ||
                (if let present(sf) = expressions.expression(sub), let present(Binding.TuplePattern) = sf.binding { true } else { false }) { present(sub) } else { none }
        } else { none }
        if let present((prod, acc)) = builder.types.optional_cell_of(value.value_type), let PointerAccess.Mut = acc {
            let matched = builder.continuation(none, at, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
            let taken = builder.edge(matched)
            builder.close(Terminator.BranchOptionalCell(prod, value.slot, take taken, take missed))
            builder.enter(matched, 1usize)
            let data = try builder.pop_value(at)
            // Bind the payload's sub-pattern too, as lower_if_optional does; otherwise names in
            // `let present((a, b, _)) = owned` are never bound.
            if let present(sub) = sub_opt {
                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
            } else if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
            else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(alternative), mark, present(id))
            }
        } else if let present(access) = builder.types.byte_slice_pointer_of(value.value_type) {
            let ptr_ty = mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
            let ptr_dt = builder.types.thin_pointer(ptr_ty)
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, value.slot)), ptr_dt, at)
            let raw_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, at)
            let null_ptr = try builder.pop_value(at)
            builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, at)
            let is_non_null = try builder.pop_value(at)
            let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            let matched = builder.continuation(none, at, false, alloc.vec.from_array([slice_ty]))
            builder.emit_value(Operation.RawToByteSlice(value.slot), slice_ty, at)
            let view_v = try builder.pop_value(at)
            let base_e = builder.edge(matched)
            var full = alloc.vec.from_array([view_v.slot])
            for ex in base_e.arguments.as_slice() { full.push(ex) }
            builder.close(Terminator.Branch(is_non_null.slot, Edge(matched, take full), take missed))
            builder.enter(matched, 1usize)
            let data = try builder.pop_value(at)
            if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
            else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(alternative), mark, present(id))
            }
        } else if let present(payload) = builder.types.optional_payload_of(value.value_type) {
            let pay_ty = builder.types.copy_value_type(payload)
            if let present(source_root) = value.root {
                let dest = builder.new_root(pay_ty)
                let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                let matched = builder.continuation(none, at)
                let taken = builder.edge(matched)
                builder.close(Terminator.SwitchOwnedOptional(payload, source_root, dest_root, take taken, take missed))
                builder.enter(matched)
                if let present(sub) = sub_opt {
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, dest, present(alternative), mark, present(id))
                } else if let present(index) = binding_index {
                    try builder.bind(expressions, index, dest, at)
                } else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), dest, present(alternative), mark, present(id))
                } else { builder.drop_value(dest, at) }
            } else {
                let matched = builder.continuation(present(pay_ty), at)
                let taken = builder.edge(matched)
                builder.close(Terminator.SwitchOptional(payload, value.slot, take taken, take missed))
                builder.enter(matched)
                let data = try builder.pop_value(at)
                if let present(sub) = sub_opt {
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
                } else if let present(index) = binding_index {
                    let stored = if data.root.is_none() && expressions.local_is_addressed(index) && builder.types.stored_type(data.value_type).is_none() && builder.types.as_place(data.value_type).is_present() {
                        try builder.address(data, at)
                        try builder.pop_value(at)
                    } else { data }
                    try builder.bind(expressions, index, stored, at)
                }
                else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(alternative), mark, present(id))
                }
            }
        } else { throw LoweringError.Inconsistent(at) }
    } else if let present(fact) = fact_opt, let present(Binding.TaggedPattern(alternate, binding_index)) = fact.binding {
        let present(outcome) = builder.types.outcome_of(value.value_type) else { throw LoweringError.Inconsistent(at) }
        let pat_node = parsed.nodes[child(parsed, cnode, 0usize).index as usize]
        let sub_opt = if pat_node.children.end - pat_node.children.begin >= 2u32 {
            let sub = child(parsed, pat_node, 1usize)
            if parsed.nodes[sub.index as usize].kind.is(NodeKind.PatternTuple) ||
                (if let present(sf) = expressions.expression(sub), let present(Binding.TuplePattern) = sf.binding { true } else { false }) { present(sub) } else { none }
        } else { none }
        let pay_ty = if alternate { builder.types.effect_value_type(outcome.err) } else { builder.types.effect_value_type(outcome.ok) }
        let unmatch_ty = if alternate { builder.types.effect_value_type(outcome.ok) } else { builder.types.effect_value_type(outcome.err) }
        if let present(source_root) = value.root {
            let ok_ty = builder.types.effect_value_type(outcome.ok)
            let err_ty = builder.types.effect_value_type(outcome.err)
            let ok_root = if owns_value(checked, builder.types, ok_ty) { builder.new_root(ok_ty).root } else { none }
            let err_root = if owns_value(checked, builder.types, err_ty) { builder.new_root(err_ty).root } else { none }
            let matched_root = if alternate { err_root } else { ok_root }
            let missed_root = if alternate { ok_root } else { err_root }
            let matched = builder.continuation(if matched_root.is_present() { none } else { present(pay_ty) }, at)
            let taken = builder.edge(matched)
            let miss_wrap = builder.continuation(if missed_root.is_present() { none } else { present(unmatch_ty) }, at)
            let miss_edge = builder.edge(miss_wrap)
            if alternate {
                builder.close(Terminator.SwitchOwnedOutcome(outcome, source_root, ok_root, err_root, take miss_edge, take taken))
            } else {
                builder.close(Terminator.SwitchOwnedOutcome(outcome, source_root, ok_root, err_root, take taken, take miss_edge))
            }
            builder.enter(miss_wrap)
            if let present(mr) = missed_root {
                builder.drop_value(Value(0usize, unmatch_ty, present(mr)), at)
            } else {
                let _ = try builder.pop_value(at)
            }
            let to_alt = nested_miss_edge(mut builder, present(alternative), mark, at)
            builder.close(Terminator.Jump(take to_alt))
            builder.enter(matched)
            let data = if let present(mr) = matched_root { Value(0usize, pay_ty, present(mr)) } else { try builder.pop_value(at) }
            if let present(sub) = sub_opt {
                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
            } else if let present(index) = binding_index {
                try builder.bind(expressions, index, data, at)
            } else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(alternative), mark, present(id))
            } else { builder.drop_value(data, at) }
        } else {
            let matched = builder.continuation(present(pay_ty), at)
            let taken = builder.edge(matched)
            let miss_wrap = builder.continuation(present(unmatch_ty), at)
            let miss_edge = builder.edge(miss_wrap)
            if alternate {
                builder.close(Terminator.SwitchOutcome(outcome, value.slot, take miss_edge, take taken))
            } else {
                builder.close(Terminator.SwitchOutcome(outcome, value.slot, take taken, take miss_edge))
            }
            builder.enter(miss_wrap)
            let _ = try builder.pop_value(at)
            let to_alt = nested_miss_edge(mut builder, present(alternative), mark, at)
            builder.close(Terminator.Jump(take to_alt))
            builder.enter(matched)
            let data = try builder.pop_value(at)
            if let present(sub) = sub_opt {
                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
            } else if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
            else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(alternative), mark, present(id))
            }
        }
    } else if cnode.kind.is(NodeKind.Condition) {
        let pat = child(parsed, cnode, 0usize)
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pat, value, present(alternative), mark, present(id))
    } else {
        let next = builder.continuation(none, at)
        let taken = builder.edge(next)
        builder.close(Terminator.Branch(value.slot, take taken, take missed))
        builder.enter(next)
    }
    let _ = alt_target
    builder.work.push(Work.IfClause(id, cond_id, position + 1u32, end, alternative, joined, mark))
}

fn decode_utf8_cont_byte<region r>(mut builder: Builder<region r>, base_slot: usize, index_slot: usize, offset: usize, at: Span): Value throws LoweringError {
    builder.emit(Operation.Integer(Scalar.Usize, offset as u128), Scalar.Usize, at)
    let off_v = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, index_slot, off_v.slot), Scalar.Usize, at)
    let byte_idx = try builder.pop_value(at)
    builder.emit_value(Operation.SliceIndex(base_slot, byte_idx.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
    let b_u8 = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.U8, Scalar.U32, b_u8.slot), Scalar.U32, at)
    let b_u32 = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.U32, 0x3fu128), Scalar.U32, at)
    let mask = try builder.pop_value(at)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, b_u32.slot, mask.slot), Scalar.U32, at)
    try builder.pop_value(at)
}

fn emit_utf8_char_done<region r>(mut builder: Builder<region r>, cp_u32: Value, index_slot: usize, step: usize, keep_values: usize, utf8_done: usize, at: Span): Unit throws LoweringError {
    builder.emit_value(Operation.Ext(ExtOp.make(3u8, DataType.from_scalar(Scalar.Char), cp_u32.slot)), DataType.from_scalar(Scalar.Char), at)
    let ch_val = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, step as u128), Scalar.Usize, at)
    let step_v = try builder.pop_value(at)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, index_slot, step_v.slot), Scalar.Usize, at)
    let next_idx = try builder.pop_value(at)
    builder.values.truncate(keep_values)
    let base_e = builder.edge(utf8_done)
    var args = alloc.vec.from_array([ch_val.slot, next_idx.slot])
    for ex in base_e.arguments.as_slice() { args.push(ex) }
    builder.close(Terminator.Jump(Edge(utf8_done, take args)))
}

pub parent fn lower_for_start<region r>(mut builder: Builder<region r>, read sources: List<SourceModule>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, range_id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let range = parsed.nodes[range_id.index as usize]
    let at = item.span
    var slice_elem: DataType? = none
    var list_elem: DataType? = none
    var list_elem_mut = false
    var map_iter: (DataType, Value)? = none
    var text_iter = false
    var set_iter = false
    var base_opt: Value? = if range.kind.is(NodeKind.Range) { none } else { present(try builder.pop_value(at)) }
    if let present(base) = base_opt, let present(iter_id) = if let present((p, _)) = builder.types.product_place(base.value_type) { present(p) } else if let present(p) = builder.types.product_of(base.value_type) { present(p) } else if let present((p, _)) = builder.types.region_product_of(base.value_type) { present(p) } else { none } {
        let iprod = read checked[iter_id.module_index].products[iter_id.index]
        let is_list = iprod.name.as_slice() == b"List" && iprod.fields.len() == 4usize &&
            iprod.fields[0usize].name.as_slice() == b"ptr" && iprod.fields[1usize].name.as_slice() == b"len" &&
            iprod.fields[2usize].name.as_slice() == b"cap" && iprod.fields[3usize].name.as_slice() == b"a" &&
            builder.types.field_pointer_of(iprod.fields[0usize].field_type).is_present()
        let is_map = !iprod.fields.is_empty() && (if let FieldType.Store(ft0) = iprod.fields[0usize].field_type,
            let present(tbl_id) = builder.types.product_of(DataType.Store(ft0)),
            checked[tbl_id.module_index].products[tbl_id.index].fields.len() >= 3usize,
            let present(tpt0) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type),
            let Pointee.Product(_) = tpt0.pointee,
            let present(tpt1) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type),
            let Pointee.Scalar(Scalar.U8) = tpt1.pointee { true } else { false })
        let is_set = !iprod.fields.is_empty() && (if let FieldType.Store(ft0) = iprod.fields[0usize].field_type,
            let present(inner_map_id) = builder.types.product_of(DataType.Store(ft0)),
            !checked[inner_map_id.module_index].products[inner_map_id.index].fields.is_empty(),
            let FieldType.Store(ift0) = checked[inner_map_id.module_index].products[inner_map_id.index].fields[0usize].field_type,
            let present(tbl_id) = builder.types.product_of(DataType.Store(ift0)),
            checked[tbl_id.module_index].products[tbl_id.index].fields.len() >= 3usize,
            let present(tpt0) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type),
            let Pointee.Product(_) = tpt0.pointee,
            let present(tpt1) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type),
            let Pointee.Scalar(Scalar.U8) = tpt1.pointee { true } else { false })
        let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
        let has_witness = match fact.binding {
            present(Binding.IteratorLoop(_, _) | Binding.IterableLoop(_, _, _)) => true,
            _ => false
        }
        if has_witness || (!is_list && !is_map && !is_set) {
            let body_id = parsed.children[(item.children.end - 1u32) as usize]
            let offset = if frontend.loop_label(parsed, item).is_present() { 1usize } else { 0usize }
            let pat_id = child(parsed, item, offset)
            let (make_opt, iterator): (FunctionId?, (FunctionId, mettle_types.CopyPayload)?) = match fact.binding {
                present(Binding.IterableLoop(make_fn, next, _)) => {
                    let present(payload) = builder.types.optional_payload_of(checked[next.module_index].functions[next.index].result) else { throw LoweringError.Inconsistent(at) }
                    (present(FunctionId(make_fn.module_index, make_fn.index)), present((FunctionId(next.module_index, next.index), payload)))
                },
                present(Binding.IteratorLoop(next, _)) => {
                    let present(payload) = builder.types.optional_payload_of(checked[next.module_index].functions[next.index].result) else { throw LoweringError.Inconsistent(at) }
                    (none, present((FunctionId(next.module_index, next.index), payload)))
                },
                _ => (none, find_iterator_next(sources, checked, builder.types, iter_id))
            }
            if let present((next_fn, payload)) = iterator {
                var iter_base = base
                var borrow_base_root: usize? = none
                if let present(make_fn) = make_opt {
                    let make_sig = read checked[make_fn.module_index].functions[make_fn.index]
                    let make_param = make_sig.parameters[0usize]
                    let make_arg = if builder.types.mut_product_place(make_param).is_present() {
                        if let present(br) = base.root { borrow_base_root = present(br) }
                        if builder.types.mut_product_place(base.value_type).is_present() { base }
                        else if base.root.is_present() { try builder.read_value(base, at, true) }
                        else {
                            try builder.address(base, at)
                            try builder.pop_value(at)
                        }
                    } else if builder.types.product_place(make_param).is_present() {
                        if let present(br) = base.root { borrow_base_root = present(br) }
                        if builder.types.product_place(base.value_type).is_present() { base }
                        else if base.root.is_present() { try builder.read_value(base, at, false) }
                        else {
                            try builder.address(base, at)
                            try builder.pop_value(at)
                        }
                    } else {
                        try builder.take_value(base, at)
                    }
                    var iter_res = make_sig.result
                    if builder.types.region_parameter_of(iter_res) == present(0usize) {
                        var backing = if let present(b) = builder.types.region_backing_of(make_arg.value_type), !b.is(SliceBacking.Anonymous) { b } else { SliceBacking.Anonymous }
                        if backing.is(SliceBacking.Anonymous) {
                            let cur_block = read builder.blocks[builder.current]
                            let nparams = cur_block.parameters.len()
                            var cursor = make_arg.slot
                            while cursor < nparams + cur_block.instructions.len() {
                                if cursor < nparams {
                                    if let present(b) = builder.types.region_backing_of(cur_block.parameters[cursor]), !b.is(SliceBacking.Anonymous) {
                                        backing = b
                                    }
                                    break
                                }
                                match read cur_block.instructions[cursor - nparams].operation {
                                    Operation.Parameter(pidx) => {
                                        if cursor != make_arg.slot || builder.types.is_receiver_borrow(make_arg.value_type) || builder.types.mut_product_place(make_arg.value_type).is_present() {
                                            backing = SliceBacking.Parameter(pidx)
                                        }
                                        break
                                    },
                                    Operation.ProjectStorage(_, _, base_slot) | Operation.ProjectOptionalField(_, _, _, base_slot) | Operation.ProjectByteTail(_, base_slot) | Operation.TextBytes(base_slot) => {
                                        if base_slot >= cursor { break }
                                        cursor = base_slot
                                    },
                                    Operation.Ext(ext) => {
                                        if ext.kind != 3u8 || ext.a >= cursor { break }
                                        cursor = ext.a
                                    },
                                    Operation.Call(call_target, call_args) => {
                                        let callee_sig = read checked[call_target.module_index].functions[call_target.index]
                                        if !builder.types.is_receiver_borrow(callee_sig.result) { break }
                                        let source = if let present(src) = callee_sig.result_source { src } else { 0usize }
                                        if source >= call_args.len() || call_args[source] >= cursor { break }
                                        cursor = call_args[source]
                                    },
                                    _ => { break }
                                }
                            }
                        }
                        if let present(resolved) = builder.types.with_backing(iter_res, backing) { iter_res = resolved }
                    }
                    builder.emit_value(Operation.Call(make_fn, alloc.vec.from_array([make_arg.slot])), iter_res, at)
                    if owns_value(checked, builder.types, iter_res) { try builder.protect(iter_res, at) }
                    iter_base = try builder.pop_value(at)
                }
                let iter_place = if let present(_) = builder.types.mut_product_place(iter_base.value_type) { iter_base }
                    else if iter_base.root.is_present() { try builder.read_value(iter_base, at, true) }
                    else {
                        try builder.address(iter_base, at)
                        try builder.pop_value(at)
                    }
                let locals = builder.locals.len()
                let pending = builder.values.len()
                let exit = builder.continuation(none, at)
                builder.values.push(iter_place)
                let header = builder.continuation(none, at)
                let frame = LoopFrame(id.index, header, present(exit), locals, pending, false, 1usize, present(header), builder.owned.len())
                let entry_e = builder.edge(header)
                builder.close(Terminator.Jump(take entry_e))
                builder.enter(header)
                let cur_iter = builder.values[pending]
                let opt_ty = builder.types.optional_data(payload)
                builder.emit_value(Operation.Call(next_fn, alloc.vec.from_array([cur_iter.slot])), opt_ty, at)
                if owns_value(checked, builder.types, opt_ty) { try builder.protect(opt_ty, at) }
                let next_opt = try builder.pop_value(at)
                let exit_edge = try builder.loop_edge(exit, frame, pending, none, at)
                builder.loops.push(frame)
                let elem_val = if let present(src_root) = next_opt.root {
                    let dest = builder.new_root(builder.types.copy_value_type(payload))
                    let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                    let run_body = builder.continuation(none, at)
                    let body_edge = builder.edge(run_body)
                    builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take body_edge, take exit_edge))
                    builder.enter(run_body)
                    dest
                } else {
                    let run_body = builder.continuation(present(builder.types.copy_value_type(payload)), at)
                    let body_edge = builder.edge(run_body)
                    builder.close(Terminator.SwitchOptional(payload, next_opt.slot, take body_edge, take exit_edge))
                    builder.enter(run_body)
                    try builder.pop_value(at)
                }
                let binding = match fact.binding {
                    present(Binding.IterableLoop(_, _, loop_slot)) => loop_slot,
                    present(Binding.IteratorLoop(_, loop_slot)) => loop_slot,
                    present(Binding.Local(slot)) => present(slot),
                    _ => none
                }
                if let present(slot) = binding {
                    var v = elem_val
                    if expressions.local_is_addressed(slot) && v.root.is_none() && builder.types.stored_type(v.value_type).is_none() && builder.types.as_place(v.value_type).is_present() {
                        try builder.address(v, at)
                        v = try builder.pop_value(at)
                    }
                    try builder.bind(expressions, slot, v, at)
                } else if parsed.nodes[pat_id.index as usize].kind.is(NodeKind.PatternTuple) {
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, pat_id, elem_val)
                } else if elem_val.root.is_present() {
                    builder.drop_value(elem_val, at)
                }
                if let present(br) = borrow_base_root {
                    var in_local = false
                    for lb in builder.locals.as_slice() {
                        if lb.value.root == present(br) { in_local = true; break }
                    }
                    if !in_local { builder.work.push(Work.DropRoot(br, at)) }
                }
                if let present(br) = iter_base.root {
                    var in_local = false
                    for lb in builder.locals.as_slice() {
                        if lb.value.root == present(br) { in_local = true; break }
                    }
                    if !in_local { builder.work.push(Work.DropRoot(br, at)) }
                }
                builder.work.push(Work.LoopEnd(at))
                builder.work.push(Work.ContinueLoop(at))
                builder.work.push(Work.Discard(at))
                builder.work.push(Work.LeaveScope(locals, at))
                builder.work.push(Work.Evaluate(body_id))
                return
            }
            let is_place = builder.types.stored_type(base.value_type).is_present()
            let resolve_slots_bkt = if let present(Binding.Local(for_slot)) = fact.binding {
                if let present(bt) = find_local_type_in_subtree(mut builder.types, parsed, expressions, body_id, for_slot) { present(bt) }
                else if let present(vt) = value_type(mut builder.types, fact), !vt.is_scalar(Scalar.Unit) { present(vt) }
                else { none }
            } else { none }
            let set_keys_info: (ProductId, ProductId, ProductId, ProductId?, bool)? = {
                if iprod.fields.len() == 1usize, let FieldType.Store(ft0) = iprod.fields[0usize].field_type,
                    let present(f0) = builder.types.product_of(DataType.Store(ft0)) {
                    let p0 = read checked[f0.module_index].products[f0.index]
                    let pair_opt: (ProductId, ProductId, ProductId?)? = if p0.fields.len() >= 3usize,
                        let FieldType.Store(p0ft0) = p0.fields[0usize].field_type,
                        let present(CopyPayload.Product(slots_id) | CopyPayload.ReadProduct(slots_id)) = builder.types.optional_payload_of(DataType.Store(p0ft0)) {
                        present((f0, slots_id, none))
                    } else if p0.fields.len() == 1usize, let FieldType.Store(p0ft0) = p0.fields[0usize].field_type,
                        let present(f1) = builder.types.product_of(DataType.Store(p0ft0)) {
                        let p1 = read checked[f1.module_index].products[f1.index]
                        if p1.fields.len() >= 3usize,
                            let FieldType.Store(p1ft0) = p1.fields[0usize].field_type,
                            let present(CopyPayload.Product(slots_id) | CopyPayload.ReadProduct(slots_id)) = builder.types.optional_payload_of(DataType.Store(p1ft0)) {
                            present((f1, slots_id, present(f0)))
                        } else { none }
                    } else { none }
                    if let present((inner_f, slots_id, mid_opt)) = pair_opt {
                        let sfields = read checked[slots_id.module_index].products[slots_id.index].fields
                        if sfields.len() >= 3usize,
                            let present(spt0) = builder.types.field_pointer_of(sfields[0usize].field_type),
                            let Pointee.Product(bkt_id) = spt0.pointee {
                            present((inner_f, slots_id, bkt_id, mid_opt, false))
                        } else if sfields.len() == 2usize,
                            let present((Pointee.Product(mu_id), SliceBacking.Parameter(_))) = builder.types.field_slice_of(sfields[0usize].field_type) {
                            let bkt_id = if !checked[mu_id.module_index].products[mu_id.index].fields.is_empty(),
                                let FieldType.Store(muft0) = checked[mu_id.module_index].products[mu_id.index].fields[0usize].field_type,
                                let present(inner_bkt) = builder.types.product_of(DataType.Store(muft0)) {
                                inner_bkt
                            } else { mu_id }
                            present((inner_f, slots_id, bkt_id, mid_opt, true))
                        } else if sfields.len() == 2usize,
                            ({
                                let sft0 = sfields[0usize].field_type.id()
                                builder.types.byte_slice_pointer_of(DataType.Store(sft0)).is_present() ||
                                    (if let present((Pointee.Scalar(Scalar.U8), SliceBacking.Parameter(_))) = builder.types.field_slice_of(sfields[0usize].field_type) { true } else { false })
                            }),
                            let present(want_key) = resolve_slots_bkt {
                            let norm_key = if let present(tp) = builder.types.pointer_of(want_key) { builder.types.pointee_value_type(tp.pointee) } else { match want_key {
                                _ => builder.types.stored_type(want_key).or(want_key),
                            } }
                            let mod_prods = read checked[slots_id.module_index].products
                            var matched_bkt: ProductId? = none
                            for pi in 0usize..mod_prods.len() {
                                let cand = read mod_prods[pi]
                                if cand.name.as_slice() != b"Bucket" || cand.fields.len() != 2usize { continue }
                                if let success(kdt) = capture field_data_type(mut builder.types, cand.fields[0usize].field_type, at), kdt.is(norm_key) {
                                    let cid = ProductId(slots_id.module_index, pi)
                                    let cft1 = cand.fields[1usize].field_type.id()
                                    if DataType.Store(cft1).is_scalar(Scalar.Unit) {
                                        matched_bkt = present(cid)
                                        break
                                    }
                                }
                            }
                            if let present(bkt_id) = matched_bkt {
                                present((inner_f, slots_id, bkt_id, mid_opt, true))
                            } else { none }
                        } else { none }
                    } else { none }
                } else { none }
            }
            if let present((inner_iter_id, slots_id, bkt_id, mid_wrap, slice_slots)) = set_keys_info {
                var cur_v = if let present((rp, _)) = builder.types.region_product_of(base.value_type) {
                    let place_ty = builder.types.place(Pointee.Product(rp), PointerAccess.Read)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, at)
                    let pl = try builder.pop_value(at)
                    let first_id = if let present(mw) = mid_wrap { mw } else { inner_iter_id }
                    builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), builder.types.product_data(first_id), at)
                    try builder.pop_value(at)
                } else if is_place || base.root.is_present() {
                    let pl = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                    let first_id = if let present(mw) = mid_wrap { mw } else { inner_iter_id }
                    builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), builder.types.product_data(first_id), at)
                    try builder.pop_value(at)
                } else {
                    let first_id = if let present(mw) = mid_wrap { mw } else { inner_iter_id }
                    builder.emit_value(Operation.Project(iter_id, 0usize, base.slot), builder.types.product_data(first_id), at)
                    try builder.pop_value(at)
                }
                if let present(mw) = mid_wrap {
                    builder.emit_value(Operation.Project(mw, 0usize, cur_v.slot), builder.types.product_data(inner_iter_id), at)
                    cur_v = try builder.pop_value(at)
                }
                let inner_v = cur_v
                let slots_opt_ty = builder.types.optional_data(CopyPayload.Product(slots_id))
                builder.emit_value(Operation.Project(inner_iter_id, 0usize, inner_v.slot), slots_opt_ty, at)
                let items_opt = try builder.pop_value(at)
                let locals = builder.locals.len()
                let pending = builder.values.len()
                let exit = builder.continuation(none, at)
                let has_slots = builder.continuation(present(builder.types.product_data(slots_id)), at)
                let yes_e = builder.edge(has_slots)
                let no_e = builder.edge(exit)
                builder.close(Terminator.SwitchOptional(CopyPayload.Product(slots_id), items_opt.slot, take yes_e, take no_e))
                builder.enter(has_slots)
                let slots_v = try builder.pop_value(at)
                let (ptr_val, ctrl_val, cap_val) = if slice_slots {
                    let items_dt = try field_data_type(mut builder.types, checked[slots_id.module_index].products[slots_id.index].fields[0usize].field_type, at)
                    let ctrl_dt = try field_data_type(mut builder.types, checked[slots_id.module_index].products[slots_id.index].fields[1usize].field_type, at)
                    builder.emit_value(Operation.Project(slots_id, 0usize, slots_v.slot), items_dt, at)
                    let items_sl = try builder.pop_value(at)
                    builder.emit_value(Operation.Project(slots_id, 1usize, slots_v.slot), ctrl_dt, at)
                    let ctrl_sl = try builder.pop_value(at)
                    let bkt_ptr_ty = builder.types.thin_pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Product(bkt_id)))
                    let ctrl_ptr_ty = builder.types.thin_pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
                    builder.emit_value(Operation.Ext(ExtOp.make(25u8, bkt_ptr_ty, items_sl.slot)), bkt_ptr_ty, at)
                    let pv = try builder.pop_value(at)
                    builder.emit_value(Operation.Ext(ExtOp.make(25u8, ctrl_ptr_ty, ctrl_sl.slot)), ctrl_ptr_ty, at)
                    let cv = try builder.pop_value(at)
                    let ctrl_len_slot = if builder.types.byte_slice_pointer_of(ctrl_sl.value_type).is_present() {
                        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        builder.emit_value(Operation.RawToByteSlice(ctrl_sl.slot), slice_ty, at)
                        (try builder.pop_value(at)).slot
                    } else { ctrl_sl.slot }
                    builder.emit(Operation.SliceLength(ctrl_len_slot), Scalar.Usize, at)
                    let cp = try builder.pop_value(at)
                    (pv, cv, cp)
                } else {
                    let ptr_dt = try field_data_type(mut builder.types, checked[slots_id.module_index].products[slots_id.index].fields[0usize].field_type, at)
                    let ctrl_dt = try field_data_type(mut builder.types, checked[slots_id.module_index].products[slots_id.index].fields[1usize].field_type, at)
                    builder.emit_value(Operation.Project(slots_id, 0usize, slots_v.slot), ptr_dt, at)
                    let pv = try builder.pop_value(at)
                    builder.emit_value(Operation.Project(slots_id, 1usize, slots_v.slot), ctrl_dt, at)
                    let cv = try builder.pop_value(at)
                    builder.emit_value(Operation.Project(slots_id, 2usize, slots_v.slot), DataType.from_scalar(Scalar.Usize), at)
                    let cp = try builder.pop_value(at)
                    (pv, cv, cp)
                }
                builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                let zero_v = try builder.pop_value(at)
                builder.values.push(zero_v)
                builder.values.push(cap_val)
                builder.values.push(ptr_val)
                builder.values.push(ctrl_val)
                let header = builder.continuation(none, at)
                let frame = LoopFrame(id.index, header, present(exit), locals, pending, false, 4usize, none, builder.owned.len())
                let entry_e = builder.edge(header)
                builder.close(Terminator.Jump(take entry_e))
                builder.enter(header)
                let cur_i = builder.values[pending]
                let end_c = builder.values[pending + 1usize]
                builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, end_c.slot), Scalar.Bool, at)
                let cond = try builder.pop_value(at)
                let run_body = builder.continuation(none, at)
                let body_edge = builder.edge(run_body)
                let exit_edge = try builder.loop_edge(exit, frame, pending, none, at)
                builder.loops.push(frame)
                builder.close(Terminator.Branch(cond.slot, take body_edge, take exit_edge))
                builder.enter(run_body)
                let idx = builder.values[pending]
                let cptr = builder.values[pending + 3usize]
                builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), cptr.slot, idx.slot)), cptr.value_type, at)
                let cp = try builder.pop_value(at)
                builder.emit(Operation.Ext(ExtOp.make(5u8, DataType.from_scalar(Scalar.U8), cp.slot)), Scalar.U8, at)
                let cv = try builder.pop_value(at)
                builder.emit(Operation.Integer(Scalar.U8, 128u128), Scalar.U8, at)
                let lim = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Less, Scalar.U8, cv.slot, lim.slot), Scalar.Bool, at)
                let occ = try builder.pop_value(at)
                let hit = builder.continuation(none, at)
                let skip = builder.continuation(none, at)
                let hy = builder.edge(hit)
                let hn = builder.edge(skip)
                builder.close(Terminator.Branch(occ.slot, take hy, take hn))
                builder.enter(skip)
                try builder.continue_loop(builder.loops.len() - 1usize, at)
                builder.enter(hit)
                if let present(Binding.Local(slot)) = fact.binding {
                    let pv = builder.values[pending + 2usize]
                    let ci = builder.values[pending]
                    builder.emit_value(Operation.Ext(ExtOp.make(4u8, builder.types.product_data(bkt_id), pv.slot, ci.slot)), pv.value_type, at)
                    let eptr = try builder.pop_value(at)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, builder.types.place(Pointee.Product(bkt_id), PointerAccess.Read), eptr.slot)), builder.types.place(Pointee.Product(bkt_id), PointerAccess.Read), at)
                    let bkt_val = try builder.pop_value(at)
                    let key_ft = checked[bkt_id.module_index].products[bkt_id.index].fields[0usize].field_type
                    let key_dt = try field_data_type(mut builder.types, key_ft, at)
                    var bound_val = if owns_value(checked, builder.types, key_dt), let present(kp) = builder.types.as_read_place(key_dt) {
                        builder.emit_value(Operation.ProjectStorage(bkt_id, 0usize, bkt_val.slot), kp, at)
                        try builder.pop_value(at)
                    } else {
                        builder.emit_value(Operation.LoadField(bkt_id, 0usize, bkt_val.slot), key_dt, at)
                        try builder.pop_value(at)
                    }
                    if expressions.local_is_addressed(slot) && bound_val.root.is_none() && builder.types.stored_type(bound_val.value_type).is_none() && builder.types.as_place(bound_val.value_type).is_present() {
                        try builder.address(bound_val, at)
                        bound_val = try builder.pop_value(at)
                    }
                    try builder.bind(expressions, slot, bound_val, at)
                }
                if let present(br) = base.root {
                    var in_local = false
                    for lb in builder.locals.as_slice() {
                        if lb.value.root == present(br) { in_local = true; break }
                    }
                    if !in_local { builder.work.push(Work.DropRoot(br, at)) }
                }
                builder.work.push(Work.LoopEnd(at))
                builder.work.push(Work.ForStep(at, false))
                builder.work.push(Work.ContinueLoop(at))
                builder.work.push(Work.Discard(at))
                builder.work.push(Work.LeaveScope(locals, at))
                builder.work.push(Work.Evaluate(body_id))
                return
            }
            if iprod.name.as_slice() == b"Iter" || iprod.name.as_slice() == b"SplitPaths" {
                let is_split = iprod.name.as_slice() == b"SplitPaths"
                let raw_bytes = if is_split {
                    let p_dt = try field_data_type(mut builder.types, iprod.fields[0usize].field_type, at)
                    let p_val = if let present((rp, _)) = builder.types.region_product_of(base.value_type) {
                        let place_ty = builder.types.place(Pointee.Product(rp), PointerAccess.Read)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, at)
                        let pl = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), p_dt, at)
                        try builder.pop_value(at)
                    } else if is_place || base.root.is_present() {
                        let pl = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                        builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), p_dt, at)
                        try builder.pop_value(at)
                    } else {
                        builder.emit_value(Operation.Project(iter_id, 0usize, base.slot), p_dt, at)
                        try builder.pop_value(at)
                    }
                    if let present(os_id) = builder.types.read_byte_product_of(p_val.value_type) {
                        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        builder.emit_value(Operation.ProjectByteTail(os_id, p_val.slot), slice_ty, at)
                        try builder.pop_value(at)
                    } else if let present(pt) = builder.types.pointer_of(p_val.value_type), let Pointee.Product(os_id) = pt.pointee {
                        let rbp_ty = builder.types.read_byte_product(os_id)
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, rbp_ty, p_val.slot)), rbp_ty, at)
                        let rbp = try builder.pop_value(at)
                        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        builder.emit_value(Operation.ProjectByteTail(os_id, rbp.slot), slice_ty, at)
                        try builder.pop_value(at)
                    } else if let present(_) = builder.types.pointer_of(p_val.value_type) {
                        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, slice_ty, p_val.slot)), slice_ty, at)
                        try builder.pop_value(at)
                    } else { p_val }
                } else {
                    let cft0 = iprod.fields[0usize].field_type.id()
                    let present(comp_id) = builder.types.product_of(DataType.Store(cft0)) else { throw LoweringError.Inconsistent(range.span) }
                    let comp_v = if let present((rp, _)) = builder.types.region_product_of(base.value_type) {
                        let place_ty = builder.types.place(Pointee.Product(rp), PointerAccess.Read)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, at)
                        let pl = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), builder.types.product_data(comp_id), at)
                        try builder.pop_value(at)
                    } else if is_place || base.root.is_present() {
                        let pl = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                        builder.emit_value(Operation.LoadField(iter_id, 0usize, pl.slot), builder.types.product_data(comp_id), at)
                        try builder.pop_value(at)
                    } else {
                        builder.emit_value(Operation.Project(iter_id, 0usize, base.slot), builder.types.product_data(comp_id), at)
                        try builder.pop_value(at)
                    }
                    let p_dt = try field_data_type(mut builder.types, checked[comp_id.module_index].products[comp_id.index].fields[0usize].field_type, at)
                    builder.emit_value(Operation.Project(comp_id, 0usize, comp_v.slot), p_dt, at)
                    let path_v = try builder.pop_value(at)
                    if let present(path_id) = builder.types.read_byte_product_of(path_v.value_type) {
                        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        builder.emit_value(Operation.ProjectByteTail(path_id, path_v.slot), slice_ty, at)
                        try builder.pop_value(at)
                    } else if let present(pt) = builder.types.pointer_of(path_v.value_type), let Pointee.Product(path_id) = pt.pointee {
                        let rbp_ty = builder.types.read_byte_product(path_id)
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, rbp_ty, path_v.slot)), rbp_ty, at)
                        let rbp = try builder.pop_value(at)
                        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        builder.emit_value(Operation.ProjectByteTail(path_id, rbp.slot), slice_ty, at)
                        try builder.pop_value(at)
                    } else if let present(_) = builder.types.pointer_of(path_v.value_type) {
                        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, slice_ty, path_v.slot)), slice_ty, at)
                        try builder.pop_value(at)
                    } else { path_v }
                }
                let sep: u8 = if is_split { b':' } else { b'/' }
                let target_prod = if is_split { find_product_by_name(checked, b"PathBuf") } else { find_product_by_name(checked, b"OsStr") }
                builder.emit(Operation.SliceLength(raw_bytes.slot), Scalar.Usize, at)
                let total_len = try builder.pop_value(at)
                let (start_i, init_finished) = if is_split && iprod.fields.len() >= 3usize {
                    let s_val = if let present((rp, _)) = builder.types.region_product_of(base.value_type) {
                        let place_ty = builder.types.place(Pointee.Product(rp), PointerAccess.Read)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, at)
                        let pl = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(iter_id, 1usize, pl.slot), DataType.from_scalar(Scalar.Usize), at)
                        try builder.pop_value(at)
                    } else if is_place || base.root.is_present() {
                        let pl = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                        builder.emit_value(Operation.LoadField(iter_id, 1usize, pl.slot), DataType.from_scalar(Scalar.Usize), at)
                        try builder.pop_value(at)
                    } else {
                        builder.emit_value(Operation.Project(iter_id, 1usize, base.slot), DataType.from_scalar(Scalar.Usize), at)
                        try builder.pop_value(at)
                    }
                    let f_val = if let present((rp, _)) = builder.types.region_product_of(base.value_type) {
                        let place_ty = builder.types.place(Pointee.Product(rp), PointerAccess.Read)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, at)
                        let pl = try builder.pop_value(at)
                        builder.emit_value(Operation.LoadField(iter_id, 2usize, pl.slot), DataType.from_scalar(Scalar.Bool), at)
                        try builder.pop_value(at)
                    } else if is_place || base.root.is_present() {
                        let pl = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
                        builder.emit_value(Operation.LoadField(iter_id, 2usize, pl.slot), DataType.from_scalar(Scalar.Bool), at)
                        try builder.pop_value(at)
                    } else {
                        builder.emit_value(Operation.Project(iter_id, 2usize, base.slot), DataType.from_scalar(Scalar.Bool), at)
                        try builder.pop_value(at)
                    }
                    (s_val, present(f_val))
                } else {
                    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                    (try builder.pop_value(at), none)
                }
                let locals = builder.locals.len()
                let pending = builder.values.len()
                let exit = builder.continuation(none, at)
                builder.values.push(start_i)
                builder.values.push(total_len)
                builder.values.push(raw_bytes)
                if is_split {
                    if let present(fv) = init_finished {
                        builder.values.push(fv)
                    } else {
                        builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                    }
                }
                let carried_count = if is_split { 4usize } else { 3usize }
                let seg_slot = pending + carried_count
                let header = builder.continuation(none, at)
                let frame = LoopFrame(id.index, header, present(exit), locals, pending, false, carried_count, present(header), builder.owned.len())
                let entry_e = builder.edge(header)
                builder.close(Terminator.Jump(take entry_e))
                builder.enter(header)
                let has_more = if is_split {
                    let cur_finished = builder.values[pending + 3usize]
                    builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                    let false_v = try builder.pop_value(at)
                    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, cur_finished.slot, false_v.slot), Scalar.Bool, at)
                    try builder.pop_value(at)
                } else {
                    let cur_pos = builder.values[pending]
                    let cur_len = builder.values[pending + 1usize]
                    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_pos.slot, cur_len.slot), Scalar.Bool, at)
                    try builder.pop_value(at)
                }
                let scan_start = builder.continuation(none, at)
                let scan_e = builder.edge(scan_start)
                let exit_e = try builder.loop_edge(exit, frame, pending, none, at)
                builder.loops.push(frame)
                builder.close(Terminator.Branch(has_more.slot, take scan_e, take exit_e))
                builder.enter(scan_start)
                let s0 = builder.values[pending]
                builder.values.push(s0)
                let scan_loop = builder.continuation(none, at)
                let sl_e = builder.edge(scan_loop)
                builder.close(Terminator.Jump(take sl_e))
                builder.enter(scan_loop)
                let seg_end = builder.values[seg_slot]
                let slen2 = builder.values[pending + 1usize]
                builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, seg_end.slot, slen2.slot), Scalar.Bool, at)
                let in_b = try builder.pop_value(at)
                let check_ch = builder.continuation(none, at)
                let got_seg = builder.continuation(none, at)
                let c_e = builder.edge(check_ch)
                let g_e = builder.edge(got_seg)
                builder.close(Terminator.Branch(in_b.slot, take c_e, take g_e))
                builder.enter(check_ch)
                let ce = builder.values[seg_slot]
                let cb = builder.values[pending + 2usize]
                builder.emit_value(Operation.SliceIndex(cb.slot, ce.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
                let ch = try builder.pop_value(at)
                builder.emit(Operation.Integer(Scalar.U8, sep as u128), Scalar.U8, at)
                let sv = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Equal, Scalar.U8, ch.slot, sv.slot), Scalar.Bool, at)
                let is_sep = try builder.pop_value(at)
                let adv = builder.continuation(none, at)
                let g2_e = builder.edge(got_seg)
                let a_e = builder.edge(adv)
                builder.close(Terminator.Branch(is_sep.slot, take g2_e, take a_e))
                builder.enter(adv)
                let ae = builder.values[seg_slot]
                builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                let one = try builder.pop_value(at)
                builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, ae.slot, one.slot), Scalar.Usize, at)
                builder.values[seg_slot] = try builder.pop_value(at)
                let back_sl = builder.edge(scan_loop)
                builder.close(Terminator.Jump(take back_sl))
                builder.enter(got_seg)
                let seg_begin = builder.values[pending]
                let seg_stop = builder.values[seg_slot]
                let seg_len = builder.values[pending + 1usize]
                let seg_bytes = builder.values[pending + 2usize]
                let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                builder.emit_value(Operation.SliceRange(seg_bytes.slot, seg_begin.slot, present(seg_stop.slot), false, DataType.from_scalar(Scalar.U8)), slice_ty, at)
                let seg_slice = try builder.pop_value(at)
                builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, seg_stop.slot, seg_len.slot), Scalar.Bool, at)
                let has_sep = try builder.pop_value(at)
                builder.values.push(seg_slice)
                let next_start_blk = builder.continuation(present(DataType.from_scalar(Scalar.Usize)), at)
                let plus1_blk = builder.continuation(none, at)
                let at_end_blk = builder.continuation(none, at)
                let p1_e = builder.edge(plus1_blk)
                let ae_e = builder.edge(at_end_blk)
                builder.close(Terminator.Branch(has_sep.slot, take p1_e, take ae_e))
                builder.enter(plus1_blk)
                if is_split {
                    builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                    builder.values[pending + 3usize] = try builder.pop_value(at)
                }
                let st1 = builder.values[seg_slot]
                builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                let one2 = try builder.pop_value(at)
                builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, st1.slot, one2.slot), Scalar.Usize, at)
                let j_p1 = builder.edge(next_start_blk)
                builder.close(Terminator.Jump(take j_p1))
                builder.enter(at_end_blk)
                if is_split {
                    builder.emit(Operation.Boolean(true), Scalar.Bool, at)
                    builder.values[pending + 3usize] = try builder.pop_value(at)
                }
                let st2 = builder.values[seg_slot]
                builder.values.push(st2)
                let j_ae = builder.edge(next_start_blk)
                builder.close(Terminator.Jump(take j_ae))
                builder.enter(next_start_blk)
                let new_pos = try builder.pop_value(at)
                let seg_in = try builder.pop_value(at)
                let _ = try builder.pop_value(at)
                builder.values[pending] = new_pos
                let yield_val = if let present(tp) = target_prod {
                    if is_split {
                        var found_ctor: FunctionId? = none
                        let pmod = tp.module_index
                        let psrc = source_file(sources, pmod)
                        let pfns = read checked[pmod].functions
                        for pfi in 0usize..pfns.len() {
                            if checked[pmod].bodies[pfi].expression_count() == 0usize { continue }
                            let pf = read pfns[pfi]
                            if pf.parameters.len() == 1usize && pf.error.is_none() && pf.result.is(builder.types.product_data(tp)) && builder.types.is_byte_view_data(pf.parameters[0usize]) {
                                let pdecl = psrc.syntax.nodes[pf.declaration.index as usize]
                                for pci in pdecl.children.begin..pdecl.children.end {
                                    let pch = psrc.syntax.nodes[psrc.syntax.children[pci as usize].index as usize]
                                    if pch.kind.is(NodeKind.Name) {
                                        let psp = read psrc.bytes.as_slice()[pch.span.begin as usize..pch.span.end as usize]
                                        if psp == b"path_buf_from_bytes" { found_ctor = present(FunctionId(pmod, pfi)) }
                                        break
                                    }
                                }
                                if found_ctor.is_present() { break }
                            }
                        }
                        if let present(cfn) = found_ctor {
                            let tp_dt = builder.types.product_data(tp)
                            builder.emit_value(Operation.Call(cfn, alloc.vec.from_array([seg_in.slot])), tp_dt, at)
                            if owns_value(checked, builder.types, tp_dt) { try builder.protect(tp_dt, at) }
                            try builder.pop_value(at)
                        } else {
                            throw LoweringError.Inconsistent(at)
                        }
                    } else {
                        let rbp_ty = builder.types.read_byte_product(tp)
                        builder.emit_value(Operation.Ext(ExtOp.make(3u8, rbp_ty, seg_in.slot)), rbp_ty, at)
                        try builder.pop_value(at)
                    }
                } else { seg_in }
                if let present(Binding.Local(slot)) = fact.binding {
                    try builder.bind(expressions, slot, yield_val, at)
                } else if yield_val.root.is_present() {
                    builder.drop_value(yield_val, at)
                }
                builder.work.push(Work.LoopEnd(at))
                builder.work.push(Work.ContinueLoop(at))
                builder.work.push(Work.Discard(at))
                builder.work.push(Work.LeaveScope(locals, at))
                builder.work.push(Work.Evaluate(body_id))
                return
            }
        }
    }
    let array = if let present(base) = base_opt {
        if builder.types.is_text_data(base.value_type) {
            let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.TextBytes(base.slot), slice_ty, at)
            let bytes_val = try builder.pop_value(at)
            text_iter = true
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            builder.emit(Operation.SliceLength(bytes_val.slot), Scalar.Usize, at)
            present((bytes_val, none))
        } else if let present(array) = builder.types.array_of(base.value_type) {
            try builder.address(base, at)
            let addr = try builder.pop_value(at)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            builder.emit(Operation.Integer(Scalar.Usize, array.count as u128), Scalar.Usize, at)
            present((addr, present(array)))
        } else if let present(st_arr) = builder.types.stored_type(base.value_type), let present(array) = builder.types.array_of(st_arr) {
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            builder.emit(Operation.Integer(Scalar.Usize, array.count as u128), Scalar.Usize, at)
            present((base, present(array)))
        } else if let present(elem) = builder.types.slice_element_of(base.value_type) {
            slice_elem = present(elem)
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            builder.emit(Operation.SliceLength(base.slot), Scalar.Usize, at)
            present((base, none))
        } else if let present(list_id) = builder.types.product_or_place(base.value_type),
            checked[list_id.module_index].products[list_id.index].name.as_slice() == b"List" &&
            checked[list_id.module_index].products[list_id.index].fields.len() == 4usize &&
            checked[list_id.module_index].products[list_id.index].fields[0usize].name.as_slice() == b"ptr" &&
            checked[list_id.module_index].products[list_id.index].fields[1usize].name.as_slice() == b"len" &&
            checked[list_id.module_index].products[list_id.index].fields[2usize].name.as_slice() == b"cap" &&
            checked[list_id.module_index].products[list_id.index].fields[3usize].name.as_slice() == b"a",
            let present(list_pt) = builder.types.field_pointer_of(checked[list_id.module_index].products[list_id.index].fields[0usize].field_type) {
            let elem_pt = list_pt.pointee
            let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
            let ptr_dt = try field_data_type(mut builder.types, checked[list_id.module_index].products[list_id.index].fields[0usize].field_type, at)
            builder.emit_value(Operation.LoadField(list_id, 0usize, place.slot), ptr_dt, at)
            let ptr_val = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(list_id, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), at)
            let len_val = try builder.pop_value(at)
            let mut_elem_dt = builder.types.pointee_value_type(elem_pt)
            let elem_dt = if let present(for_f) = expressions.expression(id),
                let present(Binding.Local(for_slot)) = for_f.binding,
                let present(body_ty) = find_local_type_in_subtree(mut builder.types, parsed, expressions, parsed.children[(item.children.end - 1u32) as usize], for_slot),
                (mut_elem_dt.is_scalar(Scalar.U8) && !body_ty.is_scalar(Scalar.U8)) || builder.types.optional_payload_of(body_ty).is_present() {
                body_ty
            } else { mut_elem_dt }
            list_elem = present(elem_dt)
            list_elem_mut = range.kind.is(NodeKind.Unary) && (try operator(source, range)) == b"mut"
            if let present(r) = base.root, owns_value(checked, builder.types, elem_dt) {
                var in_local = false
                for lb in builder.locals.as_slice() {
                    if lb.value.root == present(r) { in_local = true; break }
                }
                if !in_local {
                    let mut_place = try builder.read_value(base, at, true)
                    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                    let zero_len = try builder.pop_value(at)
                    builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit, list_id.module_index, list_id.index, mut_place.slot, zero_len.slot, 1usize)), Scalar.Unit, at)
                    let _ = try builder.pop_value(at)
                }
            }
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            builder.values.push(len_val)
            present((ptr_val, none))
        } else if let present(map_id) = builder.types.product_or_place(base.value_type), !checked[map_id.module_index].products[map_id.index].fields.is_empty(),
            let FieldType.Store(mft0) = checked[map_id.module_index].products[map_id.index].fields[0usize].field_type,
            let present(tbl_id) = builder.types.product_of(DataType.Store(mft0)),
            checked[tbl_id.module_index].products[tbl_id.index].fields.len() >= 3usize,
            let present(mpt0) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type),
            let Pointee.Product(bkt_id) = mpt0.pointee,
            let present(mpt1) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type),
            let Pointee.Scalar(Scalar.U8) = mpt1.pointee {
            let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
            builder.emit_value(Operation.ProjectStorage(map_id, 0usize, place.slot), builder.types.place(Pointee.Product(tbl_id), PointerAccess.Read), at)
            let tbl_place = try builder.pop_value(at)
            let ptr_dt = try field_data_type(mut builder.types, checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type, at)
            let ctrl_dt = try field_data_type(mut builder.types, checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type, at)
            builder.emit_value(Operation.LoadField(tbl_id, 0usize, tbl_place.slot), ptr_dt, at)
            let ptr_val = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(tbl_id, 1usize, tbl_place.slot), ctrl_dt, at)
            let ctrl_val = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(tbl_id, 2usize, tbl_place.slot), DataType.from_scalar(Scalar.Usize), at)
            let cap_val = try builder.pop_value(at)
            map_iter = present((builder.types.product_data(bkt_id), ctrl_val))
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            builder.values.push(cap_val)
            present((ptr_val, none))
        } else if let present(set_id) = builder.types.product_or_place(base.value_type), !checked[set_id.module_index].products[set_id.index].fields.is_empty(),
            let FieldType.Store(sft0) = checked[set_id.module_index].products[set_id.index].fields[0usize].field_type,
            let present(inner_map_id) = builder.types.product_of(DataType.Store(sft0)),
            !checked[inner_map_id.module_index].products[inner_map_id.index].fields.is_empty(),
            let FieldType.Store(ift0) = checked[inner_map_id.module_index].products[inner_map_id.index].fields[0usize].field_type,
            let present(tbl_id) = builder.types.product_of(DataType.Store(ift0)),
            checked[tbl_id.module_index].products[tbl_id.index].fields.len() >= 3usize,
            let present(spt0) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type),
            let Pointee.Product(bkt_id) = spt0.pointee,
            let present(spt1) = builder.types.field_pointer_of(checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type),
            let Pointee.Scalar(Scalar.U8) = spt1.pointee {
            let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
            builder.emit_value(Operation.ProjectStorage(set_id, 0usize, place.slot), builder.types.place(Pointee.Product(inner_map_id), PointerAccess.Read), at)
            let map_place = try builder.pop_value(at)
            builder.emit_value(Operation.ProjectStorage(inner_map_id, 0usize, map_place.slot), builder.types.place(Pointee.Product(tbl_id), PointerAccess.Read), at)
            let tbl_place = try builder.pop_value(at)
            let ptr_dt = try field_data_type(mut builder.types, checked[tbl_id.module_index].products[tbl_id.index].fields[0usize].field_type, at)
            let ctrl_dt = try field_data_type(mut builder.types, checked[tbl_id.module_index].products[tbl_id.index].fields[1usize].field_type, at)
            builder.emit_value(Operation.LoadField(tbl_id, 0usize, tbl_place.slot), ptr_dt, at)
            let ptr_val = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(tbl_id, 1usize, tbl_place.slot), ctrl_dt, at)
            let ctrl_val = try builder.pop_value(at)
            builder.emit_value(Operation.LoadField(tbl_id, 2usize, tbl_place.slot), DataType.from_scalar(Scalar.Usize), at)
            let cap_val = try builder.pop_value(at)
            set_iter = true
            map_iter = present((builder.types.product_data(bkt_id), ctrl_val))
            builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
            builder.values.push(cap_val)
            present((ptr_val, none))
        } else if let present(iter_id) = builder.types.product_or_place(base.value_type), checked[iter_id.module_index].products[iter_id.index].name.as_slice() == b"Chars",
            checked[iter_id.module_index].products[iter_id.index].fields.len() == 3usize {
            let iprod = read checked[iter_id.module_index].products[iter_id.index]
            let is_place = builder.types.stored_type(base.value_type).is_present()
            let place = if base.root.is_present() { try builder.read_value(base, at, false) } else { base }
            let b_dt = try field_data_type(mut builder.types, iprod.fields[0usize].field_type, at)
            if is_place || base.root.is_present() {
                builder.emit_value(Operation.LoadField(iter_id, 0usize, place.slot), b_dt, at)
            } else {
                builder.emit_value(Operation.Project(iter_id, 0usize, place.slot), b_dt, at)
            }
            let bytes_val = try builder.pop_value(at)
            if is_place || base.root.is_present() {
                builder.emit_value(Operation.LoadField(iter_id, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), at)
            } else {
                builder.emit_value(Operation.Project(iter_id, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), at)
            }
            let front_val = try builder.pop_value(at)
            if is_place || base.root.is_present() {
                builder.emit_value(Operation.LoadField(iter_id, 2usize, place.slot), DataType.from_scalar(Scalar.Usize), at)
            } else {
                builder.emit_value(Operation.Project(iter_id, 2usize, place.slot), DataType.from_scalar(Scalar.Usize), at)
            }
            let back_val = try builder.pop_value(at)
            text_iter = true
            builder.values.push(front_val)
            builder.values.push(back_val)
            present((bytes_val, none))
        } else { throw LoweringError.Inconsistent(range.span) }
    } else { none }
    let inclusive = array.is_none() && (try operator(source, range)) == b"..="
    let upper = try builder.pop_value(at)
    let lower = try builder.pop_value(at)
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let locals = builder.locals.len()
    let pending = builder.values.len()
    let exit = builder.continuation(none, at)
    let lower_copy = lower
    builder.values.push(lower)
    builder.values.push(upper)
    if let present((base, _)) = array { builder.values.push(base) }
    if let present((_, ctrl_val)) = map_iter { builder.values.push(ctrl_val) }
    if text_iter { builder.values.push(lower_copy) }
    let header = builder.continuation(none, at)
    let step_block = if text_iter { present(builder.continuation(none, at)) } else { none }
    let frame = LoopFrame(id.index, header, present(exit), locals, pending, false,
        2usize + (array.is_present() as usize) + (map_iter.is_present() as usize) + (text_iter as usize), step_block, builder.owned.len())
    let entry = builder.edge(header)
    builder.close(Terminator.Jump(take entry))
    builder.enter(header)
    let current = builder.values[pending]
    let end = builder.values[pending + 1usize]
    let comparison = if inclusive { Comparison.LessEqual } else { Comparison.Less }
    builder.emit(Operation.Compare(comparison, try current.scalar(at), current.slot, end.slot), Scalar.Bool, at)
    let condition = try builder.pop_value(at)
    let run_body = builder.continuation(none, at)
    let body_edge = builder.edge(run_body)
    let exit_edge = try builder.loop_edge(exit, frame, pending, none, at)
    builder.loops.push(frame)
    builder.close(Terminator.Branch(condition.slot, take body_edge, take exit_edge))
    if let present(sb) = step_block {
        builder.enter(sb)
        builder.values[pending] = builder.values[pending + 3usize]
        let back_h = builder.edge(header)
        builder.close(Terminator.Jump(take back_h))
    }
    builder.enter(run_body)
    var decoded_char: Value? = none
    if text_iter {
        let keep_values = pending + 4usize
        let utf8_done = builder.continuation(none, at, false, alloc.vec.from_array([DataType.from_scalar(Scalar.Char), DataType.from_scalar(Scalar.Usize)]))
        let index_v = builder.values[pending]
        let end_v = builder.values[pending + 1usize]
        let base_v = builder.values[pending + 2usize]
        builder.emit_value(Operation.SliceIndex(base_v.slot, index_v.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
        let b0_u8 = try builder.pop_value(at)
        builder.emit(Operation.Cast(Scalar.U8, Scalar.U32, b0_u8.slot), Scalar.U32, at)
        let b0_u32 = try builder.pop_value(at)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, end_v.slot, index_v.slot), Scalar.Usize, at)
        let remaining = try builder.pop_value(at)
        let b0_slot = b0_u32.slot
        builder.values.push(b0_u32)
        builder.values.push(remaining)
        builder.emit(Operation.Integer(Scalar.U32, 0x80u128), Scalar.U32, at)
        let lim1 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.U32, b0_slot, lim1.slot), Scalar.Bool, at)
        let is_1b = try builder.pop_value(at)
        let b1_blk = builder.continuation(none, at)
        let try2 = builder.continuation(none, at)
        let b1_e = builder.edge(b1_blk)
        let t2_e = builder.edge(try2)
        builder.close(Terminator.Branch(is_1b.slot, take b1_e, take t2_e))
        builder.enter(b1_blk)
        let b1_ch = builder.values[pending + 4usize]
        let b1_idx = builder.values[pending].slot
        try emit_utf8_char_done(mut builder, b1_ch, b1_idx, 1usize, keep_values, utf8_done, at)
        builder.enter(try2)
        let b0_2 = builder.values[pending + 4usize]
        builder.emit(Operation.Integer(Scalar.U32, 0xe0u128), Scalar.U32, at)
        let m2 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, b0_2.slot, m2.slot), Scalar.U32, at)
        let masked2 = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 0xc0u128), Scalar.U32, at)
        let p2 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U32, masked2.slot, p2.slot), Scalar.Bool, at)
        let is_2b = try builder.pop_value(at)
        let b2_chk = builder.continuation(none, at)
        let try3 = builder.continuation(none, at)
        let b2c_e = builder.edge(b2_chk)
        let t3_e = builder.edge(try3)
        builder.close(Terminator.Branch(is_2b.slot, take b2c_e, take t3_e))
        builder.enter(b2_chk)
        builder.emit(Operation.Integer(Scalar.Usize, 2u128), Scalar.Usize, at)
        let need2 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, Scalar.Usize, builder.values[pending + 5usize].slot, need2.slot), Scalar.Bool, at)
        let has2 = try builder.pop_value(at)
        let b2_ok = builder.continuation(none, at)
        let b2_bad = builder.continuation(none, at)
        let b2ok_e = builder.edge(b2_ok)
        let b2bad_e = builder.edge(b2_bad)
        builder.close(Terminator.Branch(has2.slot, take b2ok_e, take b2bad_e))
        builder.enter(b2_bad)
        builder.emit(Operation.Integer(Scalar.U32, 0xfffdu128), Scalar.U32, at)
        let rep2 = try builder.pop_value(at)
        let b2_bad_idx = builder.values[pending].slot
        try emit_utf8_char_done(mut builder, rep2, b2_bad_idx, 1usize, keep_values, utf8_done, at)
        builder.enter(b2_ok)
        let b2_lead = builder.values[pending + 4usize]
        let b2_idx = builder.values[pending]
        let b2_base = builder.values[pending + 2usize]
        builder.emit(Operation.Integer(Scalar.U32, 0x1fu128), Scalar.U32, at)
        let lm2 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, b2_lead.slot, lm2.slot), Scalar.U32, at)
        let l2_bits = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 6u128), Scalar.U32, at)
        let sh2 = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, Scalar.U32, Scalar.U32, l2_bits.slot, sh2.slot), Scalar.U32, at)
        let hi2 = try builder.pop_value(at)
        let c2_1 = try decode_utf8_cont_byte(mut builder, b2_base.slot, b2_idx.slot, 1usize, at)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, hi2.slot, c2_1.slot), Scalar.U32, at)
        let cp2 = try builder.pop_value(at)
        try emit_utf8_char_done(mut builder, cp2, b2_idx.slot, 2usize, keep_values, utf8_done, at)
        builder.enter(try3)
        let b0_3 = builder.values[pending + 4usize]
        builder.emit(Operation.Integer(Scalar.U32, 0xf0u128), Scalar.U32, at)
        let m3 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, b0_3.slot, m3.slot), Scalar.U32, at)
        let masked3 = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 0xe0u128), Scalar.U32, at)
        let p3 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U32, masked3.slot, p3.slot), Scalar.Bool, at)
        let is_3b = try builder.pop_value(at)
        let b3_chk = builder.continuation(none, at)
        let try4 = builder.continuation(none, at)
        let b3c_e = builder.edge(b3_chk)
        let t4_e = builder.edge(try4)
        builder.close(Terminator.Branch(is_3b.slot, take b3c_e, take t4_e))
        builder.enter(b3_chk)
        builder.emit(Operation.Integer(Scalar.Usize, 3u128), Scalar.Usize, at)
        let need3 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, Scalar.Usize, builder.values[pending + 5usize].slot, need3.slot), Scalar.Bool, at)
        let has3 = try builder.pop_value(at)
        let b3_ok = builder.continuation(none, at)
        let b3_bad = builder.continuation(none, at)
        let b3ok_e = builder.edge(b3_ok)
        let b3bad_e = builder.edge(b3_bad)
        builder.close(Terminator.Branch(has3.slot, take b3ok_e, take b3bad_e))
        builder.enter(b3_bad)
        builder.emit(Operation.Integer(Scalar.U32, 0xfffdu128), Scalar.U32, at)
        let rep3 = try builder.pop_value(at)
        let b3_bad_idx = builder.values[pending].slot
        try emit_utf8_char_done(mut builder, rep3, b3_bad_idx, 1usize, keep_values, utf8_done, at)
        builder.enter(b3_ok)
        let b3_lead = builder.values[pending + 4usize]
        let b3_idx = builder.values[pending]
        let b3_base = builder.values[pending + 2usize]
        builder.emit(Operation.Integer(Scalar.U32, 0x0fu128), Scalar.U32, at)
        let lm3 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, b3_lead.slot, lm3.slot), Scalar.U32, at)
        let l3_bits = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 12u128), Scalar.U32, at)
        let sh3a = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, Scalar.U32, Scalar.U32, l3_bits.slot, sh3a.slot), Scalar.U32, at)
        let hi3 = try builder.pop_value(at)
        let c3_1 = try decode_utf8_cont_byte(mut builder, b3_base.slot, b3_idx.slot, 1usize, at)
        builder.emit(Operation.Integer(Scalar.U32, 6u128), Scalar.U32, at)
        let sh3b = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, Scalar.U32, Scalar.U32, c3_1.slot, sh3b.slot), Scalar.U32, at)
        let mid3 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, hi3.slot, mid3.slot), Scalar.U32, at)
        let cp3_hi = try builder.pop_value(at)
        let c3_2 = try decode_utf8_cont_byte(mut builder, b3_base.slot, b3_idx.slot, 2usize, at)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, cp3_hi.slot, c3_2.slot), Scalar.U32, at)
        let cp3 = try builder.pop_value(at)
        try emit_utf8_char_done(mut builder, cp3, b3_idx.slot, 3usize, keep_values, utf8_done, at)
        builder.enter(try4)
        let b0_4 = builder.values[pending + 4usize]
        builder.emit(Operation.Integer(Scalar.U32, 0xf8u128), Scalar.U32, at)
        let m4 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, b0_4.slot, m4.slot), Scalar.U32, at)
        let masked4 = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 0xf0u128), Scalar.U32, at)
        let p4 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.U32, masked4.slot, p4.slot), Scalar.Bool, at)
        let is_4b = try builder.pop_value(at)
        let b4_chk = builder.continuation(none, at)
        let b4_bad = builder.continuation(none, at)
        let b4c_e = builder.edge(b4_chk)
        let b4b_e = builder.edge(b4_bad)
        builder.close(Terminator.Branch(is_4b.slot, take b4c_e, take b4b_e))
        builder.enter(b4_bad)
        builder.emit(Operation.Integer(Scalar.U32, 0xfffdu128), Scalar.U32, at)
        let rep4a = try builder.pop_value(at)
        let b4_bad_idx = builder.values[pending].slot
        try emit_utf8_char_done(mut builder, rep4a, b4_bad_idx, 1usize, keep_values, utf8_done, at)
        builder.enter(b4_chk)
        builder.emit(Operation.Integer(Scalar.Usize, 4u128), Scalar.Usize, at)
        let need4 = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.GreaterEqual, Scalar.Usize, builder.values[pending + 5usize].slot, need4.slot), Scalar.Bool, at)
        let has4 = try builder.pop_value(at)
        let b4_ok = builder.continuation(none, at)
        let b4_bad2 = builder.continuation(none, at)
        let b4ok_e = builder.edge(b4_ok)
        let b4b2_e = builder.edge(b4_bad2)
        builder.close(Terminator.Branch(has4.slot, take b4ok_e, take b4b2_e))
        builder.enter(b4_bad2)
        builder.emit(Operation.Integer(Scalar.U32, 0xfffdu128), Scalar.U32, at)
        let rep4b = try builder.pop_value(at)
        let b4_bad2_idx = builder.values[pending].slot
        try emit_utf8_char_done(mut builder, rep4b, b4_bad2_idx, 1usize, keep_values, utf8_done, at)
        builder.enter(b4_ok)
        let b4_lead = builder.values[pending + 4usize]
        let b4_idx = builder.values[pending]
        let b4_base = builder.values[pending + 2usize]
        builder.emit(Operation.Integer(Scalar.U32, 0x07u128), Scalar.U32, at)
        let lm4 = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, b4_lead.slot, lm4.slot), Scalar.U32, at)
        let l4_bits = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U32, 18u128), Scalar.U32, at)
        let sh4a = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, Scalar.U32, Scalar.U32, l4_bits.slot, sh4a.slot), Scalar.U32, at)
        let hi4 = try builder.pop_value(at)
        let c4_1 = try decode_utf8_cont_byte(mut builder, b4_base.slot, b4_idx.slot, 1usize, at)
        builder.emit(Operation.Integer(Scalar.U32, 12u128), Scalar.U32, at)
        let sh4b = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, Scalar.U32, Scalar.U32, c4_1.slot, sh4b.slot), Scalar.U32, at)
        let mid4a = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, hi4.slot, mid4a.slot), Scalar.U32, at)
        let cp4_a = try builder.pop_value(at)
        let c4_2 = try decode_utf8_cont_byte(mut builder, b4_base.slot, b4_idx.slot, 2usize, at)
        builder.emit(Operation.Integer(Scalar.U32, 6u128), Scalar.U32, at)
        let sh4c = try builder.pop_value(at)
        builder.emit(Operation.Shift(Shift.Left, Scalar.U32, Scalar.U32, c4_2.slot, sh4c.slot), Scalar.U32, at)
        let mid4b = try builder.pop_value(at)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, cp4_a.slot, mid4b.slot), Scalar.U32, at)
        let cp4_b = try builder.pop_value(at)
        let c4_3 = try decode_utf8_cont_byte(mut builder, b4_base.slot, b4_idx.slot, 3usize, at)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, cp4_b.slot, c4_3.slot), Scalar.U32, at)
        let cp4 = try builder.pop_value(at)
        try emit_utf8_char_done(mut builder, cp4, b4_idx.slot, 4usize, keep_values, utf8_done, at)
        builder.enter(utf8_done, 2usize)
        let next_idx = try builder.pop_value(at)
        let ch_val = try builder.pop_value(at)
        builder.values[pending + 3usize] = next_idx
        decoded_char = present(ch_val)
    }
    if let present((bkt_ty, _)) = map_iter, let present(bkt_id) = builder.types.product_of(bkt_ty) {
        let index = builder.values[pending]
        let ctrl_ptr = builder.values[pending + 3usize]
        builder.emit_value(Operation.Ext(ExtOp.make(4u8, DataType.from_scalar(Scalar.U8), ctrl_ptr.slot, index.slot)), ctrl_ptr.value_type, at)
        let cp = try builder.pop_value(at)
        builder.emit(Operation.Ext(ExtOp.make(5u8, DataType.from_scalar(Scalar.U8), cp.slot)), Scalar.U8, at)
        let cv = try builder.pop_value(at)
        builder.emit(Operation.Integer(Scalar.U8, 128u128), Scalar.U8, at)
        let limit = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.U8, cv.slot, limit.slot), Scalar.Bool, at)
        let occ = try builder.pop_value(at)
        let hit = builder.continuation(none, at)
        let skip = builder.continuation(none, at)
        let ye = builder.edge(hit)
        let ne = builder.edge(skip)
        builder.close(Terminator.Branch(occ.slot, take ye, take ne))
        builder.enter(skip)
        try builder.continue_loop(builder.loops.len() - 1usize, at)
        builder.enter(hit)
        if let present(Binding.Local(slot)) = fact.binding {
            let ptr_val = builder.values[pending + 2usize]
            let cur_idx = builder.values[pending]
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, builder.types.product_data(bkt_id), ptr_val.slot, cur_idx.slot)), ptr_val.value_type, at)
            let elem_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(3u8, builder.types.place(Pointee.Product(bkt_id), PointerAccess.Read), elem_ptr.slot)), builder.types.place(Pointee.Product(bkt_id), PointerAccess.Read), at)
            let bkt_val = try builder.pop_value(at)
            let bound_val = if set_iter {
                let key_ft = checked[bkt_id.module_index].products[bkt_id.index].fields[0usize].field_type
                let key_dt = try field_data_type(mut builder.types, key_ft, at)
                if owns_value(checked, builder.types, key_dt), let present(kp) = builder.types.as_read_place(key_dt) {
                    builder.emit_value(Operation.ProjectStorage(bkt_id, 0usize, bkt_val.slot), kp, at)
                    try builder.pop_value(at)
                } else {
                    builder.emit_value(Operation.LoadField(bkt_id, 0usize, bkt_val.slot), key_dt, at)
                    try builder.pop_value(at)
                }
            } else { bkt_val }
            try builder.bind(expressions, slot, bound_val, at)
        }
    } else if let present(Binding.Local(slot)) = fact.binding {
        let index = builder.values[pending]
        var value = if let present(ch) = decoded_char {
            ch
        } else if let present((_, present(array))) = array {
            let base = builder.values[pending + 2usize]
            let place = if builder.types.is_read_place(base.value_type) { builder.types.place(Pointee.Scalar(array.element), PointerAccess.Read) }
                else { builder.types.place(Pointee.Scalar(array.element), PointerAccess.Mut) }
            builder.emit_value(Operation.IndexArray(array, base.slot, index.slot, Scalar.Usize), place, at)
            let address = try builder.pop_value(at)
            try builder.load(address, at)
        } else if let present(elem) = slice_elem {
            let base = builder.values[pending + 2usize]
            try lower_read_slice_element(mut builder, checked, base, index, elem, at)
            try builder.pop_value(at)
        } else if let present(elem) = list_elem {
            let ptr_val = builder.values[pending + 2usize]
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem, ptr_val.slot, index.slot)), ptr_val.value_type, at)
            let elem_ptr = try builder.pop_value(at)
            if list_elem_mut {
                if let present(sc) = elem.scalar() {
                    let sp = builder.types.place(Pointee.Scalar(sc), PointerAccess.Mut)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, sp, elem_ptr.slot)), sp, at)
                    try builder.pop_value(at)
                } else if let present(p) = builder.types.product_of(elem) {
                    let pp = builder.types.place(Pointee.Product(p), PointerAccess.Mut)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, pp, elem_ptr.slot)), pp, at)
                    try builder.pop_value(at)
                } else { elem_ptr }
            } else {
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem, elem_ptr.slot)), elem, at)
                if owns_value(checked, builder.types, elem) { try builder.protect(elem, at) }
                try builder.pop_value(at)
            }
        } else { index }
        if expressions.local_is_addressed(slot) && value.root.is_none() && builder.types.stored_type(value.value_type).is_none() && builder.types.as_place(value.value_type).is_present() {
            try builder.address(value, at)
            value = try builder.pop_value(at)
        }
        try builder.bind(expressions, slot, value, at)
    } else if let present(Binding.TuplePattern) = fact.binding {
        let offset = if frontend.loop_label(parsed, item).is_present() { 1usize } else { 0usize }
        let pat_id = child(parsed, item, offset)
        let index = builder.values[pending]
        let value = if let present(elem) = slice_elem {
            let base = builder.values[pending + 2usize]
            if let present(p) = builder.types.product_of(elem), owns_value(checked, builder.types, elem) {
                builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit, p.module_index, p.index, base.slot, index.slot, 0usize)), builder.types.place(Pointee.Product(p), PointerAccess.Read), at)
                try builder.pop_value(at)
            } else {
                builder.emit_value(Operation.SliceIndex(base.slot, index.slot, Scalar.Usize, elem, false), elem, at)
                try builder.pop_value(at)
            }
        } else if let present(elem) = list_elem {
            let ptr_val = builder.values[pending + 2usize]
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem, ptr_val.slot, index.slot)), ptr_val.value_type, at)
            let elem_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem, elem_ptr.slot)), elem, at)
            if owns_value(checked, builder.types, elem) { try builder.protect(elem, at) }
            try builder.pop_value(at)
        } else { index }
        try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, pat_id, value)
    } else if let present(Binding.TuplePattern) = fact.binding, let present(elem) = slice_elem {
        let index = builder.values[pending]
        let base = builder.values[pending + 2usize]
        try lower_read_slice_element(mut builder, checked, base, index, elem, at)
        let value = try builder.pop_value(at)
        let pat_offset = if frontend.loop_label(parsed, item).is_present() { 1usize } else { 0usize }
        try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, child(parsed, item, pat_offset), value)
    }
    let base_temp_root: usize? = if let present(b) = base_opt, let present(r) = b.root {
        var in_local = false
        for lb in builder.locals.as_slice() {
            if lb.value.root == present(r) { in_local = true; break }
        }
        if !in_local { present(r) } else { none }
    } else { none }
    if let present(br) = base_temp_root {
        builder.work.push(Work.DropRoot(br, at))
    }
    builder.work.push(Work.LoopEnd(at))
    if !text_iter { builder.work.push(Work.ForStep(at, inclusive)) }
    builder.work.push(Work.ContinueLoop(at))
    builder.work.push(Work.Discard(at))
    builder.work.push(Work.LeaveScope(locals, at))
    builder.work.push(Work.Evaluate(parsed.children[(item.children.end - 1u32) as usize]))
}

pub parent fn lower_for_windows<region r>(mut builder: Builder<region r>, read parsed: Parsed, read expressions: BodyFacts,
    id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    let width = try builder.pop_value(at)
    let slice = try builder.pop_value(at)
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let locals = builder.locals.len()
    let pending = builder.values.len()
    let exit = builder.continuation(none, at)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    builder.emit(Operation.SliceLength(slice.slot), Scalar.Usize, at)
    builder.values.push(slice)
    builder.values.push(width)
    let initial = builder.values[pending]
    let size = builder.values[pending + 3usize]
    builder.emit(Operation.Compare(Comparison.NotEqual, Scalar.Usize, size.slot, initial.slot), Scalar.Bool, at)
    let nonzero = try builder.pop_value(at)
    let header = builder.continuation(none, at)
    let invalid = builder.continuation(none, at)
    builder.branch(nonzero.slot, header, invalid)
    builder.enter(invalid)
    let text_ty = builder.types.text_data(SliceBacking.Static)
    builder.emit_value(Operation.StaticView(b"window size must be nonzero".to_vec(), true), text_ty, at)
    let message = try builder.pop_value(at)
    builder.close(Terminator.Panic(message.slot))
    builder.enter(header)
    let frame = LoopFrame(id.index, header, present(exit), locals, pending, false, 4usize, none, builder.owned.len())
    let index = builder.values[pending]
    let length = builder.values[pending + 1usize]
    let size = builder.values[pending + 3usize]
    builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, length.slot, index.slot), Scalar.Usize, at)
    let remaining = try builder.pop_value(at)
    builder.emit(Operation.Compare(Comparison.LessEqual, Scalar.Usize, size.slot, remaining.slot), Scalar.Bool, at)
    let in_bounds = try builder.pop_value(at)
    let body = builder.continuation(none, at)
    let yes = builder.edge(body)
    let no = try builder.loop_edge(exit, frame, pending, none, at)
    builder.loops.push(frame)
    builder.close(Terminator.Branch(in_bounds.slot, take yes, take no))
    builder.enter(body)
    if let present(Binding.Local(slot)) = fact.binding {
        let index = builder.values[pending]
        let slice = builder.values[pending + 2usize]
        let width = builder.values[pending + 3usize]
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, index.slot, width.slot), Scalar.Usize, at)
        let end = try builder.pop_value(at)
        builder.emit_value(Operation.SliceRange(slice.slot, index.slot, present(end.slot), false, DataType.from_scalar(Scalar.U8)),
            slice.value_type, at)
        let window = try builder.pop_value(at)
        try builder.bind(expressions, slot, window, at)
    }
    builder.work.push(Work.LoopEnd(at))
    builder.work.push(Work.ForStep(at, false))
    builder.work.push(Work.ContinueLoop(at))
    builder.work.push(Work.Discard(at))
    builder.work.push(Work.LeaveScope(locals, at))
    builder.work.push(Work.Evaluate(parsed.children[(item.children.end - 1u32) as usize]))
}

pub parent fn lower_for_array<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, range_id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let range = parsed.nodes[range_id.index as usize]
    let at = item.span
    let offset = if frontend.loop_label(parsed, item).is_present() { 1usize } else { 0usize }
    let pat_id = child(parsed, item, offset)
    let pat_node = parsed.nodes[pat_id.index as usize]
    let body_id = parsed.children[(item.children.end - 1u32) as usize]
    let count = (range.children.end - range.children.begin) as usize
    if count == 0usize {
        builder.emit(Operation.Unit, Scalar.Unit, at)
        return
    }
    let first_elem = child(parsed, range, 0usize)
    let unboxed_tuple = pat_node.kind.is(NodeKind.PatternTuple) &&
        parsed.nodes[first_elem.index as usize].kind.is(NodeKind.Tuple) &&
        expressions.expression(first_elem).is_none()
    let arity = if unboxed_tuple { (pat_node.children.end - pat_node.children.begin) as usize } else { 1usize }
    let total_vals = count * arity
    var elems = with_capacity<Value>(total_vals)
    for _ in 0usize..total_vals { elems.push(try builder.pop_value(at)) }
    elems.reverse()
    var carriers = List<usize>()
    for index in 0usize..elems.len() {
        let value = elems[index]
        if value.root.is_none() { continue }
        let present(payload) = builder.types.copy_payload(value.value_type) else { throw LoweringError.Unsupported(at) }
        let raw = try builder.take_value(value, at)
        let optional = builder.types.optional_data(payload)
        builder.emit_value(Operation.ConstructOptional(payload, present(raw.slot)), optional, at)
        try builder.protect(optional, at)
        let carrier = try builder.pop_value(at)
        let present(discard) = carrier.root else { throw LoweringError.Inconsistent(at) }
        carriers.push(discard)
        elems[index] = carrier
    }
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let lower = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, count as u128), Scalar.Usize, at)
    let upper = try builder.pop_value(at)
    let locals = builder.locals.len()
    let pending = builder.values.len()
    let exit = builder.continuation(none, at)
    builder.values.push(lower)
    builder.values.push(upper)
    for ev in elems.as_slice() { builder.values.push(ev) }
    let header = builder.continuation(none, at)
    let frame = LoopFrame(id.index, header, present(exit), locals, pending, false, 2usize + total_vals, none, builder.owned.len())
    let entry_e = builder.edge(header)
    builder.close(Terminator.Jump(take entry_e))
    builder.enter(header)
    let current = builder.values[pending]
    let end_v = builder.values[pending + 1usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, current.slot, end_v.slot), Scalar.Bool, at)
    let cond = try builder.pop_value(at)
    let dispatch = builder.continuation(none, at)
    let disp_edge = builder.edge(dispatch)
    let exit_edge = try builder.loop_edge(exit, frame, pending, none, at)
    builder.loops.push(frame)
    builder.close(Terminator.Branch(cond.slot, take disp_edge, take exit_edge))
    builder.enter(dispatch)
    var elem_types = with_capacity<DataType>(arity)
    var selected = with_capacity<Value?>(arity)
    for ci in 0usize..arity {
        let element = builder.values[pending + 2usize + ci]
        if element.root.is_present(), let present(payload) = builder.types.optional_payload_of(element.value_type) {
            selected.push(present(builder.new_root(builder.types.copy_value_type(payload))))
        } else {
            elem_types.push(element.value_type)
            selected.push(none)
        }
    }
    let leading = elem_types.len()
    let run_body = builder.continuation(none, at, false, take elem_types)
    for ei in 0usize..count {
        if ei + 1usize == count {
            try continue_array_iteration(mut builder, selected, pending + 2usize + ei * arity, run_body, at)
        } else {
            let cur_i = builder.values[pending]
            builder.emit(Operation.Integer(Scalar.Usize, ei as u128), Scalar.Usize, at)
            let lit_i = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, cur_i.slot, lit_i.slot), Scalar.Bool, at)
            let eq_i = try builder.pop_value(at)
            let hit = builder.continuation(none, at)
            let next = builder.continuation(none, at)
            let ye = builder.edge(hit)
            let ne = builder.edge(next)
            builder.close(Terminator.Branch(eq_i.slot, take ye, take ne))
            builder.enter(hit)
            try continue_array_iteration(mut builder, selected, pending + 2usize + ei * arity, run_body, at)
            builder.enter(next)
        }
    }
    builder.enter(run_body, leading)
    var chosen = with_capacity<Value>(arity)
    for index in 0usize..arity {
        chosen.push(if let present(value) = selected[arity - index - 1usize] { value } else { try builder.pop_value(at) })
    }
    chosen.reverse()
    if unboxed_tuple {
        for ci in 0usize..arity {
            let cid = child(parsed, pat_node, ci)
            let cnode = parsed.nodes[cid.index as usize]
            if cnode.kind.is(NodeKind.PatternWildcard) {
                builder.drop_value(chosen[ci], at)
                continue
            }
            let slot_opt = if let present(cf) = expressions.expression(cid), let present(Binding.Local(s)) = cf.binding {
                present(s)
            } else if cnode.kind.is(NodeKind.Name) {
                let sp = read source.bytes.as_slice()[cnode.span.begin as usize..cnode.span.end as usize]
                find_local_slot_in_subtree(source, parsed, expressions, builder, body_id, sp)
            } else { none }
            if let present(slot) = slot_opt {
                var v = chosen[ci]
                if expressions.local_is_addressed(slot) && v.root.is_none() && builder.types.stored_type(v.value_type).is_none() && builder.types.as_place(v.value_type).is_present() {
                    try builder.address(v, cnode.span)
                    v = try builder.pop_value(cnode.span)
                }
                try builder.bind(expressions, slot, v, cnode.span)
            }
        }
    } else if let present(Binding.Local(slot)) = fact.binding {
        var v = chosen[0usize]
        if expressions.local_is_addressed(slot) && v.root.is_none() && builder.types.stored_type(v.value_type).is_none() && builder.types.as_place(v.value_type).is_present() {
            try builder.address(v, at)
            v = try builder.pop_value(at)
        }
        try builder.bind(expressions, slot, v, at)
    } else if let present(Binding.TuplePattern) = fact.binding {
        try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, pat_id, chosen[0usize])
    } else {
        builder.drop_value(chosen[0usize], at)
    }
    for root in carriers.as_slice() { builder.work.push(Work.DropRoot(root, at)) }
    builder.work.push(Work.LoopEnd(at))
    builder.work.push(Work.ForStep(at, false))
    builder.work.push(Work.ContinueLoop(at))
    builder.work.push(Work.Discard(at))
    builder.work.push(Work.LeaveScope(locals, at))
    builder.work.push(Work.Evaluate(body_id))
}

fn continue_array_iteration<region r>(mut builder: Builder<region r>, read selected: List<Value?>,
    first: usize, body: usize, span: Span): Unit throws LoweringError {
    for index in 0usize..selected.len() {
        let present(output) = selected[index] else { continue }
        let carrier = builder.values[first + index]
        let present(payload) = builder.types.optional_payload_of(carrier.value_type) else { throw LoweringError.Inconsistent(span) }
        let present(source) = carrier.root else { throw LoweringError.Inconsistent(span) }
        let present(destination) = output.root else { throw LoweringError.Inconsistent(span) }
        let next = builder.continuation(none, span)
        let missing = builder.add_block(List<DataType>(), span)
        builder.blocks[missing].terminator = present(Terminator.Abort)
        let valid = builder.edge(next)
        builder.close(Terminator.SwitchOwnedOptional(payload, source, destination, take valid, Edge(missing, List<usize>())))
        builder.enter(next)
        builder.emit_value(Operation.ConstructOptional(payload, none), carrier.value_type, span)
        let empty = try builder.pop_value(span)
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(source, empty.slot), span))
    }
    var leading = with_capacity<usize>(selected.len())
    for index in 0usize..selected.len() {
        if selected[index].is_none() { leading.push(builder.values[first + index].slot) }
    }
    let inherited = builder.edge(body)
    for operand in inherited.arguments.as_slice() { leading.push(operand) }
    builder.close(Terminator.Jump(Edge(body, take leading)))
}
