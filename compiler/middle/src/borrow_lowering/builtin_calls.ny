import alloc.vec.List
import nylon_foundation.Span
import nylon_frontend.{ Binding, BodyFacts, SourceFile }
import nylon_frontend as frontend
import nylon_ir.borrow_ir.{ BorrowLocal, BorrowOp, BorrowValue, Place, Projection, ValueAccess }
import nylon_ir.borrow_views.{ view_paths }
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ DataType, ProductId }
import nylon_types.store.records.{ AggregateKind, ParameterMode, TypeId }
import super.super.{ Operator, child, optional_operator }
import super.{ Context, Lowering, Parameter, Signature, Unsupported }
import super.closure_lowering.{ placeholder }
import super.dispatch_lowering.{ expression }
import super.invocations.{ call }
import super.operator_lowering.{ merge }
import super.pattern_lowering.{ construct_variant }
import super.place_lowering.{ binding_of, fact_type, lower_place, variant_branch }
import super.signature_building.{ arity, erased_only, fat_pair, holds_payload, mentions_parameter, node, reference, remap_cell_type, text, type_id }
import super.view_tracking.{ borrowed_operand, static_views_only }

// `a.b.c` whose root name is not a local is a module or type path such as
// `core.intrinsics`, not a receiver to borrow.
fn qualified_path(read state: Lowering, read source: SourceFile, id: NodeId): bool {
    var current = id
    var depth = 0usize
    while depth < 64usize {
        let item = node(source, current)
        if item.kind.is(NodeKind.Name) {
            let name = text(source, item.span)
            return state.lookup(name).is_none()
        }
        if !item.kind.is(NodeKind.Field) || arity(item) != 2usize { return false }
        current = child(source.syntax, item, 0usize)
        depth += 1usize
    }
    false
}

// A call with no lowered callee: intrinsics and erased dispatch. The receiver is
// borrowed, the arguments evaluated, and a view result is taken to view the
// receiver, or the first argument when there is none.
pub parent fn builtin_call(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId, callee_id: NodeId, read arguments: List<NodeId>): BorrowValue throws Unsupported {
    let item = node(source, id)
    let callee = node(source, callee_id)
    var viewed: Place? = none
    var recv_ty = TypeId.unknown()
    var member_name = List<u8>()
    var operands = List<BorrowValue>()
    if callee.kind.is(NodeKind.Field) && arity(callee) == 2usize {
        member_name = text(source, node(source, child(source.syntax, callee, 1usize)).span)
        let base = child(source.syntax, callee, 0usize)
        // A qualified path such as `Type.function` has no receiver.
        if !qualified_path(state, source, base) {
            // An entry on the call itself says how an outer consumer uses this call's
            // result (a temporary receiver), not how this call takes its own receiver.
            let by_call = if let present(frontend.MutArgument.Temporary(_)) = facts.mutable_argument(id) { false } else { !facts.mutable_argument(id).is_none() }
            let mut_arg = by_call || !facts.mutable_argument(base).is_none() ||
                member_name.as_slice() == b"split_at_mut" || member_name.as_slice() == b"as_mut"
            var is_shared_cell_op = false
            let mname = member_name.as_slice()
            if mname == b"borrow" || mname == b"borrow_mut" || mname == b"try_borrow" ||
                mname == b"try_borrow_mut" || mname == b"get_ref" {
                if let present(raw_base) = fact_type(mut types, facts, base) {
                    var bty = remap_cell_type(context.cell_remap, mut types, raw_base)
                    if types.is_view(bty) { bty = types.view(bty).payload }
                    if types.is_product(bty) {
                        let bkind = types.product(bty).kind
                        if (if let AggregateKind.RefCell = bkind { true } else { false }) &&
                            (mname == b"borrow" || mname == b"borrow_mut" || mname == b"try_borrow" || mname == b"try_borrow_mut") {
                            is_shared_cell_op = true
                        } else if ((if let AggregateKind.Ref = bkind { true } else { false }) ||
                            (if let AggregateKind.RefMut = bkind { true } else { false })) && mname == b"get_ref" {
                            is_shared_cell_op = true
                        }
                    }
                }
            }
            var exclusive = if is_shared_cell_op { false } else { mut_arg }
            if exclusive && std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_present() {
                std.io.eprint(f"nylon: note: exclusive receiver at {item.span.begin} (call {by_call})\n")
            }
            state.exclusive = exclusive
            var place = try lower_place(mut state, source, facts, context, mut types, borrowed_operand(source, base))
            state.exclusive = false
            let present(found) = state.place_type(types, place) else { throw Unsupported(item.span, 1117u32) }
            var ty = found
            // A receiver that is itself a view is reborrowed: the result views what it refers to.
            if types.is_view(ty) {
                place.project(Projection.dereference())
                ty = types.view(ty).payload
            }
            if exclusive && types.is_product(ty) {
                let rkind = types.product(ty).kind
                if ((if let AggregateKind.RefCell = rkind { true } else { false }) &&
                    (mname == b"borrow" || mname == b"borrow_mut" || mname == b"try_borrow" || mname == b"try_borrow_mut")) ||
                    (((if let AggregateKind.Ref = rkind { true } else { false }) ||
                        (if let AggregateKind.RefMut = rkind { true } else { false })) && mname == b"get_ref") {
                    exclusive = false
                }
            }
            recv_ty = ty
            if !exclusive && !types.is_view(found) &&
                (fat_pair(types, ty) || types.byte_slice_pointer_of(DataType.Store(ty)).is_present()) {
                let value = state.emit(BorrowOp.Load, ty, ValueAccess.Read, List<BorrowValue>(), present(place.duplicate()), item.span)
                { let copied0 = value; operands.push(copied0) }
            } else {
                let value = state.emit(if exclusive { BorrowOp.BorrowMut } else { BorrowOp.BorrowRead }, ty,
                    if exclusive { ValueAccess.Mut } else { ValueAccess.Read }, List<BorrowValue>(), present(place.duplicate()), item.span)
                { let copied0 = value; operands.push(copied0) }
                viewed = present(take place)
            }
        }
    }
    let is_mem_forget = viewed.is_none() && member_name.as_slice() == b"forget" && arguments.len() == 1usize
    for position in 0usize..arguments.len() {
        var given = arguments[position]
        let argument_node = node(source, given)
        if argument_node.kind.is(NodeKind.NamedArgument) && arity(argument_node) == 2usize {
            given = child(source.syntax, argument_node, 1usize)
        }
        if is_mem_forget {
            let arg_place = try lower_place(mut state, source, facts, context, mut types, given)
            let arg_ty = state.place_type(types, arg_place).or(TypeId.unknown())
            let op = if !arg_ty.is_unknown() && !types.is_copy(arg_ty) { BorrowOp.Move } else { BorrowOp.Load }
            let value = state.emit(op, arg_ty, ValueAccess.Owned, List<BorrowValue>(), present(take arg_place), node(source, given).span)
            { let copied0 = value; operands.push(copied0) }
        } else {
            let value = try expression(mut state, source, facts, context, mut types, given)
            { let copied0 = value; operands.push(copied0) }
        }
    }
    var result = type_id(DataType.from_scalar(nylon_types.Scalar.Unit))
    if let present(found) = fact_type(mut types, facts, id) { result = remap_cell_type(context.cell_remap, mut types, found) }
    if !recv_ty.is_unknown() && types.is_product(recv_ty) && !operands.is_empty() && arguments.is_empty() {
        let rkind = types.product(recv_ty).kind
        let is_ref_cell = if let AggregateKind.RefCell = rkind { true } else { false }
        let is_ref_guard = if let AggregateKind.Ref = rkind { true } else if let AggregateKind.RefMut = rkind { true } else { false }
        let m = member_name.as_slice()
        if (is_ref_cell && (m == b"borrow" || m == b"borrow_mut" || m == b"try_borrow" || m == b"try_borrow_mut")) ||
            (is_ref_guard && (m == b"get_ref" || m == b"get_mut")) {
            var machine_name = b"cell.".to_vec()
            for bi in 0usize..m.len() {
                let ch = m[bi]
                machine_name.push(ch)
            }
            var type_args = List<TypeId>()
            type_args.push(recv_ty)
            var cell_ops = List<BorrowValue>()
            { let copied0 = operands[0usize]; cell_ops.push(copied0) }
            let emitted = state.emit(BorrowOp.Machine, result, ValueAccess.Owned, take cell_ops, none, item.span)
            if state.live {
                let at = state.last()
                state.function.blocks[state.current].instructions[at].text = take machine_name
                state.function.blocks[state.current].instructions[at].type_arguments = take type_args
            }
            return emitted
        }
    }
    if let present(binding) = binding_of(facts, id), let Binding.ErasedCall(_, shape, slot) = binding, !viewed.is_none(),
        shape < context.erased.len(), slot < context.erased[shape].len(),
        context.erased[shape][slot].parameters.len() == arguments.len() {
        return dispatch_contract(mut state, types, context.erased[shape][slot], result, take operands, item.span)
    }
    if types.is_view(result) || types.contains_views(result, true) || !view_paths(result, types).is_empty() {
        if let present(place) = viewed {
            if !types.is_view(result) && types.is_product(result) && !fat_pair(types, result) &&
                types.product(result).variants.is_empty() && !types.product(result).fields.is_empty() &&
                !operands.is_empty() {
                var contract = placeholder(item.span)
                contract.result = result
                contract.parameters = 1usize
                let self_mut = if let ValueAccess.Mut = operands[0usize].access { true } else { false }
                let self_mode = if self_mut { ParameterMode.Mut } else { ParameterMode.Read }
                contract.locals.push(BorrowLocal(b"self".to_vec(), operands[0usize].ty, self_mut, item.span, self_mode, 0usize, 0u32, false, 0usize))
                contract.result_sources.push(0usize)
                let target = state.closure_base + state.closures.len()
                state.closures.push(take contract)
                var call_ops = List<BorrowValue>()
                { let copied0 = operands[0usize]; call_ops.push(copied0) }
                let emitted = state.emit(BorrowOp.Call, result, ValueAccess.Owned, take call_ops, none, item.span)
                if state.live {
                    let at = state.last()
                    state.function.blocks[state.current].instructions[at].callee = present(target + 0usize)
                }
                return emitted
            }
            let exclusive = if types.is_view(result) {
                if let ParameterMode.Mut = types.view(result).mode { true } else { false }
            } else {
                member_name.as_slice() == b"as_mut"
            }
            return state.emit(if exclusive { BorrowOp.ViewMut } else { BorrowOp.ViewRead }, result, ValueAccess.Owned,
                List<BorrowValue>(), present(place.duplicate()), item.span)
        }
        if !operands.is_empty() {
            var sources = List<BorrowValue>()
            if static_views_only(types, result) && !mentions_parameter(types, result, 0u32) && !erased_only(types, result) {
                return state.emit(BorrowOp.Constant, result, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            }
            let erased = erased_only(types, result)
            for oi in 0usize..operands.len() {
                let op_val = operands[oi]
                if erased {
                    if holds_payload(types, op_val.ty) { sources.push(op_val) }
                } else if types.is_view(op_val.ty) || types.contains_views(op_val.ty, true) || fat_pair(types, op_val.ty) {
                    sources.push(op_val)
                }
            }
            if erased && sources.is_empty() {
                return state.emit(BorrowOp.Constant, result, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            }
            if sources.is_empty() {
                for oi in 0usize..operands.len() { { let copied0 = operands[oi]; sources.push(copied0) } }
            }
            return state.emit(BorrowOp.Cast, result, ValueAccess.Owned, take sources, none, item.span)
        }
    }
    state.emit(BorrowOp.Constant, result, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
}

// A call through `any I` goes to a bodiless function with the method's
// signature, so its views flow as they would for any declaration.
fn dispatch_contract(mut state: Lowering, read types: nylon_types.TypeStore, read method: Signature, result: TypeId, take operands: List<BorrowValue>, span: Span): BorrowValue {
    var parameters = List<Parameter>()
    let exclusive = if let ValueAccess.Mut = operands[0usize].access { true } else { false }
    parameters.push(Parameter(b"self".to_vec(), operands[0usize].ty, if exclusive { ParameterMode.Mut } else { ParameterMode.Read }))
    for index in 0usize..method.parameters.len() {
        let parameter = read method.parameters[index]
        parameters.push(Parameter(parameter.name.as_slice().to_vec(), parameter.ty, parameter.mode))
    }
    var contract = placeholder(span)
    contract.result = result
    contract.parameters = parameters.len()
    for index in 0usize..parameters.len() {
        let parameter = read parameters[index]
        contract.locals.push(BorrowLocal(parameter.name.as_slice().to_vec(), parameter.ty, if let ParameterMode.Mut = parameter.mode { true } else { false }, span, parameter.mode, 0usize, index as u32, false, 0usize))
        if (types.is_view(result) || types.contains_views(result, true)) &&
            (reference(parameter.mode) || types.is_view(parameter.ty) || types.contains_views(parameter.ty, true)) &&
            (!erased_only(types, result) || holds_payload(types, parameter.ty)) &&
            !(static_views_only(types, result) && !mentions_parameter(types, result, 0u32) && !erased_only(types, result)) {
            contract.result_sources.push(index + 0usize)
        }
    }
    let target = state.closure_base + state.closures.len()
    state.closures.push(take contract)
    let value = state.emit(BorrowOp.Call, result, ValueAccess.Owned, take operands, none, span)
    if state.live {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].callee = present(target + 0usize)
    }
    value
}

// The payload of a present optional or successful outcome.
pub parent fn unwrap(mut state: Lowering, read types: nylon_types.TypeStore, value: BorrowValue, span: Span): BorrowValue throws Unsupported {
    if !types.is_product(value.ty) || types.product(value.ty).variants.len() != 2usize { throw Unsupported(span, 1196u32) }
    let held = state.declare(b"<unwrapped>".to_vec(), value.ty, true, span)
    state.store(Place.of_local(held), value, span)
    var payload = Place.of_local(held)
    payload.project(Projection.field(1u32))
    let present(ty) = state.place_type(types, payload) else { throw Unsupported(span, 1201u32) }
    state.emit(BorrowOp.Move, ty, ValueAccess.Owned, List<BorrowValue>(), present(take payload), span)
}

pub parent fn unwrap_or(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, value: BorrowValue, fallback: NodeId, span: Span): BorrowValue throws Unsupported {
    if !types.is_product(value.ty) || types.product(value.ty).variants.len() != 2usize { throw Unsupported(span, 1206u32) }
    let held = state.declare(b"<optional>".to_vec(), value.ty, true, span)
    state.store(Place.of_local(held), value, span)
    let some = state.block()
    let empty = state.block()
    let done = state.block()
    let place = Place.of_local(held)
    // Both optionals and outcomes keep the usable payload in field 1; only the tag order differs.
    let outcome = types.product(value.ty).fields.len() == 3usize
    variant_branch(mut state, place, if outcome { 0usize } else { 1usize }, some, empty, span)
    var values = List<BorrowValue>()
    var blocks = List<usize>()
    state.enter(some)
    var payload = Place.of_local(held)
    payload.project(Projection.field(1u32))
    let present(ty) = state.place_type(types, payload) else { throw Unsupported(span, 1221u32) }
    let taken = state.emit(BorrowOp.Move, ty, ValueAccess.Owned, List<BorrowValue>(), present(take payload), span)
    { let copied0 = taken; values.push(copied0) }
    { let copied0 = state.current; blocks.push(copied0) }
    state.jump(done, span)
    state.enter(empty)
    let other = try expression(mut state, source, facts, context, mut types, fallback)
    if state.live {
        { let copied0 = other; values.push(copied0) }
        { let copied0 = state.current; blocks.push(copied0) }
        state.jump(done, span)
    }
    state.enter(done)
    merge(mut state, ty, take values, take blocks, span)
}

pub parent fn optional_member(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId, operand: NodeId, owner: nylon_types.ProductId, member: usize): BorrowValue throws Unsupported {
    let span = node(source, id).span
    let present(result_ty) = fact_type(mut types, facts, id) else { throw Unsupported(span, 1210u32) }
    let owner_ty = types.product_data(owner).id()
    if member >= types.product(owner_ty).fields.len() { throw Unsupported(span, 1211u32) }
    let field_ty = types.product(owner_ty).fields[member].ty
    let moving = !types.is_copy(field_ty)
    let place = if moving {
        let value = try expression(mut state, source, facts, context, mut types, operand)
        let held = state.declare(b"<optional>".to_vec(), value.ty, true, span)
        state.store(Place.of_local(held), value, span)
        Place.of_local(held)
    } else {
        try lower_place(mut state, source, facts, context, mut types, operand)
    }
    var optional_ty = if let present(ty) = state.place_type(types, place) { ty } else { throw Unsupported(span, 1212u32) }
    var field = place.duplicate()
    var empty_blocks = List<usize>()
    let done = state.block()
    loop {
        let present(payload_ty) = types.optional_payload(optional_ty) else { throw Unsupported(span, 1213u32) }
        let some = state.block()
        let empty = state.block()
        variant_branch(mut state, field, 1usize, some, empty, span)
        empty_blocks.push(empty)
        state.enter(some)
        field.project(Projection.field(1u32))
        if types.is_view(payload_ty) { field.project(Projection.dereference()) }
        if types.is_optional(payload_ty) { optional_ty = payload_ty } else { break }
    }
    field.project(Projection.field(member as u32))
    let value = state.emit(if moving { BorrowOp.Move } else { BorrowOp.Load }, field_ty, ValueAccess.Owned,
        List<BorrowValue>(), present(take field), span)
    var operands = List<BorrowValue>()
    operands.push(value)
    let present_value = construct_variant(mut state, result_ty, 1usize, take operands, span)
    var values = List<BorrowValue>()
    var blocks = List<usize>()
    values.push(present_value)
    { let copied = state.current; blocks.push(copied) }
    state.jump(done, span)
    let empty = state.block()
    for target in empty_blocks.as_slice() {
        state.enter(target)
        state.jump(empty, span)
    }
    state.enter(empty)
    values.push(construct_variant(mut state, result_ty, 0usize, List<BorrowValue>(), span))
    { let copied = state.current; blocks.push(copied) }
    state.jump(done, span)
    state.enter(done)
    merge(mut state, result_ty, take values, take blocks, span)
}

// Names a single pattern introduces into the enclosing scope.
pub parent fn pattern_names(read source: SourceFile, id: NodeId, mut out: List<List<u8>>): Unit {
    let item = node(source, id)
    if item.kind.is(NodeKind.Name) {
        let spelled = text(source, item.span)
        if spelled.as_slice() != b"_" { out.push(take spelled) }
        return
    }
    for index in 0usize..arity(item) {
        pattern_names(source, child(source.syntax, item, index), mut out)
    }
}

fn is_shadowed(read shadowed: List<List<u8>>, read name: [u8]): bool {
    for index in 0usize..shadowed.len() {
        if shadowed[index].as_slice() == name { return true }
    }
    false
}

fn mutating_receiver(read facts: BodyFacts, read context: Context, id: NodeId): bool {
    let present(binding) = binding_of(facts, id) else { return false }
    let present(target) = (match binding {
        Binding.ValueReceiverCall(found) => present(found),
        Binding.ClosureCall(closure) => {
            if let present(fact) = facts.expression(closure),
                let present(Binding.Closure(true, _, _)) = fact.binding { return true }
            return false
        },
        _ => none
    }) else { return false }
    if target.module_index >= context.offsets.len() { return false }
    let index = context.offsets[target.module_index] + target.index
    if index >= context.signatures.len() || context.signatures[index].parameters.is_empty() { return false }
    if let ParameterMode.Mut = context.signatures[index].parameters[0usize].mode { true } else { false }
}

// The outer names a closure body mentions, respecting lexical shadowing, and whether each is written through.
pub parent fn used_names(read source: SourceFile, read facts: BodyFacts, read context: Context, id: NodeId, writing: bool,
    mut shadowed: List<List<u8>>, mut names: List<List<u8>>, mut written: List<bool>): Unit {
    let item = node(source, id)
    let writes = writing || (facts.mutable_argument(id).is_present() && !(if let present(frontend.MutArgument.Temporary(_)) = facts.mutable_argument(id) { true } else { false }))
    if item.kind.is(NodeKind.Name) {
        let name = text(source, item.span)
        if is_shadowed(shadowed, name.as_slice()) { return }
        for index in 0usize..names.len() {
            if names[index].as_slice() == name.as_slice() {
                if writes { written[index] = true }
                return
            }
        }
        names.push(take name)
        { let copied0 = writes; written.push(copied0) }
        return
    }
    if item.kind.is(NodeKind.Block) {
        let mark = shadowed.len()
        for index in 0usize..arity(item) {
            let stmt_id = child(source.syntax, item, index)
            let stmt = node(source, stmt_id)
            if stmt.kind.is(NodeKind.Binding) && arity(stmt) >= 2usize {
                for pi in 1usize..arity(stmt) {
                    used_names(source, facts, context, child(source.syntax, stmt, pi), false, mut shadowed, mut names, mut written)
                }
                pattern_names(source, child(source.syntax, stmt, 0usize), mut shadowed)
            } else {
                used_names(source, facts, context, stmt_id, false, mut shadowed, mut names, mut written)
            }
        }
        shadowed.truncate(mark)
        return
    }
    if item.kind.is(NodeKind.Arm) && arity(item) >= 2usize {
        let mark = shadowed.len()
        pattern_names(source, child(source.syntax, item, 0usize), mut shadowed)
        for index in 1usize..arity(item) {
            used_names(source, facts, context, child(source.syntax, item, index), false, mut shadowed, mut names, mut written)
        }
        shadowed.truncate(mark)
        return
    }
    if item.kind.is(NodeKind.For) && arity(item) >= 3usize {
        let count = arity(item)
        let iter_idx = count - 2usize
        let body_idx = count - 1usize
        let pat_idx = count - 3usize
        used_names(source, facts, context, child(source.syntax, item, iter_idx), false, mut shadowed, mut names, mut written)
        let mark = shadowed.len()
        pattern_names(source, child(source.syntax, item, pat_idx), mut shadowed)
        used_names(source, facts, context, child(source.syntax, item, body_idx), false, mut shadowed, mut names, mut written)
        shadowed.truncate(mark)
        return
    }
    if item.kind.is(NodeKind.Closure) && arity(item) >= 1usize {
        let mark = shadowed.len()
        for index in 0usize..arity(item) {
            let part = node(source, child(source.syntax, item, index))
            if part.kind.is(NodeKind.Parameters) {
                for pi in 0usize..arity(part) {
                    let param = node(source, child(source.syntax, part, pi))
                    if arity(param) > 0usize { pattern_names(source, child(source.syntax, param, 0usize), mut shadowed) }
                }
            }
        }
        used_names(source, facts, context, child(source.syntax, item, arity(item) - 1usize), false, mut shadowed, mut names, mut written)
        shadowed.truncate(mark)
        return
    }
    let spelled = optional_operator(source, item)
    let exclusive = item.kind.is(NodeKind.Unary) && (if let present(Operator.Mut) = spelled { true } else { false })
    let inherits = item.kind.is(NodeKind.Field) || item.kind.is(NodeKind.Index) || item.kind.is(NodeKind.Group)
    let mutates_base = item.kind.is(NodeKind.Call) && mutating_receiver(facts, context, id)
    for index in 0usize..arity(item) {
        let first = index == 0usize
        let inner = exclusive || (first && item.kind.is(NodeKind.Assign)) || (first && inherits && writes) || (first && mutates_base)
        used_names(source, facts, context, child(source.syntax, item, index), inner, mut shadowed, mut names, mut written)
    }
}

// A closure value captures views (or, for `take fn`, the values); its body is a
// function over that environment.
// The type the facts give a use of `name` inside `root`, searched depth first.
pub parent fn name_use_type(read source: SourceFile, read facts: BodyFacts, mut types: nylon_types.TypeStore, root: NodeId, read name: [u8], depth: u32): TypeId? {
    if depth > 64u32 { return none }
    let item = node(source, root)
    if item.kind.is(NodeKind.Name) && text(source, item.span).as_slice() == name {
        return fact_type(mut types, facts, root)
    }
    for index in 0usize..arity(item) {
        if let present(found) = name_use_type(source, facts, mut types, child(source.syntax, item, index), name, depth + 1u32) { return present(found) }
    }
    none
}

// Whether any expression below a node carries a fact of this body.
pub parent fn typed_within(read source: SourceFile, read facts: BodyFacts, root: NodeId): bool {
    var pending = List<NodeId>()
    let top = node(source, root)
    for index in 0usize..arity(top) { pending.push(child(source.syntax, top, index)) }
    while let present(current) = pending.pop() {
        if facts.expression(current).is_present() { return true }
        let part = node(source, current)
        for index in 0usize..arity(part) { pending.push(child(source.syntax, part, index)) }
    }
    false
}
