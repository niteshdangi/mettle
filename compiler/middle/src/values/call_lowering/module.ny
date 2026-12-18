import alloc.vec.{ List, with_capacity }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile, SourceModule, source_file }
import nylon_ir.{ Arithmetic, Comparison, ExtOp, FunctionId, Instruction, Operation, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ CopyPayload, DataType, OutcomeType, Pointee, PointerAccess, Scalar, ScalarArray, SliceBacking, SliceElement }
import super.super.{ Builder, LoweringError, Value, Work, callee_param_names, child, coerce_call_arg, owns_value, value_type }
import super.super.patterns.{ field_data_type }
import super.super.unions.{ is_union }
import binding_calls.{ call_bind_construct, call_bind_erased_call, call_bind_indirect_call }

internal module binding_calls;

fn returns_borrowed_view(read types: nylon_types.TypeStore, read checked: List<CheckedModule>, ty: DataType): bool {
    if types.is_receiver_borrow(ty) || types.is_text_data(ty) || types.slice_of(ty).is_present() || types.is_byte_view_data(ty) { return true }
    if let present(cp) = types.optional_payload_of(ty) {
        return match cp {
            CopyPayload.ReadProduct(_) | CopyPayload.ReadEnumeration(_) | CopyPayload.Text | CopyPayload.Erased(_) => true,
            CopyPayload.Store(sid) => !checked.is_empty() && checked[0usize].types.contains(sid) &&
                (checked[0usize].types.is_view(sid) || checked[0usize].types.is_pointer(sid) || checked[0usize].types.contains_views(sid, true)),
            _ => false
        }
    }
    if let present(o) = types.outcome_of(ty) {
        return returns_borrowed_view(types, checked, types.effect_value_type(o.ok)) || returns_borrowed_view(types, checked, types.effect_value_type(o.err))
    }
    let sid = ty.id()
    !checked.is_empty() && checked[0usize].types.contains(sid) &&
        (checked[0usize].types.is_view(sid) || checked[0usize].types.is_pointer(sid) || checked[0usize].types.contains_views(sid, true))
}

fn default_call<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, helper: FunctionId,
    take arguments: List<usize>, capture_outcome: OutcomeType?, capture_join: usize?,
    first_default: usize, span: nylon_foundation.Span): (Value, usize?) throws LoweringError {
    let function = read checked[helper.module_index].functions[helper.index]
    var join = capture_join
    if let present(error) = function.error {
        let result = function.result
        let result_owned = owns_value(checked, builder.types, result)
        let error_owned = owns_value(checked, builder.types, error)
        if let present(outer) = capture_outcome {
            let present(ok_payload) = builder.types.effect_payload(result) else { throw LoweringError.Inconsistent(span) }
            let error_type = if error.is_scalar(Scalar.Never) { DataType.from_scalar(Scalar.Unit) } else { error }
            let present(error_payload) = builder.types.effect_payload(error_type) else { throw LoweringError.Inconsistent(span) }
            let outcome = OutcomeType(ok_payload, error_payload)
            let outcome_type = builder.types.outcome_data(outcome)
            let outer_type = builder.types.outcome_data(outer)
            let outer_owned = owns_value(checked, builder.types, outer_type)
            if join.is_none() { join = present(builder.continuation(present(outer_type), span, outer_owned)) }
            let join_index = join.or_panic()
            builder.emit_value(Operation.CaptureCall(helper, take arguments), outcome_type, span)
            let outcome_value = try builder.pop_value(span)
            let owned = owns_value(checked, builder.types, outcome_type)
            let outcome_value = try builder.root_owned_outcome(outcome_value, owned, span)
            let ok_root = if result_owned { builder.new_root(result).root } else { none }
            let err_root = if error_owned { builder.new_root(error_type).root } else { none }
            let ok = builder.continuation(if result_owned { none } else { present(result) }, span, false)
            let failed = builder.continuation(if error_owned { none } else { present(error_type) }, span)
            let ok_edge = builder.edge(ok)
            let failed_edge = builder.edge(failed)
            if let present(root) = outcome_value.root {
                builder.close(Terminator.SwitchOwnedOutcome(outcome, root, ok_root, err_root, take ok_edge, take failed_edge))
            } else {
                builder.close(Terminator.SwitchOutcome(outcome, outcome_value.slot, take ok_edge, take failed_edge))
            }
            builder.enter(failed)
            let failed_value = if let present(root) = err_root { Value(0usize, error_type, present(root)) }
                else { try builder.pop_value(span) }
            let raw_failure = try builder.take_value(failed_value, span)
            builder.emit_value(Operation.ConstructOutcome(outer, true, raw_failure.slot), outer_type, span)
            let raw_outcome = try builder.pop_value(span)
            let join_root = if let present(value) = builder.blocks[join_index].result_root { value.root } else { none }
            builder.drop_roots(first_default, span, join_root)
            if outer_owned {
                let present(join_root) = builder.blocks[join_index].result_root else { throw LoweringError.Inconsistent(span) }
                let present(root) = join_root.root else { throw LoweringError.Inconsistent(span) }
                builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, raw_outcome.slot), span))
            } else { builder.values.push(raw_outcome) }
            builder.close(Terminator.Jump(builder.edge(join_index)))
            builder.enter(ok)
            let value = if let present(root) = ok_root { Value(0usize, result, present(root)) }
                else { try builder.pop_value(span) }
            return (value, present(join_index))
        } else {
            try builder.invoke(nylon_ir.InvokeTarget.Direct(helper), take arguments, present(result), error, span,
                none, result_owned, error_owned)
            return (try builder.pop_value(span), join)
        }
    } else {
        builder.emit_value(Operation.Call(helper, take arguments), function.result, span)
        return (try builder.pop_value(span), join)
    }
}

internal fn lower_call<region r>(mut builder: Builder<region r>, read sources: List<SourceModule>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, count: usize): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(item.span) }
    let first_variadic = if let present(Binding.Function(target)) = fact.binding,
        let present(symbol) = checked[target.module_index].functions[target.index].c_symbol.as_view(),
        symbol.variadic { checked[target.module_index].functions[target.index].parameters.len() }
        else { count }
    if first_variadic > count { throw LoweringError.Inconsistent(item.span) }
    var variadic = with_capacity<DataType>(count - first_variadic)
    var arguments = with_capacity<usize>(count)
    arguments.resize(count, 0usize)
    var owned_arguments = List<(usize, Value)>()
    var temp_borrowed_roots = List<usize>()
    var temp_forget_roots = List<usize>()
    var index = count
    let call_target_opt = match fact.binding {
        present(Binding.Function(t) | Binding.ValueReceiverCall(t) | Binding.ClosureEnvCall(t) | Binding.ThrowingCall(t, _, _) | Binding.CaptureCall(t, _, _)) => present(t),
        _ => none
    }
    var param_map = with_capacity<usize>(count)
    for i in 0usize..count { param_map.push(i) }
    var any_named = false
    if item.kind.is(NodeKind.Call), let present(t) = call_target_opt {
        let args_node = parsed.nodes[child(parsed, item, 1usize).index as usize]
        let supplied_n = (args_node.children.end - args_node.children.begin) as usize
        let recv_off = if count > supplied_n { count - supplied_n } else { 0usize }
        for ai in 0usize..supplied_n {
            let raw_arg = parsed.children[args_node.children.begin as usize + ai]
            if parsed.nodes[raw_arg.index as usize].kind.is(NodeKind.NamedArgument) {
                any_named = true
                break
            }
        }
        if any_named {
            let pnames = callee_param_names(sources, checked, t.module_index, t.index)
            for ai in 0usize..supplied_n {
                let raw_arg = parsed.children[args_node.children.begin as usize + ai]
                if parsed.nodes[raw_arg.index as usize].kind.is(NodeKind.NamedArgument) {
                    let lbl_node = parsed.nodes[child(parsed, parsed.nodes[raw_arg.index as usize], 0usize).index as usize]
                    let lbl = read source.bytes.as_slice()[lbl_node.span.begin as usize..lbl_node.span.end as usize]
                    for pi in 0usize..pnames.len() {
                        if pnames[pi].as_slice() == lbl {
                            param_map[recv_off + ai] = pi
                            break
                        }
                    }
                }
            }
        }
    } else if item.kind.is(NodeKind.Call), let present(Binding.ConstructVariant(ordinal)) = fact.binding,
        let present(owner) = fact.enumeration {
        let args_node = parsed.nodes[child(parsed, item, 1usize).index as usize]
        let supplied_n = (args_node.children.end - args_node.children.begin) as usize
        for ai in 0usize..supplied_n {
            let raw_arg = parsed.children[args_node.children.begin as usize + ai]
            if parsed.nodes[raw_arg.index as usize].kind.is(NodeKind.NamedArgument) {
                any_named = true
                break
            }
        }
        if any_named {
            let esrc = source_file(sources, owner.module_index)
            let eparsed = read esrc.syntax
            let ebytes = esrc.bytes.as_slice()
            let variant = read checked[owner.module_index].enumerations[owner.index].variants[ordinal]
            var fbegins = List<usize>()
            var fends = List<usize>()
            for fpos in variant.fields.begin..variant.fields.end {
                let entry = eparsed.nodes[eparsed.children[fpos as usize].index as usize]
                if entry.kind.is(NodeKind.Members) {
                    for mpos in entry.children.begin..entry.children.end {
                        let member = eparsed.nodes[eparsed.children[mpos as usize].index as usize]
                        let fname_node = eparsed.nodes[child(eparsed, member, 0usize).index as usize]
                        fbegins.push(fname_node.span.begin as usize)
                        fends.push(fname_node.span.end as usize)
                    }
                }
            }
            for ai in 0usize..supplied_n {
                let raw_arg = parsed.children[args_node.children.begin as usize + ai]
                if parsed.nodes[raw_arg.index as usize].kind.is(NodeKind.NamedArgument) {
                    let lbl_node = parsed.nodes[child(parsed, parsed.nodes[raw_arg.index as usize], 0usize).index as usize]
                    let lbl = read source.bytes.as_slice()[lbl_node.span.begin as usize..lbl_node.span.end as usize]
                    for fi in 0usize..fbegins.len() {
                        if (read ebytes[fbegins[fi]..fends[fi]]) == lbl {
                            param_map[ai] = fi
                            break
                        }
                    }
                }
            }
        }
    } else if item.kind.is(NodeKind.Call), let present(Binding.Construct(prod)) = fact.binding {
        // A generated constructor names its fields; arguments run in source order.
        let args_node = parsed.nodes[child(parsed, item, 1usize).index as usize]
        let supplied_n = (args_node.children.end - args_node.children.begin) as usize
        let pfields = read checked[prod.module_index].products[prod.index].fields
        if supplied_n == count && (supplied_n == pfields.len() || is_union(builder.types, prod)) {
            for ai in 0usize..supplied_n {
                let raw_arg = parsed.children[args_node.children.begin as usize + ai]
                if parsed.nodes[raw_arg.index as usize].kind.is(NodeKind.NamedArgument) {
                    let lbl_node = parsed.nodes[child(parsed, parsed.nodes[raw_arg.index as usize], 0usize).index as usize]
                    let lbl = read source.bytes.as_slice()[lbl_node.span.begin as usize..lbl_node.span.end as usize]
                    for fi in 0usize..pfields.len() {
                        if pfields[fi].name.as_slice() == lbl {
                            param_map[ai] = fi
                            any_named = true
                            break
                        }
                    }
                }
            }
        }
    }
    while index > 0usize {
        index -= 1usize
        let target_idx = param_map[index]
        let value = try builder.pop_value(item.span)
        if index >= first_variadic {
            if value.root.is_present() { throw LoweringError.Inconsistent(item.span) }
            arguments[index] = value.slot
            variadic.push(value.value_type)
        } else if value.root.is_present() { owned_arguments.push((index, value)) }
        else if let present(t) = call_target_opt,
            target_idx < checked[t.module_index].functions[t.index].parameters.len(),
            let present(coerced) = try coerce_call_arg(mut builder, checked, value, checked[t.module_index].functions[t.index].parameters[target_idx], id.index, item.span, mut temp_forget_roots) {
            arguments[index] = coerced.slot
        } else if let present(t) = call_target_opt,
            target_idx < checked[t.module_index].functions[t.index].parameters.len(),
            builder.types.stored_type(checked[t.module_index].functions[t.index].parameters[target_idx]).is_present(),
            builder.types.stored_type(value.value_type).is_none(), builder.types.as_place(value.value_type).is_present() {
            let pty = checked[t.module_index].functions[t.index].parameters[target_idx]
            if owns_value(checked, builder.types, value.value_type) {
                let root_v = builder.new_root(value.value_type)
                let present(r_idx) = root_v.root else { throw LoweringError.Inconsistent(item.span) }
                builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(r_idx, value.slot), item.span))
                temp_borrowed_roots.push(r_idx)
                let borrowed = try builder.read_value(root_v, item.span, !builder.types.is_read_place(pty))
                arguments[index] = borrowed.slot
            } else {
                try builder.address(value, item.span)
                let addr = try builder.pop_value(item.span)
                arguments[index] = addr.slot
            }
        } else if let present(t) = call_target_opt,
            target_idx < checked[t.module_index].functions[t.index].parameters.len(),
            builder.types.stored_type(checked[t.module_index].functions[t.index].parameters[target_idx]).is_none(),
            let present(st) = builder.types.stored_type(value.value_type), !owns_value(checked, builder.types, st) {
            let loaded = try builder.load(value, item.span)
            arguments[index] = loaded.slot
        } else if let present(Binding.Construct(prod)) = fact.binding,
            target_idx < checked[prod.module_index].products[prod.index].fields.len() {
            let fdt = try field_data_type(mut builder.types, checked[prod.module_index].products[prod.index].fields[target_idx].field_type, item.span)
            if let present(coerced) = try coerce_call_arg(mut builder, checked, value, fdt, id.index, item.span, mut temp_forget_roots) {
                arguments[index] = coerced.slot
            } else if let present(st) = builder.types.stored_type(value.value_type), !owns_value(checked, builder.types, st), builder.types.stored_type(fdt).is_none() {
                let loaded = try builder.load(value, item.span)
                arguments[index] = loaded.slot
            } else { arguments[index] = value.slot }
        } else if let present(Binding.ConstructVariant(ordinal)) = fact.binding,
            let present(owner) = fact.enumeration,
            target_idx < checked[owner.module_index].enumerations[owner.index].variants[ordinal].types.len() {
            let vty = checked[owner.module_index].enumerations[owner.index].variants[ordinal].types[target_idx]
            if let present(coerced) = try coerce_call_arg(mut builder, checked, value, vty, id.index, item.span, mut temp_forget_roots) {
                arguments[index] = coerced.slot
            } else if let present(st) = builder.types.stored_type(value.value_type), !owns_value(checked, builder.types, st), builder.types.stored_type(vty).is_none() {
                let loaded = try builder.load(value, item.span)
                arguments[index] = loaded.slot
            } else { arguments[index] = value.slot }
        }
        else { arguments[index] = value.slot }
    }
    variadic.reverse()
    let counter = if let present(Binding.ConstructRefCell(_)) = fact.binding {
        if count != 1usize { throw LoweringError.Inconsistent(item.span) }
        builder.emit(Operation.Integer(Scalar.Isize, 0u128), Scalar.Isize, item.span)
        present((try builder.pop_value(item.span)).slot)
    } else { none }
    var move_arguments = List<(usize, Value)>()
    while let present((position, value)) = owned_arguments.pop() {
        let target_idx = param_map[position]
        let pty_opt = if let present(t) = call_target_opt,
            target_idx < checked[t.module_index].functions[t.index].parameters.len() {
            present(checked[t.module_index].functions[t.index].parameters[target_idx])
        } else if let present(Binding.Construct(prod)) = fact.binding,
            target_idx < checked[prod.module_index].products[prod.index].fields.len() {
            match capture field_data_type(mut builder.types, checked[prod.module_index].products[prod.index].fields[target_idx].field_type, item.span) {
                success(dt) => present(dt),
                failure(_) => none
            }
        } else if let present(Binding.ConstructVariant(ordinal)) = fact.binding,
            let present(owner) = fact.enumeration,
            target_idx < checked[owner.module_index].enumerations[owner.index].variants[ordinal].types.len() {
            present(checked[owner.module_index].enumerations[owner.index].variants[ordinal].types[target_idx])
        } else { none }
        let need_place = if let present(pty) = pty_opt, builder.types.stored_type(pty).is_present() {
            present(!builder.types.is_read_place(pty))
        } else { none }
        var did_borrow = false
        var moved = false
        var raw = value
        if let present(pty) = pty_opt, !value.value_type.is(pty), need_place.is_none(),
            let present(coerced) = try coerce_call_arg(mut builder, checked, value, pty, id.index, item.span, mut temp_forget_roots) {
            did_borrow = true
            raw = coerced
        } else if let present(writable) = need_place {
            did_borrow = true
            raw = try builder.read_value(value, item.span, writable)
            if let present(pty) = pty_opt, !raw.value_type.is(pty),
                builder.types.pointer_of(raw.value_type).is_present(),
                builder.types.stored_type(pty).is_present() {
                builder.emit_value(Operation.Ext(ExtOp.make(3u8, pty, raw.slot)), pty, item.span)
                raw = try builder.pop_value(item.span)
            }
        } else {
            moved = true
            let dst_pos = if any_named && call_target_opt.is_present() { target_idx } else { position }
            move_arguments.push((dst_pos, value))
        }
        if did_borrow, let present(r) = value.root {
            var owned_by_local = false
            for lb in builder.locals.as_slice() {
                if lb.value.root == present(r) { owned_by_local = true; break }
            }
            if !owned_by_local { temp_borrowed_roots.push(r) }
        }
        if !moved { arguments[position] = raw.slot }
    }
    let first_default = builder.owned.len()
    let capture_outcome = if let present(Binding.CaptureCall(_, outcome, _)) = fact.binding { present(outcome) } else { none }
    var capture_join: usize? = none
    match fact.binding {
        present(Binding.Function(target)) | present(Binding.ValueReceiverCall(target)) | present(Binding.ClosureEnvCall(target)) | present(Binding.ThrowingCall(target, _, _)) | present(Binding.CaptureCall(target, _, _)) => {
            let callee = read checked[target.module_index].functions[target.index]
            if !any_named && callee.c_symbol.is_none() && callee.parameters.len() == 1usize && arguments.len() == 2usize {
                let _ = arguments.pop()
            }
            if any_named {
                var reordered = with_capacity<usize?>(callee.parameters.len())
                reordered.resize(callee.parameters.len(), none)
                for i in 0usize..count {
                    let dst = param_map[i]
                    let arg_slot = arguments[i]
                    if dst < reordered.len() { reordered[dst] = present(arg_slot) }
                }
                var final_args = with_capacity<usize>(callee.parameters.len())
                for position in 0usize..callee.parameters.len() {
                    if let present(slot) = reordered[position] {
                        final_args.push(slot)
                    } else if let present(plan) = callee.defaults, position >= plan.first_parameter {
                        let helper = FunctionId(target.module_index, plan.first_helper + (position - plan.first_parameter))
                        let helper_fn = read checked[helper.module_index].functions[helper.index]
                        let helper_params = helper_fn.parameters.len()
                        var helper_args = with_capacity<usize>(helper_params)
                        for hi in 0usize..helper_params {
                            if hi < final_args.len() {
                                var ha = final_args[hi]
                                for (mpos, mval) in move_arguments.as_slice() {
                                    if mpos == hi, let present(mr) = mval.root {
                                        let hpty = helper_fn.parameters[hi]
                                        if builder.types.stored_type(hpty).is_present() {
                                            ha = (try builder.read_value(mval, item.span, !builder.types.is_read_place(hpty))).slot
                                        } else if let present(CopyPayload.ReadProduct(dst_p)) = builder.types.optional_payload_of(hpty),
                                            let present(CopyPayload.Product(src_p)) = builder.types.optional_payload_of(mval.value_type), src_p.is(dst_p) {
                                            try builder.borrow_owned_optional(mval, item.span)
                                            let cell_v = try builder.pop_value(item.span)
                                            builder.emit_value(Operation.Ext(ExtOp(26u8, 0u8, 1u8, Scalar.Unit, dst_p.module_index, dst_p.index, cell_v.slot, src_p.module_index, src_p.index)), hpty, item.span)
                                            ha = (try builder.pop_value(item.span)).slot
                                        } else if let present(CopyPayload.ReadEnumeration(dst_e)) = builder.types.optional_payload_of(hpty),
                                            let present(CopyPayload.Enumeration(src_e)) = builder.types.optional_payload_of(mval.value_type), src_e.is(dst_e) {
                                            builder.emit_value(Operation.BorrowOwned(mr, false), mval.value_type, item.span)
                                            let bv = try builder.pop_value(item.span)
                                            builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, dst_e.module_index, dst_e.index, bv.slot, src_e.module_index, src_e.index)), hpty, item.span)
                                            ha = (try builder.pop_value(item.span)).slot
                                        } else {
                                            builder.emit_value(Operation.BorrowOwned(mr, false), mval.value_type, item.span)
                                            let bv = try builder.pop_value(item.span)
                                            builder.emit_value(Operation.Ext(ExtOp.make(5u8, hpty, bv.slot)), hpty, item.span)
                                            ha = (try builder.pop_value(item.span)).slot
                                        }
                                        break
                                    }
                                }
                                helper_args.push(ha)
                            }
                        }
                        let result = checked[helper.module_index].functions[helper.index].result
                        let (default_value, joined) = try default_call(mut builder, checked, helper, take helper_args,
                            capture_outcome, capture_join, first_default, item.span)
                        capture_join = joined
                        if let present(pid) = builder.types.read_product_place(callee.parameters[position]) {
                            var value = default_value
                            if !result.is(builder.types.product_data(pid)) { throw LoweringError.Inconsistent(item.span) }
                            let product = read checked[pid.module_index].products[pid.index]
                            try builder.borrow_default(value, pid, product.copyable, item.span)
                            value = try builder.pop_value(item.span)
                            final_args.push(value.slot)
                        } else if owns_value(checked, builder.types, result) {
                            let prot = if default_value.root.is_present() { default_value } else {
                                builder.values.push(default_value)
                                try builder.protect(result, item.span)
                                try builder.pop_value(item.span)
                            }
                            move_arguments.push((position, prot))
                            final_args.push(0usize)
                        } else {
                            final_args.push(default_value.slot)
                        }
                    } else {
                        throw LoweringError.Inconsistent(item.span)
                    }
                }
                arguments = take final_args
            } else if let present(plan) = callee.defaults {
                if count < plan.first_parameter { throw LoweringError.Inconsistent(item.span) }
                arguments.reserve_exact(callee.parameters.len() - arguments.len())
                for position in count..callee.parameters.len() {
                    let helper = FunctionId(target.module_index, plan.first_helper + (position - plan.first_parameter))
                    let helper_fn = read checked[helper.module_index].functions[helper.index]
                    let helper_params = helper_fn.parameters.len()
                    var helper_args = with_capacity<usize>(helper_params)
                    for hi in 0usize..helper_params {
                        if hi < arguments.len() {
                            var ha = arguments[hi]
                            for (mpos, mval) in move_arguments.as_slice() {
                                if mpos == hi, let present(mr) = mval.root {
                                    let hpty = helper_fn.parameters[hi]
                                    if builder.types.stored_type(hpty).is_present() {
                                        ha = (try builder.read_value(mval, item.span, !builder.types.is_read_place(hpty))).slot
                                    } else if let present(CopyPayload.ReadProduct(dst_p)) = builder.types.optional_payload_of(hpty),
                                        let present(CopyPayload.Product(src_p)) = builder.types.optional_payload_of(mval.value_type), src_p.is(dst_p) {
                                        try builder.borrow_owned_optional(mval, item.span)
                                        let cell_v = try builder.pop_value(item.span)
                                        builder.emit_value(Operation.Ext(ExtOp(26u8, 0u8, 1u8, Scalar.Unit, dst_p.module_index, dst_p.index, cell_v.slot, src_p.module_index, src_p.index)), hpty, item.span)
                                        ha = (try builder.pop_value(item.span)).slot
                                    } else if let present(CopyPayload.ReadEnumeration(dst_e)) = builder.types.optional_payload_of(hpty),
                                        let present(CopyPayload.Enumeration(src_e)) = builder.types.optional_payload_of(mval.value_type), src_e.is(dst_e) {
                                        builder.emit_value(Operation.BorrowOwned(mr, false), mval.value_type, item.span)
                                        let bv = try builder.pop_value(item.span)
                                        builder.emit_value(Operation.Ext(ExtOp(26u8, 1u8, 1u8, Scalar.Unit, dst_e.module_index, dst_e.index, bv.slot, src_e.module_index, src_e.index)), hpty, item.span)
                                        ha = (try builder.pop_value(item.span)).slot
                                    } else {
                                        builder.emit_value(Operation.BorrowOwned(mr, false), mval.value_type, item.span)
                                        let bv = try builder.pop_value(item.span)
                                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, hpty, bv.slot)), hpty, item.span)
                                        ha = (try builder.pop_value(item.span)).slot
                                    }
                                    break
                                }
                            }
                            helper_args.push(ha)
                        }
                    }
                    let result = checked[helper.module_index].functions[helper.index].result
                    let (default_value, joined) = try default_call(mut builder, checked, helper, take helper_args,
                        capture_outcome, capture_join, first_default, item.span)
                    capture_join = joined
                    if let present(id) = builder.types.read_product_place(callee.parameters[position]) {
                        var value = default_value
                        if !result.is(builder.types.product_data(id)) { throw LoweringError.Inconsistent(item.span) }
                        let product = read checked[id.module_index].products[id.index]
                        try builder.borrow_default(value, id, product.copyable, item.span)
                        value = try builder.pop_value(item.span)
                        arguments.push(value.slot)
                    } else if owns_value(checked, builder.types, result) {
                        let prot = if default_value.root.is_present() { default_value } else {
                            builder.values.push(default_value)
                            try builder.protect(result, item.span)
                            try builder.pop_value(item.span)
                        }
                        move_arguments.push((position, prot))
                        arguments.push(0usize)
                    } else {
                        arguments.push(default_value.slot)
                    }
                }
            } else if arguments.len() < callee.parameters.len() {
                throw LoweringError.Inconsistent(item.span)
            }
        },
        _ => {}
    }
    while let present((position, value)) = move_arguments.pop() {
        let raw = try builder.take_value(value, item.span)
        arguments[position] = raw.slot
    }
    let fmt_roots = core.mem.replace(mut builder.format_roots, List<usize>())
    for fmt_r in fmt_roots.as_slice() {
        temp_borrowed_roots.push(fmt_r)
    }
    match fact.binding {
        present(Binding.RawWitnessCall(target, _, field)) => {
            builder.emit_value(Operation.RawWitnessCall(FunctionId(target.module_index, target.index), field, take arguments),
                DataType.from_scalar(Scalar.Unit), item.span)
        },
        present(Binding.ErasedCall(receiver_shape, owner, slot)) => { try call_bind_erased_call(mut builder, parsed, expressions, checked, item, fact, mut arguments, mut temp_borrowed_roots, mut temp_forget_roots, receiver_shape, owner, slot) },
        present(Binding.IndirectCall(effect)) => { try call_bind_indirect_call(mut builder, checked, item, fact, mut arguments, mut temp_borrowed_roots, mut temp_forget_roots, effect) },
        present(Binding.Function(target) | Binding.ValueReceiverCall(target) | Binding.ClosureEnvCall(target)) => {
            let fn_id = FunctionId(target.module_index, target.index)
            let callee_res = checked[target.module_index].functions[target.index].result
            let fact_res = value_type(mut builder.types, fact)
            let sret_value = if let present(pid) = builder.types.mut_product_place(callee_res),
                checked[target.module_index].functions[target.index].result_source.is_none(),
                source_file(sources, target.module_index).syntax.nodes[checked[target.module_index].functions[target.index].declaration.index as usize].kind.is(NodeKind.Constructor),
                let present(fr) = fact_res, let present(fpid) = builder.types.product_of(fr), fpid.is(pid) {
                present(builder.types.product_data(pid))
            } else { none }
            let call_res = if sret_value.is_present() { present(callee_res) }
                else if builder.types.product_of(callee_res).is_present() { present(callee_res) }
                else if let present((_, _)) = builder.types.scalar_place(callee_res) { present(callee_res) }
                else { fact_res }
            if let present(result) = call_res {
                let operation = if variadic.is_empty() { Operation.Call(fn_id, take arguments) }
                    else { Operation.CallVariadic(fn_id, take arguments, take variadic) }
                builder.emit_value(take operation, result, item.span)
                // A scalar view result read as a value is loaded at the call, unless
                // an enclosing atomic intrinsic consumes the scalar place directly.
                if let present((viewed, _)) = builder.types.scalar_place(result),
                    let present(res_dt) = fact_res, let present(wanted) = res_dt.scalar(), wanted.is(viewed) {
                    var atomic_receiver = false
                    var wi = builder.work.len()
                    while wi > 0usize {
                        wi -= 1usize
                        if let Work.PtrIntrinsic(pid) = builder.work[wi] {
                            if let present(pf) = expressions.expression(pid) {
                                if let present(Binding.Ext(55u8, _, a_id, _, _)) = pf.binding {
                                    var target_a = a_id
                                    while parsed.nodes[target_a.index as usize].kind.is(NodeKind.Group) {
                                        target_a = child(parsed, parsed.nodes[target_a.index as usize], 0usize)
                                    }
                                    if target_a.index == id.index { atomic_receiver = true; break }
                                }
                            }
                        }
                    }
                    if !atomic_receiver {
                        let place = try builder.pop_value(item.span)
                        let loaded = try builder.load(place, item.span)
                        builder.values.push(loaded)
                    }
                }
                if let present(prod_ty) = sret_value {
                    if owns_value(checked, builder.types, prod_ty) {
                        try builder.protect(prod_ty, item.span)
                    } else {
                        let place = try builder.pop_value(item.span)
                        let loaded = try builder.load(place, item.span)
                        builder.values.push(loaded)
                    }
                } else if owns_value(checked, builder.types, result) {
                    try builder.protect(result, item.span)
                }
                let root = builder.values[builder.values.len() - 1usize].root
                builder.drop_roots(first_default, item.span, root)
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
            } else { builder.close(Terminator.CallNever(fn_id, take arguments, take variadic, item.span)) }
        },
        present(Binding.ThrowingCall(target, error, _)) => {
            let callee_res = checked[target.module_index].functions[target.index].result
            let result = if builder.types.product_of(callee_res).is_present() { present(callee_res) } else { value_type(mut builder.types, fact) }
            let owned = if let present(ty) = result { owns_value(checked, builder.types, ty) } else { false }
            let err_owned = owns_value(checked, builder.types, error)
            try builder.invoke(nylon_ir.InvokeTarget.Direct(FunctionId(target.module_index, target.index)), take arguments,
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
        },
        present(Binding.CaptureCall(target, outcome, _)) => {
            let ty = builder.types.outcome_data(outcome)
            builder.emit_value(Operation.CaptureCall(FunctionId(target.module_index, target.index),
                take arguments), ty, item.span)
            let raw = try builder.pop_value(item.span)
            let owned = owns_value(checked, builder.types, ty)
            if let present(join) = capture_join, owned {
                let present(join_root) = builder.blocks[join].result_root else { throw LoweringError.Inconsistent(item.span) }
                let present(root) = join_root.root else { throw LoweringError.Inconsistent(item.span) }
                builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, raw.slot), item.span))
                builder.values.push(Value(0usize, ty, present(root)))
            } else {
                builder.values.push(raw)
                if owned { try builder.protect(ty, item.span) }
            }
            let root = if let present(join) = capture_join {
                if let present(join_root) = builder.blocks[join].result_root { join_root.root } else { none }
            } else { builder.values[builder.values.len() - 1usize].root }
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
            if let present(join) = capture_join {
                builder.close(Terminator.Jump(builder.edge(join)))
                builder.enter(join)
            }
        },
        present(Binding.Construct(product)) => { try call_bind_construct(mut builder, checked, item, fact, mut arguments, mut temp_borrowed_roots, mut temp_forget_roots, param_map, any_named, product) },
        present(Binding.ConstructRefCell(product)) => {
            let present(zero) = counter else { throw LoweringError.Inconsistent(item.span) }
            let fields = alloc.vec.from_array([zero, arguments[0usize]])
            let ty = builder.types.product_data(product)
            builder.emit_value(Operation.Construct(product, take fields), ty, item.span)
            try builder.protect(ty, item.span)
        },
        present(Binding.ConstructVariant(ordinal)) => {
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
                builder.emit_value(Operation.ConstructVariant(owner, ordinal, take arguments), ty, item.span)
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
        },
        _ => {
            if fact.binding.is_none() && item.kind.is(NodeKind.Call) {
                let callee = parsed.nodes[child(parsed, item, 0usize).index as usize]
                if callee.kind.is(NodeKind.Field) {
                    let member_node = parsed.nodes[child(parsed, callee, 1usize).index as usize]
                    let msp = read source.bytes.as_slice()[member_node.span.begin as usize..member_node.span.end as usize]
                    if (msp == b"min" || msp == b"max") && arguments.len() == 2usize, let present(sc) = fact.scalar {
                        let cmp = if msp == b"min" { Comparison.Less } else { Comparison.Greater }
                        let l_val = Value(arguments[0usize], DataType.from_scalar(sc), none)
                        let r_val = Value(arguments[1usize], DataType.from_scalar(sc), none)
                        builder.emit(Operation.Compare(cmp, sc, l_val.slot, r_val.slot), Scalar.Bool, item.span)
                        let cond = try builder.pop_value(item.span)
                        let base_vals = builder.values.len()
                        let done = builder.continuation(present(DataType.from_scalar(sc)), item.span)
                        builder.values.push(l_val)
                        let take_l = builder.continuation(none, item.span)
                        let yes = builder.edge(take_l)
                        builder.values.truncate(base_vals)
                        builder.values.push(r_val)
                        let take_r = builder.continuation(none, item.span)
                        let no = builder.edge(take_r)
                        builder.values.truncate(base_vals)
                        builder.close(Terminator.Branch(cond.slot, take yes, take no))
                        builder.enter(take_l)
                        let el = builder.edge(done)
                        builder.close(Terminator.Jump(take el))
                        builder.enter(take_r)
                        let er = builder.edge(done)
                        builder.close(Terminator.Jump(take er))
                        builder.enter(done)
                        return
                    }
                    if msp == b"wrapping_neg" && arguments.len() == 1usize, let present(sc) = fact.scalar {
                        builder.emit(Operation.Integer(sc, 0u128), sc, item.span)
                        let zero = try builder.pop_value(item.span)
                        builder.emit(Operation.WrappingSub(sc, zero.slot, arguments[0usize]), sc, item.span)
                        return
                    }
                    if msp == b"is_ascii" && arguments.len() == 1usize {
                        let at = item.span
                        let raw_slot = arguments[0usize]
                        let recv_id = child(parsed, callee, 0usize)
                        let is_txt = if let present(rf) = expressions.expression(recv_id), let present(rt) = value_type(mut builder.types, rf) { builder.types.is_text_data(rt) } else { false }
                        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        let bslot = if is_txt {
                            builder.emit_value(Operation.TextBytes(raw_slot), anon_bytes, at)
                            (try builder.pop_value(at)).slot
                        } else { raw_slot }
                        let bval = Value(bslot, anon_bytes, none)
                        builder.emit(Operation.SliceLength(bslot), Scalar.Usize, at)
                        let blen = try builder.pop_value(at)
                        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                        let zero = try builder.pop_value(at)
                        let base_vals = builder.values.len()
                        let done = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), at)
                        let fail_blk = builder.continuation(none, at)
                        builder.values.push(zero)
                        builder.values.push(blen)
                        builder.values.push(bval)
                        let header = builder.continuation(none, at)
                        let enter_e = builder.edge(header)
                        builder.close(Terminator.Jump(take enter_e))
                        builder.enter(header)
                        let cur_i = builder.values[base_vals]
                        let cur_len = builder.values[base_vals + 1usize]
                        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_len.slot), Scalar.Bool, at)
                        let in_b = try builder.pop_value(at)
                        let step_blk = builder.continuation(none, at)
                        let go_step = builder.edge(step_blk)
                        builder.values.truncate(base_vals)
                        let ok_blk = builder.continuation(none, at)
                        let go_ok = builder.edge(ok_blk)
                        builder.close(Terminator.Branch(in_b.slot, take go_step, take go_ok))
                        builder.enter(step_blk)
                        let s_i = builder.values[base_vals]
                        let s_len = builder.values[base_vals + 1usize]
                        let s_b = builder.values[base_vals + 2usize]
                        builder.emit_value(Operation.SliceIndex(s_b.slot, s_i.slot, Scalar.Usize, DataType.from_scalar(Scalar.U8), false), DataType.from_scalar(Scalar.U8), at)
                        let ch = try builder.pop_value(at)
                        builder.emit(Operation.Integer(Scalar.U8, 128u128), Scalar.U8, at)
                        let lim = try builder.pop_value(at)
                        builder.emit(Operation.Compare(Comparison.Less, Scalar.U8, ch.slot, lim.slot), Scalar.Bool, at)
                        let is_a = try builder.pop_value(at)
                        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                        let one = try builder.pop_value(at)
                        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
                        let next_i = try builder.pop_value(at)
                        builder.values.truncate(base_vals)
                        let go_fail = builder.edge(fail_blk)
                        builder.values.push(next_i)
                        builder.values.push(s_len)
                        builder.values.push(s_b)
                        let go_next = builder.edge(header)
                        builder.close(Terminator.Branch(is_a.slot, take go_next, take go_fail))
                        builder.enter(fail_blk)
                        builder.emit(Operation.Boolean(false), Scalar.Bool, at)
                        let ef = builder.edge(done)
                        builder.close(Terminator.Jump(take ef))
                        builder.enter(ok_blk)
                        builder.emit(Operation.Boolean(true), Scalar.Bool, at)
                        let eo = builder.edge(done)
                        builder.close(Terminator.Jump(take eo))
                        builder.enter(done)
                        return
                    }
                    if msp == b"copy_from_slice" && arguments.len() == 2usize {
                        let at = item.span
                        let dst_slot = arguments[0usize]
                        let src_slot = arguments[1usize]
                        let recv_id = child(parsed, callee, 0usize)
                        let args_node = parsed.nodes[child(parsed, item, 1usize).index as usize]
                        let arg0_id = child(parsed, args_node, 0usize)
                        let recv_ty = if let present(rf) = expressions.expression(recv_id) { value_type(mut builder.types, rf) } else { none }
                        let src_ty = if let present(af) = expressions.expression(arg0_id) { value_type(mut builder.types, af) } else { none }
                        let elem_ty = if let present(st) = src_ty, let present(el) = builder.types.slice_element_of(st) { el }
                            else if let present(arr) = builder.types.array_or_place_opt(src_ty) { DataType.from_scalar(arr.element) }
                            else if let present(rt) = recv_ty, let present(el) = builder.types.slice_element_of(rt) { el }
                            else if let present(arr) = builder.types.array_or_place_opt(recv_ty) { DataType.from_scalar(arr.element) }
                            else { DataType.from_scalar(Scalar.U8) }
                        let dst_arr_opt: ScalarArray? = if let present(ty) = recv_ty, let present(arr) = builder.types.array_of(ty) { present(arr) } else if let present(ty) = recv_ty { builder.types.mut_array_place(ty) } else { none }
                        let src_arr_opt: ScalarArray? = if let present(arr) = builder.types.array_or_place_opt(src_ty) { present(arr) } else { none }
                        builder.emit(Operation.SliceLength(dst_slot), Scalar.Usize, at)
                        let dlen = try builder.pop_value(at)
                        builder.emit(Operation.SliceLength(src_slot), Scalar.Usize, at)
                        let slen = try builder.pop_value(at)
                        builder.emit(Operation.Compare(Comparison.Equal, Scalar.Usize, dlen.slot, slen.slot), Scalar.Bool, at)
                        let same_len = try builder.pop_value(at)
                        let base_vals = builder.values.len()
                        let bad_blk = builder.continuation(none, at)
                        let dst_val = Value(dst_slot, recv_ty.or(builder.types.byte_slice_pointer(nylon_types.PointerAccess.Mut)), none)
                        let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                        let src_val = Value(src_slot, src_ty.or(anon_bytes), none)
                        builder.values.push(dst_val)
                        builder.values.push(src_val)
                        builder.values.push(slen)
                        let copy_blk = builder.continuation(none, at)
                        let go_copy = builder.edge(copy_blk)
                        builder.values.truncate(base_vals)
                        let go_bad = builder.edge(bad_blk)
                        builder.close(Terminator.Branch(same_len.slot, take go_copy, take go_bad))
                        builder.enter(bad_blk)
                        let static_text = builder.types.text_data(SliceBacking.Static)
                        builder.emit_value(Operation.StaticView(b"source slice length does not match destination slice length".to_vec(), true), static_text, at)
                        let panic_msg = try builder.pop_value(at)
                        builder.close(Terminator.Panic(panic_msg.slot))
                        builder.enter(copy_blk)
                        let c_slen = try builder.pop_value(at)
                        let c_src = try builder.pop_value(at)
                        let c_dst = try builder.pop_value(at)
                        if dst_arr_opt.is_none() && src_arr_opt.is_none() {
                            let mut_ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
                            let rd_ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
                            builder.emit_value(Operation.Ext(ExtOp.make(25u8, mut_ptr_ty, c_dst.slot)), mut_ptr_ty, at)
                            let dst_ptr = try builder.pop_value(at)
                            builder.emit_value(Operation.Ext(ExtOp.make(25u8, rd_ptr_ty, c_src.slot)), rd_ptr_ty, at)
                            let src_ptr = try builder.pop_value(at)
                            builder.emit(Operation.Ext(ExtOp.make(7u8, elem_ty, src_ptr.slot, dst_ptr.slot, c_slen.slot)), Scalar.Unit, at)
                            return
                        }
                        builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
                        let zero = try builder.pop_value(at)
                        let done = builder.continuation(none, at)
                        builder.values.push(zero)
                        builder.values.push(c_slen)
                        builder.values.push(c_dst)
                        builder.values.push(c_src)
                        let header = builder.continuation(none, at)
                        let enter_e = builder.edge(header)
                        builder.close(Terminator.Jump(take enter_e))
                        builder.enter(header)
                        let cur_i = builder.values[base_vals]
                        let cur_len = builder.values[base_vals + 1usize]
                        builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, cur_i.slot, cur_len.slot), Scalar.Bool, at)
                        let in_b = try builder.pop_value(at)
                        let step_blk = builder.continuation(none, at)
                        let go_step = builder.edge(step_blk)
                        builder.values.truncate(base_vals)
                        let go_done = builder.edge(done)
                        builder.close(Terminator.Branch(in_b.slot, take go_step, take go_done))
                        builder.enter(step_blk)
                        let s_i = builder.values[base_vals]
                        let s_len = builder.values[base_vals + 1usize]
                        let s_dst = builder.values[base_vals + 2usize]
                        let s_src = builder.values[base_vals + 3usize]
                        builder.emit_value(Operation.SliceIndex(s_src.slot, s_i.slot, Scalar.Usize, elem_ty, false), elem_ty, at)
                        let sb = try builder.pop_value(at)
                        if let present(arr) = dst_arr_opt {
                            builder.emit_value(Operation.IndexArray(arr, s_dst.slot, s_i.slot, Scalar.Usize), builder.types.place(Pointee.Scalar(arr.element), PointerAccess.Mut), at)
                            let dp = try builder.pop_value(at)
                            try builder.store(dp, sb, at)
                        } else {
                            let mut_ptr_ty = builder.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
                            builder.emit_value(Operation.Ext(ExtOp.make(25u8, mut_ptr_ty, s_dst.slot)), mut_ptr_ty, at)
                            let dp = try builder.pop_value(at)
                            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_ty, dp.slot, s_i.slot)), mut_ptr_ty, at)
                            let ep = try builder.pop_value(at)
                            builder.emit(Operation.Ext(ExtOp.make(6u8, elem_ty, ep.slot, sb.slot)), Scalar.Unit, at)
                            let _ = try builder.pop_value(at)
                        }
                        builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, at)
                        let one = try builder.pop_value(at)
                        builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, s_i.slot, one.slot), Scalar.Usize, at)
                        let next_i = try builder.pop_value(at)
                        builder.values.truncate(base_vals)
                        builder.values.push(next_i)
                        builder.values.push(s_len)
                        builder.values.push(s_dst)
                        builder.values.push(s_src)
                        let go_next = builder.edge(header)
                        builder.close(Terminator.Jump(take go_next))
                        builder.enter(done)
                        builder.emit(Operation.Unit, Scalar.Unit, at)
                        return
                    }
                }
            }
            throw LoweringError.Inconsistent(item.span)
        }
    }
}

// Direct-parent slots from erased shape `from` to `to` (mirrors frontend checking/erasure.ny).
fn erased_path(read checked: List<CheckedModule>, from: usize, to: usize): List<usize> {
    if from == to { return List<usize>() }
    let parents = read checked[0usize].erased_shapes[from].parents
    for slot in 0usize..parents.len() {
        let rest = erased_path(checked, parents[slot], to)
        if parents[slot] == to || !rest.is_empty() {
            var path = List<usize>()
            path.push(slot)
            for step in rest.as_slice() { { let copied0 = step; path.push(copied0) } }
            return path
        }
    }
    List<usize>()
}
