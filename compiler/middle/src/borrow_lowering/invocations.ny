import alloc.vec.List
import nylon_frontend.{ Binding, BodyFacts, SourceFile }
import nylon_ir.borrow_ir.{ BorrowOp, BorrowValue, ValueAccess }
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ DataType }
import nylon_types.store.records.{ ParameterMode, TypeId }
import super.super.{ child }
import super.{ Context, Lowering, Unsupported }
import super.builtin_calls.{ builtin_call, optional_member, unwrap, unwrap_or }
import super.closure_lowering.{ closure_call }
import super.dispatch_lowering.{ expression }
import super.operator_lowering.{ literal }
import super.pattern_lowering.{ construct_variant }
import super.place_lowering.{ binding_of, fact_type, lower_place, variant_field_index }
import super.signature_building.{ arity, canonical, lowered_view, mentions_parameter, node, text, type_id }
import super.view_tracking.{ argument }

pub parent fn call(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    if arity(item) != 2usize { throw Unsupported(item.span, 1598u32) }
    let callee_id = child(source.syntax, item, 0usize)
    let list = node(source, child(source.syntax, item, 1usize))
    var arguments = List<NodeId>()
    for index in 0usize..arity(list) {
        let found = child(source.syntax, list, index)
        { let copied0 = found; arguments.push(copied0) }
    }
    // Intrinsics such as `core.mem.size_of<T>()` and builtin methods record no binding.
    let present(binding) = binding_of(facts, id) else { return try builtin_call(mut state, source, facts, context, mut types, id, callee_id, arguments) }
    if let Binding.ConstructVariant(ordinal) = binding {
        let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 1608u32) }
        var has_named = false
        for index in 0usize..arguments.len() {
            if node(source, arguments[index]).kind.is(NodeKind.NamedArgument) { has_named = true; break }
        }
        var operands = List<BorrowValue>()
        if has_named && types.is_product(ty) && ordinal < types.product(ty).variants.len() {
            var vfields = List<usize>()
            for vi in 0usize..types.product(ty).variants[ordinal].fields.len() {
                vfields.push(types.product(ty).variants[ordinal].fields[vi] as usize)
            }
            var evaluated = List<BorrowValue?>()
            for _ in 0usize..vfields.len() { var nothing: BorrowValue? = none; evaluated.push(nothing) }
            var next = 0usize
            for index in 0usize..arguments.len() {
                let arg_node = node(source, arguments[index])
                if arg_node.kind.is(NodeKind.NamedArgument) && arity(arg_node) == 2usize {
                    let fname = text(source, node(source, child(source.syntax, arg_node, 0usize)).span)
                    let val_id = child(source.syntax, arg_node, 1usize)
                    var slot = vfields.len()
                    if let present(fidx) = variant_field_index(types, ty, ordinal, fname) {
                        for vi in 0usize..vfields.len() {
                            if vfields[vi] == fidx { slot = vi; break }
                        }
                    }
                    let value = try expression(mut state, source, facts, context, mut types, val_id)
                    if slot < vfields.len() { { let copied0 = value; evaluated[slot] = present(copied0) } }
                } else {
                    let value = try expression(mut state, source, facts, context, mut types, arguments[index])
                    if next < vfields.len() { { let copied0 = value; evaluated[next] = present(copied0) } }
                    next += 1usize
                }
            }
            for vi in 0usize..vfields.len() {
                if let present(value) = evaluated[vi] {
                    { let copied0 = value; operands.push(copied0) }
                } else {
                    let fidx = vfields[vi]
                    let fty = if fidx < types.product(ty).fields.len() { types.product(ty).fields[fidx].ty } else { TypeId.unknown() }
                    let value = state.emit(BorrowOp.Constant, fty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
                    { let copied0 = value; operands.push(copied0) }
                }
            }
        } else {
            for index in 0usize..arguments.len() {
                let arg_node = node(source, arguments[index])
                let val_id = if arg_node.kind.is(NodeKind.NamedArgument) && arity(arg_node) == 2usize { child(source.syntax, arg_node, 1usize) } else { arguments[index] }
                let value = try expression(mut state, source, facts, context, mut types, val_id)
                { let copied0 = value; operands.push(copied0) }
            }
        }
        return construct_variant(mut state, ty, ordinal, take operands, item.span)
    }
    match binding {
        Binding.ClosureCall(closure_node) => {
            return try closure_call(mut state, source, facts, context, mut types, id, closure_node, callee_id, arguments)
        },
        Binding.IndirectCall(_) => {
            let target = try expression(mut state, source, facts, context, mut types, callee_id)
            let contract = if let present(ty) = fact_type(mut types, facts, callee_id) {
                if types.is_callable(ty) { present(ty) } else { none }
            } else if types.is_callable(target.ty) { present(target.ty) } else { none }
            var call_operands = List<BorrowValue>()
            for position in 0usize..arguments.len() {
                let arg_node = node(source, arguments[position])
                let val_id = if arg_node.kind.is(NodeKind.NamedArgument) && arity(arg_node) == 2usize { child(source.syntax, arg_node, 1usize) } else { arguments[position] }
                let value = if let present(id) = contract, position < types.callable(id).parameters.len() {
                    let parameter_ty = types.callable(id).parameters[position].ty
                    let parameter_mode = types.callable(id).parameters[position].mode
                    try argument(mut state, source, facts, context, mut types, val_id, parameter_ty, parameter_mode, false)
                } else { try expression(mut state, source, facts, context, mut types, val_id) }
                { let copied0 = value; call_operands.push(copied0) }
            }
            let result = fact_type(mut types, facts, id).or(type_id(DataType.from_scalar(nylon_types.Scalar.Unit)))
            let value = state.emit(BorrowOp.IndirectCall, result, ValueAccess.Owned, take call_operands, none, item.span)
            if state.live {
                let at = state.last()
                state.function.blocks[state.current].instructions[at].target = present(target)
            }
            return value
        },
        Binding.OptionalUnwrap(operand) | Binding.OutcomeUnwrap(operand) => {
            let value = try expression(mut state, source, facts, context, mut types, operand)
            return try unwrap(mut state, types, value, item.span)
        },
        Binding.OptionalOr(operand, fallback) => {
            let value = try expression(mut state, source, facts, context, mut types, operand)
            return try unwrap_or(mut state, source, facts, context, mut types, value, fallback, item.span)
        },
        Binding.OptionalMember(operand, owner, member) => {
            return try optional_member(mut state, source, facts, context, mut types, id, operand, owner, member)
        },
        Binding.OptionalCheck(operand, _) | Binding.OptionalClone(operand, _) | Binding.OutcomeCheck(operand, _) => {
            let place = try lower_place(mut state, source, facts, context, mut types, operand)
            if let present(pty) = state.place_type(types, place) {
                let _ = state.emit(BorrowOp.Load, pty, ValueAccess.Read, List<BorrowValue>(), present(take place), item.span)
            }
            return try literal(mut state, facts, mut types, id, item.span)
        },
        _ => {}
    }
    if let Binding.Construct(prod) = binding {
        let present(raw_ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 1698u32) }
        let ty = if types.is_view(raw_ty) {
            let pd = types.product_data(prod)
            canonical(mut types, pd)
        } else { raw_ty }
        var has_named = false
        for index in 0usize..arguments.len() {
            if node(source, arguments[index]).kind.is(NodeKind.NamedArgument) { has_named = true; break }
        }
        var operands = List<BorrowValue>()
        if has_named && types.is_product(ty) {
            let fcount = types.product(ty).fields.len()
            var evaluated = List<BorrowValue?>()
            for _ in 0usize..fcount { var nothing: BorrowValue? = none; evaluated.push(nothing) }
            var next = 0usize
            for index in 0usize..arguments.len() {
                let arg_node = node(source, arguments[index])
                if arg_node.kind.is(NodeKind.NamedArgument) && arity(arg_node) == 2usize {
                    let fname = text(source, node(source, child(source.syntax, arg_node, 0usize)).span)
                    let val_id = child(source.syntax, arg_node, 1usize)
                    var slot = fcount
                    for fi in 0usize..fcount {
                        if types.product(ty).fields[fi].name.as_slice() == fname.as_slice() { slot = fi + 0usize }
                    }
                    let value = try expression(mut state, source, facts, context, mut types, val_id)
                    if slot < fcount { { let copied0 = value; evaluated[slot] = present(copied0) } }
                } else {
                    let value = try expression(mut state, source, facts, context, mut types, arguments[index])
                    if next < fcount { { let copied0 = value; evaluated[next] = present(copied0) } }
                    next += 1usize
                }
            }
            for fi in 0usize..fcount {
                if let present(value) = evaluated[fi] {
                    { let copied0 = value; operands.push(copied0) }
                } else {
                    let fty = types.product(ty).fields[fi].ty
                    let value = state.emit(BorrowOp.Constant, fty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
                    { let copied0 = value; operands.push(copied0) }
                }
            }
        } else {
            for index in 0usize..arguments.len() {
                let arg_node = node(source, arguments[index])
                let val_id = if arg_node.kind.is(NodeKind.NamedArgument) && arity(arg_node) == 2usize { child(source.syntax, arg_node, 1usize) } else { arguments[index] }
                let value = try expression(mut state, source, facts, context, mut types, val_id)
                { let copied0 = value; operands.push(copied0) }
            }
        }
        return state.emit(BorrowOp.Construct, ty, ValueAccess.Owned, take operands, none, item.span)
    }
    let direct = match binding {
        Binding.Function(_) | Binding.ValueReceiverCall(_) | Binding.ClosureEnvCall(_) | Binding.CaptureCall(_, _, _) | Binding.ThrowingCall(_, _, _) => true,
        _ => false
    }
    if !direct { return try builtin_call(mut state, source, facts, context, mut types, id, callee_id, arguments) }
    var is_value_receiver = false
    var is_closure_env_call = false
    let target = match binding {
        Binding.Function(found) => found,
        Binding.ValueReceiverCall(found) => {
            is_value_receiver = true
            found
        },
        Binding.ClosureEnvCall(found) => {
            is_closure_env_call = true
            found
        },
        Binding.CaptureCall(found, _, vr) => {
            is_value_receiver = vr
            found
        },
        Binding.ThrowingCall(found, _, vr) => {
            is_value_receiver = vr
            found
        },
        _ => { throw Unsupported(item.span, 1765u32) }
    }
    if target.module_index >= context.offsets.len() { throw Unsupported(item.span, 1767u32) }
    let index = context.offsets[target.module_index] + target.index
    if index >= context.signatures.len() { throw Unsupported(item.span, 1769u32) }
    var method = false
    if is_closure_env_call {
        var with_env = List<NodeId>()
        with_env.push(callee_id)
        for position in 0usize..arguments.len() { { let copied0 = arguments[position]; with_env.push(copied0) } }
        arguments = take with_env
    } else {
        let actual_callee = if node(source, callee_id).kind.is(NodeKind.GenericApply) && arity(node(source, callee_id)) > 0usize {
            child(source.syntax, node(source, callee_id), 0usize)
        } else { callee_id }
        let callee_node = node(source, actual_callee)
        let base_is_value = callee_node.kind.is(NodeKind.Field) && arity(callee_node) == 2usize && {
            let base_id = child(source.syntax, callee_node, 0usize)
            let base_node = node(source, base_id)
            facts.expression(base_id).is_present() ||
                (base_node.kind.is(NodeKind.Name) && state.lookup(text(source, base_node.span)).is_present())
        }
        // A receiver that is itself a call (`slot.as_mut().poll(..)`) carries no fact of its own here;
        // one argument fewer than the parameters still marks a method call.
        let receiver_by_count = context.signatures[index].has_receiver && !context.signatures[index].variadic &&
            arguments.len() + 1usize == context.signatures[index].parameters.len()
        let polled = context.polls.contains(index)
        method = callee_node.kind.is(NodeKind.Field) && (polled || is_value_receiver || (context.signatures[index].has_receiver && (base_is_value || receiver_by_count)))
        if method {
            if !callee_node.kind.is(NodeKind.Field) || arity(callee_node) != 2usize { throw Unsupported(item.span, 1782u32) }
            var with_receiver = List<NodeId>()
            with_receiver.push(child(source.syntax, callee_node, 0usize))
            for position in 0usize..arguments.len() { { let copied0 = arguments[position]; with_receiver.push(copied0) } }
            arguments = take with_receiver
        }
    }
    // Evaluate arguments in written source order, then place each into its parameter slot.
    let expects = context.signatures[index].parameters.len()
    let variadic = context.signatures[index].variadic
    var evaluated = List<BorrowValue?>()
    for _ in 0usize..expects {
        var nothing: BorrowValue? = none
        evaluated.push(nothing)
    }
    var extra_operands = List<BorrowValue>()
    var reservation: BorrowValue? = none
    var next = 0usize
    for position in 0usize..arguments.len() {
        let given = node(source, arguments[position])
        var slot = next
        var value_id = arguments[position]
        if given.kind.is(NodeKind.NamedArgument) && arity(given) == 2usize {
            let name = text(source, node(source, child(source.syntax, given, 0usize)).span)
            value_id = child(source.syntax, given, 1usize)
            slot = expects
            for candidate in 0usize..expects {
                if context.signatures[index].parameters[candidate].name.as_slice() == name.as_slice() { slot = candidate + 0usize }
            }
        } else { next += 1usize }
        if slot >= expects {
            if variadic || context.polls.contains(index) {
                let value = try expression(mut state, source, facts, context, mut types, value_id)
                { let copied0 = value; extra_operands.push(copied0) }
                continue
            }
            if std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_present() {
                let have = arguments.len()
                let want = expects
                let has_self = context.signatures[index].has_receiver
                let callee_module = target.module_index
                let callee_index = target.index
                std.io.eprint(f"nylon: note: call has {have} arguments for {want} parameters (receiver {has_self}, method {method}, callee {callee_module}:{callee_index})\n")
            }
            throw Unsupported(item.span, 1817u32)
        }
        let expected = context.signatures[index].parameters[slot].ty
        let mode = context.signatures[index].parameters[slot].mode
        // A mutable receiver is reserved while the arguments are evaluated.
        let reserved = method && slot == 0usize && (if let ParameterMode.Mut = mode { true } else { false })
        let value = try argument(mut state, source, facts, context, mut types, value_id, expected, mode, reserved)
        if reserved { reservation = present(value) }
        { let copied0 = value; evaluated[slot] = present(copied0) }
    }
    var operands = List<BorrowValue>()
    for position in 0usize..expects {
        if let present(value) = evaluated[position] {
            { let copied0 = value; operands.push(copied0) }
        } else {
            // An omitted argument takes its default, which holds no view.
            let expected = context.signatures[index].parameters[position].ty
            let value = state.emit(BorrowOp.Constant, expected, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            { let copied0 = value; operands.push(copied0) }
        }
    }
    for extra in 0usize..extra_operands.len() {
        let copied0 = extra_operands[extra]
        operands.push(copied0)
    }
    if let present(reserved) = reservation {
        var activated = List<BorrowValue>()
        { let copied0 = reserved; activated.push(copied0) }
        let _ = state.emit(BorrowOp.Activate, TypeId.unknown(), ValueAccess.Owned, take activated, none, item.span)
    }
    var result = context.signatures[index].result
    // A generic result instantiated to a type holding no view (`to_vec` on `[u8]` gives `List<u8>`)
    // carries nothing borrowed; its uninstantiated `List<T>` would link it to the receiver's storage.
    // The facts type a throwing call by its success value; the call itself still yields the outcome.
    if let present(found) = fact_type(mut types, facts, id), mentions_parameter(types, result, 0u32),
        !found.is_unknown(), types.is_outcome(result) == types.is_outcome(found), !mentions_parameter(types, found, 0u32), !lowered_view(types, found, 0u32),
        !types.contains_views(found, true) {
        result = found
    }
    // A call of an async poll yields the `Poll` the facts type, not the body's own result.
    if context.polls.contains(index), let present(found) = fact_type(mut types, facts, id), !found.is_unknown() { result = found }
    let value = state.emit(BorrowOp.Call, result, ValueAccess.Owned, take operands, none, item.span)
    if state.live {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].callee = present(index + 0usize)
    }
    value
}
