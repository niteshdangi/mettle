import alloc.vec.{ List, with_capacity }
import nylon_foundation.{ Span }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile }
import nylon_frontend as frontend
import nylon_ir.{ Arithmetic, Comparison, ExtOp, Function, FunctionId, Enumeration, Operation, Product, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ CopyPayload, DataType, FieldType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking }
import super.places.{ storage_place }
import super.patterns.{ field_data_type }
import super.{ Builder, LoweringError, Value }
import super.value_helpers.{ owns_value, value_type }
import super.zero_values.{ emit_zero_value }

internal fn lower_unwrap_outcome<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, at: Span): Unit throws LoweringError {
    let popped = try builder.pop_value(at)
    let input = try builder.root_owned_outcome(popped, owns_value(checked, builder.types, popped.value_type), at)
    let present(outcome) = builder.types.outcome_of(input.value_type) else { throw LoweringError.Inconsistent(at) }
    let ok_ty = builder.types.effect_value_type(outcome.ok)
    let err_ty = builder.types.effect_value_type(outcome.err)
    let ok_owned = owns_value(checked, builder.types, ok_ty)
    let err_owned = owns_value(checked, builder.types, err_ty)
    let ok_root = if ok_owned { builder.new_root(ok_ty, none).root } else { none }
    let err_root = if err_owned { builder.new_root(err_ty, none).root } else { none }
    let ok_block = builder.continuation(if ok_owned { none } else { present(ok_ty) }, at)
    let err_block = builder.continuation(if err_owned { none } else { present(err_ty) }, at)
    let succeeded = builder.edge(ok_block)
    let failed = builder.edge(err_block)
    if let present(root) = input.root {
        builder.close(Terminator.SwitchOwnedOutcome(outcome, root, ok_root, err_root, take succeeded, take failed))
    } else {
        builder.close(Terminator.SwitchOutcome(outcome, input.slot, take succeeded, take failed))
    }
    builder.enter(err_block)
    let err_value = if let present(root) = err_root { Value(0usize, err_ty, present(root)) }
        else { try builder.pop_value(at) }
    try builder.finish(err_value, true, at)
    builder.enter(ok_block)
    if let present(root) = ok_root {
        builder.values.push(Value(0usize, ok_ty, present(root)))
    }
}

internal fn lower_to_vec<region r>(mut builder: Builder<region r>, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts,
    push_fn: FunctionId, id: NodeId, span: Span): Unit throws LoweringError {
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let (recv_id, clone_fn) = match fact.binding {
        present(Binding.ToVec(_, recv)) => (recv, none),
        present(Binding.ClonedToVec(_, clone, recv)) => (recv, present(clone)),
        _ => { throw LoweringError.Inconsistent(span) }
    }
    let fact_vt = value_type(mut builder.types, fact)
    let present(list_id) = builder.types.product_or_place_opt(fact_vt) else {
        throw LoweringError.Inconsistent(span)
    }
    let list_ty = builder.types.product_data(list_id)
    let list_fields = read checked[list_id.module_index].products[list_id.index].fields
    var ctor_args = with_capacity<usize>(list_fields.len())
    for fi in 0usize..list_fields.len() {
        let ft = try field_data_type(mut builder.types, list_fields[fi].field_type, span)
        if fi == 0usize, let present(_) = builder.types.pointer_of(ft) {
            builder.emit(Operation.Integer(Scalar.Usize, 8u128), Scalar.Usize, span)
            let align_v = try builder.pop_value(span)
            builder.emit_value(Operation.Ext(ExtOp.make(0u8, ft, align_v.slot)), ft, span)
            let p_v = try builder.pop_value(span)
            ctor_args.push(p_v.slot)
        } else {
            let z = try emit_zero_value(mut builder, checked, ft, span)
            ctor_args.push(z.slot)
        }
    }
    let rn = parsed.nodes[recv_id.index as usize]
    if rn.kind.is(NodeKind.Array) {
        let count = (rn.children.end - rn.children.begin) as usize
        var elems = with_capacity<Value>(count)
        for _ in 0usize..count { elems.push(try builder.pop_value(span)) }
        elems.reverse()
        builder.emit_value(Operation.Construct(list_id, take ctor_args), list_ty, span)
        try builder.protect(list_ty, span)
        let list_root_val = try builder.pop_value(span)
        let present(list_root) = list_root_val.root else { throw LoweringError.Inconsistent(span) }
        for elem in elems.as_slice() {
            let ev = try builder.take_value(elem, span)
            builder.emit_value(Operation.BorrowOwned(list_root, true), builder.types.place(Pointee.Product(list_id), PointerAccess.Mut), span)
            let place = try builder.pop_value(span)
            builder.emit_value(Operation.Call(FunctionId(push_fn.module_index, push_fn.index), alloc.vec.from_array([place.slot, ev.slot])), DataType.from_scalar(Scalar.Unit), span)
            let _ = try builder.pop_value(span)
        }
        builder.values.push(list_root_val)
        return
    }
    let slice = try builder.pop_value(span)
    builder.emit_value(Operation.Construct(list_id, take ctor_args), list_ty, span)
    try builder.protect(list_ty, span)
    let list_root_val = try builder.pop_value(span)
    let present(list_root) = list_root_val.root else { throw LoweringError.Inconsistent(span) }
    builder.emit(Operation.SliceLength(slice.slot), Scalar.Usize, span)
    let len_val = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    let zero_idx = try builder.pop_value(span)
    let base_vals = builder.values.len()
    let done = builder.continuation(none, span)
    builder.values.push(zero_idx)
    builder.values.push(len_val)
    builder.values.push(slice)
    let header = builder.continuation(none, span)
    let body_block = builder.continuation(none, span)
    let enter_edge = builder.edge(header)
    builder.close(Terminator.Jump(take enter_edge))
    builder.enter(header)
    let h_idx = builder.values[base_vals]
    let h_len = builder.values[base_vals + 1usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, h_idx.slot, h_len.slot), Scalar.Bool, span)
    let cond = try builder.pop_value(span)
    let yes_edge = builder.edge(body_block)
    let _ = builder.values.pop()
    let _ = builder.values.pop()
    let _ = builder.values.pop()
    let no_edge = builder.edge(done)
    builder.close(Terminator.Branch(cond.slot, take yes_edge, take no_edge))
    builder.enter(body_block)
    let b_idx = builder.values[base_vals]
    let b_len = builder.values[base_vals + 1usize]
    let b_slice = builder.values[base_vals + 2usize]
    let present(elem_ty) = builder.types.slice_element_of(b_slice.value_type) else { throw LoweringError.Inconsistent(span) }
    let elem = if let present(clone) = clone_fn {
        // Owned elements: borrow each in place and push its clone.
        let present(elem_id) = builder.types.product_of(builder.types.stored_type(elem_ty).or(elem_ty)) else { throw LoweringError.Inconsistent(span) }
        let place_ty = builder.types.place(Pointee.Product(elem_id), PointerAccess.Read)
        builder.emit_value(Operation.SliceIndex(b_slice.slot, b_idx.slot, Scalar.Usize, place_ty, false), place_ty, span)
        let place = try builder.pop_value(span)
        builder.emit_value(Operation.Call(FunctionId(clone.module_index, clone.index), alloc.vec.from_array([place.slot])), builder.types.product_data(elem_id), span)
        try builder.pop_value(span)
    } else {
        builder.emit_value(Operation.SliceIndex(b_slice.slot, b_idx.slot, Scalar.Usize, elem_ty, false), elem_ty, span)
        try builder.pop_value(span)
    }
    builder.emit_value(Operation.BorrowOwned(list_root, true), builder.types.place(Pointee.Product(list_id), PointerAccess.Mut), span)
    let place = try builder.pop_value(span)
    builder.emit_value(Operation.Call(FunctionId(push_fn.module_index, push_fn.index), alloc.vec.from_array([place.slot, elem.slot])), DataType.from_scalar(Scalar.Unit), span)
    let _ = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let one = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, b_idx.slot, one.slot), Scalar.Usize, span)
    let next_idx = try builder.pop_value(span)
    builder.values[base_vals] = next_idx
    builder.values[base_vals + 1usize] = b_len
    builder.values[base_vals + 2usize] = b_slice
    let back_edge = builder.edge(header)
    builder.close(Terminator.Jump(take back_edge))
    builder.enter(done)
    builder.values.push(list_root_val)
}

// A list index is a usize; an unsuffixed literal can reach here typed as another integer.
internal fn usize_index<region r>(mut builder: Builder<region r>, idx: Value, span: Span): Value throws LoweringError {
    let present(scalar) = idx.value_type.scalar() else { return idx }
    if scalar.is(Scalar.Usize) || scalar.integer_width() == 0u32 { return idx }
    builder.emit(Operation.Cast(scalar, Scalar.Usize, idx.slot), Scalar.Usize, span)
    try builder.pop_value(span)
}

internal fn emit_collection_index<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>,
    product: ProductId, base: Value, by_address: bool, given_idx: Value, elem_ty: DataType, span: Span): (Value, DataType) throws LoweringError {
    let idx = try usize_index(mut builder, given_idx, span)
    let prod = read checked[product.module_index].products[product.index]
    let ptr_dt = try field_data_type(mut builder.types, prod.fields[0usize].field_type, span)
    let is_deque = prod.fields.len() >= 4usize &&
        (try field_data_type(mut builder.types, prod.fields[1usize].field_type, span)).is_scalar(Scalar.Usize) &&
        (try field_data_type(mut builder.types, prod.fields[2usize].field_type, span)).is_scalar(Scalar.Usize) &&
        (try field_data_type(mut builder.types, prod.fields[3usize].field_type, span)).is_scalar(Scalar.Usize)
    if by_address {
        builder.emit_value(Operation.LoadField(product, 0usize, base.slot), ptr_dt, span)
    } else {
        builder.emit_value(Operation.Project(product, 0usize, base.slot), ptr_dt, span)
    }
    var ptr_val = try builder.pop_value(span)
    let len_field = if is_deque { 3usize } else { 1usize }
    if by_address {
        builder.emit_value(Operation.LoadField(product, len_field, base.slot), DataType.from_scalar(Scalar.Usize), span)
    } else {
        builder.emit_value(Operation.Project(product, len_field, base.slot), DataType.from_scalar(Scalar.Usize), span)
    }
    let len_val = try builder.pop_value(span)
    var cap_opt: Value? = none
    var head_opt: Value? = none
    if is_deque {
        if by_address {
            builder.emit_value(Operation.LoadField(product, 1usize, base.slot), DataType.from_scalar(Scalar.Usize), span)
        } else {
            builder.emit_value(Operation.Project(product, 1usize, base.slot), DataType.from_scalar(Scalar.Usize), span)
        }
        cap_opt = present(try builder.pop_value(span))
        if by_address {
            builder.emit_value(Operation.LoadField(product, 2usize, base.slot), DataType.from_scalar(Scalar.Usize), span)
        } else {
            builder.emit_value(Operation.Project(product, 2usize, base.slot), DataType.from_scalar(Scalar.Usize), span)
        }
        head_opt = present(try builder.pop_value(span))
    }
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, idx.slot, len_val.slot), Scalar.Bool, span)
    let in_b = try builder.pop_value(span)
    let static_text = builder.types.text_data(SliceBacking.Static)
    let base_vals = builder.values.len()
    builder.values.push(ptr_val)
    builder.values.push(idx)
    if let present(c) = cap_opt { builder.values.push(c) }
    if let present(h) = head_opt { builder.values.push(h) }
    let ok_b = builder.continuation(none, span)
    let bad_b = builder.continuation(none, span)
    let j_ok = builder.edge(ok_b)
    let j_bad = builder.edge(bad_b)
    builder.close(Terminator.Branch(in_b.slot, take j_ok, take j_bad))
    builder.enter(bad_b)
    builder.emit_value(Operation.StaticView(b"index out of bounds".to_vec(), true), static_text, span)
    let msg = try builder.pop_value(span)
    builder.close(Terminator.Panic(msg.slot))
    builder.enter(ok_b)
    ptr_val = builder.values[base_vals]
    var phys_idx = builder.values[base_vals + 1usize]
    if is_deque {
        let cap_val = builder.values[base_vals + 2usize]
        let head_val = builder.values[base_vals + 3usize]
        builder.values.truncate(base_vals)
        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, head_val.slot, phys_idx.slot), Scalar.Usize, span)
        let sum_val = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, sum_val.slot, cap_val.slot), Scalar.Bool, span)
        let no_wrap = try builder.pop_value(span)
        builder.values.push(ptr_val)
        let done_b = builder.continuation(present(DataType.from_scalar(Scalar.Usize)), span)
        builder.values.push(sum_val)
        builder.values.push(cap_val)
        let nowrap_b = builder.continuation(none, span)
        let wrap_b = builder.continuation(none, span)
        let j_nw = builder.edge(nowrap_b)
        let j_w = builder.edge(wrap_b)
        builder.close(Terminator.Branch(no_wrap.slot, take j_nw, take j_w))
        builder.enter(wrap_b)
        let w_cap = try builder.pop_value(span)
        let w_sum = try builder.pop_value(span)
        builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, w_sum.slot, w_cap.slot), Scalar.Usize, span)
        let j_done_w = builder.edge(done_b)
        builder.close(Terminator.Jump(take j_done_w))
        builder.enter(nowrap_b)
        let _ = try builder.pop_value(span)
        let j_done_nw = builder.edge(done_b)
        builder.close(Terminator.Jump(take j_done_nw))
        builder.enter(done_b)
        phys_idx = try builder.pop_value(span)
        ptr_val = try builder.pop_value(span)
    } else {
        builder.values.truncate(base_vals)
    }
    builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, ptr_val.slot, phys_idx.slot)), ptr_dt, span)
    (try builder.pop_value(span), ptr_dt)
}

internal fn lower_list_index<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts,
    read signature: frontend.Function, product: ProductId, id: NodeId, base_id: NodeId, is_place: bool, span: Span): Unit throws LoweringError {
    let idx = try builder.pop_value(span)
    let base = if is_place {
        try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id)
    } else {
        try builder.pop_value(span)
    }
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let present(elem_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
    let base = if let present((rp, _)) = builder.types.region_product_of(base.value_type) {
        let place_ty = builder.types.place(Pointee.Product(rp), PointerAccess.Read)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, place_ty, base.slot)), place_ty, span)
        try builder.pop_value(span)
    } else { base }
    let by_address = builder.types.is_read_place(base.value_type) || base.value_type.is(builder.types.place(Pointee.Product(product), PointerAccess.Mut)) ||
        (if let present(pt) = builder.types.pointer_of(base.value_type), let Pointee.Product(pp) = pt.pointee { pp.is(product) } else { false })
    if let present(CopyPayload.Product(payload)) = builder.types.optional_payload_of(elem_ty), owns_value(checked, builder.types, elem_ty) {
        let (elem_ptr, _) = try emit_collection_index(mut builder, checked, product, base, by_address, idx, elem_ty, span)
        let cell = builder.types.optional_cell(payload, PointerAccess.Mut)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, cell, elem_ptr.slot)), cell, span)
        return
    }
    if let present(p) = builder.types.read_product_place(elem_ty) {
        let prod_ty = builder.types.product_data(p)
        let (elem_ptr, _) = try emit_collection_index(mut builder, checked, product, base, by_address, idx, prod_ty, span)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, elem_ty, elem_ptr.slot)), elem_ty, span)
        return
    }
    if let present(p) = builder.types.product_of(elem_ty), owns_value(checked, builder.types, elem_ty) {
        let (elem_ptr, _) = try emit_collection_index(mut builder, checked, product, base, by_address, idx, elem_ty, span)
        let rp = builder.types.place(Pointee.Product(p), PointerAccess.Read)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, rp, elem_ptr.slot)), rp, span)
        return
    }
    if let present(e) = builder.types.enumeration_of(elem_ty), owns_value(checked, builder.types, elem_ty) {
        let (elem_ptr, _) = try emit_collection_index(mut builder, checked, product, base, by_address, idx, elem_ty, span)
        let re = builder.types.place(Pointee.Enumeration(e), PointerAccess.Read)
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, re, elem_ptr.slot)), re, span)
        return
    }
    let (elem_ptr, _) = try emit_collection_index(mut builder, checked, product, base, by_address, idx, elem_ty, span)
    builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_ty, elem_ptr.slot)), elem_ty, span)
}

internal fn unwrap_byte_list_chain(read checked: List<CheckedModule>, read types: nylon_types.TypeStore, start: ProductId): List<ProductId>? {
    var chain = List<ProductId>()
    var cur = start
    var depth = 0usize
    while depth < 4usize {
        let cur_m = cur.module_index
        let cur_i = cur.index
        chain.push(ProductId(cur_m, cur_i))
        let cf = read checked[cur_m].products[cur_i].fields
        if cf.len() == 4usize, let present(fpt) = types.field_pointer_of(cf[0usize].field_type),
            let Pointee.Scalar(Scalar.U8) = fpt.pointee {
            return present(take chain)
        }
        if cf.len() == 1usize, let FieldType.Store(ft0) = cf[0usize].field_type,
            let present(inner) = types.product_of(DataType.Store(ft0)) {
            cur = inner
            depth += 1usize
        } else { break }
    }
    none
}
