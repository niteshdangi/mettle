import alloc.vec.{ List, with_capacity }
import core.text.Text
import nylon_foundation.Span
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile }
import nylon_frontend as frontend
import nylon_ir.{ Comparison, ExtOp, Function, FunctionId, Operation }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ CopyPayload, DataType, Pointee, PointerAccess, Scalar, SliceBacking, TypeId, TypeIdentity }
import super.places.{ storage_place }
import super.{ Builder, LoweringError, Value, Work }
import super.operand_helpers.{ Operator, binary, operator, parameter_value }
import super.program_lowering.{ lower }
import super.value_helpers.{ address_value, child }

internal fn stored_array_parts(read types: nylon_types.TypeStore, ty: DataType): (TypeId, u64)? {
    let DataType.Store(id) = ty else { return none }
    if let present(parts) = types.array_parts(id) { return present(parts) }
    if types.is_view(id) {
        let view = types.view(id)
        if types.is_array(view.payload) { return types.array_parts(view.payload) }
    }
    if let present(pointer) = types.pointer_of(ty), let Pointee.Store(inner) = pointer.pointee {
        return types.array_parts(inner)
    }
    none
}

internal fn stored_array_index<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>,
    base: Value, index: Value, element: TypeId, count: u64, writable: bool, span: Span): Value throws LoweringError {
    let address = if builder.types.pointer_of(base.value_type).is_present() || builder.types.stored_type(base.value_type).is_present() ||
        (if let DataType.Store(id) = base.value_type { builder.types.is_view(id) && builder.types.is_array(builder.types.view(id).payload) } else { false }) {
        base
    } else { try address_value(mut builder, checked, base, span) }
    let elem_ty = if let present(scalar) = nylon_types.id_scalar(element) { DataType.from_scalar(scalar) }
        else { DataType.Store(element) }
    let present(slice_element) = builder.types.slice_element_from_data(elem_ty) else { throw LoweringError.Inconsistent(span) }
    let slice = builder.types.tracked_slice(slice_element, SliceBacking.Anonymous)
    builder.emit(Operation.Integer(Scalar.Usize, count as u128), Scalar.Usize, span)
    let length = try builder.pop_value(span)
    builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice, address.slot, length.slot)), slice, span)
    let view = try builder.pop_value(span)
    let result = if writable { builder.types.as_place(elem_ty).or(elem_ty) }
        else { builder.types.as_read_place(elem_ty).or(elem_ty) }
    builder.emit_value(Operation.SliceIndex(view.slot, index.slot, try index.scalar(span), result, writable), result, span)
    try builder.pop_value(span)
}

internal fn eval_simple_index<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>,
    read expressions: BodyFacts, read signature: frontend.Function, idx_id: NodeId): Value throws LoweringError {
    let idx_node = parsed.nodes[idx_id.index as usize]
    let span = idx_node.span
    if idx_node.kind.is(NodeKind.Group) {
        return try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, child(parsed, idx_node, 0usize))
    }
    let present(idx_fact) = expressions.expression(idx_id) else { throw LoweringError.Inconsistent(span) }
    if let present(bits) = idx_fact.integer {
        let sc = idx_fact.scalar.or(Scalar.Usize)
        builder.emit(Operation.Integer(sc, bits), sc, span)
        return try builder.pop_value(span)
    }
    if idx_node.kind.is(NodeKind.Cast) {
        let inner = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, child(parsed, idx_node, 0usize))
        let dst = idx_fact.scalar.or(Scalar.Usize)
        let src = try inner.scalar(span)
        if !src.is(dst) {
            builder.emit(Operation.Cast(src, dst, inner.slot), dst, span)
            return try builder.pop_value(span)
        }
        return inner
    }
    if idx_node.kind.is(NodeKind.Unary), (try operator(source, idx_node)).is(Operator.Dereference) {
        let inner = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, child(parsed, idx_node, 0usize))
        return try builder.load(inner, span)
    }
    if idx_node.kind.is(NodeKind.Binary) {
        let lhs = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, child(parsed, idx_node, 0usize))
        let rhs = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, child(parsed, idx_node, 1usize))
        let op = try operator(source, idx_node)
        let operation = try binary(builder.types, op, lhs, rhs, span)
        let sc = try lhs.scalar(span)
        builder.emit(take operation, sc, span)
        return try builder.pop_value(span)
    }
    if idx_node.kind.is(NodeKind.Field) || idx_node.kind.is(NodeKind.Index) {
        let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, idx_id, false)
        return try builder.load(place, span)
    }
    if idx_node.kind.is(NodeKind.Call) {
        if let present(Binding.SliceLength(empty)) = idx_fact.binding {
            let callee = parsed.nodes[child(parsed, idx_node, 0usize).index as usize]
            let recv_id = child(parsed, callee, 0usize)
            let recv_val = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, recv_id)
            builder.emit(Operation.SliceLength(recv_val.slot), Scalar.Usize, span)
            if empty {
                let l = try builder.pop_value(span)
                builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
                let z = try builder.pop_value(span)
                builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, l.slot, z.slot), Scalar.Bool, span)
            }
            return try builder.pop_value(span)
        }
        if let present(Binding.Function(target) | Binding.ValueReceiverCall(target)) = idx_fact.binding {
            let callee = parsed.nodes[child(parsed, idx_node, 0usize).index as usize]
            let args_node = parsed.nodes[child(parsed, idx_node, 1usize).index as usize]
            var call_args = List<usize>()
            if callee.kind.is(NodeKind.Field) {
                let recv_id = child(parsed, callee, 0usize)
                let recv_p = try storage_place(mut builder, source, parsed, checked, expressions, signature, recv_id, false)
                // A method reached through `Deref`: its member records the projecting call.
                let projector = if let present(member_fact) = expressions.expression(child(parsed, callee, 1usize)),
                    let present(Binding.Function(found)) = member_fact.binding,
                    checked[found.module_index].functions[found.index].parameters.len() == 1usize { present(found) } else { none }
                if let present(projecting) = projector {
                    let projected_ty = checked[projecting.module_index].functions[projecting.index].result
                    var projector_args = List<usize>()
                    projector_args.push(recv_p.slot)
                    builder.emit_value(Operation.Call(FunctionId(projecting.module_index, projecting.index), take projector_args), projected_ty, span)
                    let projected = try builder.pop_value(span)
                    call_args.push(projected.slot)
                } else {
                    call_args.push(recv_p.slot)
                }
            }
            for ai in args_node.children.begin..args_node.children.end {
                let av = try eval_simple_index(mut builder, source, parsed, checked, expressions, signature, parsed.children[ai as usize])
                call_args.push(av.slot)
            }
            let res_ty = checked[target.module_index].functions[target.index].result
            builder.emit_value(Operation.Call(FunctionId(target.module_index, target.index), take call_args), res_ty, span)
            return try builder.pop_value(span)
        }
    }
    if let present(Binding.Local(slot)) = idx_fact.binding {
        let pos = try builder.local_position(slot, span)
        return try builder.load(builder.locals[pos].value, span)
    }
    if let present(Binding.Parameter(index)) = idx_fact.binding {
        let pv = try parameter_value(mut builder, expressions, signature, index, span)
        return try builder.load(pv, span)
    }
    throw LoweringError.Inconsistent(span)
}

internal fn type_name_bytes(read checked: List<CheckedModule>, read types: nylon_types.TypeStore, identity: TypeIdentity): List<u8> {
    let tid = identity.id()
    if types.is_text_data(DataType.Store(tid)) { return b"Text".to_vec() }
    if tid.is_unknown() || types.erased_of(DataType.Store(tid)).is_present() { return b"any".to_vec() }
    if types.is_slice(tid) {
        let elem = type_name_bytes(checked, types, TypeIdentity.Store(types.slice(tid).element))
        var bytes = with_capacity<u8>(elem.len() + 2usize)
        bytes.push(b'[')
        bytes.extend_from_slice(elem.as_slice())
        bytes.push(b']')
        return take bytes
    }
    if let present(id) = types.product_of(DataType.Store(tid)) {
        return checked[id.module_index].products[id.index].name.as_slice().to_vec()
    }
    if let present(id) = types.enumeration_of(DataType.Store(tid)) {
        return checked[id.module_index].enumerations[id.index].name.as_slice().to_vec()
    }
    if let present(scalar) = nylon_types.id_scalar(tid) {
        return scalar.spelling().as_bytes().to_vec()
    }
    if let present(cp) = types.optional_payload_of(DataType.Store(tid)) {
        if let CopyPayload.Store(inner) = cp, !checked.is_empty() && types.contains(inner) {
            var name = types.name(inner).as_slice().to_vec()
            name.push(b'?')
            return take name
        }
        return b"Optional".to_vec()
    }
    if !checked.is_empty() && types.contains(tid) {
        return types.name(tid).as_slice().to_vec()
    }
    b"store".to_vec()
}

internal fn schedule_array_index<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>, read expressions: BodyFacts,
    read signature: frontend.Function, id: NodeId, addressed: bool, load: bool): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let operand = child(parsed, item, 0usize)
    builder.work.push(Work.ArrayIndex(id, load))
    builder.work.push(Work.Evaluate(child(parsed, item, 1usize)))
    if load {
        if addressed {
            let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, operand)
            builder.values.push(place)
        } else {
            let general_array = if let present(fact) = expressions.expression(operand),
                let present(ty) = super.value_helpers.value_type(mut builder.types, fact) {
                stored_array_parts(builder.types, ty).is_present()
            } else { false }
            if !general_array { builder.work.push(Work.BorrowTemporary(item.span)) }
            builder.work.push(Work.Evaluate(operand))
        }
    }
}

internal fn schedule_slice_bounds<region r>(mut builder: Builder<region r>, lower: NodeId?, upper: NodeId?): Unit {
    if let present(bound) = upper { builder.work.push(Work.Evaluate(bound)) }
    if let present(bound) = lower { builder.work.push(Work.Evaluate(bound)) }
}
