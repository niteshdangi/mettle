import alloc.vec.{ List, with_capacity }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, MutArgument }
import nylon_frontend as frontend
import nylon_ir.{ Bitwise, Comparison, ExtOp, Function, Instruction, Operation, Product, StaticId, Terminator }
import nylon_syntax.{ NodeKind }
import nylon_types.{ CopyPayload, EnumId, Pointee, PointerAccess, ProductId, Scalar }
import super.super.coercions.{ coerce_value_to }
import super.super.places.{ storage_place }
import super.super.patterns.{ field_data_type, nested_miss_edge, split_owned_product }
import super.super.{ Builder, LocalEvent, LoweringError, Value, Work }
import super.super.operand_helpers.{ parameter_value }
import super.super.program_lowering.{ unsize_owner }
import super.super.value_helpers.{ branch_view, child, owns_value, value_type }
import nylon_syntax.NodeId
import nylon_syntax.Parsed
import nylon_frontend.SourceFile
import nylon_foundation.Span

pub parent fn work_erase<region r>(mut builder: Builder<region r>, read expressions: BodyFacts, read checked: List<CheckedModule>, argument: NodeId, at: Span): Unit throws LoweringError {
    let value = try builder.pop_value(at)
    let present(erasure) = expressions.erasure(argument) else { throw LoweringError.Inconsistent(at) }
    let owner_pair: (ProductId, ProductId)? = erasure.owner
    if let present(pair) = owner_pair, let present(table) = erasure.table.as_view() {
        try unsize_owner(mut builder, checked, value, pair.0, pair.1, table, at)
    } else if let present(table) = erasure.table.as_view() {
        let shape = table.shape
        builder.emit_value(Operation.EraseView(table.duplicate(), value.slot), builder.types.erased_data(shape), at)
    } else {
        let path = read erasure.path
            var current = value
            for parent in path.as_slice() {
                let present(shape) = builder.types.erased_of(current.value_type) else { throw LoweringError.Inconsistent(at) }
                let next = checked[0usize].erased_shapes[shape].parents[parent]
                builder.emit_value(Operation.ErasedUpcast(current.slot, parent), builder.types.erased_data(next), at)
                current = try builder.pop_value(at)
            }
            builder.values.push(current)
    }
}

pub parent fn work_borrow<region r>(mut builder: Builder<region r>, read expressions: BodyFacts, read signature: frontend.Function, read checked: List<CheckedModule>, read source: SourceFile, read parsed: Parsed, argument: MutArgument, at: Span, writable: bool): Unit throws LoweringError {
    match argument {
        MutArgument.Local(id, operand) => {
            let position = try builder.local_position(id, at)
            let place = builder.locals[position].value
            if expressions.local_is_taken(id) || place.root.is_present() {
                builder.blocks[builder.current].locals.push(LocalEvent.Read(id, operand))
            }
            let address = try builder.read_value(place, at, writable || expressions.local_is_addressed(id))
            if address.root.is_none() && builder.types.stored_type(address.value_type).is_none() && builder.types.as_place(address.value_type).is_present() {
                try builder.address(address, at)
            } else {
                builder.values.push(address)
            }
        },
        MutArgument.Parameter(index) => {
            let place = try parameter_value(mut builder, expressions, signature, index, at)
            let address = try builder.read_value(place, at, writable)
            builder.values.push(address)
        },
        MutArgument.StaticScalar(index, scalar) =>
            builder.emit_value(Operation.StaticAddress(StaticId(index)), builder.types.place(Pointee.Scalar(scalar), PointerAccess.Read), at),
        MutArgument.AtomicPlace(node) => builder.work.push(Work.Evaluate(node)),
        MutArgument.Projected(id) => {
            let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, id, writable)
            builder.values.push(place)
        },
        MutArgument.Temporary(id) => {
            builder.work.push(Work.BorrowTemporary(at))
            builder.work.push(Work.EvaluateDirect(id))
        }
    }
}

pub parent fn work_borrow_temporary<region r>(mut builder: Builder<region r>, at: Span): Unit throws LoweringError {
    let value = try builder.pop_value(at)
    if value.root.is_present() {
        let addr = try builder.read_value(value, at)
        builder.values.push(addr)
    } else if builder.types.stored_type(value.value_type).is_present() {
        builder.values.push(value)
    } else if builder.types.pointer_of(value.value_type).is_present() {
        builder.values.push(value)
    } else if builder.types.read_byte_product_of(value.value_type).is_present() || builder.types.region_product_of(value.value_type).is_present() {
        builder.values.push(value)
    } else if builder.types.is_text_data(value.value_type) || builder.types.is_byte_view_data(value.value_type) {
        builder.values.push(value)
    } else { try builder.address(value, at) }
}

pub parent fn work_construct_present<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, payload: CopyPayload, at: Span): Unit throws LoweringError {
    var operand = try builder.pop_value(at)
    if let CopyPayload.ReadProduct(p) = payload {
        if operand.root.is_present() {
            operand = try builder.read_value(operand, at, false)
        } else if operand.value_type.is(builder.types.product_data(p)) {
            try builder.address(operand, at)
            operand = try builder.pop_value(at)
        }
    } else if let CopyPayload.ReadEnumeration(e) = payload {
        if operand.root.is_present() {
            operand = try builder.read_value(operand, at, false)
        } else if operand.value_type.is(builder.types.enumeration_data(e)) {
            try builder.address(operand, at)
            operand = try builder.pop_value(at)
        }
    } else if let present(st) = builder.types.stored_type(operand.value_type), st.is(builder.types.copy_value_type(payload)) {
        let cp_ty = builder.types.copy_value_type(payload)
        builder.emit_value(Operation.Ext(ExtOp.make(5u8, cp_ty, operand.slot)), cp_ty, at)
        operand = try builder.pop_value(at)
    } else if operand.root.is_none() && !operand.value_type.is(builder.types.copy_value_type(payload)) {
        let cp_ty = builder.types.copy_value_type(payload)
        operand = try coerce_value_to(mut builder, checked, operand, cp_ty, at)
    }
    let operand = try builder.take_value(operand, at)
    let ty = builder.types.optional_data(payload)
    builder.emit_value(Operation.ConstructOptional(payload, present(operand.slot)), ty, at)
    if owns_value(checked, builder.types, ty) { try builder.protect(ty, at) }
}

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

pub parent fn work_complement<region r>(mut builder: Builder<region r>, span: Span): Unit throws LoweringError {
    let operand = try builder.pop_value(span)
    let scalar = try operand.scalar(span)
    if scalar.is(Scalar.Bool) {
        builder.emit(Operation.Boolean(false), scalar, span)
        let zero = try builder.pop_value(span)
        builder.emit(Operation.Compare(Comparison.Equal, scalar, operand.slot, zero.slot), scalar, span)
    } else {
        let width = scalar.integer_width()
        if width == 0u32 { throw LoweringError.Inconsistent(span) }
        builder.emit(Operation.Integer(scalar, scalar.integer_mask()), scalar, span)
        let mask = try builder.pop_value(span)
        builder.emit(Operation.Bitwise(Bitwise.Xor, scalar, operand.slot, mask.slot), scalar, span)
    }
}

pub parent fn work_select_if<region r>(mut builder: Builder<region r>, read expressions: BodyFacts, read checked: List<CheckedModule>, read source: SourceFile, read parsed: Parsed, id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(item.span) }
    let yes = Work.Evaluate(child(parsed, item, 1))
    let no = if item.children.end - item.children.begin == 3u32 {
        Work.Evaluate(child(parsed, item, 2))
    } else { Work.Unit(item.span) }
    if let present(literal) = frontend.literal_condition(source, child(parsed, item, 0)) {
        let _ = try builder.pop_value(item.span)
        builder.work.push(if literal { yes } else { no })
    } else {
        var result = value_type(mut builder.types, fact)
        // An if choosing between borrowed products joins the borrow, not an owned copy.
        if let present(res_ty) = result, let present(pid) = builder.types.product_of(res_ty), item.children.end - item.children.begin == 3u32,
            let present(yes_view) = branch_view(builder.types, parsed, expressions, child(parsed, item, 1)), let present(yes_id) = builder.types.read_product_place(yes_view),
            let present(no_view) = branch_view(builder.types, parsed, expressions, child(parsed, item, 2)), let present(no_id) = builder.types.read_product_place(no_view),
            yes_id.is(pid) && no_id.is(pid) {
            result = present(builder.types.place(Pointee.Product(pid), PointerAccess.Read))
        }
        let owned = if let present(ty) = result { owns_value(checked, builder.types, ty) } else { false }
        try builder.select(yes, no, result, item.span, owned)
    }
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

pub parent fn work_select_optional_or<region r>(mut builder: Builder<region r>, owner: usize, read checked: List<CheckedModule>, default_id: NodeId, at: Span): Unit throws LoweringError {
    let input = try builder.pop_value(at)
    let present(payload) = builder.types.optional_payload_of(input.value_type) else { throw LoweringError.Inconsistent(at) }
    let ty = builder.types.copy_value_type(payload)
    let owned = owns_value(checked, builder.types, ty)
    let joined = builder.continuation(present(ty), at, owned)
    if let present(src_root) = input.root {
        let present(owner) = builder.blocks[joined].result_root else { throw LoweringError.Inconsistent(at) }
        let present(dest_root) = owner.root else { throw LoweringError.Inconsistent(at) }
        let matched = builder.continuation(none, at)
        let missed = builder.continuation(none, at)
        let taken = builder.edge(matched)
        let skipped = builder.edge(missed)
        builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take skipped))
        builder.enter(matched)
        let yes = builder.edge(joined)
        builder.close(Terminator.Jump(take yes))
        builder.work.push(Work.Enter(joined))
        builder.work.push(Work.Jump(joined))
        builder.work.push(Work.Evaluate(default_id))
        builder.enter(missed)
        return
    }
    let matched = builder.continuation(present(ty), at)
    let missed = builder.continuation(none, at)
    let taken = builder.edge(matched)
    let skipped = builder.edge(missed)
    builder.close(Terminator.SwitchOptional(payload, input.slot, take taken, take skipped))
    builder.enter(matched)
    let yes = builder.edge(joined)
    builder.close(Terminator.Jump(take yes))
    builder.work.push(Work.Enter(joined))
    builder.work.push(Work.Jump(joined))
    builder.work.push(Work.Evaluate(default_id))
    builder.enter(missed)
}

pub parent fn work_if_clause<region r>(mut builder: Builder<region r>, read expressions: BodyFacts, read signature: frontend.Function, read parsed: Parsed, id: NodeId, cond_id: NodeId, position: u32, end: u32, alternative: usize, joined: usize?, mark: usize): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    if position == end {
        if let present(block) = joined { builder.work.push(Work.Jump(block)) }
        builder.work.push(Work.LeaveScope(mark, item.span))
        builder.work.push(Work.Evaluate(child(parsed, item, 1)))
    } else {
        let clause = parsed.children[position as usize]
        let cnode = parsed.nodes[clause.index as usize]
        builder.work.push(Work.IfGuard(id, cond_id, position, end, alternative, joined, mark))
        if cnode.kind.is(NodeKind.Binding) {
            builder.work.push(Work.Evaluate(clause))
        } else if cnode.kind.is(NodeKind.Condition) {
            let rhs = child(parsed, cnode, 1usize)
            let rnode = parsed.nodes[rhs.index as usize]
            if rnode.kind.is(NodeKind.Tuple) && expressions.expression(rhs).is_none() {
                var pos = rnode.children.end
                while pos > rnode.children.begin {
                    pos -= 1u32
                    builder.work.push(Work.Evaluate(parsed.children[pos as usize]))
                }
            } else if rnode.kind.is(NodeKind.Name),
                let present(rf) = expressions.expression(rhs),
                let present(slot_id) = match rf.binding {
                    present(Binding.TakeOwned(r_param, r_idx)) => present(if r_param { signature.local_count + r_idx } else { r_idx }),
                    present(Binding.TakeLocal(r_idx)) => present(r_idx),
                    _ => none
                } {
                builder.work.push(Work.CopyOptional(slot_id, rnode.span, false))
            } else {
                builder.work.push(Work.Evaluate(rhs))
            }
        } else { builder.work.push(Work.Evaluate(clause)) }
    }
}

pub parent fn work_guard_branch<region r>(mut builder: Builder<region r>, owner: usize, read expressions: BodyFacts, read checked: List<CheckedModule>, read parsed: Parsed, branch: NodeId, missed: usize, joined: usize?, mark: usize, at: Span, pop_count: usize, guard_drop: usize?, consume_enum: (nylon_types.EnumId, usize, usize, NodeId, u32)?): Unit throws LoweringError {
    let cond = try builder.pop_value(at)
    let body_blk = builder.continuation(none, at)
    let yes = builder.edge(body_blk)
    let no = nested_miss_edge(mut builder, present(missed), mark, at)
    builder.close(Terminator.Branch(cond.slot, take yes, take no))
    builder.enter(body_blk)
    for _ in 0usize..pop_count { let _ = try builder.pop_value(at) }
    if let present((owner, ordinal, source_root, pat_id, first)) = consume_enum {
        builder.leave_scope(mark, at, true)
        let owned_arm = builder.continuation(none, at)
        let pat_node = parsed.nodes[pat_id.index as usize]
        let end = pat_node.children.end
        let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
        var owned_fields = List<usize?>()
        for position in first..end {
            let fidx = (position - first) as usize
            let id = parsed.children[position as usize]
            let ty = if fidx < vtypes.len() { vtypes[fidx] }
                else if let present(field) = expressions.expression(id), let present(t) = value_type(builder.types, field) { t }
                else { throw LoweringError.Inconsistent(at) }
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
        for position in first..end {
            let offset = (position - first) as usize
            let id = parsed.children[position as usize]
            let fat = parsed.nodes[id.index as usize].span
            let slot = if let present(field) = expressions.expression(id), let present(Binding.Local(s)) = field.binding { present(s) } else { none }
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
        if let present(dr) = guard_drop { builder.work.push(Work.DropRoot(dr, at)) }
    }
}

pub parent fn work_copy_optional<region r>(mut builder: Builder<region r>, owner: usize, read checked: List<CheckedModule>, slot_id: usize, at: Span, load_value: bool): Unit throws LoweringError {
    let pos = try builder.local_position(slot_id, at)
    let owner = builder.locals[pos].value
    builder.blocks[builder.current].locals.push(LocalEvent.Read(slot_id, at))
    if let present(r) = owner.root {
        if load_value {
            builder.emit_value(Operation.BorrowOwned(r, false), owner.value_type, at)
            let bv = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, owner.value_type, bv.slot)), owner.value_type, at)
        } else if owns_value(checked, builder.types, owner.value_type), let present(CopyPayload.Product(_)) = builder.types.optional_payload_of(owner.value_type) {
            try builder.borrow_owned_optional(owner, at)
        } else if builder.types.optional_payload_of(owner.value_type).is_present() || builder.types.outcome_of(owner.value_type).is_present() {
            builder.emit_value(Operation.BorrowOwned(r, false), owner.value_type, at)
        } else if let present(rp) = builder.types.as_read_place(owner.value_type) {
            builder.emit_value(Operation.BorrowOwned(r, false), rp, at)
        } else {
            builder.emit_value(Operation.BorrowOwned(r, false), owner.value_type, at)
        }
    } else {
        builder.values.push(owner)
    }
}
