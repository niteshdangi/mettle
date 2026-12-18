import alloc.vec.{ List }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile }
import nylon_frontend as frontend
import nylon_ir.{ ExtOp, Instruction, Operation, StaticId }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ Pointee, PointerAccess, Scalar }
import super.super.{ Builder, LocalEvent, LoweringError, UnsupportedReason, Value, binary, child, operator, owns_value, value_type }
import super.super.places.{ storage_place }
import super.super.match_arms.optional_cell_pointer
import super.super.patterns.{ field_data_type }
import super.super.unions.{ is_union, union_load, union_store }

internal fn lower_assignment<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read signature: frontend.Function, read checked: List<CheckedModule>, id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let op = try operator(source, item)
    let compound = op.assignment_binary()
    if let present(Binding.ListIndex(product)) = fact.binding {
        let idx_val = try builder.pop_value(at)
        let val = try builder.pop_value(at)
        // Copied out: the popped value is a view of the stack that the lowering below writes.
        let val_slot = val.slot
        let val_type = val.value_type
        let element_type = val.value_type
        let val_root = val.root
        var target = child(parsed, item, 0usize)
        while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
            target = child(parsed, parsed.nodes[target.index as usize], 0usize)
        }
        let base_id = child(parsed, parsed.nodes[target.index as usize], 0usize)
        let base = try storage_place(mut builder, source, parsed, checked, expressions, signature, base_id)
        // Indexing ends the block, so the value is moved out only afterwards: a moved owned value
        // cannot stay live across blocks. It travels on the value stack meanwhile.
        let raw_val_ty = if let present(stored) = builder.types.stored_type(element_type) { stored } else { element_type }
        builder.values.push(Value(val_slot, val_type, val_root))
        let (elem_ptr, _) = try super.super.emit_collection_index(mut builder, checked, product, base, true, idx_val, raw_val_ty, at)
        let held = try builder.pop_value(at)
        var raw_val = try builder.take_value(held, at)
        if let present(rst) = builder.types.stored_type(raw_val.value_type) {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, rst, raw_val.slot)), rst, at)
            raw_val = try builder.pop_value(at)
        }
        if let present(kind) = compound {
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, raw_val.value_type, elem_ptr.slot)), raw_val.value_type, at)
            let cur_val = try builder.pop_value(at)
            let operation = try binary(builder.types, kind, cur_val, raw_val, at)
            builder.emit(take operation, try cur_val.scalar(at), at)
            raw_val = try builder.pop_value(at)
        }
        builder.emit(Operation.Ext(ExtOp.make(6u8, raw_val.value_type, elem_ptr.slot, raw_val.slot)), Scalar.Unit, at)
        return
    }
    let element = if let present(Binding.ArrayIndex(_) | Binding.MutableSliceIndex) = fact.binding {
        present(try builder.pop_value(at))
    } else { none }
    let right = try builder.pop_value(at)
    if let present(Binding.LoadField(owner, member)) = fact.binding {
        var target = child(parsed, item, 0usize)
        while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
            target = child(parsed, parsed.nodes[target.index as usize], 0usize)
        }
        var parent_id = child(parsed, parsed.nodes[target.index as usize], 0usize)
        while parsed.nodes[parent_id.index as usize].kind.is(NodeKind.Group) {
            parent_id = child(parsed, parsed.nodes[parent_id.index as usize], 0usize)
        }
        if let present(parent_fact) = expressions.expression(parent_id) {
            let slot = match parent_fact.binding {
                present(Binding.Local(index)) => present(index),
                present(Binding.Parameter(index)) => present(signature.local_count + index),
                _ => none
            }
            if let present(root) = slot, let present(first) = builder.split_local(root) {
                let field = first + member
                let position = try builder.local_position(field, at)
                let present(dest) = builder.locals[position].value.root else { throw LoweringError.Inconsistent(at) }
                if right.root != present(dest) {
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(dest), at))
                    let raw = try builder.take_value(right, at)
                    builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(dest, raw.slot), at))
                }
                builder.blocks[builder.current].locals.push(LocalEvent.Assign(field, at))
                builder.emit(Operation.Unit, Scalar.Unit, at)
                return
            }
        }
        let base = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, parsed.nodes[target.index as usize], 0usize), true)
        if is_union(builder.types, owner) {
            if let present(parent_fact) = expressions.expression(parent_id), let present(Binding.Local(root)) = parent_fact.binding {
                if compound.is_present() { builder.emit_field_event_read(root, member, parsed.nodes[target.index as usize].span) }
                builder.emit_field_event_assign(root, member, at)
            }
            if let present(kind) = compound {
                let current = try union_load(mut builder, checked, owner, member, base, at)
                let operation = try binary(builder.types, kind, current, right, at)
                builder.emit(take operation, try current.scalar(at), at)
                let updated = try builder.pop_value(at)
                try union_store(mut builder, checked, owner, member, base, updated, at)
            } else { try union_store(mut builder, checked, owner, member, base, right, at) }
            builder.emit(Operation.Unit, Scalar.Unit, at)
            return
        }
        if let present(parent_fact) = expressions.expression(parent_id), let present(Binding.Local(root)) = parent_fact.binding {
            if compound.is_present() { builder.emit_field_event_read(root, member, parsed.nodes[target.index as usize].span) }
            builder.emit_field_event_assign(root, member, at)
        }
        var raw_right = try builder.take_value(right, at)
        if let present(kind) = compound {
            let fty = try field_data_type(mut builder.types, checked[owner.module_index].products[owner.index].fields[member].field_type, at)
            builder.emit_value(Operation.LoadField(owner, member, base.slot), fty, at)
            let cur_val = try builder.pop_value(at)
            let operation = try binary(builder.types, kind, cur_val, raw_right, at)
            builder.emit(take operation, try cur_val.scalar(at), at)
            raw_right = try builder.pop_value(at)
        }
        builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit, owner.module_index, owner.index, base.slot, raw_right.slot, member)), Scalar.Unit, at)
        return
    }
    if let present(Binding.ReplaceOptionalCell(storage, payload)) = fact.binding {
        let present(root) = right.root else { throw LoweringError.Inconsistent(at) }
        let pointer = try optional_cell_pointer(mut builder, storage, payload, at)
        builder.emit(Operation.ReplaceOptionalCell(payload, pointer.slot, root), Scalar.Unit, at)
        return
    }
    if let present(Binding.InitializeResultField(product, member)) = fact.binding {
        if builder.types.is_read_place(right.value_type) { throw LoweringError.Unsupported(at, UnsupportedReason.ReadPlaceInitialization) }
        var raw = try builder.take_value(right, at)
        if let present(rp) = builder.types.mut_product_place(raw.value_type) {
            let fty = try field_data_type(mut builder.types, checked[product.module_index].products[product.index].fields[member].field_type, at)
            if fty.is(builder.types.product_data(rp)) {
                builder.emit_value(Operation.Ext(ExtOp.make(5u8, fty, raw.slot)), fty, at)
                raw = try builder.pop_value(at)
            }
        }
        builder.emit(Operation.InitializeResultField(product, member, raw.slot), Scalar.Unit, at)
        return
    }
    if right.root.is_present(), let present(Binding.ProjectPlace(owner, member) | Binding.Project(owner, member)) = fact.binding {
        var target = child(parsed, item, 0usize)
        while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
            target = child(parsed, parsed.nodes[target.index as usize], 0usize)
        }
        let base = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, parsed.nodes[target.index as usize], 0usize), true)
        if is_union(builder.types, owner) {
            var p_id = child(parsed, parsed.nodes[target.index as usize], 0usize)
            while parsed.nodes[p_id.index as usize].kind.is(NodeKind.Group) {
                p_id = child(parsed, parsed.nodes[p_id.index as usize], 0usize)
            }
            if let present(pf) = expressions.expression(p_id), let present(Binding.Local(root)) = pf.binding {
                builder.emit_field_event_assign(root, member, at)
            }
            let raw = try builder.take_value(right, at)
            try union_store(mut builder, checked, owner, member, base, raw, at)
            builder.emit(Operation.Unit, Scalar.Unit, at)
            return
        }
        var p_id = child(parsed, parsed.nodes[target.index as usize], 0usize)
        while parsed.nodes[p_id.index as usize].kind.is(NodeKind.Group) {
            p_id = child(parsed, parsed.nodes[p_id.index as usize], 0usize)
        }
        if let present(pf) = expressions.expression(p_id), let present(Binding.Local(root)) = pf.binding {
            builder.emit_field_event_assign(root, member, at)
        }
        let raw_right = try builder.take_value(right, at)
        builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit, owner.module_index, owner.index, base.slot, raw_right.slot, member)), Scalar.Unit, at)
        return
    }
    let position = if let present(Binding.Local(slot)) = fact.binding {
        present(try builder.local_position(slot, at))
    } else { none }
    let destination = if let present(place) = element { place }
        else if let present(index) = position { builder.locals[index].value }
        else if let present(Binding.Parameter(index)) = fact.binding {
            builder.emit_value(Operation.Parameter(index), signature.parameters[index], at)
            try builder.pop_value(at)
        } else if let present(Binding.StaticScalar(slot)) = fact.binding {
            let scalar = try right.scalar(at)
            builder.emit_value(Operation.StaticAddress(StaticId(slot)), builder.types.place(Pointee.Scalar(scalar), PointerAccess.Mut), at)
            try builder.pop_value(at)
        } else if let present(Binding.StaticAggregate(slot)) = fact.binding {
            let present(place) = builder.types.as_place(right.value_type) else { throw LoweringError.Inconsistent(at) }
            builder.emit_value(Operation.StaticAddress(StaticId(slot)), place, at)
            try builder.pop_value(at)
        } else if let present(Binding.ProjectPlace(_, member) | Binding.Project(_, member)) = fact.binding {
            var target = child(parsed, item, 0usize)
            while parsed.nodes[target.index as usize].kind.is(NodeKind.Group) {
                target = child(parsed, parsed.nodes[target.index as usize], 0usize)
            }
            if parsed.nodes[target.index as usize].kind.is(NodeKind.Field) {
                var p_id = child(parsed, parsed.nodes[target.index as usize], 0usize)
                while parsed.nodes[p_id.index as usize].kind.is(NodeKind.Group) {
                    p_id = child(parsed, parsed.nodes[p_id.index as usize], 0usize)
                }
                if let present(pf) = expressions.expression(p_id), let present(Binding.Local(root)) = pf.binding {
                    if compound.is_present() { builder.emit_field_event_read(root, member, parsed.nodes[target.index as usize].span) }
                    builder.emit_field_event_assign(root, member, at)
                }
            }
            try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, item, 0usize), true)
        } else if parsed.nodes[child(parsed, item, 0usize).index as usize].kind.is(NodeKind.Field) {
            let base_f = child(parsed, item, 0usize)
            let f_node = parsed.nodes[base_f.index as usize]
            let owner_place = try storage_place(mut builder, source, parsed, checked, expressions, signature, child(parsed, f_node, 0usize), true)
            if let present(ff) = expressions.expression(base_f),
                let present(Binding.Project(owner, member) | Binding.ProjectPlace(owner, member) | Binding.LoadField(owner, member)) = ff.binding {
                var p_id = child(parsed, f_node, 0usize)
                while parsed.nodes[p_id.index as usize].kind.is(NodeKind.Group) {
                    p_id = child(parsed, parsed.nodes[p_id.index as usize], 0usize)
                }
                if let present(pf) = expressions.expression(p_id), let present(Binding.Local(root)) = pf.binding {
                    if compound.is_present() { builder.emit_field_event_read(root, member, f_node.span) }
                    builder.emit_field_event_assign(root, member, at)
                }
                var raw_right = try builder.take_value(right, at)
                if let present(kind) = compound {
                    let fty = try field_data_type(mut builder.types, checked[owner.module_index].products[owner.index].fields[member].field_type, at)
                    builder.emit_value(Operation.LoadField(owner, member, owner_place.slot), fty, at)
                    let cur_val = try builder.pop_value(at)
                    let operation = try binary(builder.types, kind, cur_val, raw_right, at)
                    builder.emit(take operation, try cur_val.scalar(at), at)
                    raw_right = try builder.pop_value(at)
                }
                builder.emit(Operation.Ext(ExtOp(17u8, 0u8, 1u8, Scalar.Unit, owner.module_index, owner.index, owner_place.slot, raw_right.slot, member)), Scalar.Unit, at)
                return
            }
            throw LoweringError.Inconsistent(at)
        } else { throw LoweringError.Inconsistent(at) }
    if let present(Binding.Local(slot)) = fact.binding {
        let lhs = child(parsed, item, 0usize)
        let through_alias = if let present(left) = expressions.expression(lhs),
            let present(Binding.MutableAlias(_)) = left.binding { true } else { false }
        if compound.is_present() || through_alias {
            let target = parsed.nodes[lhs.index as usize].span
            builder.blocks[builder.current].locals.push(LocalEvent.Read(slot, target))
            builder.emit_whole_read(slot, target)
        }
        builder.blocks[builder.current].locals.push(LocalEvent.Assign(slot, at))
        builder.emit_whole_assign(slot, at)
    }
    let value = if let present(kind) = compound {
        // A destination the store below writes through a thin pointer (a tracked-slice element is
        // addressed by an untyped byte pointer, see `Work.ArrayIndex`) is read through it too, as
        // the element type, which the checker requires of the operand.
        let element_pointer = destination.root.is_none() && position.is_none() && builder.types.pointer_of(destination.value_type).is_present()
        let left = if element_pointer {
            let element_type = if let present(st) = builder.types.stored_type(right.value_type) { st } else { right.value_type }
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, element_type, destination.slot)), element_type, at)
            try builder.pop_value(at)
        } else { try builder.load(destination, at) }
        let operation = try binary(builder.types, kind, left, right, at)
        builder.emit(take operation, try left.scalar(at), at)
        try builder.pop_value(at)
    } else { right }
    if let present(dest_root) = destination.root {
        if value.root != present(dest_root) {
            builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(dest_root), at))
            let raw = try builder.take_value(value, at)
            builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(dest_root, raw.slot), at))
        }
    } else if let present(_) = builder.types.pointer_of(destination.value_type), position.is_none() {
        let raw = try builder.take_value(value, at)
        builder.emit(Operation.Ext(ExtOp.make(6u8, raw.value_type, destination.slot, raw.slot)), Scalar.Unit, at)
        let _ = try builder.pop_value(at)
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
    } else if let present(index) = position { builder.locals[index].value = value }
    else { throw LoweringError.Inconsistent(at) }
    builder.emit(Operation.Unit, Scalar.Unit, at)
}
