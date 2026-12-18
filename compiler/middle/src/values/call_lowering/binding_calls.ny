import alloc.vec.{ List, with_capacity }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule }
import nylon_frontend as frontend
import nylon_ir.{ ExtOp, FunctionId, Instruction, Operation }
import nylon_syntax.{ NodeKind, Parsed }
import nylon_types.{ DataType, Scalar }
import super.super.super.{ Builder, LoweringError, Value, child, emit_zero_value, owns_value, value_type }
import super.super.super.unions.{ is_union, union_construct, union_field_type }
import super.{ erased_path, returns_borrowed_view }
import nylon_frontend.Expression
import nylon_types.OutcomeType
import nylon_types.ProductId
import nylon_syntax.SyntaxNode

pub parent fn call_bind_erased_call<region r>(mut builder: Builder<region r>, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, item: SyntaxNode, fact: Expression, mut arguments: List<usize>, mut temp_borrowed_roots: List<usize>, mut temp_forget_roots: List<usize>, receiver_shape: usize, owner: usize, slot: usize): Unit throws LoweringError {
    let callee = parsed.nodes[child(parsed, item, 0usize).index as usize]
    let projected = if callee.kind.is(NodeKind.Field),
        let present(member_fact) = expressions.expression(child(parsed, callee, 1usize)),
        let present(Binding.Function(_)) = member_fact.binding { true } else { false }
    var target_slot = if callee.kind.is(NodeKind.Projection) || projected {
        if arguments.is_empty() { throw LoweringError.Inconsistent(item.span) }
        let first = arguments[0usize]
        var rest = with_capacity<usize>(arguments.len() - 1usize)
        for idx in 1usize..arguments.len() {
            let arg_slot = arguments[idx]
            rest.push(arg_slot)
        }
        arguments = take rest
        first
    } else {
        (try builder.pop_value(item.span)).slot
    }
    var shape = receiver_shape
    for parent in erased_path(checked, receiver_shape, owner).as_slice() {
        let next = checked[0usize].erased_shapes[shape].parents[parent]
        let erased_ty = builder.types.erased_data(next)
        builder.emit_value(Operation.ErasedUpcast(target_slot, parent), erased_ty, item.span)
        target_slot = (try builder.pop_value(item.span)).slot
        shape = next
    }
    let result = checked[0usize].erased_shapes[owner].methods[slot].result
    if let present(error) = checked[0usize].erased_shapes[owner].methods[slot].error {
        // A throwing slot dispatches like an indirect throwing call: the failure edge propagates.
        let invoked = value_type(mut builder.types, fact)
        try builder.invoke(nylon_ir.InvokeTarget.Erased(target_slot, slot), core.mem.replace(mut arguments, List<usize>()), invoked, error, item.span)
        if !builder.blocks[builder.current].terminator.is_present() {
            let keeps_borrow = if let present(r) = invoked { returns_borrowed_view(builder.types, checked, r) } else { false }
            if !keeps_borrow {
                for tr in temp_borrowed_roots.as_slice() {
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                }
            }
            for fr in temp_forget_roots.as_slice() {
                builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                let mv = try builder.pop_value(item.span)
                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                let _ = try builder.pop_value(item.span)
            }
        }
        return
    }
    builder.emit_value(Operation.ErasedCall(target_slot, slot, core.mem.replace(mut arguments, List<usize>())), result, item.span)
    if !returns_borrowed_view(builder.types, checked, result) {
        for tr in temp_borrowed_roots.as_slice() {
            builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
        }
    }
    for fr in temp_forget_roots.as_slice() {
        builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
        let mv = try builder.pop_value(item.span)
        builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
        let _ = try builder.pop_value(item.span)
    }
}

pub parent fn call_bind_indirect_call<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, item: SyntaxNode, fact: Expression, mut arguments: List<usize>, mut temp_borrowed_roots: List<usize>, mut temp_forget_roots: List<usize>, effect: frontend.IndirectEffect): Unit throws LoweringError {
    let target = try builder.pop_value(item.span)
    let present(contract) = builder.types.callable_of(target.value_type) else { throw LoweringError.Inconsistent(item.span) }
    let result = value_type(mut builder.types, fact)
    match effect {
        frontend.IndirectEffect.Propagate(error) => {
            try builder.invoke(nylon_ir.InvokeTarget.Indirect(target.slot, contract), core.mem.replace(mut arguments, List<usize>()), result, error, item.span)
            if !builder.blocks[builder.current].terminator.is_present() {
                let keeps_borrow = if let present(r) = result { returns_borrowed_view(builder.types, checked, r) } else { false }
                if !keeps_borrow {
                    for tr in temp_borrowed_roots.as_slice() {
                        builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                    }
                }
                for fr in temp_forget_roots.as_slice() {
                    builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                    let mv = try builder.pop_value(item.span)
                    builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                    let _ = try builder.pop_value(item.span)
                }
            }
        },
        frontend.IndirectEffect.Plain | frontend.IndirectEffect.Capture => {
            let present(value) = result else { throw LoweringError.Inconsistent(item.span) }
            let capturing = if let frontend.IndirectEffect.Capture = effect { true } else { false }
            builder.emit_value(Operation.IndirectCall(target.slot, contract, core.mem.replace(mut arguments, List<usize>()), capturing), value, item.span)
            // An owned product or enumeration result is rooted, as for a direct call.
            if (builder.types.product_of(value).is_present() || builder.types.enumeration_of(value).is_present()) &&
                owns_value(checked, builder.types, value) {
                try builder.protect(value, item.span)
            }
            if !returns_borrowed_view(builder.types, checked, value) {
                for tr in temp_borrowed_roots.as_slice() {
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
                }
            }
            for fr in temp_forget_roots.as_slice() {
                builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
                let mv = try builder.pop_value(item.span)
                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
                let _ = try builder.pop_value(item.span)
            }
        }
    }
}

pub parent fn call_bind_throwing_call<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, item: SyntaxNode, fact: Expression, mut arguments: List<usize>, mut temp_borrowed_roots: List<usize>, mut temp_forget_roots: List<usize>, first_default: usize, target: frontend.FunctionId, error: DataType): Unit throws LoweringError {
    let callee_res = checked[target.module_index].functions[target.index].result
    let result = if builder.types.product_of(callee_res).is_present() { present(callee_res) } else { value_type(mut builder.types, fact) }
    let owned = if let present(ty) = result { owns_value(checked, builder.types, ty) } else { false }
    let err_owned = owns_value(checked, builder.types, error)
    try builder.invoke(nylon_ir.InvokeTarget.Direct(FunctionId(target.module_index, target.index)), core.mem.replace(mut arguments, List<usize>()),
        result, error, item.span, present(first_default), owned, err_owned)
    if !builder.blocks[builder.current].terminator.is_present() {
        let keeps_borrow = if let present(r) = result { returns_borrowed_view(builder.types, checked, r) } else { false }
        if !keeps_borrow {
            for tr in temp_borrowed_roots.as_slice() {
                builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
            }
        }
        for fr in temp_forget_roots.as_slice() {
            builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
            let mv = try builder.pop_value(item.span)
            builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
            let _ = try builder.pop_value(item.span)
        }
    }
}

pub parent fn call_bind_capture_call<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, item: SyntaxNode, mut arguments: List<usize>, mut temp_borrowed_roots: List<usize>, mut temp_forget_roots: List<usize>, first_default: usize, target: frontend.FunctionId, outcome: OutcomeType): Unit throws LoweringError {
    let ty = builder.types.outcome_data(outcome)
    builder.emit_value(Operation.CaptureCall(FunctionId(target.module_index, target.index),
        core.mem.replace(mut arguments, List<usize>())), ty, item.span)
    if owns_value(checked, builder.types, ty) { try builder.protect(ty, item.span) }
    let root = builder.values[builder.values.len() - 1usize].root
    builder.drop_roots(first_default, item.span, root)
    if !returns_borrowed_view(builder.types, checked, ty) {
        for tr in temp_borrowed_roots.as_slice() {
            builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
        }
    }
    for fr in temp_forget_roots.as_slice() {
        builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
        let mv = try builder.pop_value(item.span)
        builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
        let _ = try builder.pop_value(item.span)
    }
}

pub parent fn call_bind_construct<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, item: SyntaxNode, fact: Expression, mut arguments: List<usize>, mut temp_borrowed_roots: List<usize>, mut temp_forget_roots: List<usize>, param_map: List<usize>, any_named: bool, product: ProductId): Unit throws LoweringError {
    let present(raw_result) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(item.span) }
    let result = if builder.types.region_product_of(raw_result).is_present() { raw_result } else { builder.types.product_data(product) }
    if is_union(builder.types, product) {
        if arguments.len() != 1usize || !any_named { throw LoweringError.Inconsistent(item.span) }
        let member = param_map[0usize]
        let field = try union_field_type(mut builder.types, checked, product, member, item.span)
        let value = Value(arguments[0usize], field, none)
        let constructed = try union_construct(mut builder, checked, product, member, value, item.span)
        builder.values.push(constructed)
        if owns_value(checked, builder.types, result) { try builder.protect(result, item.span) }
        return
    }
    if any_named {
        var reordered = with_capacity<usize>(arguments.len())
        reordered.resize(arguments.len(), 0usize)
        for ai in 0usize..arguments.len() {
            if ai < param_map.len() && param_map[ai] < reordered.len() {
                reordered[param_map[ai]] = arguments[ai]
            }
        }
        arguments = reordered
    }
    if arguments.is_empty() && !checked[product.module_index].products[product.index].fields.is_empty() {
        // `MaybeUninit<T>.uninit()`/`zeroed()` have no payload argument: a zero payload
        // stands for the uninitialized one (any bit pattern is a valid MaybeUninit).
        let zero = try emit_zero_value(mut builder, checked, result, item.span)
        builder.values.push(zero)
    } else {
        builder.emit_value(Operation.Construct(product, core.mem.replace(mut arguments, List<usize>())), result, item.span)
    }
    if owns_value(checked, builder.types, result) { try builder.protect(result, item.span) }
    for tr in temp_borrowed_roots.as_slice() {
        builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
    }
    for fr in temp_forget_roots.as_slice() {
        builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
        let mv = try builder.pop_value(item.span)
        builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
        let _ = try builder.pop_value(item.span)
    }
}

pub parent fn call_bind_construct_variant<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, item: SyntaxNode, fact: Expression, mut arguments: List<usize>, mut temp_borrowed_roots: List<usize>, mut temp_forget_roots: List<usize>, param_map: List<usize>, any_named: bool, ordinal: usize): Unit throws LoweringError {
    let present(owner) = fact.enumeration else { throw LoweringError.Inconsistent(item.span) }
    let ty = builder.types.enumeration_data(owner)
    if any_named {
        var reordered = with_capacity<usize>(arguments.len())
        reordered.resize(arguments.len(), 0usize)
        for ai in 0usize..arguments.len() {
            if ai < param_map.len() && param_map[ai] < reordered.len() {
                reordered[param_map[ai]] = arguments[ai]
            }
        }
        builder.emit_value(Operation.ConstructVariant(owner, ordinal, take reordered), ty, item.span)
    } else {
        builder.emit_value(Operation.ConstructVariant(owner, ordinal, core.mem.replace(mut arguments, List<usize>())), ty, item.span)
    }
    if owns_value(checked, builder.types, ty) { try builder.protect(ty, item.span) }
    for tr in temp_borrowed_roots.as_slice() {
        builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(tr), item.span))
    }
    for fr in temp_forget_roots.as_slice() {
        builder.emit_value(Operation.MoveOwned(fr), builder.owned[fr].value_type, item.span)
        let mv = try builder.pop_value(item.span)
        builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, item.span)
        let _ = try builder.pop_value(item.span)
    }
}
