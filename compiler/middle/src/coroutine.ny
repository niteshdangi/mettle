import super.initialization.successors
import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_frontend.{ Binding, BodyFacts, CheckedModule }
import nylon_frontend as frontend
import nylon_ir.{ Block, Comparison, Edge, ExtOp, Function, FunctionId, Instruction, Operation, OwnedRoot, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ CopyPayload, DataType, EnumId, FieldType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.{ Builder, LocalEvent, LocalValue, LoopFrame, LoweringError, UnsupportedReason, PendingBlock, Value, Work, emit_zero_value, owns_value, value_type }

pub parent type CoroutinePlan {
    pub parent fields: List<DataType>
    param_count: usize
    param_base: usize
    owned_params: List<bool>
    local_fields: Map<usize, usize>
    await_fields: Map<u32, usize>
    await_order: List<u32>
    await_stacks: Map<u32, List<usize>>
}

pub parent type AsyncState {
    pub parent coro_id: ProductId
    pub parent poll_enum: EnumId
    pub parent body_error: DataType?
    pub parent body_result: DataType
    param_count: usize
    param_base: usize
    local_count: usize
    plan: CoroutinePlan
    await_indices: Map<u32, usize>
    resumes: List<usize>
}

fn param_field_index(param_base: usize, param_count: usize, p: usize): usize {
    param_base + (param_count - 1usize - p)
}

fn coro_optional_type(read checked: List<CheckedModule>, mut types: nylon_types.TypeStore, ty: DataType): DataType? {
    if !owns_value(checked, types, ty) { return present(ty) }
    if types.optional_payload_of(ty).is_present() { return present(ty) }
    if let present(cp) = types.copy_payload(ty) { return present(types.optional_data(cp)) }
    if let present((p, _)) = types.region_product_of(ty) { return present(types.optional_data(CopyPayload.Product(p))) }
    none
}

fn append_coro_field_types(read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    mut types: nylon_types.TypeStore, parent_id: NodeId, child_id: NodeId, mut stack: List<DataType>): Unit {
    let pnode = parsed.nodes[parent_id.index as usize]
    match pnode.kind {
        NodeKind.Binary => {
            if pnode.children.end - pnode.children.begin >= 2u32 {
                let left = parsed.children[pnode.children.begin as usize]
                let right = parsed.children[(pnode.children.begin + 1u32) as usize]
                if child_id.index == right.index,
                    let present(lf) = expressions.expression(left),
                    let present(lt) = value_type(mut types, lf) {
                    stack.push(lt)
                }
            }
        },
        NodeKind.Tuple => {
            for ci in pnode.children.begin..pnode.children.end {
                let ch = parsed.children[ci as usize]
                if ch.index == child_id.index { break }
                if let present(cf) = expressions.expression(ch), let present(ct) = value_type(mut types, cf) {
                    stack.push(ct)
                }
            }
        },
        NodeKind.Array => {
            for ci in pnode.children.begin..pnode.children.end {
                let ch = parsed.children[ci as usize]
                if ch.index == child_id.index { break }
                if let present(cf) = expressions.expression(ch), let present(ct) = value_type(mut types, cf) {
                    stack.push(ct)
                }
            }
        },
        NodeKind.Index => {
            if pnode.children.end - pnode.children.begin >= 2u32 {
                let base = parsed.children[pnode.children.begin as usize]
                let idx = parsed.children[(pnode.children.begin + 1u32) as usize]
                if child_id.index == idx.index,
                    let present(bf) = expressions.expression(base),
                    let present(bt) = value_type(mut types, bf) {
                    stack.push(bt)
                }
            }
        },
        NodeKind.Call => {
            if pnode.children.end - pnode.children.begin >= 2u32,
                let present(cf) = expressions.expression(parent_id) {
                let callee_id = parsed.children[pnode.children.begin as usize]
                let args_id = parsed.children[(pnode.children.begin + 1u32) as usize]
                let callee = parsed.nodes[callee_id.index as usize]
                let args = parsed.nodes[args_id.index as usize]
                match cf.binding {
                    present(Binding.Function(t) | Binding.ValueReceiverCall(t) | Binding.ThrowingCall(t, _, _) | Binding.CaptureCall(t, _, _)) => {
                        let supplied = (args.children.end - args.children.begin) as usize
                        let sig = read checked[t.module_index].functions[t.index]
                        let has_recv = callee.kind.is(NodeKind.Field) && sig.parameters.len() > supplied
                        if child_id.index == args_id.index && has_recv {
                            let p0 = sig.parameters[0usize]
                            stack.push(p0)
                        } else if child_id.index != callee_id.index {
                            if has_recv {
                                let p0 = sig.parameters[0usize]
                                stack.push(p0)
                            }
                            for ci in args.children.begin..args.children.end {
                                let ch = parsed.children[ci as usize]
                                if ch.index == child_id.index { break }
                                let actual_arg = if parsed.nodes[ch.index as usize].kind.is(NodeKind.NamedArgument) {
                                    parsed.children[(parsed.nodes[ch.index as usize].children.begin + 1u32) as usize]
                                } else { ch }
                                if let present(af) = expressions.expression(actual_arg), let present(at) = value_type(mut types, af) {
                                    stack.push(at)
                                }
                            }
                        }
                    },
                    present(Binding.Construct(_) | Binding.ConstructVariant(_)) => {
                        if child_id.index != callee_id.index {
                            for ci in args.children.begin..args.children.end {
                                let ch = parsed.children[ci as usize]
                                if ch.index == child_id.index { break }
                                let actual_arg = if parsed.nodes[ch.index as usize].kind.is(NodeKind.NamedArgument) {
                                    parsed.children[(parsed.nodes[ch.index as usize].children.begin + 1u32) as usize]
                                } else { ch }
                                if let present(af) = expressions.expression(actual_arg), let present(at) = value_type(mut types, af) {
                                    stack.push(at)
                                }
                            }
                        }
                    },
                    present(Binding.IntegerMethod(_)) => {
                        if child_id.index == args_id.index {
                            let recv_id = parsed.children[callee.children.begin as usize]
                            if let present(rf) = expressions.expression(recv_id), let present(rt) = value_type(mut types, rf) {
                                stack.push(rt)
                            }
                        }
                    },
                    present(Binding.PointerAdd) => {
                        if child_id.index == args_id.index {
                            let recv_id = parsed.children[callee.children.begin as usize]
                            if let present(rf) = expressions.expression(recv_id), let present(rt) = value_type(mut types, rf) {
                                stack.push(rt)
                            }
                        }
                    },
                    _ => {}
                }
            }
        },
        NodeKind.For => {
            if pnode.children.end > pnode.children.begin && child_id.index == parsed.children[(pnode.children.end - 1u32) as usize].index {
                let offset = if pnode.children.end - pnode.children.begin >= 4u32 { 1usize } else { 0usize }
                let range_id = parsed.children[pnode.children.begin as usize + offset + 1usize]
                let range_n = parsed.nodes[range_id.index as usize]
                if range_n.kind.is(NodeKind.Range) {
                    let lo_id = parsed.children[range_n.children.begin as usize]
                    if let present(lf) = expressions.expression(lo_id), let present(lt) = value_type(mut types, lf) {
                        let lt2 = lt
                        stack.push(lt)
                        stack.push(lt2)
                    }
                } else {
                    var seq_id = range_id
                    while parsed.nodes[seq_id.index as usize].kind.is(NodeKind.Group) {
                        seq_id = parsed.children[parsed.nodes[seq_id.index as usize].children.begin as usize]
                    }
                    if let present(sf) = expressions.expression(seq_id),
                        let present(Binding.ByteWindows(base_id, _)) = sf.binding,
                        let present(bf) = expressions.expression(base_id),
                        let present(bt) = value_type(mut types, bf) {
                        stack.push(DataType.from_scalar(Scalar.Usize))
                        stack.push(DataType.from_scalar(Scalar.Usize))
                        stack.push(bt)
                        stack.push(DataType.from_scalar(Scalar.Usize))
                    } else if let present(sf) = expressions.expression(range_id), let present(st) = value_type(mut types, sf) {
                        stack.push(DataType.from_scalar(Scalar.Usize))
                        stack.push(DataType.from_scalar(Scalar.Usize))
                        stack.push(st)
                    }
                }
            }
        },
        NodeKind.Arm => {
            let ac = pnode.children.end - pnode.children.begin
            if ac == 3u32 && child_id.index == parsed.children[(pnode.children.begin + 1u32) as usize].index {
                // Guard expression: parent Match scrutinee might be on stack
            }
        },
        _ => {}
    }
}

pub parent fn plan_coroutine_product(read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    mut types: nylon_types.TypeStore, read body_params: List<DataType>, at: Span): CoroutinePlan throws LoweringError {
    var owned_params = with_capacity<bool>(body_params.len())
    var param_types = with_capacity<DataType>(body_params.len())
    for ty in body_params.as_slice() {
        owned_params.push(owns_value(checked, types, ty))
        let present(stored) = coro_optional_type(checked, mut types, ty) else {
            throw LoweringError.Unsupported(at, UnsupportedReason.CoroutineStoredType)
        }
        param_types.push(stored)
    }
    var seen_locals = Set<usize>()
    var local_list = List<(usize, DataType)>()
    var await_list = List<(u32, DataType)>()
    var await_order = List<u32>()
    let first = expressions.first_node()
    let count = expressions.expression_count()
    var parent_of = List<u32?>()
    parent_of.resize(count, none)
    for offset in 0usize..count {
        let pid = (first + offset) as u32
        let pnode = parsed.nodes[pid as usize]
        for ci in pnode.children.begin..pnode.children.end {
            let ch = parsed.children[ci as usize].index as usize
            if ch >= first && ch < first + count {
                parent_of[ch - first] = present(pid)
            }
        }
    }
    for offset in 0usize..count {
        let id = NodeId((first + offset) as u32)
        let present(fact) = expressions.expression(id) else { continue }
        match fact.binding {
            present(Binding.Local(slot) | Binding.TakeLocal(slot) | Binding.TakeOwned(false, slot)) => {
                if !seen_locals.contains(slot) {
                    let item = parsed.nodes[id.index as usize]
                    let ty_opt = if item.kind.is(NodeKind.Binding) {
                        let pat_id = parsed.children[item.children.begin as usize]
                        let pat_ty = if let present(pat_fact) = expressions.expression(pat_id) { value_type(mut types, pat_fact) } else { none }
                        if pat_ty.is_present() { pat_ty } else {
                            let init_id = parsed.children[(item.children.end - 1u32) as usize]
                            if let present(init_fact) = expressions.expression(init_id) { value_type(mut types, init_fact) } else { none }
                        }
                    } else { value_type(mut types, fact) }
                    if let present(ty) = ty_opt, !ty.is_scalar(Scalar.Unit),
                        let present(stored) = coro_optional_type(checked, mut types, ty) {
                        let s = slot
                        let _ = seen_locals.insert(s + 0usize)
                        local_list.push((s, stored))
                    }
                }
            },
            present(Binding.IteratorLoop(next, present(slot)) | Binding.IterableLoop(_, next, present(slot))) => {
                if !seen_locals.contains(slot),
                    let present(payload) = types.optional_payload_of(checked[next.module_index].functions[next.index].result) {
                    let ty = types.copy_value_type(payload)
                    if !ty.is_scalar(Scalar.Unit),
                        let present(stored) = coro_optional_type(checked, mut types, ty) {
                        let s = slot
                        let _ = seen_locals.insert(s + 0usize)
                        local_list.push((s, stored))
                    }
                }
            },
            present(Binding.OptionalPattern(present(slot))) => {
                let item = parsed.nodes[id.index as usize]
                if !seen_locals.contains(slot), item.kind.is(NodeKind.Condition) {
                    let expr_id = parsed.children[(item.children.begin + 1u32) as usize]
                    let ty_opt: DataType? = if let present(ef) = expressions.expression(expr_id), let present(et) = value_type(mut types, ef) {
                        if types.byte_slice_pointer_of(et).is_present() {
                            present(types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous))
                        } else if let present(payload) = types.optional_payload_of(et) {
                            if parsed.nodes[expr_id.index as usize].kind.is(NodeKind.Field),
                                let CopyPayload.Product(p) = payload,
                                !checked[p.module_index].products[p.index].copyable {
                                present(types.place(Pointee.Product(p), PointerAccess.Read))
                            } else { present(types.copy_value_type(payload)) }
                        } else { none }
                    } else { none }
                    if let present(ty) = ty_opt, !ty.is_scalar(Scalar.Unit),
                        let present(stored) = coro_optional_type(checked, mut types, ty) {
                        let s = slot
                        let _ = seen_locals.insert(s + 0usize)
                        local_list.push((s, stored))
                    }
                }
            },
            present(Binding.TaggedPattern(alt, present(slot))) => {
                let item = parsed.nodes[id.index as usize]
                if !seen_locals.contains(slot), item.kind.is(NodeKind.Condition) {
                    let expr_id = parsed.children[(item.children.begin + 1u32) as usize]
                    if let present(ef) = expressions.expression(expr_id),
                        let present(ef_vt) = value_type(mut types, ef),
                        let present(outcome) = types.outcome_of(ef_vt) {
                        let ty = if alt { types.effect_value_type(outcome.err) } else { types.effect_value_type(outcome.ok) }
                        if !ty.is_scalar(Scalar.Unit),
                            let present(stored) = coro_optional_type(checked, mut types, ty) {
                            let s = slot
                            let _ = seen_locals.insert(s + 0usize)
                            local_list.push((s, stored))
                        }
                    }
                }
            },
            present(Binding.LetElse) => {
                let item = parsed.nodes[id.index as usize]
                if item.kind.is(NodeKind.Binding), item.children.end - item.children.begin >= 3u32 {
                    let pat_id = parsed.children[item.children.begin as usize]
                    let init_id = parsed.children[(item.children.end - 2u32) as usize]
                    if let present(pf) = expressions.expression(pat_id),
                        let present(inf) = expressions.expression(init_id),
                        let present(it) = value_type(mut types, inf) {
                        let bound: (usize, DataType)? = match pf.binding {
                            present(Binding.OptionalPattern(present(slot))) | present(Binding.TaggedPattern(false, present(slot))) => {
                                if types.byte_slice_pointer_of(it).is_present() {
                                    present((slot, types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)))
                                } else if let present(payload) = types.optional_payload_of(it) {
                                    present((slot, types.copy_value_type(payload)))
                                } else if let present(outcome) = types.outcome_of(it) {
                                    present((slot, types.effect_value_type(outcome.ok)))
                                } else { none }
                            },
                            present(Binding.TaggedPattern(true, present(slot))) => {
                                if let present(outcome) = types.outcome_of(it) {
                                    present((slot, types.effect_value_type(outcome.err)))
                                } else { none }
                            },
                            _ => none
                        }
                        if let present((slot, ty)) = bound, !seen_locals.contains(slot), !ty.is_scalar(Scalar.Unit),
                            let present(stored) = coro_optional_type(checked, mut types, ty) {
                            let s = slot
                            let _ = seen_locals.insert(s + 0usize)
                            local_list.push((s, stored))
                        }
                    }
                }
            },
            present(Binding.Await(_, fut_id)) => {
                await_list.push((id.index, types.optional_data(CopyPayload.Product(fut_id))))
                await_order.push(id.index)
            },
            _ => {}
        }
    }
    // Lay out fields in reverse declaration order so product drop (forward field order)
    // drops active awaited futures, expression stack temporaries, locals (innermost first),
    // and finally parameters (last first).
    var fields = List<DataType>()
    fields.push(DataType.from_scalar(Scalar.I32))
    var await_fields = Map<u32, usize>()
    for (node_idx, fty) in await_list.as_slice() {
        let fidx = fields.len()
        fields.push(fty)
        let _ = await_fields.insert(node_idx, fidx)
    }
    var await_stacks = Map<u32, List<usize>>()
    for node_idx in await_order.as_slice() {
        var path = List<(u32, u32)>()
        var cur = node_idx
        while (cur as usize) >= first && (cur as usize) < first + count {
            let present(pid) = parent_of[cur as usize - first] else { break }
            path.push((pid, cur))
            cur = pid
        }
        var stack_types = List<DataType>()
        while let present((pid, cid)) = path.pop() {
            append_coro_field_types(parsed, expressions, checked, mut types, NodeId(pid), NodeId(cid), mut stack_types)
        }
        var stack_fields = with_capacity<usize>(stack_types.len())
        for sty in stack_types.as_slice() {
            if sty.is_scalar(Scalar.Unit) { continue }
            let present(stored) = coro_optional_type(checked, mut types, sty) else { continue }
            let fidx = fields.len()
            fields.push(stored)
            stack_fields.push(fidx)
        }
        let _ = await_stacks.insert(node_idx, take stack_fields)
    }
    var local_fields = Map<usize, usize>()
    var li = local_list.len()
    while li > 0usize {
        li -= 1usize
        let (slot, stored) = local_list[li]
        let fidx = fields.len()
        fields.push(stored)
        let _ = local_fields.insert(slot, fidx)
    }
    let param_base = fields.len()
    var pi = param_types.len()
    while pi > 0usize {
        pi -= 1usize
        let pt = param_types[pi]
        fields.push(pt)
    }
    CoroutinePlan(take fields, body_params.len(), param_base, take owned_params, take local_fields, take await_fields, take await_order, take await_stacks)
}

pub parent fn lower_async_constructor(read plan: CoroutinePlan, coro_id: ProductId, read signature: frontend.Function,
    read checked: List<CheckedModule>, mut store: nylon_types.TypeStore, span: Span): Function throws LoweringError {
    var builder = Builder(List<PendingBlock>(), 0usize, List<Value>(), List<LocalValue>(), List<usize?>(),
        List<Work>(), List<LoopFrame>(), none, List<OwnedRoot>(), Set<usize>(), Map<usize, (usize, usize, usize)>(),
        Map<usize, (usize, usize)>(), Set<usize>(), 0x4000_0000usize, false,
        List<usize>(), Set<(usize, usize)>(), none, none, DataType.from_scalar(Scalar.Unit), mut store)
    let _ = builder.add_block(List<DataType>(), span)
    var args = with_capacity<usize>(plan.fields.len())
    builder.emit(Operation.Integer(Scalar.I32, 0u128), Scalar.I32, span)
    args.push((try builder.pop_value(span)).slot)
    for index in 1usize..plan.param_base {
        let zero = try emit_zero_value(mut builder, checked, plan.fields[index], span)
        args.push(zero.slot)
    }
    var pi = signature.parameters.len()
    while pi > 0usize {
        pi -= 1usize
        let pty = signature.parameters[pi]
        builder.emit_value(Operation.Parameter(pi), pty, span)
        let pv = try builder.pop_value(span)
        let fidx = param_field_index(plan.param_base, plan.param_count, pi)
        let fty = plan.fields[fidx]
        if !fty.is(pty), let present(cp) = builder.types.optional_payload_of(fty) {
            builder.emit_value(Operation.ConstructOptional(cp, present(pv.slot)), fty, span)
            args.push((try builder.pop_value(span)).slot)
        } else {
            args.push(pv.slot)
        }
    }
    builder.emit_value(Operation.Construct(coro_id, take args), builder.types.product_data(coro_id), span)
    let constructed = try builder.pop_value(span)
    builder.close(Terminator.Return(constructed.slot))
    var blocks = List<Block>()
    for pending in take builder.blocks {
        let present(terminator) = take pending.terminator else { throw LoweringError.Inconsistent(pending.span) }
        blocks.push(Block(take pending.parameters, take pending.instructions, take terminator, pending.span))
    }
    var parameters = with_capacity<DataType>(signature.parameters.len())
    for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
    Function(take parameters, signature.result, take blocks, span, signature.inline_hint, false,
        signature.unsafe_call, none, none, none, take builder.owned)
}

fn trace_borrow_owned<region r>(read builder: Builder<region r>, slot: usize): (usize, bool)? {
    let block = read builder.blocks[builder.current]
    let pcount = block.parameters.len()
    var cur = slot
    while cur >= pcount {
        let instr = cur - pcount
        if instr >= block.instructions.len() { break }
        match read block.instructions[instr].operation {
            Operation.BorrowOwned(root, writable) => { return present((root, writable)) },
            Operation.Ext(ext) => {
                if ext.kind == 3u8 && ext.a < cur { cur = ext.a }
                else { break }
            },
            _ => { break }
        }
    }
    none
}

fn save_owned_to_coro<region r>(mut builder: Builder<region r>, coro_id: ProductId, field: usize, field_ty: DataType,
    self_slot: usize, root: usize, val_ty: DataType, at: Span): Unit throws LoweringError {
    builder.emit_value(Operation.MoveOwned(root), val_ty, at)
    let moved = try builder.pop_value(at)
    if field_ty.is(val_ty) {
        builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit,
            coro_id.module_index, coro_id.index, self_slot, moved.slot, field)), Scalar.Unit, at)
        let _ = try builder.pop_value(at)
    } else {
        builder.blocks[builder.current].instructions.push(Instruction(
            Operation.StoreOptionalField(coro_id, field, self_slot, present(moved.slot)), at))
    }
}

fn restore_owned_from_coro<region r>(mut builder: Builder<region r>, coro_id: ProductId, field: usize, field_ty: DataType,
    root: usize, val_ty: DataType, carry_ty: DataType?, carry_slot: usize, at: Span): usize throws LoweringError {
    builder.emit_value(Operation.Parameter(0usize), builder.types.place(Pointee.Product(coro_id), PointerAccess.Mut), at)
    let self_v = try builder.pop_value(at)
    if field_ty.is(val_ty) {
        builder.emit_value(Operation.LoadField(coro_id, field, self_v.slot), field_ty, at)
        let loaded = try builder.pop_value(at)
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, loaded.slot), at))
        builder.blocks[builder.current].instructions.push(Instruction(
            Operation.StoreOptionalField(coro_id, field, self_v.slot, none), at))
        return carry_slot
    }
    if let present(cp) = builder.types.optional_payload_of(field_ty) {
        if let CopyPayload.Product(p) = cp {
            builder.emit_value(Operation.BorrowOptionalField(coro_id, field, self_v.slot), builder.types.place(Pointee.Product(p), PointerAccess.Mut), at)
            let place = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, builder.types.product_data(p), place.slot)), builder.types.product_data(p), at)
            let loaded = try builder.pop_value(at)
            builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, loaded.slot), at))
            builder.blocks[builder.current].instructions.push(Instruction(
                Operation.StoreOptionalField(coro_id, field, self_v.slot, none), at))
            return carry_slot
        }
        if let CopyPayload.Enumeration(e) = cp {
            builder.emit_value(Operation.LoadField(coro_id, field, self_v.slot), field_ty, at)
            let opt_val = try builder.pop_value(at)
            let tmp_opt = builder.new_root(field_ty)
            let present(tmp_root) = tmp_opt.root else { throw LoweringError.Inconsistent(at) }
            builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(tmp_root, opt_val.slot), at))
            builder.blocks[builder.current].instructions.push(Instruction(
                Operation.StoreOptionalField(coro_id, field, self_v.slot, none), at))
            let ok_params = if let present(ct) = carry_ty { alloc.vec.from_array([ct]) } else { List<DataType>() }
            let ok_args = if carry_ty.is_present() { alloc.vec.from_array([carry_slot]) } else { List<usize>() }
            let ok_blk = builder.add_block(take ok_params, at)
            let bad_blk = builder.add_block(List<DataType>(), at)
            builder.close(Terminator.SwitchOwnedOptional(CopyPayload.Enumeration(e), tmp_root, root,
                Edge(ok_blk, take ok_args), Edge(bad_blk, List<usize>())))
            builder.current = bad_blk
            builder.values.clear()
            builder.close(Terminator.Abort)
            builder.current = ok_blk
            builder.values.clear()
            return if carry_ty.is_present() { 0usize } else { carry_slot }
        }
        if let CopyPayload.Store(id) = cp {
            builder.emit_value(Operation.LoadField(coro_id, field, self_v.slot), field_ty, at)
            let opt_val = try builder.pop_value(at)
            let tmp_opt = builder.new_root(field_ty)
            let present(tmp_root) = tmp_opt.root else { throw LoweringError.Inconsistent(at) }
            builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(tmp_root, opt_val.slot), at))
            builder.blocks[builder.current].instructions.push(Instruction(
                Operation.StoreOptionalField(coro_id, field, self_v.slot, none), at))
            let ok_params = if let present(ct) = carry_ty { alloc.vec.from_array([ct]) } else { List<DataType>() }
            let ok_args = if carry_ty.is_present() { alloc.vec.from_array([carry_slot]) } else { List<usize>() }
            let ok_blk = builder.add_block(take ok_params, at)
            let bad_blk = builder.add_block(List<DataType>(), at)
            builder.close(Terminator.SwitchOwnedOptional(CopyPayload.Store(id), tmp_root, root,
                Edge(ok_blk, take ok_args), Edge(bad_blk, List<usize>())))
            builder.current = bad_blk
            builder.values.clear()
            builder.close(Terminator.Abort)
            builder.current = ok_blk
            builder.values.clear()
            return if carry_ty.is_present() { 0usize } else { carry_slot }
        }
    }
    throw LoweringError.Unsupported(at, UnsupportedReason.CoroutineCarryRestore)
}

fn build_cfg_predecessors<region r>(read builder: Builder<region r>): List<List<usize>> {
    var preds = with_capacity<List<usize>>(builder.blocks.len())
    for _ in 0usize..builder.blocks.len() { preds.push(List<usize>()) }
    for bi in 0usize..builder.blocks.len() {
        let present(terminator) = builder.blocks[bi].terminator.as_view() else { continue }
        let (first, second) = successors(terminator)
        if let present(target) = first, target < preds.len() { let idx = bi; preds[target].push(idx) }
        if let present(target) = second, target < preds.len() { let idx = bi; preds[target].push(idx) }
    }
    preds
}

fn is_local_live<region r>(read builder: Builder<region r>, read expressions: BodyFacts,
    read preds: List<List<usize>>, local_id: usize): bool {
    if !expressions.local_is_taken(local_id) { return true }
    var visited = Set<usize>()
    var stack = alloc.vec.from_array([builder.current])
    var saw_init = false
    while let present(bi) = stack.pop() {
        let bi_vis = bi
        if !visited.insert(bi_vis) { continue }
        let evs = read builder.blocks[bi].locals
        var found: bool? = none
        var ei = evs.len()
        while ei > 0usize {
            ei -= 1usize
            match evs[ei] {
                LocalEvent.Initialize(id) | LocalEvent.Assign(id, _) => { if id == local_id { found = present(true); break } },
                LocalEvent.Move(id) | LocalEvent.Declare(id, _) => { if id == local_id { found = present(false); break } },
                LocalEvent.Read(_, _) => {}
            }
        }
        if let present(live) = found {
            if !live { return false }
            saw_init = true
            continue
        }
        for p in preds[bi].as_slice() { stack.push(p) }
    }
    saw_init
}

pub parent fn init_async_entry<region r>(mut builder: Builder<region r>, read expressions: BodyFacts, read signature: frontend.Function,
    take plan: CoroutinePlan, coro_id: ProductId, poll_enum: EnumId, body_error: DataType?,
    take body_params: List<DataType>, body_result: DataType, span: Span): Unit throws LoweringError {
    let start_block = builder.add_block(List<DataType>(), span)
    var resumes = with_capacity<usize>(plan.await_order.len())
    var await_indices = Map<u32, usize>()
    for k in 0usize..plan.await_order.len() {
        let node_idx = plan.await_order[k]
        let _ = await_indices.insert(node_idx, k)
        resumes.push(builder.add_block(List<DataType>(), span))
    }
    builder.emit_value(Operation.Parameter(0usize), builder.types.place(Pointee.Product(coro_id), PointerAccess.Mut), span)
    let self_param = try builder.pop_value(span)
    builder.emit_value(Operation.LoadField(coro_id, 0usize, self_param.slot), DataType.from_scalar(Scalar.I32), span)
    var current_state = (try builder.pop_value(span)).slot
    builder.emit_value(Operation.ProjectStorage(coro_id, 0usize, self_param.slot), builder.types.place(Pointee.Scalar(Scalar.I32), PointerAccess.Mut), span)
    let state_ptr = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.I32, 0xffffffffu128), Scalar.I32, span)
    let running = try builder.pop_value(span)
    try builder.store(state_ptr, running, span)
    let total_cases = 1usize + resumes.len()
    for case_idx in 0usize..total_cases {
        let target = if case_idx == 0usize { start_block } else { resumes[case_idx - 1usize] }
        let has_more = case_idx + 1usize < total_cases
        let next_params = if has_more { alloc.vec.from_array([DataType.from_scalar(Scalar.I32)]) } else { List<DataType>() }
        let next_dispatch = builder.add_block(take next_params, span)
        let next_args = if has_more { alloc.vec.from_array([current_state]) } else { List<usize>() }
        builder.emit(Operation.Integer(Scalar.I32, case_idx as u128), Scalar.I32, span)
        let expected_code = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.I32, current_state, expected_code.slot), Scalar.Bool, span)
        let cond = try builder.pop_value(span)
        builder.close(Terminator.Branch(cond.slot, Edge(target, List<usize>()), Edge(next_dispatch, take next_args)))
        builder.current = next_dispatch
        builder.values.clear()
        current_state = 0usize
    }
    builder.close(Terminator.Abort)
    builder.current = start_block
    builder.values.clear()
    let param_base = plan.param_base
    for p in 0usize..body_params.len() {
        let ty = body_params[p]
        let fidx = param_field_index(param_base, body_params.len(), p)
        let fty = plan.fields[fidx]
        if plan.owned_params[p] {
            let root_val = builder.new_root(ty)
            let present(r) = root_val.root else { throw LoweringError.Inconsistent(span) }
            let _ = try restore_owned_from_coro(mut builder, coro_id, fidx, fty, r, ty, none, 0usize, span)
            try builder.bind(expressions, signature.local_count + p, root_val, span, false)
        } else {
            builder.emit_value(Operation.Parameter(0usize), builder.types.place(Pointee.Product(coro_id), PointerAccess.Mut), span)
            let start_self = try builder.pop_value(span)
            builder.emit_value(Operation.LoadField(coro_id, fidx, start_self.slot), ty, span)
            let val = try builder.pop_value(span)
            try builder.bind(expressions, signature.local_count + p, val, span, false)
        }
    }
    builder.async_state = present(AsyncState(coro_id, poll_enum, body_error, body_result,
        body_params.len(), param_base, signature.local_count, take plan, take await_indices, take resumes))
}

pub parent fn lower_await<region r>(mut builder: Builder<region r>, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
    let at = parsed.nodes[id.index as usize].span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let present(Binding.Await(child_poll, child_fut)) = fact.binding else {
        throw LoweringError.Inconsistent(at)
    }
    let present(child_poll_enum) = builder.types.enumeration_of(checked[child_poll.module_index].functions[child_poll.index].result) else {
        throw LoweringError.Inconsistent(at)
    }
    let ready_types = read checked[child_poll_enum.module_index].enumerations[child_poll_enum.index].variants[0usize].types
    let output_ty = if ready_types.is_empty() { DataType.from_scalar(Scalar.Unit) } else { ready_types[0usize] }
    let inner_val = try builder.pop_value(at)
    let present(coro_view) = builder.async_state.as_view() else { throw LoweringError.Inconsistent(at) }
    let coro_id = coro_view.coro_id
    let poll_enum = coro_view.poll_enum
    let present(await_field_ref) = coro_view.plan.await_fields.get(id.index) else { throw LoweringError.Inconsistent(at) }
    let await_field = *await_field_ref
    let present(await_k_ref) = coro_view.await_indices.get(id.index) else { throw LoweringError.Inconsistent(at) }
    let await_k = *await_k_ref
    let resume_block = coro_view.resumes[await_k]
    let local_count = coro_view.local_count
    let param_count = coro_view.param_count
    let param_base = coro_view.param_base
    var stack_plan = List<usize>()
    if let present(sf_ref) = coro_view.plan.await_stacks.get(id.index) {
        for sf in (*sf_ref).as_slice() { stack_plan.push(sf) }
    }
    var plan_fields = List<DataType>()
    for pf in coro_view.plan.fields.as_slice() { plan_fields.push(pf) }
    var saved_stack = List<(usize, DataType, usize?, (usize, bool)?)>()
    if !builder.values.is_empty() {
        var pending_vals = List<Value>()
        for pv in builder.values.as_slice() { pending_vals.push(pv) }
        builder.values.clear()
        builder.emit_value(Operation.Parameter(0usize), builder.types.place(Pointee.Product(coro_id), PointerAccess.Mut), at)
        let stack_self = try builder.pop_value(at)
        var sp_cursor = 0usize
        for pv in pending_vals.as_slice() {
            if pv.value_type.is_scalar(Scalar.Unit) {
                saved_stack.push((0usize, pv.value_type, none, none))
                continue
            }
            if pv.root.is_none(), let present(st) = builder.types.stored_type(pv.value_type), owns_value(checked, builder.types, st),
                let present((broot, bwrite)) = trace_borrow_owned(builder, pv.slot) {
                saved_stack.push((0usize, pv.value_type, none, present((broot, bwrite))))
                continue
            }
            let target_stored = if let present(st) = builder.types.stored_type(pv.value_type) {
                st
            } else { pv.value_type }
            var matched_field: usize? = none
            while sp_cursor < stack_plan.len() {
                let candidate = stack_plan[sp_cursor]
                sp_cursor += 1usize
                let cf_ty = plan_fields[candidate]
                let expected_cf = coro_optional_type(checked, mut builder.types, target_stored)
                if cf_ty.is(target_stored) || (if let present(ec) = expected_cf { cf_ty.is(ec) } else { false }) {
                    matched_field = present(candidate)
                    break
                }
            }
            let present(field) = matched_field else { throw LoweringError.Unsupported(at, UnsupportedReason.CoroutineAwaitField) }
            let field_ty = plan_fields[field]
            if let present(sv_root) = pv.root {
                try save_owned_to_coro(mut builder, coro_id, field, field_ty, stack_self.slot, sv_root, pv.value_type, at)
                saved_stack.push((field, pv.value_type, present(sv_root), none))
            } else {
                let stored_val = if field_ty.is(pv.value_type) { pv } else { try builder.load(pv, at) }
                if let present(place_ty) = builder.types.as_place(stored_val.value_type) {
                    builder.emit_value(Operation.ProjectStorage(coro_id, field, stack_self.slot), place_ty, at)
                    let dst = try builder.pop_value(at)
                    try builder.store(dst, stored_val, at)
                } else {
                    builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit,
                        coro_id.module_index, coro_id.index, stack_self.slot, stored_val.slot, field)), Scalar.Unit, at)
                    let _ = try builder.pop_value(at)
                }
                saved_stack.push((field, pv.value_type, none, none))
            }
        }
    }
    let inner_raw = try builder.take_value(inner_val, at)
    builder.emit_value(Operation.Parameter(0usize), builder.types.place(Pointee.Product(coro_id), PointerAccess.Mut), at)
    let self_param = try builder.pop_value(at)
    builder.blocks[builder.current].instructions.push(Instruction(
        Operation.StoreOptionalField(coro_id, await_field, self_param.slot, present(inner_raw.slot)), at))
    var saved_owned_locals = List<(usize, usize, DataType)>()
    var cached_preds: List<List<usize>>? = none
    for pos in 0usize..builder.locals.len() {
        let local_id = builder.locals[pos].id
        let local_val = builder.locals[pos].value
        let (field, field_ty) = if local_id >= local_count && local_id < local_count + param_count {
            let f = param_field_index(param_base, param_count, local_id - local_count)
            (f, plan_fields[f])
        } else if let present(coro) = builder.async_state.as_view(), let present(f) = coro.plan.local_fields.get(local_id) {
            let fi = *f
            (fi, plan_fields[fi])
        } else { continue }
        if let present(lroot) = local_val.root {
            if expressions.local_is_taken(local_id) {
                if cached_preds.is_none() { cached_preds = present(build_cfg_predecessors(builder)) }
                if let present(preds) = cached_preds.as_view(), !is_local_live(builder, expressions, preds, local_id) { continue }
            }
            try save_owned_to_coro(mut builder, coro_id, field, field_ty, self_param.slot, lroot, local_val.value_type, at)
            saved_owned_locals.push((lroot, field, local_val.value_type))
            continue
        }
        let stored_val = if field_ty.is(local_val.value_type) { local_val }
            else { try builder.load(local_val, at) }
        if stored_val.value_type.is_scalar(Scalar.Unit) { continue }
        if let present(place_ty) = builder.types.as_place(stored_val.value_type) {
            builder.emit_value(Operation.ProjectStorage(coro_id, field, self_param.slot), place_ty, at)
            let dst = try builder.pop_value(at)
            try builder.store(dst, stored_val, at)
        } else {
            builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit,
                coro_id.module_index, coro_id.index, self_param.slot, stored_val.slot, field)), Scalar.Unit, at)
            let _ = try builder.pop_value(at)
        }
    }
    builder.close(Terminator.Jump(Edge(resume_block, List<usize>())))
    builder.current = resume_block
    builder.values.clear()
    builder.emit_value(Operation.Parameter(0usize), builder.types.place(Pointee.Product(coro_id), PointerAccess.Mut), at)
    let resume_self = try builder.pop_value(at)
    builder.emit_value(Operation.BorrowOptionalField(coro_id, await_field, resume_self.slot),
        builder.types.place(Pointee.Product(child_fut), PointerAccess.Mut), at)
    let inner_ptr = try builder.pop_value(at)
    let poll_ty = builder.types.enumeration_data(child_poll_enum)
    builder.emit_value(Operation.Call(FunctionId(child_poll.module_index, child_poll.index),
        alloc.vec.from_array([inner_ptr.slot])), poll_ty, at)
    let poll_val = try builder.pop_value(at)
    let out_owned = owns_value(checked, builder.types, output_ty)
    let ready_root = if out_owned { builder.new_root(output_ty).root } else { none }
    let ready_params = if out_owned { List<DataType>() } else { alloc.vec.from_array([output_ty]) }
    let ready_block = builder.add_block(take ready_params, at)
    let pending_block = builder.add_block(List<DataType>(), at)
    if owns_value(checked, builder.types, poll_ty) {
        let poll_root = builder.new_root(poll_ty)
        let present(pr) = poll_root.root else { throw LoweringError.Inconsistent(at) }
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(pr, poll_val.slot), at))
        builder.close(Terminator.BranchOwnedVariant(child_poll_enum, 0usize, pr,
            alloc.vec.from_array([ready_root]), Edge(ready_block, List<usize>()), Edge(pending_block, List<usize>())))
        builder.current = pending_block
        builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(pr), at))
    } else {
        builder.close(Terminator.BranchVariant(child_poll_enum, 0usize, poll_val.slot,
            Edge(ready_block, List<usize>()), Edge(pending_block, List<usize>())))
        builder.current = pending_block
    }
    builder.values.clear()
    builder.emit_value(Operation.Parameter(0usize), builder.types.place(Pointee.Product(coro_id), PointerAccess.Mut), at)
    let pend_self = try builder.pop_value(at)
    builder.emit_value(Operation.ProjectStorage(coro_id, 0usize, pend_self.slot), builder.types.place(Pointee.Scalar(Scalar.I32), PointerAccess.Mut), at)
    let pend_state_ptr = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.I32, (await_k + 1usize) as u128), Scalar.I32, at)
    let next_state = try builder.pop_value(at)
    try builder.store(pend_state_ptr, next_state, at)
    builder.emit_value(Operation.ConstructVariant(poll_enum, 1usize, List<usize>()),
        builder.types.enumeration_data(poll_enum), at)
    let pending_val = try builder.pop_value(at)
    builder.close(Terminator.Return(pending_val.slot))
    builder.current = ready_block
    builder.values.clear()
    var ready_slot = 0usize
    let carry_ty = if out_owned { none } else { present(output_ty) }
    builder.emit_value(Operation.Parameter(0usize), builder.types.place(Pointee.Product(coro_id), PointerAccess.Mut), at)
    let drop_self = try builder.pop_value(at)
    builder.blocks[builder.current].instructions.push(Instruction(
        Operation.DropOptionalField(coro_id, await_field, drop_self.slot), at))
    for (lroot, field, lty) in saved_owned_locals.as_slice() {
        ready_slot = try restore_owned_from_coro(mut builder, coro_id, field, plan_fields[field], lroot, lty, carry_ty, ready_slot, at)
    }
    for (sfield, sty, sroot_opt, _) in saved_stack.as_slice() {
        if let present(sroot) = sroot_opt {
            ready_slot = try restore_owned_from_coro(mut builder, coro_id, sfield, plan_fields[sfield], sroot, sty, carry_ty, ready_slot, at)
        }
    }
    builder.emit_value(Operation.Parameter(0usize), builder.types.place(Pointee.Product(coro_id), PointerAccess.Mut), at)
    let ready_self = try builder.pop_value(at)
    for pos in 0usize..builder.locals.len() {
        let local_id = builder.locals[pos].id
        let local_val = builder.locals[pos].value
        if local_val.root.is_present() { continue }
        let (field, field_ty) = if local_id >= local_count && local_id < local_count + param_count {
            let f = param_field_index(param_base, param_count, local_id - local_count)
            (f, plan_fields[f])
        } else if let present(coro) = builder.async_state.as_view(), let present(f) = coro.plan.local_fields.get(local_id) {
            let fi = *f
            (fi, plan_fields[fi])
        } else { continue }
        if field_ty.is(local_val.value_type) {
            if field_ty.is_scalar(Scalar.Unit) { continue }
            builder.emit_value(Operation.LoadField(coro_id, field, ready_self.slot), field_ty, at)
            builder.locals[pos].value = try builder.pop_value(at)
        } else if let present(inner_ty) = builder.types.stored_type(local_val.value_type) {
            if inner_ty.is_scalar(Scalar.Unit) { continue }
            builder.emit_value(Operation.LoadField(coro_id, field, ready_self.slot), inner_ty, at)
            let loaded = try builder.pop_value(at)
            try builder.address(loaded, at)
            builder.locals[pos].value = try builder.pop_value(at)
        } else {
            if field_ty.is_scalar(Scalar.Unit) { continue }
            builder.emit_value(Operation.LoadField(coro_id, field, ready_self.slot), field_ty, at)
            builder.locals[pos].value = try builder.pop_value(at)
        }
    }
    for (sfield, sty, sroot_opt, borrow_opt) in saved_stack.as_slice() {
        if let present((broot, bwrite)) = borrow_opt {
            builder.emit_value(Operation.BorrowOwned(broot, bwrite), sty, at)
        } else if let present(sroot) = sroot_opt {
            builder.values.push(Value(0usize, sty, present(sroot)))
        } else if sty.is_scalar(Scalar.Unit) {
            builder.emit(Operation.Unit, Scalar.Unit, at)
        } else {
            let fty = plan_fields[sfield]
            if fty.is(sty) {
                builder.emit_value(Operation.LoadField(coro_id, sfield, ready_self.slot), fty, at)
            } else if let present(inner_ty) = builder.types.stored_type(sty) {
                builder.emit_value(Operation.LoadField(coro_id, sfield, ready_self.slot), inner_ty, at)
                let loaded = try builder.pop_value(at)
                try builder.address(loaded, at)
            } else {
                builder.emit_value(Operation.LoadField(coro_id, sfield, ready_self.slot), fty, at)
            }
        }
    }
    let ready_val = if let present(root) = ready_root {
        Value(0usize, output_ty, present(root))
    } else {
        Value(ready_slot, output_ty, none)
    }
    builder.values.push(ready_val)
}
