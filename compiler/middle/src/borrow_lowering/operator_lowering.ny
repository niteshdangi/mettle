import alloc.vec.List
import nylon_foundation.Span
import nylon_frontend.{ Binding, BodyFacts, SourceFile }
import nylon_frontend as frontend
import nylon_ir.borrow_ir.{ BorrowExit, BorrowOp, BorrowValue, Place, Projection, ValueAccess }
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ DataType }
import nylon_types.store.records.{ ParameterMode, TypeId }
import super.super.{ Operator, child, optional_operator, value_type }
import super.{ Context, Lowering, Unsupported }
import super.dispatch_lowering.{ expression }
import super.pattern_lowering.{ condition_chain, pattern_bind, pattern_test }
import super.place_lowering.{ binding_of, fact_type, lower_place }
import super.signature_building.{ arity, fat_pair, is_identifier, node, reference, remap_cell_type, text, type_id, view_like }
import super.view_tracking.{ argument }

pub parent fn merge(mut state: Lowering, ty: TypeId, take values: List<BorrowValue>, take blocks: List<usize>,
    span: Span): BorrowValue {
    let value = state.emit(BorrowOp.Phi, ty, ValueAccess.Owned, take values, none, span)
    if state.live {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].predecessors = take blocks
    }
    value
}

pub parent fn branch(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    let count = arity(item)
    if count < 2usize || count > 3usize || !node(source, child(source.syntax, item, 1usize)).kind.is(NodeKind.Block) { throw Unsupported(item.span, 1869u32) }
    let yes = state.block()
    let no = state.block()
    let done = state.block()
    let failed = state.block()
    let _ = state.open_scope()
    let visible = state.names.len()
    try condition_chain(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize), yes, failed)
    state.enter(failed)
    let scope = state.scope()
    state.scope_exit(types, scope, item.span)
    state.jump(no, item.span)
    var values = List<BorrowValue>()
    var blocks = List<usize>()
    var result = TypeId.unknown()
    state.enter(yes)
    let taken = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
    let branch_scope = state.scope()
    var branch_exit_span = item.span
    var loc_idx = state.function.locals.len()
    while loc_idx > 0usize {
        loc_idx -= 1usize
        if state.function.locals[loc_idx].scope == branch_scope {
            branch_exit_span = state.function.locals[loc_idx].span
            break
        }
    }
    state.close_scope(types, branch_exit_span)
    while state.names.len() > visible { let _ = state.names.pop() }
    if state.live {
        result = taken.ty
        { let copied0 = taken; values.push(copied0) }
        { let copied0 = state.current; blocks.push(copied0) }
        state.jump(done, item.span)
    }
    state.enter(no)
    var fallback = state.unit(types, item.span)
    if count == 3usize {
        fallback = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 2usize))
    }
    if state.live {
        if result.is_unknown() || types.contains_views(fallback.ty, true) || view_like(types, fallback.ty) ||
            (!types.contains_views(result, true) && !view_like(types, result)) {
            result = fallback.ty
        }
        { let copied0 = fallback; values.push(copied0) }
        { let copied0 = state.current; blocks.push(copied0) }
        state.jump(done, item.span)
    }
    state.enter(done)
    if values.is_empty() {
        state.terminate(BorrowExit.Unreachable, none, 0usize, 0usize, item.span)
        return BorrowValue(none, result, ValueAccess.Owned)
    }
    merge(mut state, result, take values, take blocks, item.span)
}

pub parent fn braces(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    let _ = state.open_scope()
    let visible = state.names.len()
    var result = state.unit(types, item.span)
    for index in 0usize..arity(item) {
        if !state.live { break }
        let statement = child(source.syntax, item, index)
        let value = try expression(mut state, source, facts, context, mut types, statement)
        if index + 1usize == arity(item) && !node(source, statement).semicolon { result = value }
    }
    var ending = item.span
    if ending.end > ending.begin { ending.begin = ending.end - 1u32 }
    state.close_scope(types, ending)
    while state.names.len() > visible { let _ = state.names.pop() }
    result
}

pub parent fn bind(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    let count = arity(item)
    if count < 2usize || count > 4usize { throw Unsupported(item.span, 1936u32) }
    let pattern = child(source.syntax, item, 0usize)
    let name = text(source, node(source, pattern).span)
    var last = child(source.syntax, item, count - 1usize)
    if node(source, last).kind.is(NodeKind.LetElse) || !is_identifier(name) {
        var otherwise: NodeId? = none
        if node(source, last).kind.is(NodeKind.LetElse) {
            otherwise = present(last)
            last = child(source.syntax, item, count - 2usize)
        }
        let value = try expression(mut state, source, facts, context, mut types, last)
        let held = state.declare(b"<matched>".to_vec(), value.ty, true, item.span)
        state.store(Place.of_local(held), value, item.span)
        let matched = Place.of_local(held)
        if let present(clause) = otherwise {
            let yes = state.block()
            let no = state.block()
            try pattern_test(mut state, source, mut types, pattern, matched, yes, no)
            state.enter(no)
            let refused = node(source, clause)
            let _ = try expression(mut state, source, facts, context, mut types, child(source.syntax, refused, 0usize))
            state.terminate(BorrowExit.Unreachable, none, 0usize, 0usize, item.span)
            state.enter(yes)
        }
        try pattern_bind(mut state, source, mut types, pattern, matched, ParameterMode.Take)
        return state.unit(types, item.span)
    }
    let spelled = text(source, item.span)
    let mutable_binding = spelled.len() > 3usize && spelled[0usize] == b'v' && spelled[1usize] == b'a' && spelled[2usize] == b'r'
    let kind = node(source, last).kind
    let uninitialized = count == 2usize && (kind.is(NodeKind.TypeName) || kind.is(NodeKind.TypeApply) ||
        kind.is(NodeKind.TypeTuple) || kind.is(NodeKind.TypeOptional) || kind.is(NodeKind.TypePointer) ||
        kind.is(NodeKind.TypeArray) || kind.is(NodeKind.TypeSlice) || kind.is(NodeKind.TypeBorrow) ||
        kind.is(NodeKind.TypeOutcome) || kind.is(NodeKind.TypeSources) || kind.is(NodeKind.TypeErased) ||
        kind.is(NodeKind.TypeOpaque) || kind.is(NodeKind.TypeCallable) || kind.is(NodeKind.TypeOwner) ||
        kind.is(NodeKind.TypePinned) || kind.is(NodeKind.TypeGroup) || kind.is(NodeKind.TypeProjection) ||
        kind.is(NodeKind.TypeEffect))
    if uninitialized {
        let present(raw_ty) = fact_type(mut types, facts, pattern) else { throw Unsupported(item.span, 1974u32) }
        let ty = remap_cell_type(context.cell_remap, mut types, raw_ty)
        let _ = state.declare(take name, ty, mutable_binding, item.span)
        return state.unit(types, item.span)
    }
    let value = try expression(mut state, source, facts, context, mut types, last)
    let fallback = value.ty
    let raw_ty = fact_type(mut types, facts, pattern).or(fallback)
    var ty = remap_cell_type(context.cell_remap, mut types, raw_ty)
    if count == 2usize && types.is_view(ty) && types.is_view(value.ty) &&
        (if let ParameterMode.Mut = types.view(ty).mode { false } else { true }) &&
        (if let ParameterMode.Mut = types.view(value.ty).mode { true } else { false }) &&
        types.view(ty).payload.index == types.view(value.ty).payload.index {
        ty = types.view_type(types.view(ty).payload, ParameterMode.Mut, types.view(ty).lifetime)
    }
    let local_id = state.declare(take name, ty, mutable_binding, item.span)
    state.store(Place.of_local(local_id), value, item.span)
    state.unit(types, item.span)
}

pub parent fn assign(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    if arity(item) != 2usize { throw Unsupported(item.span, 1989u32) }
    let target = child(source.syntax, item, 0usize)
    // `a op= b` on a product calls its compound-assignment overload: `b` first, then `mut a`.
    if let present(Binding.EnumComparison(op_target)) = binding_of(facts, id), op_target.module_index < context.offsets.len() {
        let fn_idx = context.offsets[op_target.module_index] + op_target.index
        if fn_idx < context.signatures.len() && context.signatures[fn_idx].parameters.len() == 2usize {
            let present(out) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 1990u32) }
            let p0_ty = context.signatures[fn_idx].parameters[0usize].ty
            let p0_mode = context.signatures[fn_idx].parameters[0usize].mode
            let p1_ty = context.signatures[fn_idx].parameters[1usize].ty
            let p1_mode = context.signatures[fn_idx].parameters[1usize].mode
            let v1 = try argument(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize), p1_ty, p1_mode, false)
            let v0 = try argument(mut state, source, facts, context, mut types, target, p0_ty, p0_mode, false)
            var operands = List<BorrowValue>()
            { let copied0 = v0; operands.push(copied0) }
            { let copied0 = v1; operands.push(copied0) }
            let call_val = state.emit(BorrowOp.Call, out, ValueAccess.Owned, take operands, none, item.span)
            if state.live {
                let at = state.last()
                state.function.blocks[state.current].instructions[at].callee = present(fn_idx + 0usize)
            }
            return call_val
        }
    }
    var value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
    state.exclusive = true
    let place = if let present(Binding.StaticScalar(sid) | Binding.StaticAtomic(sid)) = binding_of(facts, target),
        fact_type(mut types, facts, target).is_none() {
        Place.of_local(state.static_local(sid, value.ty, true, node(source, target).span))
    } else {
        try lower_place(mut state, source, facts, context, mut types, target)
    }
    state.exclusive = false
    if let present(kind) = optional_operator(source, item), kind.assignment_binary().is_present() {
        // A compound assignment reads and writes one scalar type; a static's place may not carry it.
        let value_type = value.ty
        let ty = state.place_type(types, place).or(value_type)
        let held = state.emit(BorrowOp.Load, ty, ValueAccess.Owned, List<BorrowValue>(), present(place.duplicate()), item.span)
        var operands = List<BorrowValue>()
        { let copied0 = held; operands.push(copied0) }
        { let copied0 = value; operands.push(copied0) }
        value = state.emit(BorrowOp.Binary, ty, ValueAccess.Owned, take operands, none, item.span)
    }
    state.store(take place, value, item.span)
    state.unit(types, item.span)
}

// Reads a place, moving out of it where the checker recorded a take.
pub parent fn load(mut state: Lowering, read facts: BodyFacts, mut types: nylon_types.TypeStore, take place: Place, id: NodeId,
    moving: bool, span: Span): BorrowValue throws Unsupported {
    let present(ty) = state.place_type(types, place) else { throw Unsupported(span, 2010u32) }
    var takes = moving
    if let present(binding) = binding_of(facts, id) {
        match binding {
            Binding.TakeLocal(_) | Binding.TakeOwned(_, _) => { takes = true },
            _ => {}
        }
    }
    state.emit(if takes { BorrowOp.Move } else { BorrowOp.Load }, ty, ValueAccess.Owned, List<BorrowValue>(),
        present(take place), span)
}

pub parent fn literal(mut state: Lowering, read facts: BodyFacts, mut types: nylon_types.TypeStore, id: NodeId,
    span: Span): BorrowValue throws Unsupported {
    let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(span, 2024u32) }
    let value = state.emit(BorrowOp.Constant, ty, ValueAccess.Owned, List<BorrowValue>(), none, span)
    if state.live, let present(fact) = facts.expression(id), let present(bits) = fact.integer, bits == 0u128 {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].zero_constant = true
    }
    value
}

pub parent fn unary(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    if arity(item) != 1usize { throw Unsupported(item.span, 2036u32) }
    let operand = child(source.syntax, item, 0usize)
    let spelled = optional_operator(source, item)
    if let present(Operator.Take) = spelled {
        let place = try lower_place(mut state, source, facts, context, mut types, operand)
        return try load(mut state, facts, mut types, take place, id, true, node(source, operand).span)
    }
    if let present(Operator.Dereference) = spelled {
        let place = try lower_place(mut state, source, facts, context, mut types, id)
        return try load(mut state, facts, mut types, take place, id, false, item.span)
    }
    if let present(Operator.Read | Operator.Mut) = spelled {
        let is_mut = if let present(Operator.Mut) = spelled { true } else { false }
        state.exclusive = is_mut
        var place = try lower_place(mut state, source, facts, context, mut types, operand)
        state.exclusive = false
        // `read state` on a local that already holds a view reborrows through it (a `present(state)`
        // binding of an optional cell), not the local's own storage.
        if let present(held) = state.place_type(types, place), types.is_view(held),
            !is_mut || (if let ParameterMode.Mut = types.view(held).mode { true } else { false }),
            place.fields.is_empty() || !place.fields[place.fields.len() - 1usize].is_dereference() {
            place.project(Projection.dereference())
            let op = if is_mut { BorrowOp.ViewMut } else { BorrowOp.ViewRead }
            return state.emit(op, held, ValueAccess.Owned, List<BorrowValue>(), present(take place), item.span)
        }
        // `read x` on a local holding a lowered read view (`<text>`, `<read_bytes>`, `ptr<read [u8]>`,
        // or an erased trait view) carries its existing loans directly rather than borrowing the local slot.
        if !is_mut, let present(held) = state.place_type(types, place),
            fat_pair(types, held) || types.byte_slice_pointer_of(DataType.Store(held)).is_present() ||
            types.is_erased(held) || types.erased_of(DataType.Store(held)).is_present(),
            !(place.fields.is_empty() && (place.root as usize) < state.function.parameters &&
                reference(state.function.locals[place.root as usize].mode)) {
            return state.emit(BorrowOp.Load, held, ValueAccess.Owned, List<BorrowValue>(), present(take place), item.span)
        }
        // An argument such as `mut state` may carry no fact of its own: use the place's type.
        var raw_ty = if let present(found) = fact_type(mut types, facts, id) { found }
            else if let present(found) = state.place_type(types, place) { found }
            else { throw Unsupported(item.span, 2048u32) }
        // A generic body's facts may type `read *p` as Unit; the place knows its real type.
        let unit_index = type_id(DataType.from_scalar(nylon_types.Scalar.Unit)).index
        let spelled_payload = if types.is_view(raw_ty) { types.view(raw_ty).payload } else { raw_ty }
        if spelled_payload.index == unit_index, let present(found) = state.place_type(types, place),
            !found.is_unknown(), found.index != unit_index { raw_ty = found }
        let ty = if types.is_view(raw_ty) {
            if is_mut && (if let ParameterMode.Mut = types.view(raw_ty).mode { false } else { true }) {
                types.view_type(types.view(raw_ty).payload, ParameterMode.Mut, types.view(raw_ty).lifetime)
            } else { raw_ty }
        } else { types.view_type(raw_ty, if is_mut { ParameterMode.Mut } else { ParameterMode.Read }) }
        let op = if is_mut { BorrowOp.ViewMut } else { BorrowOp.ViewRead }
        return state.emit(op, ty, ValueAccess.Owned, List<BorrowValue>(), present(take place), item.span)
    }
    if let present(fact) = facts.expression(id), fact.integer.is_present() {
        return try literal(mut state, facts, mut types, id, item.span)
    }
    // `-x` or `!x` on a product calls its Neg or Not overload.
    if let present(Binding.EnumComparison(target)) = binding_of(facts, id), target.module_index < context.offsets.len() {
        let fn_idx = context.offsets[target.module_index] + target.index
        if fn_idx < context.signatures.len() && context.signatures[fn_idx].parameters.len() == 1usize {
            let present(out) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2072u32) }
            let p0_ty = context.signatures[fn_idx].parameters[0usize].ty
            let p0_mode = context.signatures[fn_idx].parameters[0usize].mode
            let v0 = try argument(mut state, source, facts, context, mut types, operand, p0_ty, p0_mode, false)
            var call_operands = List<BorrowValue>()
            { let copied0 = v0; call_operands.push(copied0) }
            let call_val = state.emit(BorrowOp.Call, out, ValueAccess.Owned, take call_operands, none, item.span)
            if state.live {
                let at = state.last()
                state.function.blocks[state.current].instructions[at].callee = present(fn_idx + 0usize)
            }
            return call_val
        }
    }
    let value = try expression(mut state, source, facts, context, mut types, operand)
    let copied0 = value
    let out_ty = fact_type(mut types, facts, id).or(value.ty)
    var operands = List<BorrowValue>()
    operands.push(copied0)
    state.emit(BorrowOp.Unary, out_ty, ValueAccess.Owned, take operands, none, item.span)
}

pub parent fn binary(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    if arity(item) != 2usize { throw Unsupported(item.span, 2071u32) }
    let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2072u32) }
    let spelled = optional_operator(source, item)
    if let present(binding) = binding_of(facts, id) {
        let op_target: frontend.FunctionId? = match binding {
            Binding.Function(found) | Binding.ValueReceiverCall(found) | Binding.EnumComparison(found) => present(found),
            _ => none
        }
        if let present(target) = op_target, target.module_index < context.offsets.len() {
            let fn_idx = context.offsets[target.module_index] + target.index
            if fn_idx < context.signatures.len() && context.signatures[fn_idx].parameters.len() == 2usize {
                let p0_ty = context.signatures[fn_idx].parameters[0usize].ty
                let p0_mode = context.signatures[fn_idx].parameters[0usize].mode
                let p1_ty = context.signatures[fn_idx].parameters[1usize].ty
                let p1_mode = context.signatures[fn_idx].parameters[1usize].mode
                let v0 = try argument(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize), p0_ty, p0_mode, false)
                let v1 = try argument(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize), p1_ty, p1_mode, false)
                var operands = List<BorrowValue>()
                { let copied0 = v0; operands.push(copied0) }
                { let copied0 = v1; operands.push(copied0) }
                let call_val = state.emit(BorrowOp.Call, ty, ValueAccess.Owned, take operands, none, item.span)
                if state.live {
                    let at = state.last()
                    state.function.blocks[state.current].instructions[at].callee = present(fn_idx + 0usize)
                }
                return call_val
            }
        }
    }
    let left = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
    if let present(Operator.ShortAnd | Operator.ShortOr) = spelled {
        let more = state.block()
        let done = state.block()
        let first = state.current + 0usize
        let both = if let present(Operator.ShortAnd) = spelled { true } else { false }
        state.terminate(BorrowExit.Branch, present(left), if both { more } else { done }, if both { done } else { more },
            item.span)
        state.enter(more)
        let right = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
        var values = List<BorrowValue>()
        var blocks = List<usize>()
        { let copied0 = left; values.push(copied0) }
        { let copied0 = first; blocks.push(copied0) }
        { let copied0 = right; values.push(copied0) }
        blocks.push(state.current + 0usize)
        state.jump(done, item.span)
        state.enter(done)
        return merge(mut state, ty, take values, take blocks, item.span)
    }
    let right = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
    var operands = List<BorrowValue>()
    { let copied0 = left; operands.push(copied0) }
    { let copied0 = right; operands.push(copied0) }
    state.emit(BorrowOp.Binary, ty, ValueAccess.Owned, take operands, none, item.span)
}
