import alloc.vec.List
import nylon_foundation.Span
import nylon_frontend.{ Binding, BodyFacts, SourceFile }
import nylon_ir.borrow_ir.{ BorrowBlock, BorrowExit, BorrowFunction, BorrowLocal, BorrowOp, BorrowValue, Place, Projection, ValueAccess, WithinFlow }
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ DataType }
import nylon_types.store.records.{ AggregateKind, ParameterMode, TypeId }
import super.super.{ Operator, child, optional_operator }
import super.{ Context, LoopTargets, Lowering, Named, Parameter, Signature, Unsupported }
import super.builtin_calls.{ name_use_type, pattern_names, typed_within, used_names }
import super.dispatch_lowering.{ expression }
import super.operator_lowering.{ literal }
import super.pattern_lowering.{ leave, pattern_bind }
import super.place_lowering.{ fact_type, primitive_annotation }
import super.signature_building.{ arity, canonical, declared_with, node, reference, text, type_id }
import super.view_tracking.{ argument }

fn copy_signature(read signature: Signature): Signature {
    var parameters = List<Parameter>()
    for parameter in signature.parameters.as_slice() {
        parameters.push(Parameter(parameter.name.as_slice().to_vec(), parameter.ty, parameter.mode))
    }
    Signature(take parameters, signature.result, signature.error, signature.has_receiver, signature.variadic)
}

fn closure_references(read source: SourceFile, read facts: BodyFacts, root: NodeId): List<u32> {
    var pending = List<NodeId>()
    pending.push(root)
    var references = List<u32>()
    while let present(current) = pending.pop() {
        if let present(fact) = facts.expression(current), let present(Binding.ClosureCall(target)) = fact.binding,
            !references.contains(target.index) {
            references.push(target.index)
        }
        let item = node(source, current)
        for index in 0usize..arity(item) { pending.push(child(source.syntax, item, index)) }
    }
    references
}

pub parent fn closure_environment(mut state: Lowering, read source: SourceFile, read facts: BodyFacts,
    mut types: nylon_types.TypeStore, id: NodeId, ty: TypeId): BorrowValue {
    let item = node(source, id)
    var operands = List<BorrowValue>()
    if ty.is_unknown() || !types.is_product(ty) { return state.emit(BorrowOp.Construct, ty, ValueAccess.Owned, take operands, none, item.span) }
    var taking = declared_with(source, item, Operator.Take)
    var base_alias: Place? = none
    if item.kind.is(NodeKind.Name), let present(fact) = facts.expression(id),
        let present(Binding.ClosureConstruct(_)) = fact.binding {
        base_alias = state.lookup(text(source, item.span))
        for entry in facts.captures.as_slice() {
            if entry.closure.index == id.index && entry.owned { taking = true; break }
        }
    }
    let count = types.product(ty).fields.len()
    for fi in 0usize..count {
        let field = read types.product(ty).fields[fi]
        let fty = field.ty
        var found: Place? = none
        if let present(base) = base_alias {
            var projected = base.duplicate()
            projected.project(Projection.field(fi as u32))
            if state.place_type(types, projected).is_present() { found = present(take projected) }
        }
        if found.is_none() { found = state.lookup(field.name) }
        if let present(place) = found {
            var captured = place.duplicate()
            let cap_ty = state.place_type(types, captured).or(TypeId.unknown())
            let op = if types.is_view(fty) {
                if !cap_ty.is_unknown() && types.is_view(cap_ty) &&
                    types.view(cap_ty).payload.index == types.view(fty).payload.index {
                    if taking { BorrowOp.Move } else {
                        captured.project(Projection.dereference())
                        if let ParameterMode.Mut = types.view(fty).mode { BorrowOp.ViewMut } else { BorrowOp.ViewRead }
                    }
                } else if let ParameterMode.Mut = types.view(fty).mode { BorrowOp.ViewMut } else { BorrowOp.ViewRead }
            } else if !cap_ty.is_unknown() && types.is_view(cap_ty) && types.view(cap_ty).payload.index == fty.index {
                captured.project(Projection.dereference())
                BorrowOp.Load
            } else if taking || !types.is_copy(fty) { BorrowOp.Move } else { BorrowOp.Load }
            let value = state.emit(op, fty, ValueAccess.Owned, List<BorrowValue>(), present(take captured), item.span)
            operands.push(value)
        } else {
            let value = state.emit(BorrowOp.Constant, fty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            operands.push(value)
        }
    }
    state.emit(BorrowOp.Construct, ty, ValueAccess.Owned, take operands, none, item.span)
}

pub parent fn closure(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    if arity(item) == 0usize { throw Unsupported(item.span, 1352u32) }
    let local_closure = if let present(fact) = facts.expression(id),
        let present(Binding.Closure(_, _, _)) = fact.binding { true } else { false }
    // A function literal the body's facts never typed was checked as a function of its own; here it
    // is only a function value, which holds no loan of this body.
    if facts.expression(id).is_none() && facts.expression(child(source.syntax, item, arity(item) - 1usize)).is_none() {
        return state.emit(BorrowOp.Constant, fact_type(mut types, facts, id).or(TypeId.unknown()), ValueAccess.Owned, List<BorrowValue>(), none, item.span)
    }
    let body_id = child(source.syntax, item, arity(item) - 1usize)
    // A literal handed to a generic callable (`stream_state(cell, fn(): T { ... })`) gets a function
    // of its own, whose facts hold its body; this body typed only the literal itself. A named
    // local closure still needs a call target even when its empty body has no descendant facts.
    if !local_closure && !typed_within(source, facts, body_id) {
        if std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_present() {
            std.io.eprint(f"nylon: note: function literal checked on its own at {item.span.begin}\n")
        }
        return state.emit(BorrowOp.Constant, fact_type(mut types, facts, id).or(TypeId.unknown()), ValueAccess.Owned, List<BorrowValue>(), none, item.span)
    }
    var taking = false
    var parameter_list: NodeId? = none
    var shadowed = List<List<u8>>()
    for index in 0usize..arity(item) {
        let part_id = child(source.syntax, item, index)
        let part = node(source, part_id)
        if part.kind.is(NodeKind.Modifier) {
            if let present(Operator.Take) = optional_operator(source, part) { taking = true }
        }
        if part.kind.is(NodeKind.Parameters) {
            parameter_list = present(part_id)
            for pi in 0usize..arity(part) {
                let param = node(source, child(source.syntax, part, pi))
                if arity(param) > 0usize { pattern_names(source, child(source.syntax, param, 0usize), mut shadowed) }
            }
        }
    }
    var names = List<List<u8>>()
    var written = List<bool>()
    used_names(source, facts, context, body_id, false, mut shadowed, mut names, mut written)

    var operands = List<BorrowValue>()
    var components = List<TypeId>()
    var captured = List<List<u8>>()
    var viewed = List<bool>()
    var mutates = false
    for index in 0usize..names.len() {
        let present(found) = state.lookup(names[index]) else { continue }
        let present(ty) = state.place_type(types, found) else { throw Unsupported(item.span, 1383u32) }
        var held = ty
        var op = BorrowOp.Load
        var view = false
        if taking {
            if !types.is_copy(ty) { op = BorrowOp.Move }
        } else if !types.is_view(ty) {
            let exclusive = written[index]
            if exclusive { mutates = true }
            held = types.view_type(ty, if exclusive { ParameterMode.Mut } else { ParameterMode.Read })
            op = if exclusive { BorrowOp.ViewMut } else { BorrowOp.ViewRead }
            view = true
        }
        let value = state.emit(op, held, ValueAccess.Owned, List<BorrowValue>(), present(found.duplicate()), item.span)
        { let copied0 = value; operands.push(copied0) }
        { let copied0 = held; components.push(copied0) }
        captured.push(names[index].as_slice().to_vec())
        { let copied0 = view; viewed.push(copied0) }
    }

    var parameters = List<Parameter>()
    var environment = TypeId.unknown()
    if !components.is_empty() {
        let count = components.len() as u32
        var copies = List<TypeId>()
        for index in 0usize..components.len() { { let copied0 = components[index]; copies.push(copied0) } }
        environment = types.structural(AggregateKind.Tuple, take copies, count)
        parameters.push(Parameter(b"<environment>".to_vec(), environment, if mutates { ParameterMode.Mut } else { ParameterMode.Read }))
    }
    let captures = parameters.len()
    var patterns = List<NodeId>()
    if let present(list_id) = parameter_list {
        let list = node(source, list_id)
        for index in 0usize..arity(list) {
            let parameter_id = child(source.syntax, list, index)
            let parameter = node(source, parameter_id)
            if arity(parameter) == 0usize { throw Unsupported(parameter.span, 1419u32) }
            // A closure parameter's type may be recorded on its pattern or its annotation instead.
            var typed = fact_type(mut types, facts, parameter_id)
            for part in 0usize..arity(parameter) {
                if typed.is_none() { typed = fact_type(mut types, facts, child(source.syntax, parameter, part)) }
            }
            // Otherwise the closure's own callable type lists it.
            if typed.is_none(), let present(callable) = fact_type(mut types, facts, id), types.is_callable_entry(callable),
                index < types.callable(callable).parameters.len() {
                let declared = types.callable(callable).parameters[index].ty
                if !declared.is_unknown() { typed = present(canonical(types, DataType.Store(declared))) }
            }
            // A function literal checked as a function of its own leaves its parameters untyped here,
            // but the body's uses of a parameter carry its type.
            if typed.is_none() {
                let wanted = text(source, node(source, child(source.syntax, parameter, 0usize)).span)
                typed = name_use_type(source, facts, mut types, body_id, wanted.as_slice(), 0u32)
            }
            // A primitive annotation (`fn(read value: i32)`) names its type directly.
            if typed.is_none() && arity(parameter) >= 2usize {
                let annotation = node(source, child(source.syntax, parameter, arity(parameter) - 1usize))
                if annotation.kind.is(NodeKind.TypeName), let present(scalar) = primitive_annotation(text(source, annotation.span).as_slice()) {
                    typed = present(type_id(DataType.from_scalar(scalar)))
                }
            }
            if typed.is_none() && std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_present() {
                let has_fact = facts.expression(parameter_id).is_present()
                let closure_typed = fact_type(mut types, facts, id).is_present()
                std.io.eprint(f"nylon: note: closure parameter untyped: fact {has_fact} closure typed {closure_typed}\n")
            }
            let present(found) = typed else { throw Unsupported(parameter.span, 1420u32) }
            var ty = found
            let spelled = optional_operator(source, parameter)
            var mode = match spelled {
                present(Operator.Read) => ParameterMode.Read,
                present(Operator.Mut) => ParameterMode.Mut,
                present(Operator.Take) => ParameterMode.Take,
                _ => ParameterMode.Value
            }
            if reference(mode) && types.is_view(ty) { ty = types.view(ty).payload } else if reference(mode) { mode = ParameterMode.Value }
            let pattern = child(source.syntax, parameter, 0usize)
            let name = text(source, node(source, pattern).span)
            { let copied0 = pattern; patterns.push(copied0) }
            parameters.push(Parameter(take name, ty, mode))
        }
    }
    var result = type_id(DataType.from_scalar(nylon_types.Scalar.Unit))
    if let present(found) = fact_type(mut types, facts, body_id) { result = found }

    var locals = List<BorrowLocal>()
    var visible = List<Named>()
    for index in 0usize..parameters.len() {
        let parameter = read parameters[index]
        locals.push(BorrowLocal(parameter.name.as_slice().to_vec(), parameter.ty, if let ParameterMode.Mut = parameter.mode { true } else { false }, item.span, parameter.mode, 0usize, index as u32, false, 0usize))
        visible.push(Named(parameter.name.as_slice().to_vec(), index + 0usize, List<Projection>()))
    }
    for index in 0usize..captured.len() {
        var fields = List<Projection>()
        fields.push(Projection.field(index as u32))
        if viewed[index] { fields.push(Projection.dereference()) }
        visible.push(Named(captured[index].as_slice().to_vec(), 0usize, take fields))
    }
    var parents = List<usize?>()
    parents.push(none)
    var function = BorrowFunction(b"closure".to_vec(), result, parameters.len(), take locals, List<BorrowBlock>(),
        take parents, List<usize>(), List<usize>(), List<WithinFlow>(), false, false, false, false, item.span, 0usize,
        TypeId.unknown(), none, List<usize>(), false, List<TypeId>(), List<usize>(), false)
    if types.contains_views(result, true) || types.is_view(result) {
        for index in 0usize..parameters.len() { function.result_sources.push(index + 0usize) }
    }
    var scopes = List<usize>()
    scopes.push(0usize)
    let base = state.closure_base + state.closures.len()
    var closure_nodes = List<u32>()
    var closure_indices = List<usize>()
    var closure_signatures = List<Signature>()
    let references = closure_references(source, facts, body_id)
    for referenced in references.as_slice() {
        for index in 0usize..state.closure_nodes.len() {
            if state.closure_nodes[index] == referenced {
                let closure_node = state.closure_nodes[index]
                let closure_index = state.closure_indices[index]
                closure_nodes.push(closure_node)
                closure_indices.push(closure_index)
                closure_signatures.push(copy_signature(state.closure_signatures[index]))
                break
            }
        }
    }
    var child_state = Lowering(take function, 0usize, true, take scopes, take visible, List<LoopTargets>(), parameters.len() as u32, state.depth + 1usize, false, TypeId.unknown(), List<BorrowFunction>(), base, take closure_nodes, take closure_indices, take closure_signatures, none)
    let _ = child_state.block()
    for index in 0usize..patterns.len() {
        let pattern = node(source, patterns[index])
        if !pattern.kind.is(NodeKind.Name) {
            try pattern_bind(mut child_state, source, mut types, patterns[index], Place.of_local(captures + index), ParameterMode.Read)
        }
    }
    let value = try expression(mut child_state, source, facts, context, mut types, body_id)
    if child_state.live { leave(mut child_state, types, value, false, item.span) }
    finish_blocks(mut child_state)
    drain(mut child_state.closures, mut state.closures)
    let position = state.closure_base + state.closures.len()
    let body = core.mem.replace(mut child_state.function, placeholder(item.span))
    state.closures.push(take body)
    { let copied0 = id.index; state.closure_nodes.push(copied0) }
    state.closure_indices.push(position + 0usize)
    state.closure_signatures.push(Signature(take parameters, result, TypeId.unknown(), false, false))

    if operands.is_empty() {
        let present(ty) = fact_type(mut types, facts, id) else { return state.unit(types, item.span) }
        return state.emit(BorrowOp.Constant, ty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
    }
    state.emit(BorrowOp.Construct, environment, ValueAccess.Owned, take operands, none, item.span)
}

pub parent fn closure_call(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId, closure_node: NodeId, callee_id: NodeId, read arguments: List<NodeId>): BorrowValue throws Unsupported {
    let item = node(source, id)
    var found: usize? = none
    for index in 0usize..state.closure_nodes.len() {
        if state.closure_nodes[index] == closure_node.index { found = present(index + 0usize) }
    }
    let present(at) = found else { throw Unsupported(item.span, 1490u32) }
    let target = state.closure_indices[at]
    let expects = state.closure_signatures[at].parameters.len()
    if expects < arguments.len() || expects > arguments.len() + 1usize { throw Unsupported(item.span, 1493u32) }
    let environment = expects - arguments.len()
    var operands = List<BorrowValue>()
    for position in 0usize..expects {
        let expected = state.closure_signatures[at].parameters[position].ty
        let mode = state.closure_signatures[at].parameters[position].mode
        let given = if position < environment { callee_id } else { arguments[position - environment] }
        let value = try argument(mut state, source, facts, context, mut types, given, expected, mode, false)
        { let copied0 = value; operands.push(copied0) }
    }
    let result = state.closure_signatures[at].result
    let value = state.emit(BorrowOp.Call, result, ValueAccess.Owned, take operands, none, item.span)
    if state.live {
        let last = state.last()
        state.function.blocks[state.current].instructions[last].callee = present(target + 0usize)
    }
    value
}

pub parent fn placeholder(span: Span): BorrowFunction {
    var parents = List<usize?>()
    parents.push(none)
    BorrowFunction(List<u8>(), TypeId.unknown(), 0usize, List<BorrowLocal>(), List<BorrowBlock>(), take parents,
        List<usize>(), List<usize>(), List<WithinFlow>(), false, false, true, false, span, 0usize, TypeId.unknown(),
        none, List<usize>(), false, List<TypeId>(), List<usize>(), false)
}

// Blocks no path reaches still need a terminator.
pub parent fn finish_blocks(mut state: Lowering): Unit {
    for block in 0usize..state.function.blocks.len() {
        if let BorrowExit.None = state.function.blocks[block].exit.kind {
            state.function.blocks[block].exit.kind = BorrowExit.Unreachable
        }
    }
}

// Moves every function of `from` onto the end of `into`, in order.
pub parent fn drain(mut from: List<BorrowFunction>, mut into: List<BorrowFunction>): Unit {
    var reversed = List<BorrowFunction>()
    loop {
        let present(function) = from.pop() else { break }
        reversed.push(take function)
    }
    loop {
        let present(function) = reversed.pop() else { break }
        into.push(take function)
    }
}
