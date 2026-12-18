import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, Pointee, ProductId, Scalar, SliceElement }
import super.super.super.{ Binding, CheckError, CheckPhase, CheckReason, Context, Body, Fact, FunctionId, GenericArgument, NominalType, ProductDemand, ValueType, child, declared_module, expression, name, node, require_type, ungroup, unsupported_reason }
import super.super.store_support.{ require_value_type, store_scalar, store_value_type }
import super.super.super.types.nominal_types.{ product_pointee, signature_type }
import super.{ ReceiverCall }
import super.receiver_entry.{ partition_predicate }

pub parent fn can_inline_sort_closure<region r>(read context: Context<region r>, closure_arg: NodeId, by_key: bool): bool {
    let parsed = read context.source.syntax
    let closure = node(parsed, ungroup(parsed, closure_arg))
    if !closure.kind.is(NodeKind.Closure) || closure.children.end - closure.children.begin != 3u32 { return false }
    if node(parsed, child(parsed, closure, 1u32)).kind.is(NodeKind.TypeEffect) { return false }
    let inputs = node(parsed, child(parsed, closure, 0u32))
    let expected_params = if by_key { 1u32 } else { 2u32 }
    if inputs.children.end - inputs.children.begin != expected_params { return false }
    let p0 = node(parsed, child(parsed, inputs, 0u32))
    if p0.children.end - p0.children.begin != 2u32 { return false }
    if !by_key {
        let p1 = node(parsed, child(parsed, inputs, 1u32))
        if p1.children.end - p1.children.begin != 2u32 { return false }
    }
    if by_key {
        let ret_ann = node(parsed, child(parsed, closure, 1u32))
        let success(Pointee.Scalar(key_scalar)) = capture product_pointee(context.sources, context.declarations, context.mounts, context.libraries, context.owner.module_index, none, ret_ann) else {
            return false
        }
        match key_scalar {
            Scalar.F32 | Scalar.F64 | Scalar.Never => { return false },
            _ => {}
        }
    }
    true
}

fn validate_sort_param_annotation<region r>(read context: Context<region r>, param: SyntaxNode, expected: Pointee): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if let present(op) = param.operation {
        let sp = parsed.tokens[op as usize].span
        let mode = read bytes[sp.begin as usize..sp.end as usize]
        if mode == b"mut" || mode == b"take" {
            throw CheckError(CheckPhase.Type, param.span, "sort comparator parameter cannot be mutable")
        }
    }
    if param.children.end - param.children.begin != 2u32 { return }
    let ann = node(parsed, child(parsed, param, 1u32))
    let raw = if ann.kind.is(NodeKind.TypeBorrow) && ann.children.end - ann.children.begin >= 1u32 {
        if let present(op) = ann.operation {
            let sp = parsed.tokens[op as usize].span
            if read bytes[sp.begin as usize..sp.end as usize] == b"mut" {
                throw CheckError(CheckPhase.Type, ann.span, "sort comparator parameter cannot be mutable")
            }
        }
        node(parsed, child(parsed, ann, 0u32))
    } else { ann }
    if let success(actual_pt) = capture product_pointee(context.sources, context.declarations, context.mounts, context.libraries, context.owner.module_index, none, raw) {
        if actual_pt.identity_key() != expected.identity_key() {
            throw CheckError(CheckPhase.Type, ann.span, "sort comparator parameter type does not match slice element type")
        }
        return
    }
    let actual_dt = if let success(GenericArgument.Store(tid)) = capture super.super.super.generics.specialization.call_arguments.generic_call_argument(context, raw) {
        DataType.Store(tid)
    } else {
        try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
            context.mounts, context.libraries, context.owner.module_index, raw, true, false, false, true)
    }
    let matches = match expected {
        Pointee.Scalar(s) => if let present(sc) = store_scalar(actual_dt.id()) { sc.is(s) } else { false },
        Pointee.Product(p) => if let present(ap) = context.types.store.product_of(actual_dt) { p.is(ap) } else { false },
        Pointee.Enumeration(e) => if let present(ae) = context.types.store.enumeration_of(actual_dt) { e.is(ae) } else { false },
        Pointee.Store(tid) => actual_dt.id().same(tid),
        _ => false
    }
    if !matches {
        throw CheckError(CheckPhase.Type, ann.span, "sort comparator parameter type does not match slice element type")
    }
}

internal fn check_sort_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    closure_arg: NodeId, known_elem: Pointee?, list: ProductId?, by_key: bool, stable: bool, reachable: bool,
    cached: bool = false): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let closure = node(parsed, ungroup(parsed, closure_arg))
    if !closure.kind.is(NodeKind.Closure) || closure.children.end - closure.children.begin != 3u32 ||
        node(parsed, child(parsed, closure, 1u32)).kind.is(NodeKind.TypeEffect) {
        let _ = try expression(context, mut body, closure_arg, reachable, false, false, none, false, false, true)
        throw CheckError(CheckPhase.Type, closure.span, "sort comparator must be a closure")
    }
    let inputs = node(parsed, child(parsed, closure, 0u32))
    let expected_params = if by_key { 1u32 } else { 2u32 }
    if inputs.children.end - inputs.children.begin != expected_params { throw unsupported_reason(inputs.span, CheckReason.UnsupportedClosureShape) }
    let p0 = node(parsed, child(parsed, inputs, 0u32))
    if p0.children.end - p0.children.begin != 2u32 { throw unsupported_reason(p0.span, CheckReason.UnsupportedClosureShape) }
    let elem_pt = if let present(pt) = known_elem {
        try validate_sort_param_annotation(context, p0, pt)
        pt
    } else {
        let ann0 = node(parsed, child(parsed, p0, 1u32))
        let raw0 = if ann0.kind.is(NodeKind.TypeBorrow) && ann0.children.end - ann0.children.begin >= 1u32 {
            node(parsed, child(parsed, ann0, 0u32))
        } else { ann0 }
        let pt = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries, context.owner.module_index, none, raw0)
        try validate_sort_param_annotation(context, p0, pt)
        pt
    }
    let elem_vt = match elem_pt {
        Pointee.Scalar(s) => ValueType.Concrete(s),
        Pointee.Product(p) => ValueType.ReadProduct(p),
        Pointee.Enumeration(e) => ValueType.Enumeration(e),
        Pointee.Store(tid) => store_value_type(context, tid),
        _ => throw unsupported_reason(closure.span, CheckReason.UnsupportedSliceElement)
    }
    let closure_body = child(parsed, closure, 2u32)
    let mark = body.shadows.len()
    let slot_a = body.local_count
    body.local_count += if by_key { 1usize } else { 2usize }
    let id0 = try name(bytes, parsed, node(parsed, child(parsed, p0, 0u32)))
    body.bind_local(take id0, super.super.super.Local(present(elem_vt), Binding.Local(slot_a), false))
    if !by_key {
        let p1 = node(parsed, child(parsed, inputs, 1u32))
        if p1.children.end - p1.children.begin != 2u32 { throw unsupported_reason(p1.span, CheckReason.UnsupportedClosureShape) }
        try validate_sort_param_annotation(context, p1, elem_pt)
        let id1 = try name(bytes, parsed, node(parsed, child(parsed, p1, 0u32)))
        body.bind_local(take id1, super.super.super.Local(present(elem_vt), Binding.Local(slot_a + 1usize), false))
    }
    var key_scalar: Scalar? = none
    if by_key {
        let ret_ann = node(parsed, child(parsed, closure, 1u32))
        let key_pt = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries, context.owner.module_index, none, ret_ann)
        let Pointee.Scalar(key_sc) = key_pt else { throw unsupported_reason(ret_ann.span, CheckReason.UnsupportedSortKey) }
        if cached { key_scalar = present(key_sc) }
        let exp_key = ValueType.Concrete(key_sc)
        let res_k = try expression(context, mut body, closure_body, reachable, false, false, present(exp_key))
        try require_value_type(context, mut body, res_k, exp_key, node(parsed, closure_body).span)
    } else {
        let present(core_root) = context.libraries.get(b"core".to_vec()) else { throw unsupported_reason(closure.span, CheckReason.UnsupportedReceiverMethod) }
        let present(cmp_mod) = declared_module(context.sources, *core_root, b"cmp".to_vec()) else { throw unsupported_reason(closure.span, CheckReason.UnsupportedReceiverMethod) }
        let present(found_ord) = context.declarations[cmp_mod.index].type_names.get(b"Ordering".to_vec()) else { throw unsupported_reason(closure.span, CheckReason.UnsupportedReceiverMethod) }
        let NominalType.Enumeration(ord_id) = *found_ord else { throw unsupported_reason(closure.span, CheckReason.UnsupportedReceiverMethod) }
        let ret_ann = node(parsed, child(parsed, closure, 1u32))
        let ret_matches = match capture product_pointee(context.sources, context.declarations, context.mounts, context.libraries, context.owner.module_index, none, ret_ann) {
            success(Pointee.Enumeration(ret_enum)) => ret_enum.is(ord_id),
            success(_) => false,
            failure(_) => match capture signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                context.mounts, context.libraries, context.owner.module_index, ret_ann, true, false, false, true) {
                success(ret_dt) => if let present(ret_enum) = context.types.store.enumeration_of(ret_dt) { ret_enum.is(ord_id) } else { false },
                failure(err) => {
                    match err.phase {
                        CheckPhase.Feature => false,
                        _ => { throw err }
                    }
                }
            }
        }
        if !ret_matches {
            throw CheckError(CheckPhase.Type, ret_ann.span, "sort comparator must return Ordering")
        }
        let exp_ord = ValueType.Enumeration(ord_id)
        let res_o = try expression(context, mut body, closure_body, reachable, false, false, present(exp_ord))
        try require_value_type(context, mut body, res_o, exp_ord, node(parsed, closure_body).span)
    }
    body.restore_scope(mark)
    let res = present(ValueType.Concrete(Scalar.Unit))
    let (target_pt, is_list) = if let present(lp) = list { (Pointee.Product(lp), true) } else { (elem_pt, false) }
    body.record(id, Fact(res, present(Binding.SortSlice(closure_body, slot_a, target_pt, by_key, is_list, stable, key_scalar)), none))
    res
}

pub parent fn check_retain_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    closure_arg: NodeId, elem_pt: Pointee, product: ProductId, is_mut: bool, is_deque: bool,
    reachable: bool): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let closure = node(parsed, ungroup(parsed, closure_arg))
    if !closure.kind.is(NodeKind.Closure) || closure.children.end - closure.children.begin != 3u32 {
        let _ = try expression(context, mut body, closure_arg, reachable, false, false, none, false, false, true)
        throw CheckError(CheckPhase.Type, closure.span, "retain predicate must be a closure")
    }
    let inputs = node(parsed, child(parsed, closure, 0u32))
    if inputs.children.end - inputs.children.begin != 1u32 { throw unsupported_reason(inputs.span, CheckReason.UnsupportedClosureShape) }
    let p0 = node(parsed, child(parsed, inputs, 0u32))
    if p0.children.begin == p0.children.end { throw unsupported_reason(p0.span, CheckReason.UnsupportedClosureShape) }
    let elem_vt = match elem_pt {
        Pointee.Scalar(s) => ValueType.Concrete(s),
        Pointee.Product(p) => if is_mut { ValueType.Product(p) } else { ValueType.ReadProduct(p) },
        Pointee.Enumeration(e) => ValueType.Enumeration(e),
        Pointee.Store(tid) => store_value_type(context, tid),
        _ => throw unsupported_reason(closure.span, CheckReason.UnsupportedSliceElement)
    }
    let closure_body = child(parsed, closure, 2u32)
    let mark = body.shadows.len()
    let slot_a = body.local_count
    body.local_count += 1usize
    let id0 = try name(bytes, parsed, node(parsed, child(parsed, p0, 0u32)))
    body.bind_local(take id0, super.super.super.Local(present(elem_vt), Binding.Local(slot_a), is_mut))
    let exp_bool = ValueType.Concrete(Scalar.Bool)
    let res_b = try expression(context, mut body, closure_body, reachable, false, false, present(exp_bool))
    try require_value_type(context, mut body, res_b, exp_bool, node(parsed, closure_body).span)
    body.restore_scope(mark)
    let res = present(ValueType.Concrete(Scalar.Unit))
    body.record(id, Fact(res, present(Binding.RetainCollection(closure_body, slot_a, Pointee.Product(product), is_mut, is_deque)), none))
    res
}

pub parent fn check_resize_with_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    callee_span: Span, n_arg: NodeId, closure_arg: NodeId, elem_pt: Pointee, product: ProductId,
    reachable: bool): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let n_val = try expression(context, mut body, n_arg, reachable, false, false, present(ValueType.Concrete(Scalar.Usize)))
    try require_value_type(context, mut body, n_val, ValueType.Concrete(Scalar.Usize), node(parsed, n_arg).span)
    let closure = node(parsed, ungroup(parsed, closure_arg))
    if !closure.kind.is(NodeKind.Closure) || closure.children.end - closure.children.begin != 3u32 {
        let _ = try expression(context, mut body, closure_arg, reachable, false, false, none, false, false, true)
        throw CheckError(CheckPhase.Type, closure.span, "resize_with generator must be a closure")
    }
    let inputs = node(parsed, child(parsed, closure, 0u32))
    if inputs.children.begin != inputs.children.end { throw unsupported_reason(inputs.span, CheckReason.UnsupportedClosureShape) }
    let present(push_decl) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, b"push".to_vec())) else {
        body.product_demand = present(ProductDemand.GenericMethod(product, b"push".to_vec(), callee_span))
        throw unsupported_reason(callee_span, CheckReason.GenericMethodDemand)
    }
    let present(push_idx) = context.declarations[push_decl.module_index].definition_ids[push_decl.index] else {
        body.product_demand = present(ProductDemand.GenericMethod(product, b"push".to_vec(), callee_span))
        throw unsupported_reason(callee_span, CheckReason.GenericMethodDemand)
    }
    let push_fn = FunctionId(push_decl.module_index, push_idx)
    let elem_vt = ValueType.from_data(context.types.store, context.types.store.pointee_value_type(elem_pt))
    let closure_body = child(parsed, closure, 2u32)
    let res_v = try expression(context, mut body, closure_body, reachable, false, false, present(elem_vt))
    try require_value_type(context, mut body, res_v, elem_vt, node(parsed, closure_body).span)
    let res = present(ValueType.Concrete(Scalar.Unit))
    body.record(id, Fact(res, present(Binding.ResizeWith(n_arg, closure_body, product, elem_pt, push_fn)), none))
    res
}

pub parent fn check_partition_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    arguments: SyntaxNode, element: SliceElement, list: ProductId?, reachable: bool): ReceiverCall throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let (pointee, value) = match element {
        SliceElement.Byte => (Pointee.Scalar(Scalar.U8), ValueType.Concrete(Scalar.U8)),
        SliceElement.Scalar(scalar) => (Pointee.Scalar(scalar), ValueType.Concrete(scalar)),
        SliceElement.Product(product) => (Pointee.Product(product), ValueType.ReadProduct(product)),
        SliceElement.Enumeration(id) => (Pointee.Enumeration(id), ValueType.Enumeration(id)),
        SliceElement.Store(tid) => (Pointee.Store(tid), store_value_type(context, tid)),
        _ => { throw unsupported_reason(arguments.span, CheckReason.UnsupportedSliceElement) }
    }
    let (parameter, predicate) = try partition_predicate(context, arguments, pointee)
    let mark = body.shadows.len()
    let slot = body.local_count
    body.local_count += 1usize
    let identifier = try name(bytes, parsed, node(parsed, parameter))
    body.bind_local(take identifier, super.super.super.Local(present(value), Binding.Local(slot), false))
    let result = try expression(context, mut body, predicate, reachable, false, false, present(ValueType.Concrete(Scalar.Bool)))
    try require_type(context.types.store, mut body, result, ValueType.Concrete(Scalar.Bool), node(parsed, predicate).span)
    body.restore_scope(mark)
    let res = present(ValueType.Concrete(Scalar.Usize))
    body.record(id, Fact(res, present(Binding.PartitionPoint(predicate, slot, list)), none))
    return ReceiverCall.Checked(res)
}
