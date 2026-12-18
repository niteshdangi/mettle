import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_frontend.{ CheckedModule }
import nylon_ir.{ Arithmetic, Comparison, ExtOp, FunctionId, Operation }
import nylon_types.{ CopyPayload, DataType, Pointee, PointerAccess, Scalar }
import super.super.{ Builder, LoweringError, Value, Work, owns_value, value_type }
import partition_point.{ lower_partition_array_try_from, lower_partition_partition_point, lower_partition_partition_step }
import retain_resize.{ lower_partition_resize_grow_step, lower_partition_resize_with, lower_partition_retain_collection, lower_partition_retain_step }
import sort_phases.{ lower_partition_sort_cache_key, lower_partition_sort_cache_start, lower_partition_sort_finish_compare, lower_partition_sort_key_first }
import sort_slice.{ lower_partition_sort_slice }
import sort_stable.{ lower_partition_sort_stable_cached, lower_partition_sort_stable_finish, lower_partition_sort_stable_key_first }

internal module sort_slice;
internal module sort_stable;
internal module sort_phases;
internal module retain_resize;
internal module partition_point;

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
    let present(function) = sort_runtime_function(checked, b"nylon_rt_dealloc") else { throw LoweringError.Inconsistent(span) }
    let pointer = try sort_cache_ptr(mut builder, base, span)
    let raw_type = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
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
    let ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.Usize)))
    builder.emit_value(Operation.Ext(ExtOp.make(4u8, usize_ty, stk_ptr.slot, idx_slot)), ptr_ty, span)
    let slot_ptr = try builder.pop_value(span)
    builder.emit(Operation.Ext(ExtOp.make(6u8, usize_ty, slot_ptr.slot, val.slot)), Scalar.Unit, span)
    let _ = try builder.pop_value(span)
}

fn sort_stk_load<region r>(mut builder: Builder<region r>, stk_ptr: Value, idx_slot: usize, span: Span): Value throws LoweringError {
    let usize_ty = DataType.from_scalar(Scalar.Usize)
    let ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.Usize)))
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

internal fn lower_partition<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, task: Work): Unit throws LoweringError {
    match task {
        Work.ArrayTryFrom(list, array, length, span) => { try lower_partition_array_try_from(mut builder, checked, list, array, length, span) },
        Work.SortSlice(body_expr, slot_a, target_pt, by_key, is_list, stable, cached, span) => { try lower_partition_sort_slice(mut builder, checked, body_expr, slot_a, target_pt, by_key, is_list, stable, cached, span) },
        Work.SortKeyFirst(body_expr, slot_a, elem_pt, base, locals, inner_hdr, next_outer, span) => { try lower_partition_sort_key_first(mut builder, checked, body_expr, slot_a, elem_pt, base, locals, inner_hdr, next_outer, span) },
        Work.SortFinishCompare(elem_pt, by_key, base, locals, inner_hdr, next_outer, span) => { try lower_partition_sort_finish_compare(mut builder, checked, elem_pt, by_key, base, locals, inner_hdr, next_outer, span) },
        Work.SortCacheStart(body_expr, slot_a, elem_pt, scalar, base, header, span) => { try lower_partition_sort_cache_start(mut builder, checked, body_expr, slot_a, elem_pt, scalar, base, header, span) },
        Work.SortCacheKey(scalar, base, locals, header, span) => { try lower_partition_sort_cache_key(mut builder, scalar, base, locals, header, span) },
        Work.SortStableCached(base, scalar, locals, targets, span) => { try lower_partition_sort_stable_cached(mut builder, base, scalar, locals, targets, span) },
        Work.SortStableKeyFirst(body_expr, slot_a, elem_pt, base, locals, targets, span) => { try lower_partition_sort_stable_key_first(mut builder, checked, body_expr, slot_a, elem_pt, base, locals, targets, span) },
        Work.SortStableFinish(by_key, base, locals, targets, span) => { try lower_partition_sort_stable_finish(mut builder, checked, by_key, base, locals, targets, span) },
        Work.RetainCollection(body_expr, slot_a, target_pt, is_mut, is_deque, span) => { try lower_partition_retain_collection(mut builder, checked, body_expr, slot_a, target_pt, is_mut, is_deque, span) },
        Work.RetainStep(elem_pt, is_deque, base, locals, loop_hdr, span) => { try lower_partition_retain_step(mut builder, checked, elem_pt, is_deque, base, locals, loop_hdr, span) },
        Work.ResizeWith(body_expr, prod, elem_pt, push_fn, span) => { try lower_partition_resize_with(mut builder, checked, body_expr, prod, elem_pt, push_fn, span) },
        Work.ResizeGrowStep(prod, push_fn, base, locals, grow_hdr, span) => { try lower_partition_resize_grow_step(mut builder, push_fn, base, locals, grow_hdr, span) },
        Work.PartitionPoint(predicate, slot, list, span) => { try lower_partition_partition_point(mut builder, checked, predicate, slot, list, span) },
        Work.PartitionStep(base, locals, header, done, span) => { try lower_partition_partition_step(mut builder, base, locals, header, done, span) },
        _ => { panic("unexpected partition work") }
    }
}
