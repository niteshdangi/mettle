import alloc.vec.{ List, with_capacity }
import nylon_foundation.{ Diagnostics, Span }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, MutArgument, SourceFile }
import nylon_frontend as frontend
import nylon_ir.{ Arithmetic, Comparison, Edge, ExtOp, Instruction, Operation, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode, character_value }
import nylon_types.{ CopyPayload, DataType, EnumId, FieldType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement }
import super.{ Builder, LocalValue, LoweringError, Operator, Value, Work, child, find_local_slot_in_subtree, optional_operator, owns_value, value_type }
import nylon_ir.{ Bitwise }

pub parent fn pattern_field_target(read parsed: Parsed, id: NodeId): NodeId {
    let item = parsed.nodes[id.index as usize]
    if item.kind.is(NodeKind.PatternField) && item.children.end > item.children.begin {
        return parsed.children[(item.children.end - 1u32) as usize]
    }
    id
}

// Variant edges carry fields in declaration order, independently of the order of named patterns.
pub parent fn pattern_field_nodes(read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>,
    owner: EnumId, ordinal: usize, pattern: NodeId, first: u32): List<NodeId?> {
    let item = parsed.nodes[pattern.index as usize]
    let variant = read checked[owner.module_index].enumerations[owner.index].variants[ordinal]
    var fields = List<NodeId?>()
    for _ in variant.types.as_slice() { fields.push(none) }
    for position in first..item.children.end {
        let id = parsed.children[position as usize]
        let part = parsed.nodes[id.index as usize]
        if !part.kind.is(NodeKind.PatternField) {
            if item.kind.is(NodeKind.PatternProduct) { continue }
            let index = (position - first) as usize
            if index < fields.len() { fields[index] = present(id) }
            continue
        }
        let field_name = parsed.nodes[child(parsed, part, 0usize).index as usize]
        let spelling = read source.bytes.as_slice()[field_name.span.begin as usize..field_name.span.end as usize]
        for index in 0usize..variant.field_names.len() {
            if variant.field_names[index].as_slice() == spelling {
                fields[index] = present(id)
                break
            }
        }
    }
    fields
}

pub parent fn pattern_field_slot(read parsed: Parsed, read expressions: BodyFacts, id: NodeId): usize? {
    let target = pattern_field_target(parsed, id)
    if let present(fact) = expressions.expression(target), let present(Binding.Local(slot)) = fact.binding { present(slot) } else { none }
}

fn lower_let_else<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, id: NodeId, given: Value, at: Span, body_root: NodeId): Unit throws LoweringError {
    let value = try builder.root_owned_outcome(given, owns_value(checked, builder.types, given.value_type), at)
    let item = parsed.nodes[id.index as usize]
    let pattern_id = child(parsed, item, 0usize)
    let else_node = parsed.nodes[parsed.children[(item.children.end - 1u32) as usize].index as usize]
    let else_block = child(parsed, else_node, 0usize)
    let pattern_node = parsed.nodes[pattern_id.index as usize]
    let pattern = expressions.expression(pattern_id)
    let nested = if let present(fact) = pattern, let present(Binding.PayloadPattern(_, first)) = fact.binding {
        can_fail_nested(parsed, expressions, first, pattern_node.children.end)
    } else { false }
    // A refutable tuple pattern (`let (a, true) = pair else`) tests its components as a nested pattern.
    if pattern_node.kind.is(NodeKind.PatternOr) || nested || pattern_node.kind.is(NodeKind.PatternTuple) {
        let else_target = builder.continuation(none, else_node.span)
        let mark = builder.locals.len()
        let input_root = value.root
        builder.values.push(value)
        let dispatch = builder.continuation(none, at)
        let to_dispatch = builder.edge(dispatch)
        builder.close(Terminator.Jump(take to_dispatch))
        builder.work.push(Work.Unit(at))
        builder.work.push(Work.BindNestedPattern(pattern_id, present(else_target), none, mark, present(body_root)))
        builder.work.push(Work.Enter(dispatch))
        builder.work.push(Work.Evaluate(else_block))
        if let present(root) = input_root { builder.work.push(Work.DropRoot(root, else_node.span)) }
        builder.work.push(Work.Enter(else_target))
        return
    }
    let present(pattern) = pattern else { throw LoweringError.Inconsistent(at) }
    match pattern.binding {
        present(Binding.TaggedPattern(_, _) | Binding.OptionalPattern(_)) => {
            let (alternate, binding_index) = match pattern.binding {
                present(Binding.TaggedPattern(alt, bi)) => (alt, bi),
                present(Binding.OptionalPattern(bi)) => (false, bi),
                _ => (false, none)
            }
            if let present((prod, access)) = builder.types.optional_cell_of(value.value_type), let PointerAccess.Mut = access {
                let matched_block = if !alternate {
                    builder.continuation(none, at, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
                } else { builder.continuation(none, at) }
                let else_target = if alternate {
                    builder.continuation(none, else_node.span, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
                } else { builder.continuation(none, else_node.span) }
                let matched_edge = builder.edge(matched_block)
                let else_edge = builder.edge(else_target)
                let (succeeded, failed) = if alternate { (take else_edge, take matched_edge) }
                    else { (take matched_edge, take else_edge) }
                builder.close(Terminator.BranchOptionalCell(prod, value.slot, take succeeded, take failed))
                builder.work.push(Work.Unit(at))
                if !alternate {
                    builder.work.push(if let present(index) = binding_index { Work.BindPayload(index, at) } else { Work.Discard(at) })
                }
                builder.work.push(if !alternate { Work.EnterReadArm(matched_block, 1usize) } else { Work.Enter(matched_block) })
                builder.work.push(Work.Evaluate(else_block))
                if alternate { builder.work.push(Work.Discard(else_node.span)) }
                builder.work.push(if alternate { Work.EnterReadArm(else_target, 1usize) } else { Work.Enter(else_target) })
                return
            }
            if let present(access) = builder.types.byte_slice_pointer_of(value.value_type) {
                let ptr_ty = nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
                let ptr_dt = builder.types.thin_pointer(ptr_ty)
                builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, value.slot)), ptr_dt, at)
                let raw_ptr = try builder.pop_value(at)
                builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, at)
                let null_ptr = try builder.pop_value(at)
                builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, at)
                let is_non_null = try builder.pop_value(at)
                let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                let matched_block = if !alternate {
                    builder.continuation(none, at, false, alloc.vec.from_array([slice_ty]))
                } else { builder.continuation(none, at) }
                let else_target = builder.continuation(none, else_node.span)
                let else_edge = builder.edge(else_target)
                let matched_edge = if !alternate {
                    builder.emit_value(Operation.RawToByteSlice(value.slot), slice_ty, at)
                    let view_val = try builder.pop_value(at)
                    let base_e = builder.edge(matched_block)
                    var full = alloc.vec.from_array([view_val.slot])
                    for ex in base_e.arguments.as_slice() { full.push(ex) }
                    Edge(matched_block, take full)
                } else { builder.edge(matched_block) }
                let (yes_edge, no_edge) = if alternate { (take else_edge, take matched_edge) }
                    else { (take matched_edge, take else_edge) }
                builder.close(Terminator.Branch(is_non_null.slot, take yes_edge, take no_edge))
                builder.work.push(Work.Unit(at))
                if !alternate {
                    if let present(index) = binding_index { builder.work.push(Work.BindPayload(index, at)) }
                    else { builder.work.push(Work.Discard(at)) }
                }
                builder.work.push(if !alternate { Work.EnterReadArm(matched_block, 1usize) } else { Work.Enter(matched_block) })
                builder.work.push(Work.Evaluate(else_block))
                builder.work.push(Work.Enter(else_target))
                return
            }
            let (positive, negative) = if let present(outcome) = builder.types.outcome_of(value.value_type) {
                (builder.types.effect_value_type(outcome.ok), present(builder.types.effect_value_type(outcome.err)))
            } else if let present(payload) = builder.types.optional_payload_of(value.value_type) {
                (builder.types.copy_value_type(payload), none)
            } else {
                throw LoweringError.Inconsistent(at)
            }
            let matched_payload = if alternate { negative } else { present(positive) }
            let unmatched_payload = if alternate { present(positive) } else { negative }
            let matched_root = if value.root.is_present(), let present(ty) = matched_payload, owns_value(checked, builder.types, ty) { builder.new_root(ty).root } else { none }
            let else_root = if value.root.is_present(), let present(ty) = unmatched_payload, owns_value(checked, builder.types, ty) { builder.new_root(ty).root } else { none }
            let matched_block = builder.continuation(if matched_root.is_present() { none } else { matched_payload }, at)
            let else_body = builder.continuation(none, else_node.span)
            let else_target = if else_root.is_present() || unmatched_payload.is_present() {
                builder.continuation(if else_root.is_present() { none } else { unmatched_payload }, else_node.span)
            } else { else_body }
            let matched_edge = builder.edge(matched_block)
            let else_edge = builder.edge(else_target)
            let (succeeded, failed, success_root, failure_root) = if alternate {
                (take else_edge, take matched_edge, else_root, matched_root)
            } else {
                (take matched_edge, take else_edge, matched_root, else_root)
            }
            if let present(outcome) = builder.types.outcome_of(value.value_type) {
                if let present(root) = value.root {
                    builder.close(Terminator.SwitchOwnedOutcome(outcome, root, success_root, failure_root, take succeeded, take failed))
                } else { builder.close(Terminator.SwitchOutcome(outcome, value.slot, take succeeded, take failed)) }
            } else if let present(payload) = builder.types.optional_payload_of(value.value_type) {
                if let present(root) = value.root {
                    let present(destination) = success_root else { throw LoweringError.Inconsistent(at) }
                    builder.close(Terminator.SwitchOwnedOptional(payload, root, destination, take succeeded, take failed))
                } else { builder.close(Terminator.SwitchOptional(payload, value.slot, take succeeded, take failed)) }
            } else {
                throw LoweringError.Inconsistent(at)
            }
            builder.work.push(Work.Unit(at))
            if matched_payload.is_present() {
                let subpattern = child(parsed, parsed.nodes[pattern_id.index as usize], 1usize)
                let is_tuple = parsed.nodes[subpattern.index as usize].kind.is(NodeKind.PatternTuple) ||
                    (if let present(sub) = expressions.expression(subpattern),
                        let present(Binding.TuplePattern) = sub.binding { true } else { false })
                let is_nested = !is_tuple && binding_index.is_none() &&
                    !parsed.nodes[subpattern.index as usize].kind.is(NodeKind.PatternWildcard)
                if is_tuple {
                    if let present(index) = matched_root { builder.work.push(Work.BindOwnedTuplePattern(subpattern, index)) }
                    else { builder.work.push(Work.BindTuplePattern(subpattern)) }
                } else if is_nested {
                    builder.work.push(Work.BindNestedPattern(subpattern, present(else_body), matched_root, builder.locals.len(), present(body_root)))
                } else {
                    builder.work.push(if let present(index) = matched_root { Work.BindOwnedPayload(binding_index, index, at) }
                        else if let present(index) = binding_index { Work.BindPayload(index, at) } else { Work.Discard(at) })
                }
            }
            builder.work.push(Work.Enter(matched_block))
            builder.work.push(Work.Evaluate(else_block))
            builder.work.push(Work.Enter(else_body))
            if else_target != else_body {
                builder.work.push(Work.Jump(else_body))
                if let present(index) = else_root { builder.work.push(Work.DropRoot(index, else_node.span)) }
                else if unmatched_payload.is_present() { builder.work.push(Work.Discard(else_node.span)) }
                builder.work.push(Work.Enter(else_target))
            }
        },
        present(Binding.PayloadPattern(ordinal, first)) => {
            let present(owner) = pattern.enumeration else { throw LoweringError.Inconsistent(at) }
            let matched_block = builder.continuation(none, at)
            let else_target = builder.continuation(none, else_node.span)
            let yes = builder.edge(matched_block)
            let no = builder.edge(else_target)
            let field_nodes = pattern_field_nodes(source, parsed, checked, owner, ordinal, pattern_id, first)
            if let present(source_root) = value.root {
                let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                var owned_fields = List<usize?>()
                for ty in vtypes.as_slice() {
                    if owns_value(checked, builder.types, ty) {
                        owned_fields.push(builder.new_root(ty).root)
                    } else {
                        owned_fields.push(none)
                        builder.blocks[matched_block].parameters.push(ty)
                    }
                }
                let saved_fields = owned_fields.as_slice().to_vec()
                builder.close(Terminator.BranchOwnedVariant(owner, ordinal, source_root, take owned_fields, take yes, take no))
                builder.work.push(Work.Unit(at))
                for offset in 0usize..field_nodes.len() {
                    let raw = field_nodes[offset]
                    let field_at = if let present(id) = raw { parsed.nodes[id.index as usize].span } else { at }
                    let slot = if let present(id) = raw { pattern_field_slot(parsed, expressions, id) } else { none }
                    if let present(root) = saved_fields[offset] {
                        builder.work.push(Work.BindOwnedPayload(slot, root, field_at))
                    } else {
                        builder.work.push(if let present(index) = slot { Work.BindPayload(index, field_at) } else { Work.Discard(field_at) })
                    }
                }
                builder.work.push(Work.Enter(matched_block))
                builder.work.push(Work.Evaluate(else_block))
                builder.work.push(Work.DropRoot(source_root, else_node.span))
                builder.work.push(Work.Enter(else_target))
            } else {
                let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                for field in vtypes.as_slice() { builder.blocks[matched_block].parameters.push(field) }
                builder.close(Terminator.BranchVariant(owner, ordinal, value.slot, take yes, take no))
                builder.work.push(Work.Unit(at))
                for offset in 0usize..field_nodes.len() {
                    let raw = field_nodes[offset]
                    let field_at = if let present(id) = raw { parsed.nodes[id.index as usize].span } else { at }
                    let slot = if let present(id) = raw { pattern_field_slot(parsed, expressions, id) } else { none }
                    builder.work.push(if let present(s) = slot { Work.BindPayload(s, field_at) }
                        else { Work.Discard(field_at) })
                }
                builder.work.push(Work.Enter(matched_block))
                builder.work.push(Work.Evaluate(else_block))
                builder.work.push(Work.Enter(else_target))
            }
        },
        present(Binding.PatternVariant(bits)) => {
            let present(owner) = pattern.enumeration else { throw LoweringError.Inconsistent(at) }
            builder.emit(Operation.EnumTest(owner, bits, value.slot), Scalar.Bool, at)
            let condition = try builder.pop_value(at)
            let matched_block = builder.continuation(none, at)
            let else_target = builder.continuation(none, else_node.span)
            builder.branch(condition.slot, matched_block, else_target)
            builder.work.push(Work.Unit(at))
            builder.work.push(Work.Enter(matched_block))
            builder.work.push(Work.Evaluate(else_block))
            builder.work.push(Work.Enter(else_target))
        },
        _ => { throw LoweringError.Inconsistent(at) }
    }
}

fn can_fail_nested(read parsed: Parsed, read expressions: BodyFacts, first: u32, end: u32): bool {
    for position in first..end {
        let child_id = parsed.children[position as usize]
        if parsed.nodes[child_id.index as usize].kind.is(NodeKind.PatternWildcard) { continue }
        if let present(field) = expressions.expression(child_id), let present(Binding.Local(_)) = field.binding { continue }
        return true
    }
    false
}

pub parent fn lower_pattern_work<region r>(mut builder: Builder<region r>, task: Work, read source: SourceFile,
    read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    read signature: frontend.Function): Unit throws LoweringError {
    match task {
        Work.StageArmPayloads(count, at) => {
            var popped = with_capacity<Value>(count)
            for _ in 0usize..count { popped.push(try builder.pop_value(at)) }
            popped.reverse()
            for i in 0usize..count {
                builder.locals.push(LocalValue(1000000000usize + i, popped[i]))
            }
        },
        Work.LoadStagedPayload(sentinel_id, at) => {
            var found_pos: usize? = none
            var li = builder.locals.len()
            while li > 0usize {
                li -= 1usize
                if builder.locals[li].id == sentinel_id { found_pos = present(li); break }
            }
            let present(pos) = found_pos else { throw LoweringError.Inconsistent(at) }
            let val = builder.locals[pos].value
            for shift in (pos + 1usize)..builder.locals.len() {
                let entry = builder.locals[shift]
                builder.locals[shift - 1usize] = entry
                if entry.id < builder.local_indices.len() {
                    builder.local_indices[entry.id] = present(shift - 1usize)
                }
            }
            let _ = builder.locals.pop()
            builder.values.push(val)
        },
        Work.BindPayload(id, at) => {
            let payload = try builder.pop_value(at)
            let stored = if expressions.local_is_addressed(id) && builder.types.stored_type(payload.value_type).is_none() && builder.types.as_place(payload.value_type).is_present() {
                try builder.address(payload, at)
                try builder.pop_value(at)
            } else { payload }
            try builder.bind(expressions, id, stored, at)
        },
        Work.BindOwnedPayload(id, root, at) => {
            let value = Value(0usize, builder.owned[root].value_type, present(root))
            if let present(index) = id { try builder.bind_maybe_split(expressions, checked, index, value, at) }
            else { builder.drop_value(value, at) }
        },
        Work.BindTuplePattern(id) => {
            let input = try builder.pop_value(parsed.nodes[id.index as usize].span)
            try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, id, input)
        },
        Work.BindNestedPattern(pat_id, missed_blk, owned_root, mark, scope_node) => {
            let at = parsed.nodes[pat_id.index as usize].span
            let input = if let present(root) = owned_root {
                Value(0usize, builder.owned[root].value_type, present(root))
            } else { try builder.pop_value(at) }
            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pat_id, input, missed_blk, mark, scope_node)
        },
        Work.BindOwnedTuplePattern(id, root) => {
            let input = Value(0usize, builder.owned[root].value_type, present(root))
            try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, id, input)
        },
        Work.Bind(id) => {
            let at = parsed.nodes[id.index as usize].span
            let value = try builder.pop_value(at)
            let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
            match fact.binding {
                present(Binding.OptionalCallableLocal(slot, contract)) => {
                    let payload = CopyPayload.Callable(contract)
                    let opt_ty = builder.types.optional_data(payload)
                    builder.emit_value(Operation.ConstructOptional(payload, present(value.slot)), opt_ty, at)
                    let wrapped = try builder.pop_value(at)
                    try builder.bind(expressions, slot, wrapped, at)
                },
                present(Binding.Local(slot)) => {
                    let addressable = value.root.is_none() && builder.types.as_place(value.value_type).is_present()
                    let spill = expressions.local_is_addressed(slot) && addressable
                    // An owned value bound by `let` must sit in an owned root, or a later
                    // drop in the same scope sees a live unrooted owner.
                    let rooted = if !spill && value.root.is_none() && owns_value(checked, builder.types, value.value_type) {
                        let vty = value.value_type
                        builder.values.push(value)
                        try builder.protect(vty, at)
                        try builder.pop_value(at)
                    } else { value }
                    let stored = if spill {
                        try builder.address(rooted, at)
                        try builder.pop_value(at)
                    } else { rooted }
                    try builder.bind_maybe_split(expressions, checked, slot, stored, at)
                },
                present(Binding.TuplePattern) => {
                    let pattern = child(parsed, parsed.nodes[id.index as usize], 0usize)
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, pattern, value)
                },
                present(Binding.LetElse) => {
                    try lower_let_else(mut builder, source, parsed, expressions, checked, id, value, at, signature.body)
                    return
                },
                none => builder.drop_value(value, at),
                _ => { throw LoweringError.Inconsistent(at) }
            }
            builder.emit(Operation.Unit, Scalar.Unit, at)
        },
        Work.TestPattern(id) => {
            try lower_pattern_test(mut builder, source, parsed, expressions, checked, id, parsed.nodes[id.index as usize].span)
        },
        _ => { throw LoweringError.Inconsistent(builder.current_span()) }
    }
}

pub parent fn pattern_count(item: SyntaxNode): u32 {
    if item.kind.is(NodeKind.PatternOr) { item.children.end - item.children.begin } else { 1u32 }
}

pub parent fn pattern_alternative(read parsed: Parsed, pattern: NodeId, item: SyntaxNode, index: u32): NodeId {
    if item.kind.is(NodeKind.PatternOr) { child(parsed, item, index as usize) } else { pattern }
}

fn enum_test(read expressions: BodyFacts, variant: NodeId, operand: usize, span: Span): Operation throws LoweringError {
    let present(fact) = expressions.expression(variant) else { throw LoweringError.Inconsistent(span) }
    let present(Binding.PatternVariant(bits)) = fact.binding else { throw LoweringError.Inconsistent(span) }
    let present(owner) = fact.enumeration else { throw LoweringError.Inconsistent(span) }
    Operation.EnumTest(owner, bits, operand)
}

pub parent fn dispatch_pattern<region r>(mut builder: Builder<region r>, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    pattern: NodeId, matched: usize, missed: usize): Unit throws LoweringError {
    let item = parsed.nodes[pattern.index as usize]
    let count = pattern_count(item)
    for index in 0u32..count {
        let id = pattern_alternative(parsed, pattern, item, index)
        let at = parsed.nodes[id.index as usize].span
        let input = try builder.pop_value(at)
        let last = index + 1u32 == count
        if let present(pf) = expressions.expression(id),
            let present(Binding.PayloadPattern(ordinal, first)) = pf.binding,
            let present(owner) = pf.enumeration {
            let pnode = parsed.nodes[id.index as usize]
            let end = pnode.children.end
            let accept = builder.continuation(none, at)
            let yes = builder.edge(accept)
            let variant_types = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
            for field in variant_types.as_slice() { builder.blocks[accept].parameters.push(field) }
            let in_slot = input.slot
            builder.values.push(input)
            let next = if last { missed } else { builder.continuation(none, at) }
            let no = builder.edge(next)
            builder.close(Terminator.BranchVariant(owner, ordinal, in_slot, take yes, take no))
            builder.enter(accept)
            for _ in first..end { let _ = try builder.pop_value(at) }
            let jump_matched = builder.edge(matched)
            builder.close(Terminator.Jump(take jump_matched))
            if !last { builder.enter(next) }
            continue
        }
        builder.emit(try enum_test(expressions, id, input.slot, at), Scalar.Bool, at)
        let condition = try builder.pop_value(at)
        let yes = builder.edge(matched)
        builder.values.push(input)
        let next = if last { missed } else { builder.continuation(none, at) }
        let no = builder.edge(next)
        builder.close(Terminator.Branch(condition.slot, take yes, take no))
        if !last { builder.enter(next) }
    }
}

pub parent fn lower_pattern_test<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    condition_id: NodeId, span: Span): Unit throws LoweringError {
    let saved_mark = builder.locals.len()
    let condition_node = parsed.nodes[condition_id.index as usize]
    let pattern = child(parsed, condition_node, 0usize)
    let item = parsed.nodes[pattern.index as usize]
    let input = try builder.pop_value(span)
    if let present(cond_fact) = expressions.expression(condition_id),
        let present(Binding.OptionalPattern(binding_index)) = cond_fact.binding {
        let joined = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), span)
        let missed = builder.continuation(none, span)
        if let present((prod, access)) = builder.types.optional_cell_of(input.value_type), let PointerAccess.Mut = access {
            let matched = builder.continuation(none, span, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
            let taken = builder.edge(matched)
            let skipped = builder.edge(missed)
            builder.close(Terminator.BranchOptionalCell(prod, input.slot, take taken, take skipped))
            builder.enter(missed)
            builder.emit(Operation.Boolean(false), Scalar.Bool, span)
            let no = builder.edge(joined)
            builder.close(Terminator.Jump(take no))
            builder.enter(matched, 1usize)
            let data = try builder.pop_value(span)
            if let present(index) = binding_index {
                try builder.bind(expressions, index, data, span)
                builder.leave_scope(saved_mark, span, true)
            } else if item.children.end - item.children.begin >= 2u32 {
                let sub_id = child(parsed, item, 1usize)
                if !parsed.nodes[sub_id.index as usize].kind.is(NodeKind.PatternWildcard) {
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sub_id, data, present(missed), saved_mark, none)
                    builder.leave_scope(saved_mark, span, true)
                }
            }
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            let yes = builder.edge(joined)
            builder.close(Terminator.Jump(take yes))
            builder.enter(joined)
            return
        }
        if let present(access) = builder.types.byte_slice_pointer_of(input.value_type) {
            let ptr_ty = nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
            let ptr_dt = builder.types.thin_pointer(ptr_ty)
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, input.slot)), ptr_dt, span)
            let raw_ptr = try builder.pop_value(span)
            builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, span)
            let null_ptr = try builder.pop_value(span)
            builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, span)
            let is_non_null = try builder.pop_value(span)
            let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            let matched = builder.continuation(none, span, false, alloc.vec.from_array([slice_ty]))
            builder.emit_value(Operation.RawToByteSlice(input.slot), slice_ty, span)
            let view_v = try builder.pop_value(span)
            let base_e = builder.edge(matched)
            var full = alloc.vec.from_array([view_v.slot])
            for ex in base_e.arguments.as_slice() { full.push(ex) }
            let skipped = builder.edge(missed)
            builder.close(Terminator.Branch(is_non_null.slot, Edge(matched, take full), take skipped))
            builder.enter(missed)
            builder.emit(Operation.Boolean(false), Scalar.Bool, span)
            let no = builder.edge(joined)
            builder.close(Terminator.Jump(take no))
            builder.enter(matched, 1usize)
            let data = try builder.pop_value(span)
            if let present(index) = binding_index {
                try builder.bind(expressions, index, data, span)
                builder.leave_scope(saved_mark, span, true)
            } else if item.children.end - item.children.begin >= 2u32 {
                let sub_id = child(parsed, item, 1usize)
                if !parsed.nodes[sub_id.index as usize].kind.is(NodeKind.PatternWildcard) {
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sub_id, data, present(missed), saved_mark, none)
                    builder.leave_scope(saved_mark, span, true)
                }
            }
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            let yes = builder.edge(joined)
            builder.close(Terminator.Jump(take yes))
            builder.enter(joined)
            return
        }
        let present(payload) = builder.types.optional_payload_of(input.value_type) else { throw LoweringError.Inconsistent(span) }
        if let present(src_root) = input.root {
            let dest = builder.new_root(builder.types.copy_value_type(payload))
            let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(span) }
            let matched = builder.continuation(none, span)
            let taken = builder.edge(matched)
            let skipped = builder.edge(missed)
            builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take skipped))
            builder.enter(missed)
            builder.emit(Operation.Boolean(false), Scalar.Bool, span)
            let no = builder.edge(joined)
            builder.close(Terminator.Jump(take no))
            builder.enter(matched)
            if let present(index) = binding_index {
                try builder.bind(expressions, index, dest, span)
                builder.leave_scope(saved_mark, span, true)
                builder.emit(Operation.Boolean(true), Scalar.Bool, span)
                let yes = builder.edge(joined)
                builder.close(Terminator.Jump(take yes))
            } else if item.children.end - item.children.begin >= 2u32 {
                let sub_id = child(parsed, item, 1usize)
                let sub_node = parsed.nodes[sub_id.index as usize]
                if sub_node.kind.is(NodeKind.PatternWildcard) {
                    builder.drop_value(dest, span)
                    builder.emit(Operation.Boolean(true), Scalar.Bool, span)
                    let yes = builder.edge(joined)
                    builder.close(Terminator.Jump(take yes))
                } else {
                    let sub_missed = builder.continuation(none, span)
                    let borrowed = if let present(owner) = builder.types.enumeration_of(dest.value_type) {
                        builder.emit_value(Operation.BorrowOwned(dest_root, false), builder.types.place(Pointee.Enumeration(owner), PointerAccess.Read), span)
                        try builder.pop_value(span)
                    } else if let present(prod) = builder.types.product_of(dest.value_type) {
                        builder.emit_value(Operation.BorrowOwned(dest_root, false), builder.types.place(Pointee.Product(prod), PointerAccess.Read), span)
                        try builder.pop_value(span)
                    } else { dest }
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sub_id, borrowed, present(sub_missed), saved_mark, none)
                    builder.leave_scope(saved_mark, span, true)
                    builder.drop_value(dest, span)
                    builder.emit(Operation.Boolean(true), Scalar.Bool, span)
                    let yes = builder.edge(joined)
                    builder.close(Terminator.Jump(take yes))
                    builder.enter(sub_missed)
                    builder.drop_value(dest, span)
                    let miss_e = builder.edge(missed)
                    builder.close(Terminator.Jump(take miss_e))
                }
            } else {
                builder.drop_value(dest, span)
                builder.emit(Operation.Boolean(true), Scalar.Bool, span)
                let yes = builder.edge(joined)
                builder.close(Terminator.Jump(take yes))
            }
            builder.enter(joined)
            return
        }
        let matched = builder.continuation(present(builder.types.copy_value_type(payload)), span)
        let taken = builder.edge(matched)
        let skipped = builder.edge(missed)
        builder.close(Terminator.SwitchOptional(payload, input.slot, take taken, take skipped))
        builder.enter(missed)
        builder.emit(Operation.Boolean(false), Scalar.Bool, span)
        let no = builder.edge(joined)
        builder.close(Terminator.Jump(take no))
        builder.enter(matched)
        let data = try builder.pop_value(span)
        if let present(index) = binding_index {
            try builder.bind(expressions, index, data, span)
            builder.leave_scope(saved_mark, span, true)
        } else if item.children.end - item.children.begin >= 2u32 {
            let sub_id = child(parsed, item, 1usize)
            if !parsed.nodes[sub_id.index as usize].kind.is(NodeKind.PatternWildcard) {
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sub_id, data, present(missed), saved_mark, none)
                builder.leave_scope(saved_mark, span, true)
            }
        }
        builder.emit(Operation.Boolean(true), Scalar.Bool, span)
        let yes = builder.edge(joined)
        builder.close(Terminator.Jump(take yes))
        builder.enter(joined)
        return
    }
    let count = pattern_count(item)
    for index in 0u32..count {
        let id = pattern_alternative(parsed, pattern, item, index)
        let anode = parsed.nodes[id.index as usize]
        let is_plain_binding = anode.kind.is(NodeKind.Name) && (if let present(af) = expressions.expression(id), let present(Binding.Local(_)) = af.binding { true } else { false })
        if anode.kind.is(NodeKind.PatternWildcard) || is_plain_binding {
            if input.root.is_present() { builder.drop_value(input, span) }
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            return
        }
    }
    if count == 1u32 && input.root.is_none(),
        let present(pf) = expressions.expression(pattern),
        let present(Binding.PatternVariant(_)) = pf.binding {
        builder.emit(try enum_test(expressions, pattern, input.slot, span), Scalar.Bool, span)
        return
    }
    let joined = builder.continuation(present(DataType.from_scalar(Scalar.Bool)), span)
    let missed = builder.continuation(none, span)
    if let present(src_root) = input.root {
        if let present(owner) = builder.types.enumeration_of(input.value_type) {
            builder.emit_value(Operation.BorrowOwned(src_root, false), builder.types.place(Pointee.Enumeration(owner), PointerAccess.Read), span)
            let borrowed = try builder.pop_value(span)
            let sub_missed = builder.continuation(none, span)
            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pattern, borrowed, present(sub_missed), saved_mark, none)
            builder.leave_scope(saved_mark, span, true)
            builder.drop_value(input, span)
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            let yes = builder.edge(joined)
            builder.close(Terminator.Jump(take yes))
            builder.enter(sub_missed)
            builder.drop_value(input, span)
            let miss_e = builder.edge(missed)
            builder.close(Terminator.Jump(take miss_e))
        } else if let present(prod) = builder.types.product_of(input.value_type) {
            builder.emit_value(Operation.BorrowOwned(src_root, false), builder.types.place(Pointee.Product(prod), PointerAccess.Read), span)
            let borrowed = try builder.pop_value(span)
            let sub_missed = builder.continuation(none, span)
            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pattern, borrowed, present(sub_missed), saved_mark, none)
            builder.leave_scope(saved_mark, span, true)
            builder.drop_value(input, span)
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            let yes = builder.edge(joined)
            builder.close(Terminator.Jump(take yes))
            builder.enter(sub_missed)
            builder.drop_value(input, span)
            let miss_e = builder.edge(missed)
            builder.close(Terminator.Jump(take miss_e))
        } else if let present(payload) = builder.types.optional_payload_of(input.value_type), item.kind.is(NodeKind.PatternOr) {
            let dest = builder.new_root(builder.types.copy_value_type(payload))
            let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(span) }
            let opt_some = builder.continuation(none, span)
            let opt_none = builder.continuation(none, span)
            let some_e = builder.edge(opt_some)
            let none_e = builder.edge(opt_none)
            builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take some_e, take none_e))
            builder.enter(opt_none)
            var any_none = false
            for index in 0u32..count {
                let aid = pattern_alternative(parsed, pattern, item, index)
                let anode = parsed.nodes[aid.index as usize]
                if anode.kind.is(NodeKind.None) || (anode.kind.is(NodeKind.PatternVariant) && anode.children.end - anode.children.begin == 1u32) {
                    any_none = true
                    break
                }
            }
            if any_none {
                builder.emit(Operation.Boolean(true), Scalar.Bool, span)
                let j_none = builder.edge(joined)
                builder.close(Terminator.Jump(take j_none))
            } else {
                let m_none = builder.edge(missed)
                builder.close(Terminator.Jump(take m_none))
            }
            builder.enter(opt_some)
            let test_dest = if let present(owner) = builder.types.enumeration_of(dest.value_type) {
                builder.emit_value(Operation.BorrowOwned(dest_root, false), builder.types.place(Pointee.Enumeration(owner), PointerAccess.Read), span)
                try builder.pop_value(span)
            } else if let present(prod) = builder.types.product_of(dest.value_type) {
                builder.emit_value(Operation.BorrowOwned(dest_root, false), builder.types.place(Pointee.Product(prod), PointerAccess.Read), span)
                try builder.pop_value(span)
            } else { dest }
            let some_yes = builder.continuation(none, span)
            let some_no = builder.continuation(none, span)
            for index in 0u32..count {
                let aid = pattern_alternative(parsed, pattern, item, index)
                let anode = parsed.nodes[aid.index as usize]
                if anode.kind.is(NodeKind.PatternVariant) && anode.children.end - anode.children.begin >= 2u32 {
                    let sub_id = child(parsed, anode, 1usize)
                    let next_alt = builder.continuation(none, span)
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sub_id, test_dest, present(next_alt), saved_mark, none)
                    builder.leave_scope(saved_mark, span, true)
                    let sy = builder.edge(some_yes)
                    builder.close(Terminator.Jump(take sy))
                    builder.enter(next_alt)
                }
            }
            let sn = builder.edge(some_no)
            builder.close(Terminator.Jump(take sn))
            builder.enter(some_yes)
            builder.drop_value(dest, span)
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            let j_sy = builder.edge(joined)
            builder.close(Terminator.Jump(take j_sy))
            builder.enter(some_no)
            builder.drop_value(dest, span)
            let m_sn = builder.edge(missed)
            builder.close(Terminator.Jump(take m_sn))
        } else {
            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pattern, input, present(missed), saved_mark, none)
            builder.leave_scope(saved_mark, span, true)
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            let yes = builder.edge(joined)
            builder.close(Terminator.Jump(take yes))
        }
    } else {
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pattern, input, present(missed), saved_mark, none)
        builder.leave_scope(saved_mark, span, true)
        builder.emit(Operation.Boolean(true), Scalar.Bool, span)
        let yes = builder.edge(joined)
        builder.close(Terminator.Jump(take yes))
    }
    builder.enter(missed)
    builder.emit(Operation.Boolean(false), Scalar.Bool, span)
    let no = builder.edge(joined)
    builder.close(Terminator.Jump(take no))
    builder.enter(joined)
}

pub parent fn field_data_type(mut types: nylon_types.TypeStore, field: FieldType, span: Span): DataType throws LoweringError {
    let id = field.id()
    let dt = DataType.Store(id)
    if let present(SliceBacking.Parameter(0usize)) = types.text_backing_of(dt) {
        return types.text_data(SliceBacking.Anonymous)
    }
    if let present((pointee, backing)) = types.field_slice_of(field) {
        if let (Pointee.Scalar(Scalar.U8), SliceBacking.Static) = (pointee, backing) {
            return types.tracked_slice(SliceElement.Byte, SliceBacking.Static)
        }
        if let SliceBacking.Parameter(p) = backing, p == 0usize || p == 1usize {
            let present(element) = SliceElement.from_pointee(pointee) else { throw LoweringError.Inconsistent(span) }
            return types.backing_view(SliceBacking.Anonymous, element)
        }
        throw LoweringError.Inconsistent(span)
    }
    if let present((target, 0usize, PointerAccess.Read)) = types.field_region_product_of(field) {
        return types.place(Pointee.Product(target), PointerAccess.Read)
    }
    if let present((target, 0usize, PointerAccess.Mut)) = types.field_region_product_of(field) {
        return types.place(Pointee.Product(target), PointerAccess.Mut)
    }
    if let present((target, 0usize)) = types.field_erased_mut_write_of(field) {
        return types.product_data(target)
    }
    if let present((_, shape)) = types.field_erased_pointer_of(field) {
        return types.erased_data(shape)
    }
    if types.field_region_product_of(field).is_present() || types.field_erased_mut_write_of(field).is_present() ||
        types.is_byte_tail_field(field) || types.is_mutable_region_bytes_field(field) ||
        types.text_backing_of(dt).is_present() && !(if let present(SliceBacking.Static | SliceBacking.Anonymous) = types.text_backing_of(dt) { true } else { false }) {
        throw LoweringError.Inconsistent(span)
    }
    dt
}

pub parent fn split_owned_product<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, product: ProductId,
    source_root: usize, span: Span, retain_field_drop_order: bool = false): List<Value> throws LoweringError {
    let fields = read checked[product.module_index].products[product.index].fields
    var types = with_capacity<DataType>(fields.len())
    var needs_borrow = false
    var mutable_borrow = false
    for field in fields.as_slice() {
        let ty = try field_data_type(mut builder.types, field.field_type, span)
        if !owns_value(checked, builder.types, ty) {
            needs_borrow = true
            if let present(_) = builder.types.mut_product_place(ty) { mutable_borrow = true }
        }
        types.push(ty)
    }
    let borrowed = if needs_borrow {
        let place_ty = if mutable_borrow { builder.types.place(Pointee.Product(product), PointerAccess.Mut) } else { builder.types.place(Pointee.Product(product), PointerAccess.Read) }
        builder.emit_value(Operation.BorrowOwned(source_root, mutable_borrow), place_ty, span)
        present((try builder.pop_value(span)).slot)
    } else { none }
    var results = with_capacity<Value>(types.len())
    var destinations = with_capacity<usize?>(types.len())
    for position in 0usize..types.len() {
        let index = if retain_field_drop_order { types.len() - 1usize - position } else { position }
        let ty = types[index]
        if owns_value(checked, builder.types, ty) {
            let dest = builder.new_root(ty)
            let dest_root = dest.root
            destinations.push(dest_root)
            results.push(dest)
        } else {
            let present(place) = borrowed else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.LoadField(product, index, place), ty, span)
            destinations.push(none)
            results.push(try builder.pop_value(span))
        }
    }
    if retain_field_drop_order {
        results.reverse()
        destinations.reverse()
    }
    builder.blocks[builder.current].instructions.push(Instruction(Operation.SplitOwned(product, source_root, take destinations), span))
    results
}

pub parent fn nested_miss_edge<region r>(mut builder: Builder<region r>, missed_blk: usize?, mark: usize, at: Span): Edge {
    if let present(mb) = missed_blk {
        var has_owned = false
        for li in mark..builder.locals.len() {
            if builder.locals[li].value.root.is_present() { has_owned = true; break }
        }
        if has_owned {
            let drop_blk = builder.continuation(none, at)
            let e = builder.edge(drop_blk)
            let prev = builder.current
            var saved_vals = List<Value>()
            for v in builder.values.as_slice() { saved_vals.push(v) }
            var saved_slots = List<usize>()
            for lb in builder.locals.as_slice() { saved_slots.push(lb.value.slot) }
            builder.enter(drop_blk)
            var saved = List<LocalValue>()
            while builder.locals.len() > mark {
                let lb = builder.locals.pop().or_panic()
                builder.drop_value(lb.value, at)
                saved.push(lb)
            }
            let to_mb = builder.edge(mb)
            builder.close(Terminator.Jump(take to_mb))
            while let present(lb) = saved.pop() { builder.locals.push(lb) }
            for li in 0usize..saved_slots.len() { builder.locals[li].value.slot = saved_slots[li] }
            builder.values = take saved_vals
            builder.current = prev
            return e
        }
        var saved = List<LocalValue>()
        while builder.locals.len() > mark { saved.push(builder.locals.pop().or_panic()) }
        let e = builder.edge(mb)
        while let present(lb) = saved.pop() { builder.locals.push(take lb) }
        return e
    }
    let ab = builder.continuation(none, at)
    let e = builder.edge(ab)
    let prev = builder.current
    builder.enter(ab)
    builder.close(Terminator.Abort)
    builder.current = prev
    e
}

fn find_slot_in_node(read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    root_id: NodeId, read target_name: [u8]): usize? {
    var stack = List<NodeId>()
    stack.push(root_id)
    while let present(nid) = stack.pop() {
        let n = parsed.nodes[nid.index as usize]
        if n.kind.is(NodeKind.Name) {
            let sp = read source.bytes.as_slice()[n.span.begin as usize..n.span.end as usize]
            if sp == target_name {
                if let present(f) = expressions.expression(nid) {
                    match f.binding {
                        present(Binding.Local(slot)) | present(Binding.TakeLocal(slot)) | present(Binding.TakeOwned(false, slot)) => { return present(slot) },
                        _ => {}
                    }
                }
                if let present(MutArgument.Local(slot, _)) = expressions.mutable_argument(nid) { return present(slot) }
            }
        }
        if n.kind.is(NodeKind.Unary), let present(f) = expressions.expression(nid) {
            let found: usize? = match f.binding {
                present(Binding.TakeLocal(slot)) | present(Binding.TakeOwned(false, slot)) => present(slot),
                _ => none
            }
            if let present(slot) = found, n.children.end > n.children.begin {
                let ch = parsed.nodes[child(parsed, n, 0usize).index as usize]
                if ch.kind.is(NodeKind.Name), read source.bytes.as_slice()[ch.span.begin as usize..ch.span.end as usize] == target_name {
                    return present(slot)
                }
            }
        }
        var ci = n.children.end
        while ci > n.children.begin {
            ci -= 1u32
            let ch_id = parsed.children[ci as usize]
            stack.push(ch_id)
        }
    }
    none
}

fn resolve_pattern_variant(read source: SourceFile, read parsed: Parsed, read checked: List<CheckedModule>,
    owner: EnumId, pnode: SyntaxNode): (usize, u32)? {
    let enum_def = read checked[owner.module_index].enumerations[owner.index]
    let begin = pnode.children.begin
    let end = pnode.children.end
    var pos = begin
    while pos < end {
        let cn = parsed.nodes[parsed.children[pos as usize].index as usize]
        if cn.kind.is(NodeKind.Name) {
            let sp = read source.bytes.as_slice()[cn.span.begin as usize..cn.span.end as usize]
            if let present(ord) = enum_def.variant_indices.get(sp.to_vec()) {
                let remaining = (end - (pos + 1u32)) as usize
                if remaining == enum_def.variants[*ord].types.len() {
                    return present((*ord, pos + 1u32))
                }
            }
        }
        pos += 1u32
    }
    none
}

pub parent fn pattern_field_at(read parsed: Parsed, read expressions: BodyFacts, pattern: NodeId, first: u32, index: usize): NodeId? {
    let item = parsed.nodes[pattern.index as usize]
    for position in first..item.children.end {
        let id = parsed.children[position as usize]
        if let present(fact) = expressions.expression(id), let present(Binding.PatternField(field)) = fact.binding, field == index {
            return present(pattern_field_target(parsed, id))
        }
    }
    none
}

pub parent fn collect_pattern_bindings(read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    mut store: nylon_types.TypeStore, pat_id: NodeId, mut slots: List<usize>, mut types: List<DataType>, read_mode: bool,
    scope_node: NodeId? = none, expected_ty: DataType? = none): Unit {
    let pnode = parsed.nodes[pat_id.index as usize]
    if pnode.kind.is(NodeKind.PatternWildcard) { return }
    if pnode.kind.is(NodeKind.PatternField) {
        let target = pattern_field_target(parsed, pat_id)
        if target.index != pat_id.index {
            let addressed = if let present(fact) = expressions.expression(target), let present(Binding.Local(slot)) = fact.binding {
                expressions.local_is_addressed(slot)
            } else { false }
            let ty = if addressed, let present(value) = expected_ty, let present(place) = store.as_place(value) { present(place) } else { expected_ty }
            collect_pattern_bindings(source, parsed, expressions, checked, mut store, target, mut slots, mut types, read_mode, scope_node, ty)
            return
        }
    }
    if pnode.kind.is(NodeKind.PatternOr) {
        if pnode.children.end > pnode.children.begin {
            collect_pattern_bindings(source, parsed, expressions, checked, mut store, child(parsed, pnode, 0usize), mut slots, mut types, read_mode, scope_node, expected_ty)
        }
        return
    }
    if let present(pf) = expressions.expression(pat_id) {
        match pf.binding {
            present(Binding.Local(slot)) => {
                let pf_vt = value_type(mut store, pf)
                let ty_opt = if let present(t) = expected_ty, store.stored_type(t).is_present(), !store.is_read_place(t) { present(t) }
                    else if let present(t) = pf_vt { present(t) } else { expected_ty }
                if let present(ty) = ty_opt {
                    var seen = false
                    for s in slots.as_slice() { if s == slot { seen = true; break } }
                    if !seen {
                        let stored_ty = if read_mode && owns_value(checked, store, ty) { store.borrowed_field(ty) } else { ty }
                        slots.push(slot)
                        types.push(stored_ty)
                    }
                }
                return
            },
            present(Binding.OptionalPattern(present(slot))) | present(Binding.TaggedPattern(_, present(slot))) => {
                let pf_vt = value_type(mut store, pf)
                let ty = if let present(vt) = pf_vt, let present(payload) = store.optional_payload_of(vt) {
                    store.copy_value_type(payload)
                } else if let present(vt) = pf_vt, let present(outcome) = store.outcome_of(vt) {
                    if let present(Binding.TaggedPattern(true, _)) = pf.binding { store.effect_value_type(outcome.err) } else { store.effect_value_type(outcome.ok) }
                } else if let present(t) = pf_vt { t }
                else if let present(et) = expected_ty, let present(payload) = store.optional_payload_of(et) { store.copy_value_type(payload) }
                else if let present(et) = expected_ty, let present(outcome) = store.outcome_of(et) {
                    if let present(Binding.TaggedPattern(true, _)) = pf.binding { store.effect_value_type(outcome.err) } else { store.effect_value_type(outcome.ok) }
                } else if let present(t) = expected_ty { t } else { return }
                var seen = false
                for s in slots.as_slice() { if s == slot { seen = true; break } }
                if !seen {
                    let stored_ty = if read_mode && owns_value(checked, store, ty) { store.borrowed_field(ty) } else { ty }
                    slots.push(slot)
                    types.push(stored_ty)
                }
                return
            },
            present(Binding.OptionalPattern(none)) | present(Binding.TaggedPattern(_, none)) => {
                if pnode.children.end - pnode.children.begin >= 2u32 {
                    let sub_ty: DataType? = if let present(et) = expected_ty, let present(payload) = store.optional_payload_of(et) { present(store.copy_value_type(payload)) }
                        else if let present(et) = expected_ty, let present(outcome) = store.outcome_of(et) {
                            if let present(Binding.TaggedPattern(true, _)) = pf.binding { present(store.effect_value_type(outcome.err)) } else { present(store.effect_value_type(outcome.ok)) }
                        } else if let present(et) = expected_ty, store.byte_slice_pointer_of(et).is_present() { present(store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)) }
                        else { none }
                    collect_pattern_bindings(source, parsed, expressions, checked, mut store, child(parsed, pnode, 1usize), mut slots, mut types, read_mode, scope_node, sub_ty)
                }
                return
            },
            present(Binding.PayloadPattern(ordinal, first)) => {
                let vtypes_opt = if let present(owner) = pf.enumeration { present(owner) } else { none }
                var fields = if let present(owner) = vtypes_opt { pattern_field_nodes(source, parsed, checked, owner, ordinal, pat_id, first) } else {
                    var positional = List<NodeId?>()
                    for pos in first..pnode.children.end { positional.push(present(parsed.children[pos as usize])) }
                    positional
                }
                for fidx in 0usize..fields.len() {
                    let present(cid) = fields[fidx] else { continue }
                    let fty = if let present(owner) = vtypes_opt { present(checked[owner.module_index].enumerations[owner.index].variants[ordinal].types[fidx]) } else { none }
                    if let present(cf) = expressions.expression(cid), let present(Binding.Local(slot)) = cf.binding {
                        let cf_vt = value_type(mut store, cf)
                        let ty_opt = if let present(t) = cf_vt { present(t) } else { fty }
                        if let present(ty) = ty_opt {
                            var seen = false
                            for s in slots.as_slice() { if s == slot { seen = true; break } }
                            if !seen {
                                let stored_ty = if read_mode && owns_value(checked, store, ty) { store.borrowed_field(ty) } else { ty }
                                slots.push(slot)
                                types.push(stored_ty)
                            }
                        }
                    } else {
                        collect_pattern_bindings(source, parsed, expressions, checked, mut store, cid, mut slots, mut types, read_mode, scope_node, fty)
                    }
                }
                return
            },
            present(Binding.TuplePattern) => {
                let prod_opt = if let present(et) = expected_ty { store.product_of(et) } else { none }
                for pos in pnode.children.begin..pnode.children.end {
                    let ci = (pos - pnode.children.begin) as usize
                    let cty: DataType? = if let present(p) = prod_opt, ci < checked[p.module_index].products[p.index].fields.len() {
                        match capture field_data_type(mut store, checked[p.module_index].products[p.index].fields[ci].field_type, pnode.span) {
                            success(dt) => present(dt),
                            failure(_) => none
                        }
                    } else { none }
                    collect_pattern_bindings(source, parsed, expressions, checked, mut store, parsed.children[pos as usize], mut slots, mut types, read_mode, scope_node, cty)
                }
                return
            },
            _ => {}
        }
    }
    if pnode.kind.is(NodeKind.Name), let present(sid) = scope_node, let present(ty) = expected_ty {
        let sp = read source.bytes.as_slice()[pnode.span.begin as usize..pnode.span.end as usize]
        if let present(slot) = find_slot_in_node(source, parsed, expressions, sid, sp) {
            var seen = false
            for s in slots.as_slice() { if s == slot { seen = true; break } }
            if !seen {
                let stored_ty = if read_mode && owns_value(checked, store, ty) { store.borrowed_field(ty) } else { ty }
                slots.push(slot)
                types.push(stored_ty)
            }
        }
        return
    }
    if pnode.kind.is(NodeKind.PatternVariant) {
        if let present(et) = expected_ty, let present(payload) = store.optional_payload_of(et), pnode.children.end - pnode.children.begin >= 2u32 {
            let inner_ty = store.copy_value_type(payload)
            collect_pattern_bindings(source, parsed, expressions, checked, mut store, child(parsed, pnode, 1usize), mut slots, mut types, read_mode, scope_node, present(inner_ty))
            return
        }
        if let present(et) = expected_ty, let present(outcome) = store.outcome_of(et), pnode.children.end - pnode.children.begin >= 2u32 {
            let tag = parsed.nodes[child(parsed, pnode, 0usize).index as usize].span
            let is_err = read source.bytes.as_slice()[tag.begin as usize..tag.end as usize] == b"failure"
            let inner_ty = if is_err { store.effect_value_type(outcome.err) } else { store.effect_value_type(outcome.ok) }
            collect_pattern_bindings(source, parsed, expressions, checked, mut store, child(parsed, pnode, 1usize), mut slots, mut types, read_mode, scope_node, present(inner_ty))
            return
        }
        if let present(et) = expected_ty, store.byte_slice_pointer_of(et).is_present(), pnode.children.end - pnode.children.begin >= 2u32 {
            let slice_ty = store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            collect_pattern_bindings(source, parsed, expressions, checked, mut store, child(parsed, pnode, 1usize), mut slots, mut types, read_mode, scope_node, present(slice_ty))
            return
        }
        let enum_owner: EnumId? = if let present(ty) = expected_ty { store.enumeration_or_read_place(ty) } else { none }
        if let present(owner) = enum_owner, let present((ord, first)) = resolve_pattern_variant(source, parsed, checked, owner, pnode) {
            let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ord].types
            for pos in first..pnode.children.end {
                let fidx = (pos - first) as usize
                let fty = if fidx < vtypes.len() { present(vtypes[fidx]) } else { none }
                collect_pattern_bindings(source, parsed, expressions, checked, mut store, parsed.children[pos as usize], mut slots, mut types, read_mode, scope_node, fty)
            }
            return
        }
        for pos in pnode.children.begin..pnode.children.end {
            collect_pattern_bindings(source, parsed, expressions, checked, mut store, parsed.children[pos as usize], mut slots, mut types, read_mode, scope_node, none)
        }
        return
    }
    if pnode.kind.is(NodeKind.PatternRange) || pnode.kind.is(NodeKind.PatternRest) { return }
    if pnode.kind.is(NodeKind.PatternAt) {
        if pnode.children.end - pnode.children.begin >= 2u32 {
            collect_pattern_bindings(source, parsed, expressions, checked, mut store, child(parsed, pnode, 0usize), mut slots, mut types, read_mode, scope_node, expected_ty)
            collect_pattern_bindings(source, parsed, expressions, checked, mut store, child(parsed, pnode, 1usize), mut slots, mut types, read_mode, scope_node, expected_ty)
        }
        return
    }
    if pnode.kind.is(NodeKind.PatternArray) {
        let elem_ty: DataType? = if let present(a) = store.array_or_place_opt(expected_ty) { present(DataType.from_scalar(a.element)) } else if let present(et) = expected_ty {
            if store.is_byte_view_data(et) || store.mutable_bytes_of(et).is_present() {
                present(DataType.from_scalar(Scalar.U8))
            } else if let present((se, sb)) = store.tracked_slice_of(et), let SliceElement.Product(p) = se, let SliceBacking.Anonymous = sb {
                present(if checked[p.module_index].products[p.index].copyable { store.product_data(p) } else { store.place(Pointee.Product(p), PointerAccess.Read) })
            } else if let present((se, _)) = store.tracked_slice_of(et) {
                present(store.slice_element_value_type(se))
            } else { none }
        } else { none }
        let total = (pnode.children.end - pnode.children.begin) as usize
        for ci in 0usize..total {
            let cid = child(parsed, pnode, ci)
            let cn = parsed.nodes[cid.index as usize]
            if cn.kind.is(NodeKind.PatternRest) { continue }
            if cn.kind.is(NodeKind.PatternAt) && cn.children.end - cn.children.begin >= 2u32 &&
                parsed.nodes[child(parsed, cn, 1usize).index as usize].kind.is(NodeKind.PatternRest) {
                let name_id = child(parsed, cn, 0usize)
                let rest_ty: DataType? = if let present(a) = store.array_or_place_opt(expected_ty) {
                    present(store.array_data(ScalarArray(a.element, a.count - (total - 1usize))))
                } else { expected_ty }
                collect_pattern_bindings(source, parsed, expressions, checked, mut store, name_id, mut slots, mut types, read_mode, scope_node, rest_ty)
                continue
            }
            collect_pattern_bindings(source, parsed, expressions, checked, mut store, cid, mut slots, mut types, read_mode, scope_node, elem_ty)
        }
        return
    }
    if pnode.kind.is(NodeKind.PatternTuple) {
        let prod_opt = if let present(et) = expected_ty { store.product_of(et) } else { none }
        for pos in pnode.children.begin..pnode.children.end {
            let ci = (pos - pnode.children.begin) as usize
            let cty: DataType? = if let present(p) = prod_opt, ci < checked[p.module_index].products[p.index].fields.len() {
                match capture field_data_type(mut store, checked[p.module_index].products[p.index].fields[ci].field_type, pnode.span) {
                    success(dt) => present(dt),
                    failure(_) => none
                }
            } else { none }
            collect_pattern_bindings(source, parsed, expressions, checked, mut store, parsed.children[pos as usize], mut slots, mut types, read_mode, scope_node, cty)
        }
    }
}

pub parent fn parse_scalar_pattern_bits(read raw: [u8], sc: Scalar): u128? {
    if read raw == b"true" { return if sc.is(Scalar.Bool) { present(1u128) } else { none } }
    if read raw == b"false" { return if sc.is(Scalar.Bool) { present(0u128) } else { none } }
    if sc.integer_width() == 0u32 { return none }
    var idx = 0usize
    var negative = false
    if idx < raw.len() && raw[idx] == b'-' {
        negative = true
        idx += 1usize
        while idx < raw.len() && (raw[idx] == b' ' || raw[idx] == b'\t') { idx += 1usize }
    }
    if negative && !sc.is_signed() { return none }
    var base = 10u128
    if idx + 1usize < raw.len() && raw[idx] == b'0' {
        let prefix = raw[idx + 1usize]
        if prefix == b'x' || prefix == b'X' { base = 16u128; idx += 2usize }
        else if prefix == b'b' || prefix == b'B' { base = 2u128; idx += 2usize }
        else if prefix == b'o' || prefix == b'O' { base = 8u128; idx += 2usize }
    }
    var acc = 0u128
    var has_digit = false
    while idx < raw.len() {
        let c = raw[idx]
        if c == b'_' { idx += 1usize; continue }
        let digit: u128? = if c >= b'0' && c <= b'9' && ((c - b'0') as u128) < base {
            present((c - b'0') as u128)
        } else if base == 16u128 && c >= b'a' && c <= b'f' {
            present((c - b'a' + 10u8) as u128)
        } else if base == 16u128 && c >= b'A' && c <= b'F' {
            present((c - b'A' + 10u8) as u128)
        } else { none }
        if let present(d) = digit {
            if acc > (0xffffffffffffffffffffffffffffffffu128 - d) / base { return none }
            acc = acc * base + d
            has_digit = true
            idx += 1usize
        } else { break }
    }
    if !has_digit { return none }
    if idx < raw.len() {
        let suffix = read raw[idx..]
        if suffix != b"i8" && suffix != b"i16" && suffix != b"i32" && suffix != b"i64" && suffix != b"i128" && suffix != b"isize" &&
            suffix != b"u8" && suffix != b"u16" && suffix != b"u32" && suffix != b"u64" && suffix != b"u128" && suffix != b"usize" {
            return none
        }
    }
    let mask = sc.integer_mask()
    present(if negative { 0u128.wrapping_sub(acc) & mask } else { acc & mask })
}

pub parent fn scalar_pattern_bits(read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    id: NodeId, sc: Scalar): u128? {
    if let present(f) = expressions.expression(id), let present(b) = f.integer { return present(b) }
    let node = parsed.nodes[id.index as usize]
    let inner_id = if node.kind.is(NodeKind.PatternLiteral) && node.children.end > node.children.begin {
        child(parsed, node, 0usize)
    } else { id }
    let inner_node = parsed.nodes[inner_id.index as usize]
    if let present(inf) = expressions.expression(inner_id), let present(b) = inf.integer { return present(b) }
    let sp = read source.bytes.as_slice()[inner_node.span.begin as usize..inner_node.span.end as usize]
    if inner_node.kind.is(NodeKind.Boolean) {
        return if sp == b"true" { present(1u128) } else if sp == b"false" { present(0u128) } else { none }
    }
    if inner_node.kind.is(NodeKind.Byte) || inner_node.kind.is(NodeKind.Character) {
        var diags = Diagnostics()
        let ch = character_value(sp, inner_node.kind.is(NodeKind.Byte), inner_node.span, mut diags)
        return if let present(v) = ch { present(v as u128) } else { none }
    }
    if inner_node.kind.is(NodeKind.Integer) || inner_node.kind.is(NodeKind.PatternLiteral) || inner_node.kind.is(NodeKind.Unary) {
        return parse_scalar_pattern_bits(sp, sc)
    }
    none
}

pub parent fn lower_array_pattern<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, pat_id: NodeId, value: Value, missed_blk: usize?, mark: usize,
    scope_node: NodeId? = none): Unit throws LoweringError {
    let pnode = parsed.nodes[pat_id.index as usize]
    let at = pnode.span
    let total = (pnode.children.end - pnode.children.begin) as usize
    var rest_pos: usize? = none
    var rest_slot: usize? = none
    for ci in 0usize..total {
        let cid = child(parsed, pnode, ci)
        let cn = parsed.nodes[cid.index as usize]
        if cn.kind.is(NodeKind.PatternRest) {
            rest_pos = present(ci)
            break
        }
        if cn.kind.is(NodeKind.PatternAt) && cn.children.end - cn.children.begin >= 2u32 &&
            parsed.nodes[child(parsed, cn, 1usize).index as usize].kind.is(NodeKind.PatternRest) {
            rest_pos = present(ci)
            let name_id = child(parsed, cn, 0usize)
            if let present(nf) = expressions.expression(name_id), let present(Binding.Local(s)) = nf.binding {
                rest_slot = present(s)
            } else if let present(sid) = scope_node {
                let nsp = read source.bytes.as_slice()[parsed.nodes[name_id.index as usize].span.begin as usize..parsed.nodes[name_id.index as usize].span.end as usize]
                rest_slot = find_local_slot_in_subtree(source, parsed, expressions, builder, sid, nsp, parsed.nodes[name_id.index as usize].span.end)
            }
            break
        }
    }
    let has_rest = rest_pos.is_present()
    let total_for_prefix = total
    let prefix_len = rest_pos.or(total_for_prefix)
    let suffix_len = if has_rest { total - 1usize - prefix_len } else { 0usize }
    let min_len = prefix_len + suffix_len
    let arr_opt: (ScalarArray, bool)? = if let present((a, _)) = builder.types.array_place(value.value_type) { present((a, true)) }
        else if let present(a) = builder.types.array_of(value.value_type) { present((a, false)) }
        else { none }
    if let present((arr, is_place)) = arr_opt {
        if (!has_rest && arr.count != total) || (has_rest && arr.count < min_len) {
            let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
            builder.close(Terminator.Jump(take no_e))
            return
        }
        let base_place = if is_place { value } else {
            try builder.address(value, at)
            try builder.pop_value(at)
        }
        let elem_place_ty = if builder.types.mut_array_place(base_place.value_type).is_present() {
            builder.types.place(Pointee.Scalar(arr.element), PointerAccess.Mut)
        } else { builder.types.place(Pointee.Scalar(arr.element), PointerAccess.Read) }
        let saved_base = builder.values.len()
        builder.values.push(base_place)
        for ci in 0usize..total {
            let cid = child(parsed, pnode, ci)
            let cn = parsed.nodes[cid.index as usize]
            if has_rest && ci == prefix_len {
                if let present(slot) = rest_slot {
                    let rest_count = arr.count - min_len
                    let cur_base = builder.values[saved_base]
                    var elems = with_capacity<usize>(rest_count)
                    for ri in 0usize..rest_count {
                        builder.emit(Operation.Integer(Scalar.Usize, (prefix_len + ri) as u128), Scalar.Usize, at)
                        let iv = try builder.pop_value(at)
                        builder.emit_value(Operation.IndexArray(arr, cur_base.slot, iv.slot, Scalar.Usize), elem_place_ty, at)
                        let pv = try builder.pop_value(at)
                        let lv = try builder.load(pv, at)
                        elems.push(lv.slot)
                    }
                    let sub_arr = ScalarArray(arr.element, rest_count)
                    let sub_arr_ty = builder.types.array_data(sub_arr)
                    builder.emit_value(Operation.ConstructArray(sub_arr, take elems), sub_arr_ty, at)
                    let sub_val = try builder.pop_value(at)
                    let stored = if expressions.local_is_addressed(slot) {
                        try builder.address(sub_val, at)
                        try builder.pop_value(at)
                    } else { sub_val }
                    try builder.bind(expressions, slot, stored, at)
                }
                continue
            }
            if cn.kind.is(NodeKind.PatternWildcard) { continue }
            let idx = if ci < prefix_len { ci } else { arr.count - (total - ci) }
            let cur_base = builder.values[saved_base]
            builder.emit(Operation.Integer(Scalar.Usize, idx as u128), Scalar.Usize, at)
            let iv = try builder.pop_value(at)
            builder.emit_value(Operation.IndexArray(arr, cur_base.slot, iv.slot, Scalar.Usize), elem_place_ty, at)
            let pv = try builder.pop_value(at)
            let elem_v = try builder.load(pv, at)
            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, elem_v, missed_blk, mark, scope_node)
        }
        builder.values.truncate(saved_base)
        return
    }
    let present(elem_dt) = builder.types.slice_element_of(value.value_type) else {
        throw LoweringError.Inconsistent(at)
    }
    builder.emit(Operation.SliceLength(value.slot), Scalar.Usize, at)
    let len_v = try builder.pop_value(at)
    let len_slot = len_v.slot
    let saved_base = builder.values.len()
    builder.values.push(value)
    builder.values.push(len_v)
    if !has_rest || min_len > 0usize {
        builder.emit(Operation.Integer(Scalar.Usize, min_len as u128), Scalar.Usize, at)
        let req_v = try builder.pop_value(at)
        let cmp = if has_rest { Comparison.GreaterEqual } else { Comparison.Equal }
        builder.emit(Operation.Compare(cmp, Scalar.Usize, len_slot, req_v.slot), Scalar.Bool, at)
        let len_ok = try builder.pop_value(at)
        let len_pass = builder.continuation(none, at)
        let yes_e = builder.edge(len_pass)
        let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
        builder.close(Terminator.Branch(len_ok.slot, take yes_e, take no_e))
        builder.enter(len_pass)
    }
    for ci in 0usize..total {
        let cid = child(parsed, pnode, ci)
        let cn = parsed.nodes[cid.index as usize]
        if has_rest && ci == prefix_len {
            if let present(slot) = rest_slot {
                let cur_base = builder.values[saved_base]
                let cur_len = builder.values[saved_base + 1usize]
                builder.emit(Operation.Integer(Scalar.Usize, prefix_len as u128), Scalar.Usize, at)
                let lo_v = try builder.pop_value(at)
                let hi_opt: usize? = if suffix_len == 0usize { none } else {
                    builder.emit(Operation.Integer(Scalar.Usize, suffix_len as u128), Scalar.Usize, at)
                    let suf_v = try builder.pop_value(at)
                    builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, cur_len.slot, suf_v.slot), Scalar.Usize, at)
                    present((try builder.pop_value(at)).slot)
                }
                builder.emit_value(Operation.SliceRange(cur_base.slot, lo_v.slot, hi_opt, false, elem_dt), cur_base.value_type, at)
                let sub_slice = try builder.pop_value(at)
                try builder.bind(expressions, slot, sub_slice, at)
            }
            continue
        }
        if cn.kind.is(NodeKind.PatternWildcard) { continue }
        let cur_base = builder.values[saved_base]
        let cur_len = builder.values[saved_base + 1usize]
        let idx_slot = if ci < prefix_len {
            builder.emit(Operation.Integer(Scalar.Usize, ci as u128), Scalar.Usize, at)
            (try builder.pop_value(at)).slot
        } else {
            let from_end = total - ci
            builder.emit(Operation.Integer(Scalar.Usize, from_end as u128), Scalar.Usize, at)
            let off_v = try builder.pop_value(at)
            builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, cur_len.slot, off_v.slot), Scalar.Usize, at)
            (try builder.pop_value(at)).slot
        }
        if let present(prod) = builder.types.product_of(elem_dt), owns_value(checked, builder.types, elem_dt) {
            builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit,
                prod.module_index, prod.index, cur_base.slot, idx_slot, 0usize)), builder.types.place(Pointee.Product(prod), PointerAccess.Read), at)
        } else if let present(CopyPayload.Product(prod)) = builder.types.optional_payload_of(elem_dt), owns_value(checked, builder.types, builder.types.product_data(prod)) {
            builder.emit_value(Operation.Ext(ExtOp(21u8, 1u8, 1u8, Scalar.Unit,
                prod.module_index, prod.index, cur_base.slot, idx_slot, 0usize)), builder.types.optional_cell(prod, PointerAccess.Mut), at)
        } else if let present(CopyPayload.Store(id)) = builder.types.optional_payload_of(elem_dt), owns_value(checked, builder.types, elem_dt) {
            let ptr_ty = builder.types.ensure_thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Optional(CopyPayload.Store(id))))
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_ty, cur_base.slot)), ptr_ty, at)
            let base_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_dt, base_ptr.slot, idx_slot)), ptr_ty, at)
            let elem_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_dt, elem_ptr.slot)), elem_dt, at)
        } else if builder.types.enumeration_of(elem_dt).is_none() &&
            builder.types.callable_of(elem_dt).is_none() && builder.types.erased_of(elem_dt).is_none() &&
            builder.types.read_byte_product_of(elem_dt).is_none() && builder.types.optional_cell_of(elem_dt).is_none() &&
            !builder.types.is_raw_byte_pointer(elem_dt) &&
            builder.types.array_of(elem_dt).is_none() && builder.types.optional_payload_of(elem_dt).is_none() &&
            builder.types.outcome_of(elem_dt).is_none() &&
            builder.types.text_backing_of(elem_dt).is_none() && builder.types.mutable_bytes_of(elem_dt).is_none() &&
            builder.types.tracked_slice_of(elem_dt).is_none() && builder.types.region_product_of(elem_dt).is_none() &&
            builder.types.exclusive_byte_descriptor_of(elem_dt).is_none(),
            let DataType.Store(id) = elem_dt, owns_value(checked, builder.types, elem_dt) {
            let ptr_ty = builder.types.ensure_thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, Pointee.Store(id)))
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_ty, cur_base.slot)), ptr_ty, at)
            let base_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(4u8, elem_dt, base_ptr.slot, idx_slot)), ptr_ty, at)
            let elem_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_dt, elem_ptr.slot)), elem_dt, at)
        } else {
            let res_dt = if owns_value(checked, builder.types, elem_dt) { builder.types.borrowed_field(elem_dt) } else { elem_dt }
            builder.emit_value(Operation.SliceIndex(cur_base.slot, idx_slot, Scalar.Usize, res_dt, false), res_dt, at)
        }
        let elem_v = try builder.pop_value(at)
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, elem_v, missed_blk, mark, scope_node)
    }
    builder.values.truncate(saved_base)
}

fn lower_owned_optional_pattern<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed,
    read expressions: BodyFacts, read checked: List<CheckedModule>, pat_id: NodeId, value: Value, payload: CopyPayload,
    binding: usize?, missed_blk: usize?, mark: usize, scope_node: NodeId?): Unit throws LoweringError {
    let pnode = parsed.nodes[pat_id.index as usize]
    let at = pnode.span
    let present(source_root) = value.root else { throw LoweringError.Inconsistent(at) }
    let absent = pnode.kind.is(NodeKind.None) || (pnode.children.end - pnode.children.begin == 1u32)
    let tag = if absent { false } else { true }
    let matched = builder.continuation(none, at)
    let miss = nested_miss_edge(mut builder, missed_blk, mark, at)
    builder.emit(Operation.OwnedOptionalPresent(source_root), Scalar.Bool, at)
    let present_tag = try builder.pop_value(at)
    let yes = builder.edge(matched)
    if tag { builder.close(Terminator.Branch(present_tag.slot, take yes, take miss)) }
    else { builder.close(Terminator.Branch(present_tag.slot, take miss, take yes)) }
    builder.enter(matched)
    if absent {
        if let present(missed) = missed_blk {
            let restore = builder.continuation(none, at)
            let _ = builder.guard_restores.insert(missed + 0usize, (restore, present(source_root)))
            let saved = builder.current
            builder.enter(restore)
            let to_missed = nested_miss_edge(mut builder, present(missed), mark, at)
            builder.close(Terminator.Jump(take to_missed))
            builder.current = saved
        } else { builder.drop_value(value, at) }
        return
    }
    let ty = builder.types.copy_value_type(payload)
    let destination = builder.new_root(ty)
    let present(dest_root) = destination.root else { throw LoweringError.Inconsistent(at) }
    let present_block = builder.continuation(none, at)
    let absent_block = builder.continuation(none, at)
    let present_edge = builder.edge(present_block)
    let absent_edge = builder.edge(absent_block)
    builder.close(Terminator.SwitchOwnedOptional(payload, source_root, dest_root, take present_edge, take absent_edge))
    builder.enter(absent_block)
    builder.close(Terminator.Abort)
    builder.enter(present_block)
    if let present(slot) = binding {
        try builder.bind(expressions, slot, destination, at)
        return
    }
    if pnode.children.end - pnode.children.begin < 2u32 {
        builder.drop_value(destination, at)
        return
    }
    let inner = child(parsed, pnode, 1usize)
    let inner_node = parsed.nodes[inner.index as usize]
    if inner_node.kind.is(NodeKind.PatternWildcard) {
        if let present(missed) = missed_blk {
            let restore = builder.continuation(none, at)
            let missed_index = missed
            let _ = builder.guard_restores.insert(missed_index, (restore, present(dest_root)))
            let saved = builder.current
            builder.enter(restore)
            builder.emit_value(Operation.MoveOwned(dest_root), ty, at)
            let raw = try builder.pop_value(at)
            builder.emit_value(Operation.ConstructOptional(payload, present(raw.slot)), value.value_type, at)
            let rebuilt = try builder.pop_value(at)
            builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(source_root, rebuilt.slot), at))
            let to_missed = nested_miss_edge(mut builder, present(missed), mark, at)
            builder.close(Terminator.Jump(take to_missed))
            builder.current = saved
        } else { builder.drop_value(destination, at) }
        return
    }
    if let present(missed) = missed_blk {
        let restore = builder.continuation(none, at)
        let missed_index = missed
        let _ = builder.guard_restores.insert(missed_index, (restore, none))
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, inner, destination, present(restore), mark, scope_node)
        let saved = builder.current
        builder.enter(restore)
        builder.emit_value(Operation.MoveOwned(dest_root), ty, at)
        let raw = try builder.pop_value(at)
        builder.emit_value(Operation.ConstructOptional(payload, present(raw.slot)), value.value_type, at)
        let rebuilt = try builder.pop_value(at)
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(source_root, rebuilt.slot), at))
        let to_missed = nested_miss_edge(mut builder, present(missed), mark, at)
        builder.close(Terminator.Jump(take to_missed))
        builder.current = saved
    } else {
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, inner, destination, missed_blk, mark, scope_node)
    }
}

pub parent fn lower_nested_pattern<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, pat_id: NodeId, value: Value, missed_blk: usize?, mark: usize,
    scope_node: NodeId? = none): Unit throws LoweringError {
    let pnode = parsed.nodes[pat_id.index as usize]
    let at = pnode.span
    if pnode.kind.is(NodeKind.PatternWildcard) || pnode.kind.is(NodeKind.PatternRest) {
        if value.root.is_present() { builder.drop_value(value, at) }
        return
    }
    if pnode.kind.is(NodeKind.PatternField) {
        let target = pattern_field_target(parsed, pat_id)
        if target.index != pat_id.index {
            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, target, value, missed_blk, mark, scope_node)
            return
        }
    }
    if pnode.kind.is(NodeKind.PatternArray) {
        try lower_array_pattern(mut builder, source, parsed, expressions, checked, pat_id, value, missed_blk, mark, scope_node)
        return
    }
    if pnode.kind.is(NodeKind.PatternAt) {
        let name_id = child(parsed, pnode, 0usize)
        let sub_id = child(parsed, pnode, 1usize)
        let n_span = parsed.nodes[name_id.index as usize].span
        let n_slot: usize? = if let present(nf) = expressions.expression(name_id), let present(Binding.Local(s)) = nf.binding {
            present(s)
        } else if let present(sid) = scope_node {
            let sp = read source.bytes.as_slice()[n_span.begin as usize..n_span.end as usize]
            find_local_slot_in_subtree(source, parsed, expressions, builder, sid, sp, n_span.end)
        } else { none }
        if let present(slot) = n_slot {
            let bound_val = if value.root.is_none() && expressions.local_is_addressed(slot) && builder.types.stored_type(value.value_type).is_none() && builder.types.as_place(value.value_type).is_present() {
                try builder.address(value, n_span)
                try builder.pop_value(n_span)
            } else if value.root.is_none() && !expressions.local_is_addressed(slot) && builder.types.stored_type(value.value_type).is_present() && !builder.types.is_read_place(value.value_type) {
                try builder.load(value, n_span)
            } else { value }
            try builder.bind(expressions, slot, bound_val, n_span)
        }
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sub_id, value, missed_blk, mark, scope_node)
        return
    }
    if pnode.kind.is(NodeKind.PatternOr) {
        let sub_n = pattern_count(pnode)
        let read_mode = builder.types.is_read_place(value.value_type)
        var or_slots = List<usize>()
        var or_types = List<DataType>()
        collect_pattern_bindings(source, parsed, expressions, checked, mut builder.types, pat_id, mut or_slots, mut or_types, read_mode, scope_node, present(value.value_type))
        let inner_mark = builder.locals.len()
        var param_types = List<DataType>()
        var param_slots = List<usize>()
        var owned_roots = List<(usize, usize)>()
        for bi in 0usize..or_slots.len() {
            let ty = or_types[bi]
            if !read_mode && owns_value(checked, builder.types, ty) {
                let r = builder.new_root(ty).root.or_panic()
                owned_roots.push((or_slots[bi], r))
            } else {
                let os = or_slots[bi]
                param_slots.push(os)
                param_types.push(ty)
            }
        }
        let cont = builder.continuation(none, at, false, take param_types)
        var cur_val = value
        for si in 0u32..sub_n {
            let sub_id = pattern_alternative(parsed, pat_id, pnode, si)
            let sub_last = si + 1u32 == sub_n
            let pushed_cur = !sub_last && cur_val.root.is_none()
            if pushed_cur { builder.values.push(Value(cur_val.slot, cur_val.value_type, none)) }
            let alt_miss = if sub_last { missed_blk } else { present(builder.continuation(none, at)) }
            let alt_cur_slot = cur_val.slot
            let alt_cur_ty = cur_val.value_type
            let alt_cur_root = cur_val.root
            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sub_id, Value(alt_cur_slot, alt_cur_ty, alt_cur_root), alt_miss, if sub_last { mark } else { inner_mark }, scope_node)
            if pushed_cur { let _ = builder.values.pop() }
            var lead_args = List<usize>()
            for pslot in param_slots.as_slice() {
                let pos = try builder.local_position(pslot, at)
                lead_args.push(builder.locals[pos].value.slot)
            }
            for (oslot, dest_r) in owned_roots.as_slice() {
                let pos = try builder.local_position(oslot, at)
                let src_v = builder.locals[pos].value
                let raw = try builder.take_value(src_v, at)
                builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(dest_r, raw.slot), at))
            }
            builder.leave_scope(inner_mark, at, false)
            let base_e = builder.edge(cont)
            for ex in base_e.arguments.as_slice() { lead_args.push(ex) }
            builder.close(Terminator.Jump(Edge(cont, take lead_args)))
            if !sub_last {
                builder.enter(alt_miss.or_panic())
                cur_val = if pushed_cur { try builder.pop_value(at) } else { Value(alt_cur_slot, alt_cur_ty, alt_cur_root) }
            }
        }
        let prefix = param_slots.len()
        if prefix == 0usize { builder.enter(cont) }
        else {
            builder.enter(cont, prefix)
            var bound_vals = with_capacity<Value>(prefix)
            for _ in 0usize..prefix { bound_vals.push(try builder.pop_value(at)) }
            bound_vals.reverse()
            for bi in 0usize..prefix {
                let bv = bound_vals[bi]
                let stored = if bv.root.is_none() && expressions.local_is_addressed(param_slots[bi]) && builder.types.stored_type(bv.value_type).is_none() && builder.types.as_place(bv.value_type).is_present() {
                    try builder.address(bv, at)
                    try builder.pop_value(at)
                } else { bv }
                try builder.bind(expressions, param_slots[bi], stored, at)
            }
        }
        for (oslot, dest_r) in owned_roots.as_slice() {
            try builder.bind(expressions, oslot, Value(0usize, builder.owned[dest_r].value_type, present(dest_r)), at)
        }
        return
    }
    if let present(pf) = expressions.expression(pat_id) {
        match pf.binding {
            present(Binding.Local(slot)) => {
                let stored = if value.root.is_none() && expressions.local_is_addressed(slot) && builder.types.stored_type(value.value_type).is_none() && builder.types.as_place(value.value_type).is_present() {
                    try builder.address(value, at)
                    try builder.pop_value(at)
                } else { value }
                try builder.bind(expressions, slot, stored, at)
                return
            },
            present(Binding.TuplePattern) => {
                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, pat_id, value, missed_blk, mark, scope_node)
                return
            },
            present(Binding.OptionalPattern(binding_index)) | present(Binding.TaggedPattern(false, binding_index)) => {
                if value.root.is_present(), let present(payload) = builder.types.optional_payload_of(value.value_type), missed_blk.is_present() {
                    try lower_owned_optional_pattern(mut builder, source, parsed, expressions, checked, pat_id, value, payload, binding_index, missed_blk, mark, scope_node)
                    return
                }
                if let present(access) = builder.types.byte_slice_pointer_of(value.value_type) {
                    let ptr_ty = nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
                    let ptr_dt = builder.types.thin_pointer(ptr_ty)
                    builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, value.slot)), ptr_dt, at)
                    let raw_ptr = try builder.pop_value(at)
                    builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, at)
                    let null_ptr = try builder.pop_value(at)
                    builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, at)
                    let is_non_null = try builder.pop_value(at)
                    let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
                    let yes_blk = builder.continuation(none, at, false, alloc.vec.from_array([slice_ty]))
                    let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                    builder.emit_value(Operation.RawToByteSlice(value.slot), slice_ty, at)
                    let view_v = try builder.pop_value(at)
                    let base_e = builder.edge(yes_blk)
                    var full = alloc.vec.from_array([view_v.slot])
                    for ex in base_e.arguments.as_slice() { full.push(ex) }
                    builder.close(Terminator.Branch(is_non_null.slot, Edge(yes_blk, take full), take no_e))
                    builder.enter(yes_blk, 1usize)
                    let inner = try builder.pop_value(at)
                    if let present(slot) = binding_index { try builder.bind(expressions, slot, inner, at) }
                    else if pnode.children.end - pnode.children.begin >= 2u32 {
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), inner, missed_blk, mark, scope_node)
                    }
                    return
                }
                let present(payload) = builder.types.optional_payload_of(value.value_type) else { throw LoweringError.Inconsistent(at) }
                let pay_ty = builder.types.copy_value_type(payload)
                let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                if let present(src_root) = value.root {
                    let dest = builder.new_root(pay_ty)
                    let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                    let yes_blk = builder.continuation(none, at)
                    let yes_e = builder.edge(yes_blk)
                    builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take yes_e, take no_e))
                    builder.enter(yes_blk)
                    if let present(slot) = binding_index { try builder.bind(expressions, slot, dest, at) }
                    else if pnode.children.end - pnode.children.begin >= 2u32 {
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), dest, missed_blk, mark, scope_node)
                    } else { builder.drop_value(dest, at) }
                } else {
                    let yes_blk = builder.continuation(present(pay_ty), at)
                    let yes_e = builder.edge(yes_blk)
                    builder.close(Terminator.SwitchOptional(payload, value.slot, take yes_e, take no_e))
                    builder.enter(yes_blk)
                    let inner = try builder.pop_value(at)
                    if let present(slot) = binding_index { try builder.bind(expressions, slot, inner, at) }
                    else if pnode.children.end - pnode.children.begin >= 2u32 {
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), inner, missed_blk, mark, scope_node)
                    }
                }
                return
            },
            present(Binding.TaggedPattern(true, _)) => {
                if let present(payload) = builder.types.optional_payload_of(value.value_type) {
                    let pay_ty = builder.types.copy_value_type(payload)
                    let no_blk = builder.continuation(none, at)
                    let no_e = builder.edge(no_blk)
                    if let present(src_root) = value.root {
                        let dest = builder.new_root(pay_ty)
                        let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                        let yes_drop = builder.continuation(none, at)
                        let yes_e = builder.edge(yes_drop)
                        builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take yes_e, take no_e))
                        builder.enter(yes_drop)
                        builder.drop_value(dest, at)
                        let miss_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                        builder.close(Terminator.Jump(take miss_e))
                    } else {
                        let yes_drop = builder.continuation(present(pay_ty), at)
                        let yes_e = builder.edge(yes_drop)
                        builder.close(Terminator.SwitchOptional(payload, value.slot, take yes_e, take no_e))
                        builder.enter(yes_drop)
                        let _ = try builder.pop_value(at)
                        let miss_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                        builder.close(Terminator.Jump(take miss_e))
                    }
                    builder.enter(no_blk)
                    return
                }
            },
            present(Binding.PayloadPattern(ordinal, first)) => {
                let present(owner) = pf.enumeration else { throw LoweringError.Inconsistent(at) }
                let definition = read checked[owner.module_index].enumerations[owner.index]
                let vtypes = read definition.variants[ordinal].types
                let field_nodes = pattern_field_nodes(source, parsed, checked, owner, ordinal, pat_id, first)
                let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                if !definition.has_payloads {
                    let subject = try builder.read_value(value, at)
                    builder.emit(Operation.EnumTest(owner, definition.variants[ordinal].discriminant_bits, subject.slot), Scalar.Bool, at)
                    let condition = try builder.pop_value(at)
                    let matched = builder.continuation(none, at)
                    let yes_e = builder.edge(matched)
                    builder.close(Terminator.Branch(condition.slot, take yes_e, take no_e))
                    builder.enter(matched)
                    return
                }
                if let present((_, access)) = builder.types.enumeration_place(value.value_type) {
                    let mutable = if let PointerAccess.Mut = access { true } else { false }
                    var field_types = with_capacity<DataType>(vtypes.len())
                    for ft in vtypes.as_slice() {
                        let fty = if mutable, let present(place) = builder.types.as_place(ft) { place }
                            else if owns_value(checked, builder.types, ft) { builder.types.borrowed_field(ft) } else { ft }
                        field_types.push(fty)
                    }
                    let fcount = field_types.len()
                    let rd_blk = builder.continuation(none, at, false, take field_types)
                    let rd_yes = builder.edge(rd_blk)
                    builder.close(Terminator.BranchReadVariant(owner, ordinal, value.slot, take rd_yes, take no_e))
                    builder.enter(rd_blk, fcount)
                    var popped = with_capacity<Value>(fcount)
                    for _ in 0usize..fcount { popped.push(try builder.pop_value(at)) }
                    popped.reverse()
                    let base_idx = builder.locals.len()
                    for pi in 1usize..fcount { builder.locals.push(LocalValue(1000000000usize, popped[pi])) }
                    for off in 0usize..field_nodes.len() {
                        let fv = if off == 0usize { popped[0usize] } else {
                            let v = builder.locals[base_idx + off - 1usize].value
                            builder.locals[base_idx + off - 1usize].value.root = none
                            v
                        }
                        if let present(cid) = field_nodes[off] {
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
                        }
                    }
                    if fcount > 1usize {
                        var write_i = base_idx
                        for read_i in base_idx..builder.locals.len() {
                            let entry = builder.locals[read_i]
                            if entry.id == 1000000000usize { continue }
                            builder.locals[write_i] = entry
                            if entry.id < builder.local_indices.len() { builder.local_indices[entry.id] = present(write_i) }
                            write_i += 1usize
                        }
                        builder.locals.truncate(write_i)
                    }
                    return
                }
                if let present(src_root) = value.root {
                    var any_borrowed = false
                    for fidx in 0usize..field_nodes.len() {
                        if owns_value(checked, builder.types, vtypes[fidx]),
                            let present(cid) = field_nodes[fidx],
                            let present(cf) = expressions.expression(pattern_field_target(parsed, cid)),
                            let present(t) = value_type(mut builder.types, cf), !owns_value(checked, builder.types, t) {
                            any_borrowed = true
                            break
                        }
                    }
                    if any_borrowed {
                        builder.emit_value(Operation.BorrowOwned(src_root, false), builder.types.place(Pointee.Enumeration(owner), PointerAccess.Read), at)
                        let borrowed_enum = try builder.pop_value(at)
                        var field_types = with_capacity<DataType>(vtypes.len())
                        for ft in vtypes.as_slice() {
                            let fty = if owns_value(checked, builder.types, ft) { builder.types.borrowed_field(ft) } else { ft }
                            field_types.push(fty)
                        }
                        let fcount = field_types.len()
                        let rd_blk = builder.continuation(none, at, false, take field_types)
                        let rd_yes = builder.edge(rd_blk)
                        builder.close(Terminator.BranchReadVariant(owner, ordinal, borrowed_enum.slot, take rd_yes, take no_e))
                        builder.enter(rd_blk, fcount)
                        var popped = with_capacity<Value>(fcount)
                        for _ in 0usize..fcount { popped.push(try builder.pop_value(at)) }
                        popped.reverse()
                        let base_idx = builder.locals.len()
                        for pi in 1usize..fcount { builder.locals.push(LocalValue(1000000000usize, popped[pi])) }
                        for off in 0usize..field_nodes.len() {
                            let fv = if off == 0usize { popped[0usize] } else {
                                let v = builder.locals[base_idx + off - 1usize].value
                                builder.locals[base_idx + off - 1usize].value.root = none
                                v
                            }
                            if let present(cid) = field_nodes[off] {
                                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
                            }
                        }
                        if fcount > 1usize {
                            var write_i = base_idx
                            for read_i in base_idx..builder.locals.len() {
                                let entry = builder.locals[read_i]
                                if entry.id == 1000000000usize { continue }
                                builder.locals[write_i] = entry
                                if entry.id < builder.local_indices.len() { builder.local_indices[entry.id] = present(write_i) }
                                write_i += 1usize
                            }
                            builder.locals.truncate(write_i)
                        }
                        return
                    }
                    let inner_blk = builder.continuation(none, at)
                    let yes_e = builder.edge(inner_blk)
                    var owned_fields = List<usize?>()
                    for fty in vtypes.as_slice() {
                        if owns_value(checked, builder.types, fty) { owned_fields.push(builder.new_root(fty).root) }
                        else { owned_fields.push(none); builder.blocks[inner_blk].parameters.push(fty) }
                    }
                    let saved_fields = owned_fields.as_slice().to_vec()
                    builder.close(Terminator.BranchOwnedVariant(owner, ordinal, src_root, take owned_fields, take yes_e, take no_e))
                    builder.enter(inner_blk)
                    var popped_non_owned = List<Value>()
                    for f in saved_fields.as_slice() {
                        if f.is_none() { popped_non_owned.push(try builder.pop_value(at)) }
                    }
                    popped_non_owned.reverse()
                    var all_vals = with_capacity<Value>(field_nodes.len())
                    var ni = 0usize
                    for off in 0usize..saved_fields.len() {
                        if let present(r) = saved_fields[off] { all_vals.push(Value(0usize, builder.owned[r].value_type, present(r))) }
                        else { let v = popped_non_owned[ni]; all_vals.push(v); ni += 1usize }
                    }
                    let base_idx = builder.locals.len()
                    for pi in 1usize..all_vals.len() { let av = all_vals[pi]; builder.locals.push(LocalValue(1000000000usize, av)) }
                    for off in 0usize..field_nodes.len() {
                        let fv = if off == 0usize { all_vals[0usize] } else {
                            let v = builder.locals[base_idx + off - 1usize].value
                            builder.locals[base_idx + off - 1usize].value.root = none
                            v
                        }
                        if let present(cid) = field_nodes[off] {
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
                        } else if fv.root.is_present() { builder.drop_value(fv, at) }
                    }
                    if all_vals.len() > 1usize {
                        var write_i = base_idx
                        for read_i in base_idx..builder.locals.len() {
                            let entry = builder.locals[read_i]
                            if entry.id == 1000000000usize { continue }
                            builder.locals[write_i] = entry
                            if entry.id < builder.local_indices.len() { builder.local_indices[entry.id] = present(write_i) }
                            write_i += 1usize
                        }
                        builder.locals.truncate(write_i)
                    }
                } else {
                    let inner_blk = builder.continuation(none, at)
                    let yes_e = builder.edge(inner_blk)
                    for field in vtypes.as_slice() { builder.blocks[inner_blk].parameters.push(field) }
                    builder.close(Terminator.BranchVariant(owner, ordinal, value.slot, take yes_e, take no_e))
                    builder.enter(inner_blk)
                    let fcount = field_nodes.len()
                    var popped = with_capacity<Value>(fcount)
                    for _ in 0usize..fcount { popped.push(try builder.pop_value(at)) }
                    popped.reverse()
                    let base_idx = builder.locals.len()
                    for pi in 1usize..fcount { builder.locals.push(LocalValue(1000000000usize, popped[pi])) }
                    for off in 0usize..field_nodes.len() {
                        let fv = if off == 0usize { popped[0usize] } else {
                            let v = builder.locals[base_idx + off - 1usize].value
                            builder.locals[base_idx + off - 1usize].value.root = none
                            v
                        }
                        if let present(cid) = field_nodes[off] {
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
                        }
                    }
                    if fcount > 1usize {
                        var write_i = base_idx
                        for read_i in base_idx..builder.locals.len() {
                            let entry = builder.locals[read_i]
                            if entry.id == 1000000000usize { continue }
                            builder.locals[write_i] = entry
                            if entry.id < builder.local_indices.len() { builder.local_indices[entry.id] = present(write_i) }
                            write_i += 1usize
                        }
                        builder.locals.truncate(write_i)
                    }
                }
                return
            },
            present(Binding.PatternVariant(bits)) => {
                let present(owner) = pf.enumeration else { throw LoweringError.Inconsistent(at) }
                builder.emit(Operation.EnumTest(owner, bits, value.slot), Scalar.Bool, at)
                let cond = try builder.pop_value(at)
                let yes_blk = builder.continuation(none, at)
                let yes_e = builder.edge(yes_blk)
                let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                builder.close(Terminator.Branch(cond.slot, take yes_e, take no_e))
                builder.enter(yes_blk)
                return
            },
            _ => {}
        }
    }
    if pnode.kind.is(NodeKind.Name) {
        let n_slot: usize? = if let present(nf) = expressions.expression(pat_id), let present(Binding.Local(s)) = nf.binding {
            present(s)
        } else if let present(sid) = scope_node {
            let sp = read source.bytes.as_slice()[at.begin as usize..at.end as usize]
            find_local_slot_in_subtree(source, parsed, expressions, builder, sid, sp, at.end)
        } else { none }
        if let present(slot) = n_slot {
            let stored = if value.root.is_none() && expressions.local_is_addressed(slot) && builder.types.stored_type(value.value_type).is_none() && builder.types.as_place(value.value_type).is_present() {
                try builder.address(value, at)
                try builder.pop_value(at)
            } else if value.root.is_none() && !expressions.local_is_addressed(slot) && builder.types.stored_type(value.value_type).is_present() && !builder.types.is_read_place(value.value_type) {
                try builder.load(value, at)
            } else { value }
            try builder.bind(expressions, slot, stored, at)
            return
        }
    }
    if pnode.kind.is(NodeKind.PatternRange) {
        let scalar_v = if let present((_, _)) = builder.types.scalar_place(value.value_type) {
            try builder.load(value, at)
        } else { value }
        if let present(sc) = scalar_v.value_type.scalar(), pnode.children.end - pnode.children.begin == 2u32 {
            let lo_id = child(parsed, pnode, 0usize)
            let hi_id = child(parsed, pnode, 1usize)
            let present(lo_bits) = scalar_pattern_bits(source, parsed, expressions, lo_id, sc) else {
                throw LoweringError.Inconsistent(at)
            }
            let present(hi_bits) = scalar_pattern_bits(source, parsed, expressions, hi_id, sc) else {
                throw LoweringError.Inconsistent(at)
            }
            let inclusive = if let present(Operator.InclusiveRange) = optional_operator(source, pnode) { true } else { false }
            builder.emit(Operation.Integer(sc, lo_bits), sc, at)
            let lo_val = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.GreaterEqual, sc, scalar_v.slot, lo_val.slot), Scalar.Bool, at)
            let ge = try builder.pop_value(at)
            builder.emit(Operation.Integer(sc, hi_bits), sc, at)
            let hi_val = try builder.pop_value(at)
            let hi_cmp = if inclusive { Comparison.LessEqual } else { Comparison.Less }
            builder.emit(Operation.Compare(hi_cmp, sc, scalar_v.slot, hi_val.slot), Scalar.Bool, at)
            let le = try builder.pop_value(at)
            builder.emit(Operation.Bitwise(Bitwise.And, Scalar.Bool, ge.slot, le.slot), Scalar.Bool, at)
            let cond = try builder.pop_value(at)
            let yes_blk = builder.continuation(none, at)
            let yes_e = builder.edge(yes_blk)
            let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
            builder.close(Terminator.Branch(cond.slot, take yes_e, take no_e))
            builder.enter(yes_blk)
            return
        }
    }
    if pnode.kind.is(NodeKind.Boolean) {
        let scalar_v = if let present((_, _)) = builder.types.scalar_place(value.value_type) {
            try builder.load(value, at)
        } else { value }
        if scalar_v.value_type.is_scalar(Scalar.Bool) {
            let bval = source.bytes[at.begin as usize] == b't'
            builder.emit(Operation.Boolean(bval), Scalar.Bool, at)
            let lit = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, scalar_v.slot, lit.slot), Scalar.Bool, at)
            let cond = try builder.pop_value(at)
            let yes_blk = builder.continuation(none, at)
            let yes_e = builder.edge(yes_blk)
            let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
            builder.close(Terminator.Branch(cond.slot, take yes_e, take no_e))
            builder.enter(yes_blk)
            return
        }
    }
    if pnode.kind.is(NodeKind.Integer) || pnode.kind.is(NodeKind.Character) || pnode.kind.is(NodeKind.Byte) || pnode.kind.is(NodeKind.PatternLiteral) || pnode.kind.is(NodeKind.Unary) {
        let scalar_v = if let present((_, _)) = builder.types.scalar_place(value.value_type) {
            try builder.load(value, at)
        } else { value }
        if let present(sc) = scalar_v.value_type.scalar(),
            let present(bits) = scalar_pattern_bits(source, parsed, expressions, pat_id, sc) {
            let literal = if sc.is(Scalar.Bool) { Operation.Boolean(bits != 0u128) }
                else { Operation.Integer(sc, bits) }
            builder.emit(literal, sc, at)
            let lit = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, sc, scalar_v.slot, lit.slot), Scalar.Bool, at)
            let cond = try builder.pop_value(at)
            let yes_blk = builder.continuation(none, at)
            let yes_e = builder.edge(yes_blk)
            let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
            builder.close(Terminator.Branch(cond.slot, take yes_e, take no_e))
            builder.enter(yes_blk)
            return
        }
    }
    if pnode.kind.is(NodeKind.PatternVariant) || pnode.kind.is(NodeKind.None) {
        if let present(access) = builder.types.byte_slice_pointer_of(value.value_type) {
            let is_none_pat = pnode.kind.is(NodeKind.None) || (pnode.children.end - pnode.children.begin == 1u32)
            let ptr_ty = nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
            let ptr_dt = builder.types.thin_pointer(ptr_ty)
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, value.slot)), ptr_dt, at)
            let raw_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, at)
            let null_ptr = try builder.pop_value(at)
            builder.emit(Operation.PointerEqual(is_none_pat, raw_ptr.slot, null_ptr.slot), Scalar.Bool, at)
            let cond = try builder.pop_value(at)
            let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
            if is_none_pat {
                let yes_blk = builder.continuation(none, at)
                let yes_e = builder.edge(yes_blk)
                builder.close(Terminator.Branch(cond.slot, take yes_e, take no_e))
                builder.enter(yes_blk)
                return
            }
            let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            let yes_blk = builder.continuation(none, at, false, alloc.vec.from_array([slice_ty]))
            builder.emit_value(Operation.RawToByteSlice(value.slot), slice_ty, at)
            let view_v = try builder.pop_value(at)
            let base_e = builder.edge(yes_blk)
            var full = alloc.vec.from_array([view_v.slot])
            for ex in base_e.arguments.as_slice() { full.push(ex) }
            builder.close(Terminator.Branch(cond.slot, Edge(yes_blk, take full), take no_e))
            builder.enter(yes_blk, 1usize)
            let inner = try builder.pop_value(at)
            if pnode.children.end - pnode.children.begin >= 2u32 {
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), inner, missed_blk, mark, scope_node)
            }
            return
        }
        if let present(payload) = builder.types.optional_payload_of(value.value_type) {
            let pay_ty = builder.types.copy_value_type(payload)
            let is_none_pat = pnode.kind.is(NodeKind.None) || (pnode.children.end - pnode.children.begin == 1u32)
            if value.root.is_present(), missed_blk.is_present() {
                try lower_owned_optional_pattern(mut builder, source, parsed, expressions, checked, pat_id, value, payload, none, missed_blk, mark, scope_node)
                return
            }
            if is_none_pat {
                let no_blk = builder.continuation(none, at)
                let no_e = builder.edge(no_blk)
                if let present(src_root) = value.root {
                    let dest = builder.new_root(pay_ty)
                    let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                    let yes_drop = builder.continuation(none, at)
                    let yes_e = builder.edge(yes_drop)
                    builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take yes_e, take no_e))
                    builder.enter(yes_drop)
                    builder.drop_value(dest, at)
                    let miss_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                    builder.close(Terminator.Jump(take miss_e))
                } else {
                    let yes_drop = builder.continuation(present(pay_ty), at)
                    let yes_e = builder.edge(yes_drop)
                    builder.close(Terminator.SwitchOptional(payload, value.slot, take yes_e, take no_e))
                    builder.enter(yes_drop)
                    let _ = try builder.pop_value(at)
                    let miss_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                    builder.close(Terminator.Jump(take miss_e))
                }
                builder.enter(no_blk)
                return
            }
            if pnode.children.end - pnode.children.begin >= 2u32 {
                let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                if let present(src_root) = value.root {
                    let dest = builder.new_root(pay_ty)
                    let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                    let yes_blk = builder.continuation(none, at)
                    let yes_e = builder.edge(yes_blk)
                    builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take yes_e, take no_e))
                    builder.enter(yes_blk)
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), dest, missed_blk, mark, scope_node)
                } else {
                    let yes_blk = builder.continuation(present(pay_ty), at)
                    let yes_e = builder.edge(yes_blk)
                    builder.close(Terminator.SwitchOptional(payload, value.slot, take yes_e, take no_e))
                    builder.enter(yes_blk)
                    let inner = try builder.pop_value(at)
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), inner, missed_blk, mark, scope_node)
                }
                return
            }
        }
        if let present(outcome) = builder.types.outcome_of(value.value_type), pnode.children.end - pnode.children.begin >= 2u32 {
            let tag = parsed.nodes[child(parsed, pnode, 0usize).index as usize].span
            let is_err = read source.bytes.as_slice()[tag.begin as usize..tag.end as usize] == b"failure"
            let ok_ty = builder.types.effect_value_type(outcome.ok)
            let err_ty = builder.types.effect_value_type(outcome.err)
            let want_ty = if is_err { err_ty } else { ok_ty }
            let drop_ty = if is_err { ok_ty } else { err_ty }
            if let present(src_root) = value.root {
                let ok_root = if owns_value(checked, builder.types, ok_ty) { builder.new_root(ok_ty).root } else { none }
                let err_root = if owns_value(checked, builder.types, err_ty) { builder.new_root(err_ty).root } else { none }
                let want_root = if is_err { err_root } else { ok_root }
                let drop_root = if is_err { ok_root } else { err_root }
                let yes_blk = builder.continuation(if want_root.is_present() { none } else { present(want_ty) }, at)
                let drop_blk = builder.continuation(if drop_root.is_present() { none } else { present(drop_ty) }, at)
                let yes_e = builder.edge(yes_blk)
                let drop_e = builder.edge(drop_blk)
                if is_err {
                    builder.close(Terminator.SwitchOwnedOutcome(outcome, src_root, ok_root, err_root, take drop_e, take yes_e))
                } else {
                    builder.close(Terminator.SwitchOwnedOutcome(outcome, src_root, ok_root, err_root, take yes_e, take drop_e))
                }
                builder.enter(drop_blk)
                if let present(dr) = drop_root { builder.drop_value(Value(0usize, drop_ty, present(dr)), at) }
                else { let _ = try builder.pop_value(at) }
                let miss_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                builder.close(Terminator.Jump(take miss_e))
                builder.enter(yes_blk)
                let inner = if let present(wr) = want_root { Value(0usize, want_ty, present(wr)) } else { try builder.pop_value(at) }
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), inner, missed_blk, mark, scope_node)
            } else {
                let yes_blk = builder.continuation(present(want_ty), at)
                let drop_blk = builder.continuation(present(drop_ty), at)
                let yes_e = builder.edge(yes_blk)
                let drop_e = builder.edge(drop_blk)
                if is_err {
                    builder.close(Terminator.SwitchOutcome(outcome, value.slot, take drop_e, take yes_e))
                } else {
                    builder.close(Terminator.SwitchOutcome(outcome, value.slot, take yes_e, take drop_e))
                }
                builder.enter(drop_blk)
                let _ = try builder.pop_value(at)
                let miss_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                builder.close(Terminator.Jump(take miss_e))
                builder.enter(yes_blk)
                let inner = try builder.pop_value(at)
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), inner, missed_blk, mark, scope_node)
            }
            return
        }
        let enum_owner: EnumId? = builder.types.enumeration_or_read_place(value.value_type)
        if let present(owner) = enum_owner, let present((ordinal, first)) = resolve_pattern_variant(source, parsed, checked, owner, pnode) {
            let end = pnode.children.end
            let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
            let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
            if vtypes.is_empty() {
                let bits = checked[owner.module_index].enumerations[owner.index].variants[ordinal].discriminant_bits
                let subject = try builder.read_value(value, at)
                builder.emit(Operation.EnumTest(owner, bits, subject.slot), Scalar.Bool, at)
                let cond = try builder.pop_value(at)
                let yes_blk = builder.continuation(none, at)
                let yes_e = builder.edge(yes_blk)
                builder.close(Terminator.Branch(cond.slot, take yes_e, take no_e))
                builder.enter(yes_blk)
                return
            }
            if let present(_) = builder.types.read_enumeration_place(value.value_type) {
                var field_types = with_capacity<DataType>(vtypes.len())
                for fidx in 0usize..vtypes.len() {
                    let ft = vtypes[fidx]
                    field_types.push(if owns_value(checked, builder.types, ft) { builder.types.borrowed_field(ft) } else { ft })
                }
                let fcount = field_types.len()
                let rd_blk = builder.continuation(none, at, false, take field_types)
                let rd_yes = builder.edge(rd_blk)
                builder.close(Terminator.BranchReadVariant(owner, ordinal, value.slot, take rd_yes, take no_e))
                builder.enter(rd_blk, fcount)
                var popped = with_capacity<Value>(fcount)
                for _ in 0usize..fcount { popped.push(try builder.pop_value(at)) }
                popped.reverse()
                for pos in first..end {
                    let cid = parsed.children[pos as usize]
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, popped[(pos - first) as usize], missed_blk, mark, scope_node)
                }
                return
            }
            let inner_blk = builder.continuation(none, at)
            let yes_e = builder.edge(inner_blk)
            if let present(src_root) = value.root {
                var owned_fields = List<usize?>()
                for fidx in 0usize..vtypes.len() {
                    let fty = vtypes[fidx]
                    if owns_value(checked, builder.types, fty) { owned_fields.push(builder.new_root(fty).root) }
                    else { owned_fields.push(none); builder.blocks[inner_blk].parameters.push(fty) }
                }
                let saved_fields = owned_fields.as_slice().to_vec()
                builder.close(Terminator.BranchOwnedVariant(owner, ordinal, src_root, take owned_fields, take yes_e, take no_e))
                builder.enter(inner_blk)
                var popped_non_owned = List<Value>()
                for f in saved_fields.as_slice() {
                    if f.is_none() { popped_non_owned.push(try builder.pop_value(at)) }
                }
                popped_non_owned.reverse()
                var ni = 0usize
                for pos in first..end {
                    let off = (pos - first) as usize
                    let cid = parsed.children[pos as usize]
                    let fv = if let present(r) = saved_fields[off] { Value(0usize, builder.owned[r].value_type, present(r)) }
                        else { let v = popped_non_owned[ni]; ni += 1usize; v }
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
                }
            } else {
                for fidx in 0usize..vtypes.len() {
                    let vt = vtypes[fidx]
                    builder.blocks[inner_blk].parameters.push(vt)
                }
                builder.close(Terminator.BranchVariant(owner, ordinal, value.slot, take yes_e, take no_e))
                builder.enter(inner_blk)
                var popped = with_capacity<Value>(vtypes.len())
                for _ in 0usize..vtypes.len() { popped.push(try builder.pop_value(at)) }
                popped.reverse()
                for pos in first..end {
                    let cid = parsed.children[pos as usize]
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, popped[(pos - first) as usize], missed_blk, mark, scope_node)
                }
            }
            return
        }
    }
    if pnode.kind.is(NodeKind.PatternVariant), let present(prod_id) = builder.types.product_of(value.value_type) {
        let field_count = checked[prod_id.module_index].products[prod_id.index].fields.len()
        let total = (pnode.children.end - pnode.children.begin) as usize
        if total > field_count {
            let first = pnode.children.end - field_count as u32
            if let present(src_root) = value.root {
                let parts = try split_owned_product(mut builder, checked, prod_id, src_root, at)
                for fi in 0usize..field_count {
                    let cid = parsed.children[(first + fi as u32) as usize]
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, parts[fi], missed_blk, mark, scope_node)
                }
            } else {
                for fi in 0usize..field_count {
                    let cid = parsed.children[(first + fi as u32) as usize]
                    let ft = try field_data_type(mut builder.types, checked[prod_id.module_index].products[prod_id.index].fields[fi].field_type, at)
                    builder.emit_value(Operation.Project(prod_id, fi, value.slot), ft, at)
                    let fv = try builder.pop_value(at)
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
                }
            }
            return
        }
    }
    if value.root.is_present() { builder.drop_value(value, at) }
}

pub parent fn lower_tuple_pattern<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    id: NodeId, input: Value, missed_blk: usize? = none, mark: usize = 0usize, scope_node: NodeId? = none): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let (product, is_place) = if let present((p, _)) = builder.types.product_place(input.value_type) { (p, true) }
        else if let present(p) = builder.types.product_of(input.value_type) { (p, false) }
        // A tuple holding views (an iterator's `(read K from r, V)` item) is a region product value.
        else if let present((p, _)) = builder.types.region_product_of(input.value_type) { (p, false) }
        else { throw LoweringError.Inconsistent(item.span) }
    if let present(pattern) = expressions.expression(id) {
        let present(Binding.TuplePattern) = pattern.binding else { throw LoweringError.Inconsistent(item.span) }
        if let present(ty) = value_type(mut builder.types, pattern) {
            let in_ty = input.value_type
            let actual_ty = if let present(st) = builder.types.stored_type(in_ty) { st } else { in_ty }
            let same_region_product = if let present((tp, _)) = builder.types.region_product_of(ty),
                let present((ip, _)) = builder.types.region_product_of(in_ty) { tp.is(ip) } else { false }
            if !ty.is(actual_ty) && !ty.is(in_ty) && !same_region_product { throw LoweringError.Inconsistent(item.span) }
        }
    }
    if let present(source_root) = input.root {
        let parts = try split_owned_product(mut builder, checked, product, source_root, item.span)
        for position in item.children.begin..item.children.end {
            let index = (position - item.children.begin) as usize
            let element = parsed.children[position as usize]
            let condition = parsed.nodes[element.index as usize]
            let value = parts[index]
            if condition.kind.is(NodeKind.PatternWildcard) {
                builder.drop_value(value, condition.span)
                continue
            }
            if let present(field) = expressions.expression(element) {
                match field.binding {
                    present(Binding.Local(slot)) => {
                        let stored = if expressions.local_is_addressed(slot) && value.root.is_none() && builder.types.stored_type(value.value_type).is_none() && builder.types.as_place(value.value_type).is_present() {
                            try builder.address(value, condition.span)
                            try builder.pop_value(condition.span)
                        } else { value }
                        try builder.bind_maybe_split(expressions, checked, slot, stored, condition.span)
                        continue
                    },
                    present(Binding.TuplePattern) => {
                        try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, element, value, missed_blk, mark, scope_node)
                        continue
                    },
                    _ => {}
                }
            }
            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, element, value, missed_blk, mark, scope_node)
        }
        return
    }
    var proj_positions = List<u32>()
    var proj_vals = List<Value>()
    for position in item.children.begin..item.children.end {
        let index = (position - item.children.begin) as usize
        let element = parsed.children[position as usize]
        let condition = parsed.nodes[element.index as usize]
        if condition.kind.is(NodeKind.PatternWildcard) { continue }
        let elem_ty = if let present(field) = expressions.expression(element), let present(t) = value_type(mut builder.types, field) { t }
            else { try field_data_type(mut builder.types, checked[product.module_index].products[product.index].fields[index].field_type, condition.span) }
        let base_elem = if let present(st) = builder.types.stored_type(elem_ty) { st } else { elem_ty }
        if is_place {
            if owns_value(checked, builder.types, base_elem), let present(rp) = builder.types.as_read_place(base_elem) {
                builder.emit_value(Operation.ProjectStorage(product, index, input.slot), rp, condition.span)
            } else {
                builder.emit_value(Operation.LoadField(product, index, input.slot), base_elem, condition.span)
            }
        } else {
            builder.emit_value(Operation.Project(product, index, input.slot), elem_ty, condition.span)
        }
        let val = try builder.pop_value(condition.span)
        proj_positions.push(position)
        proj_vals.push(val)
    }
    let base_idx = builder.locals.len()
    for pi in 1usize..proj_vals.len() {
        let pv = proj_vals[pi]
        builder.locals.push(LocalValue(1000000000usize, pv))
    }
    for pi in 0usize..proj_positions.len() {
        let position = proj_positions[pi]
        let element = parsed.children[position as usize]
        let condition = parsed.nodes[element.index as usize]
        let value = if pi == 0usize { proj_vals[0usize] } else { builder.locals[base_idx + pi - 1usize].value }
        if let present(field) = expressions.expression(element) {
            match field.binding {
                present(Binding.Local(slot)) => {
                    let stored = if expressions.local_is_addressed(slot) && builder.types.stored_type(value.value_type).is_none() && builder.types.as_place(value.value_type).is_present() {
                        try builder.address(value, condition.span)
                        try builder.pop_value(condition.span)
                    } else { value }
                    try builder.bind_maybe_split(expressions, checked, slot, stored, condition.span)
                    continue
                },
                present(Binding.TuplePattern) => {
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, element, value, missed_blk, mark, scope_node)
                    continue
                },
                _ => {}
            }
        }
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, element, value, missed_blk, mark, scope_node)
    }
    if proj_vals.len() > 1usize {
        var new_locals = List<LocalValue>()
        for li in 0usize..builder.locals.len() {
            if li >= base_idx && li < base_idx + proj_vals.len() - 1usize { continue }
            let lv = builder.locals[li]
            new_locals.push(lv)
        }
        builder.locals = take new_locals
        for si in 0usize..builder.local_indices.len() { builder.local_indices[si] = none }
        for li in 0usize..builder.locals.len() {
            let lid = builder.locals[li].id
            if lid < builder.local_indices.len() { builder.local_indices[lid] = present(li) }
        }
    }
}
