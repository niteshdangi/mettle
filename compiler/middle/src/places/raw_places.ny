import alloc.vec.{ List, with_capacity }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile }
import nylon_frontend as frontend
import nylon_ir.{ Assembly, ExtOp, FunctionId, Instruction, Operation, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ AssemblyRegister, DataType, Pointee, PointerAccess, Scalar }
import super.super.{ Builder, LocalEvent, LoweringError, child, owns_value, value_type }
import super.{ storage_place }

pub parent fn place_work_assembly<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    let success(spec) = take capture frontend.assembly.describe(source, item, false, builder.types.target()) else {
        throw LoweringError.Inconsistent(at)
    }
    var outputs = with_capacity<(Scalar, AssemblyRegister)>(spec.outputs.len())
    var destinations = with_capacity<(usize?, Scalar)>(spec.outputs.len())
    for output in 0usize..spec.outputs.len() {
        let (id, register) = spec.outputs[output]
        if parsed.nodes[id.index as usize].kind.is(NodeKind.AssemblyDiscard) {
            let present(scalar) = spec.output_classes[output].discard_scalar() else { throw LoweringError.Inconsistent(at) }
            outputs.push((scalar, register))
            destinations.push((none, scalar))
            continue
        }
        let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
        let present(Binding.Local(slot)) = fact.binding else { throw LoweringError.Inconsistent(at) }
        let scalar = if let present(scalar) = fact.scalar { scalar }
            else if fact.pointer.is_present() { Scalar.Usize } else { throw LoweringError.Inconsistent(at) }
        let position = try builder.local_position(slot, at)
        outputs.push((scalar, register))
        destinations.push((present(position), scalar))
        if expressions.local_is_taken(slot) { builder.blocks[builder.current].locals.push(LocalEvent.Initialize(slot)) }
    }
    var inputs = with_capacity<(usize, Scalar, AssemblyRegister, usize?)>(spec.inputs.len())
    var input = spec.inputs.len()
    while input > 0usize {
        input -= 1usize
        let value = try builder.pop_value(at)
        if builder.types.pointer_of(value.value_type).is_present() {
            builder.emit_value(Operation.Ext(ExtOp.make(1u8, DataType.from_scalar(Scalar.Usize), value.slot)), DataType.from_scalar(Scalar.Usize), at)
            let address = try builder.pop_value(at)
            inputs.push((address.slot, Scalar.Usize, spec.inputs[input].1, spec.inputs[input].2))
        } else { inputs.push((value.slot, try value.scalar(at), spec.inputs[input].1, spec.inputs[input].2)) }
    }
    inputs.reverse()
    for (_, scalar, _, target) in inputs.as_slice() {
        if let present(output) = target, destinations[output].0.is_none() {
            let register = outputs[output].1
            outputs[output] = (scalar, register)
            destinations[output] = (none, scalar)
        }
    }
    builder.emit(Operation.InlineAssembly(Assembly(take spec.template, take inputs, take outputs, spec.options)),
        Scalar.Unit, at)
    if spec.options.noreturn { builder.close(Terminator.Abort); return }
    let emitted = builder.values.last().or_panic().slot
    for output in 0usize..destinations.len() {
        let scalar = destinations[output].1
        builder.emit(Operation.AssemblyOutput(emitted, output), scalar, at)
    }
    var output = destinations.len()
    while output > 0usize {
        output -= 1usize
        let value = try builder.pop_value(at)
        let present(position) = destinations[output].0 else { continue }
        let destination = builder.locals[position].value
        if builder.types.pointer_of(destination.value_type).is_present() {
            builder.emit_value(Operation.Ext(ExtOp.make(0u8, destination.value_type, value.slot)), destination.value_type, at)
            builder.locals[position].value = try builder.pop_value(at)
        } else if let present(st) = builder.types.stored_type(destination.value_type) {
            if owns_value(checked, builder.types, st) {
                var raw = try builder.take_value(value, at)
                if let present(rst) = builder.types.stored_type(raw.value_type) {
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, rst, raw.slot)), rst, at)
                    raw = try builder.pop_value(at)
                }
                builder.emit(Operation.Ext(ExtOp.make(6u8, raw.value_type, destination.slot, raw.slot)), Scalar.Unit, at)
                let _ = try builder.pop_value(at)
            } else { try builder.store(destination, value, at) }
        } else { builder.locals[position].value = value }
    }
}

pub parent fn place_work_byte_pointer<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, read signature: frontend.Function, id: NodeId): Unit throws LoweringError {
    let span = parsed.nodes[id.index as usize].span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    if let present(Binding.OptionalClone(operand, clone_fn)) = fact.binding {
        let present(opt_ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
        let present(payload) = builder.types.optional_payload_of(opt_ty) else { throw LoweringError.Inconsistent(span) }
        let nylon_types.CopyPayload.Product(prod) = payload else { throw LoweringError.Inconsistent(span) }
        var target = operand
        while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
            target = child(parsed, parsed.nodes[target.index as usize], 0usize)
        }
        let rn = parsed.nodes[target.index as usize]
        let joined = builder.continuation(present(opt_ty), span)
        let missed = builder.continuation(none, span)
        let matched = builder.continuation(none, span, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
        let cell = if rn.kind.is(NodeKind.Field),
            let present(rf) = expressions.expression(target),
            let present(Binding.Project(_, member) | Binding.ProjectPlace(_, member) | Binding.LoadField(_, member)) = rf.binding {
            let base_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, rn, 0usize))
            let present(st_base) = builder.types.stored_type(base_place.value_type) else { throw LoweringError.Inconsistent(span) }
            let present(owner_prod) = builder.types.product_of(st_base) else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.ProjectOptionalField(prod, owner_prod, member, base_place.slot), builder.types.optional_cell(prod, PointerAccess.Mut), span)
            try builder.pop_value(span)
        } else {
            let raw_in = try builder.pop_value(span)
            if let present((_, PointerAccess.Mut)) = builder.types.optional_cell_of(raw_in.value_type) {
                raw_in
            } else if raw_in.root.is_present() {
                try builder.borrow_owned_optional(raw_in, span)
                try builder.pop_value(span)
            } else {
                let tmp = builder.new_root(raw_in.value_type)
                let present(tmp_root) = tmp.root else { throw LoweringError.Inconsistent(span) }
                builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(tmp_root, raw_in.slot), span))
                try builder.borrow_owned_optional(tmp, span)
                try builder.pop_value(span)
            }
        }
        let taken = builder.edge(matched)
        let skipped = builder.edge(missed)
        builder.close(Terminator.BranchOptionalCell(prod, cell.slot, take taken, take skipped))
        builder.enter(matched, 1usize)
        let view = try builder.pop_value(span)
        builder.emit_value(Operation.Call(FunctionId(clone_fn.module_index, clone_fn.index), alloc.vec.from_array([view.slot])), builder.types.product_data(prod), span)
        let cloned = try builder.pop_value(span)
        builder.emit_value(Operation.ConstructOptional(payload, present(cloned.slot)), opt_ty, span)
        let yes = builder.edge(joined)
        builder.close(Terminator.Jump(take yes))
        builder.enter(missed)
        builder.emit_value(Operation.ConstructOptional(payload, none), opt_ty, span)
        let no = builder.edge(joined)
        builder.close(Terminator.Jump(take no))
        builder.enter(joined)
        return
    }
    if let present(Binding.OptionalCheck(_, want_present)) = fact.binding {
        let raw_in = try builder.pop_value(span)
        let joined = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), span)
        let missed = builder.continuation(none, span)
        if let present((product, acc)) = builder.types.optional_cell_of(raw_in.value_type), let PointerAccess.Mut = acc {
            let matched = builder.continuation(none, span, false, alloc.vec.from_array([builder.types.place(Pointee.Product(product), PointerAccess.Read)]))
            let taken = builder.edge(matched)
            let skipped = builder.edge(missed)
            builder.close(Terminator.BranchOptionalCell(product, raw_in.slot, take taken, take skipped))
            builder.enter(matched, 1usize)
            let _ = try builder.pop_value(span)
        } else if let present(r) = raw_in.root {
            builder.emit(Operation.OwnedOptionalPresent(r), Scalar.Bool, span)
            let present_tag = try builder.pop_value(span)
            let matched = builder.continuation(none, span)
            builder.branch(present_tag.slot, matched, missed)
            builder.enter(matched)
        } else {
            let present(payload) = builder.types.optional_payload_of(raw_in.value_type) else { throw LoweringError.Inconsistent(span) }
            let matched = builder.continuation(present(builder.types.copy_value_type(payload)), span)
            let taken = builder.edge(matched)
            let skipped = builder.edge(missed)
            builder.close(Terminator.SwitchOptional(payload, raw_in.slot, take taken, take skipped))
            builder.enter(matched)
            let _ = try builder.pop_value(span)
        }
        builder.emit(Operation.Boolean(want_present), Scalar.Bool, span)
        let yes = builder.edge(joined)
        builder.close(Terminator.Jump(take yes))
        builder.enter(missed)
        builder.emit(Operation.Boolean(!want_present), Scalar.Bool, span)
        let no = builder.edge(joined)
        builder.close(Terminator.Jump(take no))
        builder.enter(joined)
        return
    }
    if let present(Binding.OptionalUnwrap(_)) = fact.binding {
        let input = try builder.pop_value(span)
        if let present((prod, acc)) = builder.types.optional_cell_of(input.value_type), let PointerAccess.Mut = acc {
            let matched = builder.continuation(none, span, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
            let missed = builder.continuation(none, span)
            let taken = builder.edge(matched)
            let skipped = builder.edge(missed)
            builder.close(Terminator.BranchOptionalCell(prod, input.slot, take taken, take skipped))
            builder.enter(missed)
            builder.close(Terminator.Abort)
            builder.enter(matched, 1usize)
            return
        }
        let present(payload) = builder.types.optional_payload_of(input.value_type) else { throw LoweringError.Inconsistent(span) }
        if let present(src_root) = input.root {
            let dest_val = builder.new_root(builder.types.copy_value_type(payload))
            let present(dest_root) = dest_val.root else { throw LoweringError.Inconsistent(span) }
            let matched = builder.continuation(none, span)
            let missed = builder.continuation(none, span)
            let taken = builder.edge(matched)
            let skipped = builder.edge(missed)
            builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take skipped))
            builder.enter(missed)
            builder.close(Terminator.Abort)
            builder.enter(matched)
            builder.values.push(dest_val)
            return
        }
        let matched = builder.continuation(present(builder.types.copy_value_type(payload)), span)
        let missed = builder.continuation(none, span)
        let taken = builder.edge(matched)
        let skipped = builder.edge(missed)
        builder.close(Terminator.SwitchOptional(payload, input.slot, take taken, take skipped))
        builder.enter(missed)
        builder.close(Terminator.Abort)
        builder.enter(matched)
        return
    }
    if let present(Binding.OutcomeCheck(_, want_ok)) = fact.binding {
        let raw_in = try builder.pop_value(span)
        let present(outcome) = builder.types.outcome_of(raw_in.value_type) else { throw LoweringError.Inconsistent(span) }
        let joined = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), span)
        let ok_ty = builder.types.effect_value_type(outcome.ok)
        let err_ty = builder.types.effect_value_type(outcome.err)
        if let present(r) = raw_in.root {
            let ok_root = if owns_value(checked, builder.types, ok_ty) { builder.new_root(ok_ty).root } else { none }
            let err_root = if owns_value(checked, builder.types, err_ty) { builder.new_root(err_ty).root } else { none }
            let ok_blk = builder.continuation(if ok_root.is_present() { none } else { present(ok_ty) }, span)
            let err_blk = builder.continuation(if err_root.is_present() { none } else { present(err_ty) }, span)
            let ok_edge = builder.edge(ok_blk)
            let err_edge = builder.edge(err_blk)
            builder.close(Terminator.SwitchOwnedOutcome(outcome, r, ok_root, err_root, take ok_edge, take err_edge))
            builder.enter(ok_blk)
            let ok_v = if let present(oroot) = ok_root {
                builder.emit_value(Operation.MoveOwned(oroot), ok_ty, span)
                try builder.pop_value(span)
            } else { try builder.pop_value(span) }
            builder.emit_value(Operation.ConstructOutcome(outcome, false, ok_v.slot), raw_in.value_type, span)
            let ok_rebuilt = try builder.pop_value(span)
            builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(r, ok_rebuilt.slot), span))
            builder.emit(Operation.Boolean(want_ok), Scalar.Bool, span)
            let yes = builder.edge(joined)
            builder.close(Terminator.Jump(take yes))
            builder.enter(err_blk)
            let err_v = if let present(eroot) = err_root {
                builder.emit_value(Operation.MoveOwned(eroot), err_ty, span)
                try builder.pop_value(span)
            } else { try builder.pop_value(span) }
            builder.emit_value(Operation.ConstructOutcome(outcome, true, err_v.slot), raw_in.value_type, span)
            let err_rebuilt = try builder.pop_value(span)
            builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(r, err_rebuilt.slot), span))
            builder.emit(Operation.Boolean(!want_ok), Scalar.Bool, span)
            let no = builder.edge(joined)
            builder.close(Terminator.Jump(take no))
            builder.enter(joined)
            return
        }
        let ok_blk = builder.continuation(present(ok_ty), span)
        let err_blk = builder.continuation(present(err_ty), span)
        let ok_edge = builder.edge(ok_blk)
        let err_edge = builder.edge(err_blk)
        builder.close(Terminator.SwitchOutcome(outcome, raw_in.slot, take ok_edge, take err_edge))
        builder.enter(ok_blk)
        let _ = try builder.pop_value(span)
        builder.emit(Operation.Boolean(want_ok), Scalar.Bool, span)
        let yes = builder.edge(joined)
        builder.close(Terminator.Jump(take yes))
        builder.enter(err_blk)
        let _ = try builder.pop_value(span)
        builder.emit(Operation.Boolean(!want_ok), Scalar.Bool, span)
        let no = builder.edge(joined)
        builder.close(Terminator.Jump(take no))
        builder.enter(joined)
        return
    }
    if let present(Binding.OutcomeUnwrap(_)) = fact.binding {
        let input = try builder.pop_value(span)
        let present(outcome) = builder.types.outcome_of(input.value_type) else { throw LoweringError.Inconsistent(span) }
        let ok_blk = builder.continuation(present(builder.types.effect_value_type(outcome.ok)), span)
        let err_blk = builder.continuation(present(builder.types.effect_value_type(outcome.err)), span)
        let ok_edge = builder.edge(ok_blk)
        let err_edge = builder.edge(err_blk)
        builder.close(Terminator.SwitchOutcome(outcome, input.slot, take ok_edge, take err_edge))
        builder.enter(err_blk)
        builder.close(Terminator.Abort)
        builder.enter(ok_blk)
        return
    }
    let present(result) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(span) }
    let operand = (try builder.pop_value(span)).slot
    let operation = match fact.binding {
        present(Binding.TextBytes(_)) => Operation.TextBytes(operand),
        present(Binding.ByteFromRef(_)) => Operation.ByteFromRef(operand),
        present(Binding.ByteTransmute(_, product)) => Operation.ByteTransmute(product, operand),
        present(Binding.ByteParts(_, product)) => Operation.ByteParts(product, operand),
        present(Binding.ByteReborrow(_, product, _)) => Operation.ByteReborrow(product, operand),
        present(Binding.ByteSliceToRaw(_, access)) => Operation.ByteSliceToRaw(access, operand),
        present(Binding.RawToByteSlice(_)) => Operation.RawToByteSlice(operand),
        _ => { throw LoweringError.Inconsistent(span) }
    }
    builder.emit_value(operation, result, span)
}
