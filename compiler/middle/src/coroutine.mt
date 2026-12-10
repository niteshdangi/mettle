import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import mettle_foundation.Span
import mettle_frontend.{ Binding, BodyFacts, CheckedModule }
import mettle_frontend as frontend
import mettle_ir.{ Block, Comparison, Edge, Function, FunctionId, Instruction, Operation, OwnedRoot, Terminator }
import mettle_syntax.{ NodeId, NodeKind, Parsed }
import mettle_types.{ CopyPayload, DataType, EnumId, ProductId, Scalar }
import super.{ Builder, LocalValue, LoopFrame, LoweringError, PendingBlock, Value, Work, emit_zero_value, owns_value, value_type }

pub parent type CoroutinePlan {
    pub parent fields: List<DataType>
    param_count: usize
    local_fields: Map<usize, usize>
    await_fields: Map<u32, usize>
    await_order: List<u32>
}

pub parent type AsyncState {
    pub parent coro_id: ProductId
    pub parent poll_enum: EnumId
    pub parent body_error: DataType?
    pub parent body_result: DataType
    param_count: usize
    local_count: usize
    plan: CoroutinePlan
    await_indices: Map<u32, usize>
    resumes: List<usize>
}

pub parent fn plan_coroutine_product(read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    read body_params: List<DataType>): CoroutinePlan throws LoweringError {
    var fields = List<DataType>()
    fields.push(DataType.Scalar(Scalar.I32))
    for ty in body_params.as_slice() {
        fields.push(ty)
    }
    var local_fields = Map<usize, usize>()
    var await_fields = Map<u32, usize>()
    var await_order = List<u32>()
    let first = expressions.first_node()
    let count = expressions.expression_count()
    for offset in 0usize..count {
        let id = NodeId((first + offset) as u32)
        let present(fact) = expressions.expression(id) else { continue }
        match fact.binding {
            present(Binding.Local(slot)) => {
                if !local_fields.contains_key(slot) {
                    let item = parsed.nodes[id.index as usize]
                    let ty_opt = if item.kind.is(NodeKind.Binding) {
                        let init_id = parsed.children[(item.children.end - 1u32) as usize]
                        if let present(init_fact) = expressions.expression(init_id) { value_type(init_fact) } else { none }
                    } else { value_type(fact) }
                    if let present(ty) = ty_opt, !owns_value(checked, ty), !ty.is_scalar(Scalar.Unit) {
                        let field_idx = fields.len()
                        fields.push(ty)
                        let s = slot
                        let _ = local_fields.insert(s, field_idx)
                    }
                }
            },
            present(Binding.Await(_, fut_id)) => {
                let field_idx = fields.len()
                fields.push(DataType.Optional(CopyPayload.Product(fut_id)))
                let node_idx = id.index
                let _ = await_fields.insert(node_idx, field_idx)
                await_order.push(id.index)
            },
            _ => {}
        }
    }
    CoroutinePlan(take fields, body_params.len(), take local_fields, take await_fields, take await_order)
}

pub parent fn lower_async_constructor(read plan: CoroutinePlan, coro_id: ProductId, read signature: frontend.Function,
    read checked: List<CheckedModule>, span: Span): Function throws LoweringError {
    var builder = Builder(List<PendingBlock>(), 0usize, List<Value>(), List<LocalValue>(), List<usize?>(),
        List<Work>(), List<LoopFrame>(), none, List<OwnedRoot>(), Set<usize>(), Map<usize, usize>(), List<usize>(), none)
    let _ = builder.add_block(List<DataType>(), span)
    var args = with_capacity<usize>(plan.fields.len())
    builder.emit(Operation.Integer(Scalar.I32, 0u128), Scalar.I32, span)
    args.push((try builder.pop_value(span)).slot)
    for index in 0usize..signature.parameters.len() {
        builder.emit_value(Operation.Parameter(index), signature.parameters[index], span)
        args.push((try builder.pop_value(span)).slot)
    }
    for index in (1usize + signature.parameters.len())..plan.fields.len() {
        let zero = try emit_zero_value(mut builder, checked, plan.fields[index], span)
        args.push(zero.slot)
    }
    builder.emit_value(Operation.Construct(coro_id, take args), DataType.Product(coro_id), span)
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

pub parent fn init_async_entry(mut builder: Builder, read expressions: BodyFacts, read signature: frontend.Function,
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
    builder.emit_value(Operation.Parameter(0usize), DataType.ProductPlace(coro_id), span)
    let self_param = try builder.pop_value(span)
    builder.emit_value(Operation.LoadField(coro_id, 0usize, self_param.slot), DataType.Scalar(Scalar.I32), span)
    var current_state = (try builder.pop_value(span)).slot
    builder.emit_value(Operation.ProjectStorage(coro_id, 0usize, self_param.slot), DataType.ScalarPlace(Scalar.I32), span)
    let state_ptr = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.I32, 0xffffffffu128), Scalar.I32, span)
    let running = try builder.pop_value(span)
    try builder.store(state_ptr, running, span)
    let total_cases = 1usize + resumes.len()
    for case_idx in 0usize..total_cases {
        let target = if case_idx == 0usize { start_block } else { resumes[case_idx - 1usize] }
        let has_more = case_idx + 1usize < total_cases
        let next_params = if has_more { alloc.vec.from_array([DataType.Scalar(Scalar.I32)]) } else { List<DataType>() }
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
    builder.emit_value(Operation.Parameter(0usize), DataType.ProductPlace(coro_id), span)
    let start_self = try builder.pop_value(span)
    for p in 0usize..body_params.len() {
        let ty = body_params[p]
        builder.emit_value(Operation.LoadField(coro_id, 1usize + p, start_self.slot), ty, span)
        let val = try builder.pop_value(span)
        try builder.bind(expressions, signature.local_count + p, val, span, false)
    }
    builder.async_state = present(AsyncState(coro_id, poll_enum, body_error, body_result,
        body_params.len(), signature.local_count, take plan, take await_indices, take resumes))
}

pub parent fn lower_await(mut builder: Builder, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
    let at = parsed.nodes[id.index as usize].span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let present(Binding.Await(child_poll, child_fut)) = fact.binding else {
        throw LoweringError.Inconsistent(at)
    }
    let DataType.Enumeration(child_poll_enum) = checked[child_poll.module_index].functions[child_poll.index].result else {
        throw LoweringError.Inconsistent(at)
    }
    let output_ty = checked[child_poll_enum.module_index].enumerations[child_poll_enum.index].variants[0usize].types[0usize]
    let inner_val = try builder.pop_value(at)
    if !builder.values.is_empty() { throw LoweringError.Unsupported(at) }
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
    let inner_raw = try builder.take_value(inner_val, at)
    builder.emit_value(Operation.Parameter(0usize), DataType.ProductPlace(coro_id), at)
    let self_param = try builder.pop_value(at)
    builder.blocks[builder.current].instructions.push(Instruction(
        Operation.StoreOptionalField(coro_id, await_field, self_param.slot, present(inner_raw.slot)), at))
    for pos in 0usize..builder.locals.len() {
        let local_id = builder.locals[pos].id
        let local_val = builder.locals[pos].value
        if local_val.root.is_present() { throw LoweringError.Unsupported(at) }
        let field_slot = if local_id >= local_count && local_id < local_count + param_count {
            present(1usize + (local_id - local_count))
        } else if let present(coro) = builder.async_state.as_view(), let present(f) = coro.plan.local_fields.get(local_id) {
            present(*f)
        } else { none }
        let present(field) = field_slot else { continue }
        let stored_val = try builder.load(local_val, at)
        if stored_val.value_type.is_scalar(Scalar.Unit) { continue }
        let present(place_ty) = stored_val.value_type.as_place() else { continue }
        builder.emit_value(Operation.ProjectStorage(coro_id, field, self_param.slot), place_ty, at)
        let dst = try builder.pop_value(at)
        try builder.store(dst, stored_val, at)
    }
    builder.close(Terminator.Jump(Edge(resume_block, List<usize>())))
    builder.current = resume_block
    builder.values.clear()
    builder.emit_value(Operation.Parameter(0usize), DataType.ProductPlace(coro_id), at)
    let resume_self = try builder.pop_value(at)
    builder.emit_value(Operation.BorrowOptionalField(coro_id, await_field, resume_self.slot),
        DataType.ProductPlace(child_fut), at)
    let inner_ptr = try builder.pop_value(at)
    let poll_ty = DataType.Enumeration(child_poll_enum)
    builder.emit_value(Operation.Call(FunctionId(child_poll.module_index, child_poll.index),
        alloc.vec.from_array([inner_ptr.slot])), poll_ty, at)
    let poll_val = try builder.pop_value(at)
    let out_owned = owns_value(checked, output_ty)
    let ready_root = if out_owned { builder.new_root(output_ty).root } else { none }
    let ready_params = if out_owned { List<DataType>() } else { alloc.vec.from_array([output_ty]) }
    let ready_block = builder.add_block(take ready_params, at)
    let pending_block = builder.add_block(List<DataType>(), at)
    if owns_value(checked, poll_ty) {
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
    builder.emit_value(Operation.Parameter(0usize), DataType.ProductPlace(coro_id), at)
    let pend_self = try builder.pop_value(at)
    builder.emit_value(Operation.ProjectStorage(coro_id, 0usize, pend_self.slot), DataType.ScalarPlace(Scalar.I32), at)
    let pend_state_ptr = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.I32, (await_k + 1usize) as u128), Scalar.I32, at)
    let next_state = try builder.pop_value(at)
    try builder.store(pend_state_ptr, next_state, at)
    builder.emit_value(Operation.ConstructVariant(poll_enum, 1usize, List<usize>()),
        DataType.Enumeration(poll_enum), at)
    let pending_val = try builder.pop_value(at)
    builder.close(Terminator.Return(pending_val.slot))
    builder.current = ready_block
    builder.values.clear()
    let ready_val = if let present(root) = ready_root {
        Value(0usize, output_ty, present(root))
    } else {
        Value(0usize, output_ty, none)
    }
    builder.emit_value(Operation.Parameter(0usize), DataType.ProductPlace(coro_id), at)
    let ready_self = try builder.pop_value(at)
    builder.blocks[builder.current].instructions.push(Instruction(
        Operation.DropOptionalField(coro_id, await_field, ready_self.slot), at))
    for pos in 0usize..builder.locals.len() {
        let local_id = builder.locals[pos].id
        let local_val = builder.locals[pos].value
        if local_val.root.is_present() { continue }
        let field_slot = if local_id >= local_count && local_id < local_count + param_count {
            present(1usize + (local_id - local_count))
        } else if let present(coro) = builder.async_state.as_view(), let present(f) = coro.plan.local_fields.get(local_id) {
            present(*f)
        } else { none }
        let present(field) = field_slot else { continue }
        if let present(inner_ty) = local_val.value_type.stored_type() {
            if inner_ty.is_scalar(Scalar.Unit) { continue }
            builder.emit_value(Operation.LoadField(coro_id, field, ready_self.slot), inner_ty, at)
            let loaded = try builder.pop_value(at)
            try builder.address(loaded, at)
            builder.locals[pos].value = try builder.pop_value(at)
        } else {
            if local_val.value_type.is_scalar(Scalar.Unit) { continue }
            builder.emit_value(Operation.LoadField(coro_id, field, ready_self.slot), local_val.value_type, at)
            builder.locals[pos].value = try builder.pop_value(at)
        }
    }
    builder.values.push(ready_val)
}
