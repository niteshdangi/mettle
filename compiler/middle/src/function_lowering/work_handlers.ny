import alloc.vec.{ List, with_capacity }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, MutArgument }
import nylon_frontend as frontend
import nylon_ir.{ Bitwise, Comparison, ExtOp, Function, Instruction, Operation, Product, StaticId, Terminator }
import nylon_syntax.{ NodeKind }
import nylon_types.{ CopyPayload, EnumId, Pointee, PointerAccess, ProductId, Scalar }
import super.super.coercions.{ coerce_value_to }
import super.super.places.{ storage_place }
import super.super.patterns.{ field_data_type, nested_miss_edge, pattern_field_nodes, pattern_field_slot, split_owned_product }
import super.super.{ Builder, LocalEvent, LoweringError, Value, Work }
import super.super.operand_helpers.{ parameter_value }
import super.super.program_lowering.{ unsize_owner }
import super.super.value_helpers.{ branch_view, child, owns_value }
import nylon_syntax.NodeId
import nylon_syntax.Parsed
import nylon_frontend.SourceFile
import nylon_foundation.Span

pub parent fn work_jump<region r>(mut builder: Builder<region r>, owner: usize, read checked: List<CheckedModule>, block: usize): Unit throws LoweringError {
    let result = builder.blocks[block].result_root
    let at = builder.blocks[block].span
    if let present(owner) = result, let present(root) = owner.root {
        let value = try builder.pop_value(at)
        var raw = try builder.take_value(value, at)
        if let present(ep) = builder.types.product_of(owner.value_type), let present(ap) = builder.types.product_of(raw.value_type), !ep.is(ap) {
            let efields = read checked[ep.module_index].products[ep.index].fields
            let afields = read checked[ap.module_index].products[ap.index].fields
            if efields.len() == afields.len() {
                var parts = with_capacity<usize>(efields.len())
                for fi in 0usize..efields.len() {
                    let fdt = try field_data_type(mut builder.types, afields[fi].field_type, at)
                    builder.emit_value(Operation.Project(ap, fi, raw.slot), fdt, at)
                    parts.push((try builder.pop_value(at)).slot)
                }
                builder.emit_value(Operation.Construct(ep, take parts), owner.value_type, at)
                raw = try builder.pop_value(at)
            }
        }
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, raw.slot), at))
    } else if !builder.blocks[block].parameters.is_empty() && !builder.values.is_empty() {
        let pcount = builder.blocks[block].parameters.len()
        var arg_count = 0usize
        for lb in builder.locals.as_slice() {
            if lb.value.root.is_none() { arg_count += 1usize }
        }
        for vv in builder.values.as_slice() {
            if vv.root.is_none() { arg_count += 1usize }
        }
        if arg_count == pcount {
            let exp_ty = builder.blocks[block].parameters[pcount - 1usize]
            let top = builder.values[builder.values.len() - 1usize]
            if top.root.is_none() && !top.value_type.is(exp_ty) {
                let popped = try builder.pop_value(at)
                let converted = try coerce_value_to(mut builder, checked, popped, exp_ty, at)
                builder.values.push(converted)
            }
        } else if arg_count + 1usize == pcount {
            let top = builder.values[builder.values.len() - 1usize]
            if top.root.is_present() {
                let exp_ty = builder.blocks[block].parameters[pcount - 1usize]
                let popped = try builder.pop_value(at)
                let unpacked = if builder.types.stored_type(exp_ty).is_present() {
                    try builder.read_value(popped, at, !builder.types.is_read_place(exp_ty))
                } else {
                    try builder.take_value(popped, at)
                }
                let converted = try coerce_value_to(mut builder, checked, unpacked, exp_ty, at)
                builder.values.push(converted)
            }
        }
    }
    let edge = builder.edge(block)
    builder.close(Terminator.Jump(take edge))
}

pub parent fn work_optional_member<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, read source: SourceFile, owner: nylon_types.ProductId, member: usize, at: Span): Unit throws LoweringError {
    var input = try builder.pop_value(at)
    let field_dt = try field_data_type(mut builder.types, checked[owner.module_index].products[owner.index].fields[member].field_type, at)
    let present(carried) = builder.types.copy_payload(field_dt) else { throw LoweringError.Inconsistent(at) }
    let result_ty = builder.types.optional_data(carried)
    let field_owned = owns_value(checked, builder.types, field_dt)
    let result_owned = owns_value(checked, builder.types, result_ty)
    let joined = builder.continuation(present(result_ty), at, result_owned)
    let missed = builder.continuation(none, at)
    var borrowed = false
    var moved = false
    var destination: usize? = none
    loop {
        let present(payload) = builder.types.optional_payload_of(input.value_type) else { throw LoweringError.Inconsistent(at) }
        let nested = if let CopyPayload.Store(tid) = payload { builder.types.optional_payload(tid).is_present() } else { false }
        if field_owned && input.root.is_none() && owns_value(checked, builder.types, input.value_type) {
            let ty = input.value_type
            builder.values.push(input)
            try builder.protect(ty, at)
            input = try builder.pop_value(at)
        }
        let ty = builder.types.copy_value_type(payload)
        borrowed = !field_owned && !nested && input.root.is_present() && (if let CopyPayload.Product(p) = payload {
            owns_value(checked, builder.types, builder.types.product_data(p))
        } else { false })
        moved = field_owned && !nested && input.root.is_present() && (if let CopyPayload.Product(_) = payload { true } else { false })
        destination = if field_owned && input.root.is_present() { builder.new_root(ty).root } else { none }
        let matched = if destination.is_present() {
            builder.continuation(none, at)
        } else if borrowed, let CopyPayload.Product(p) = payload {
            let place = builder.types.place(Pointee.Product(p), PointerAccess.Read)
            builder.continuation(none, at, false, alloc.vec.from_array([place]))
        } else { builder.continuation(present(ty), at) }
        let taken = builder.edge(matched)
        let skipped = builder.edge(missed)
        if borrowed {
            try builder.borrow_owned_optional(input, at)
            input = try builder.pop_value(at)
            builder.close(Terminator.BranchOptionalCell(owner, input.slot, take taken, take skipped))
        } else if let present(source) = input.root, let present(dest) = destination {
            builder.close(Terminator.SwitchOwnedOptional(payload, source, dest, take taken, take skipped))
        } else {
            if input.root.is_present() { input = try builder.read_value(input, at, false) }
            builder.close(Terminator.SwitchOptional(payload, input.slot, take taken, take skipped))
        }
        if borrowed { builder.enter(matched, 1usize) } else { builder.enter(matched) }
        if !nested {
            if moved { break }
            input = try builder.pop_value(at)
            break
        }
        if let present(dest) = destination { input = Value(0usize, ty, present(dest)) }
        else { input = try builder.pop_value(at) }
    }
    var field = if moved {
        let present(root) = destination else { throw LoweringError.Inconsistent(at) }
        let parts = try super.super.patterns.split_owned_product(mut builder, checked, owner, root, at)
        for fi in 0usize..parts.len() {
            if fi != member { builder.drop_value(parts[fi], at) }
        }
        parts[member]
    } else {
        if builder.types.product_of(input.value_type).is_present() {
            try builder.address(input, at)
            input = try builder.pop_value(at)
        } else if !borrowed && owns_value(checked, builder.types, input.value_type) {
            let ty = input.value_type
            builder.values.push(input)
            try builder.protect(ty, at)
            input = try builder.pop_value(at)
            input = try builder.read_value(input, at, false)
        }
        builder.emit_value(Operation.LoadField(owner, member, input.slot), field_dt, at)
        try builder.pop_value(at)
    }
    if field_owned { field = try builder.take_value(field, at) }
    builder.emit_value(Operation.ConstructOptional(carried, present(field.slot)), result_ty, at)
    if result_owned {
        let raw = try builder.pop_value(at)
        let present(result) = builder.blocks[joined].result_root else { throw LoweringError.Inconsistent(at) }
        let present(root) = result.root else { throw LoweringError.Inconsistent(at) }
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, raw.slot), at))
    }
    let yes = builder.edge(joined)
    builder.close(Terminator.Jump(take yes))
    builder.enter(missed)
    builder.emit_value(Operation.ConstructOptional(carried, none), result_ty, at)
    if result_owned {
        let raw = try builder.pop_value(at)
        let present(result) = builder.blocks[joined].result_root else { throw LoweringError.Inconsistent(at) }
        let present(root) = result.root else { throw LoweringError.Inconsistent(at) }
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, raw.slot), at))
    }
    let no = builder.edge(joined)
    builder.close(Terminator.Jump(take no))
    builder.enter(joined)
}

pub parent fn work_guard_branch<region r>(mut builder: Builder<region r>, owner: usize, read source: SourceFile, read expressions: BodyFacts, read checked: List<CheckedModule>, read parsed: Parsed, branch: NodeId, missed: usize, joined: usize?, mark: usize, at: Span, pop_count: usize, guard_drop: usize?, consume_enum: (nylon_types.EnumId, usize, usize, NodeId, u32)?, guard_bind: usize?): Unit throws LoweringError {
    let cond = try builder.pop_value(at)
    let body_blk = builder.continuation(none, at)
    let yes = builder.edge(body_blk)
    var failed_block = missed
    var guard_root = guard_drop
    while true {
        let present(entry) = builder.guard_restores.get(failed_block) else { break }
        let (restore, root) = *entry
        if let present(r) = root, guard_root.is_none() { guard_root = present(r) }
        failed_block = restore
    }
    let no = nested_miss_edge(mut builder, present(failed_block), mark, at)
    builder.close(Terminator.Branch(cond.slot, take yes, take no))
    builder.enter(body_blk)
    for _ in 0usize..pop_count { let _ = try builder.pop_value(at) }
    if let present(index) = guard_bind {
        for (slot, root) in builder.guard_bindings[index].as_slice() {
            let pos = try builder.local_position(slot, at)
            builder.locals[pos].value = Value(0usize, builder.owned[root].value_type, present(root))
        }
    }
    if let present((owner, ordinal, source_root, pat_id, first)) = consume_enum {
        builder.leave_scope(mark, at, true)
        let owned_arm = builder.continuation(none, at)
        let pat_node = parsed.nodes[pat_id.index as usize]
        let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
        let field_nodes = pattern_field_nodes(source, parsed, checked, owner, ordinal, pat_id, first)
        var owned_fields = List<usize?>()
        for ty in vtypes.as_slice() {
            if owns_value(checked, builder.types, ty) {
                owned_fields.push(builder.new_root(ty, none).root)
            } else {
                owned_fields.push(none)
                builder.blocks[owned_arm].parameters.push(ty)
            }
        }
        let yes_owned = builder.edge(owned_arm)
        let abort_blk = builder.continuation(none, at)
        let no_abort = builder.edge(abort_blk)
        let saved_fields = owned_fields.as_slice().to_vec()
        builder.close(Terminator.BranchOwnedVariant(owner, ordinal, source_root, take owned_fields, take yes_owned, take no_abort))
        builder.enter(abort_blk)
        builder.close(Terminator.Abort)
        builder.enter(owned_arm)
        if let present(j) = joined { builder.work.push(Work.Jump(j)) }
        builder.work.push(Work.LeaveScope(mark, at))
        builder.work.push(Work.Evaluate(branch))
        for offset in 0usize..field_nodes.len() {
            let raw = field_nodes[offset]
            let fat = if let present(id) = raw { parsed.nodes[id.index as usize].span } else { pat_node.span }
            let slot = if let present(id) = raw { pattern_field_slot(parsed, expressions, id) } else { none }
            if offset < saved_fields.len(), let present(root) = saved_fields[offset] {
                builder.work.push(Work.BindOwnedPayload(slot, root, fat))
            } else if let present(index) = slot {
                builder.work.push(Work.BindPayload(index, fat))
            } else {
                builder.work.push(Work.Discard(fat))
            }
        }
    } else {
        if let present(j) = joined { builder.work.push(Work.Jump(j)) }
        builder.work.push(Work.LeaveScope(mark, at))
        builder.work.push(Work.Evaluate(branch))
        if let present(dr) = guard_root { builder.work.push(Work.DropRoot(dr, at)) }
    }
}
