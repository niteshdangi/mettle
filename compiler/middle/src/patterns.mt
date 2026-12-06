import alloc.vec.{ List, with_capacity }
import mettle_foundation.{ Diagnostics, Span }
import mettle_frontend.{ Binding, BodyFacts, CheckedModule, MutArgument, SourceFile }
import mettle_frontend as frontend
import mettle_ir.{ Comparison, Edge, ExtOp, Instruction, Operation, Terminator }
import mettle_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import mettle_types.{ DataType, EnumId, FieldType, Pointee, ProductId, Scalar, SliceBacking, SliceElement }
import super.{ Builder, LocalValue, LoweringError, Value, Work, child, find_local_slot_in_subtree, owns_value, value_type }

fn lower_let_else(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, id: NodeId, value: Value, at: Span, body_root: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let pattern_id = child(parsed, item, 0usize)
    let else_node = parsed.nodes[parsed.children[(item.children.end - 1u32) as usize].index as usize]
    let else_block = child(parsed, else_node, 0usize)
    if parsed.nodes[pattern_id.index as usize].kind.is(NodeKind.PatternOr) {
        let else_target = builder.continuation(none, else_node.span)
        let mark = builder.locals.len()
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pattern_id, value, present(else_target), mark, present(body_root))
        let after_match = builder.continuation(none, at)
        let to_after = builder.edge(after_match)
        builder.close(Terminator.Jump(take to_after))
        builder.work.push(Work.Unit(at))
        builder.work.push(Work.Enter(after_match))
        builder.work.push(Work.Evaluate(else_block))
        builder.work.push(Work.Enter(else_target))
        return
    }
    let present(pattern) = expressions.expression(pattern_id) else { throw LoweringError.Inconsistent(at) }
    match pattern.binding {
        present(Binding.TaggedPattern(_, _) | Binding.OptionalPattern(_)) => {
            let (alternate, binding_index) = match pattern.binding {
                present(Binding.TaggedPattern(alt, bi)) => (alt, bi),
                present(Binding.OptionalPattern(bi)) => (false, bi),
                _ => (false, none)
            }
            if let DataType.RawOptionalCell(prod) = value.value_type {
                let matched_block = if !alternate {
                    builder.continuation(none, at, false, alloc.vec.from_array([DataType.ReadProductPlace(prod)]))
                } else { builder.continuation(none, at) }
                let else_target = if alternate {
                    builder.continuation(none, else_node.span, false, alloc.vec.from_array([DataType.ReadProductPlace(prod)]))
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
            if let DataType.ByteSlicePointer(access) = value.value_type {
                let ptr_ty = mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
                builder.emit_value(Operation.Ext(ExtOp.make(25u8, DataType.Pointer(ptr_ty), value.slot)), DataType.Pointer(ptr_ty), at)
                let raw_ptr = try builder.pop_value(at)
                builder.emit_value(Operation.NullPointer(ptr_ty), DataType.Pointer(ptr_ty), at)
                let null_ptr = try builder.pop_value(at)
                builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, at)
                let is_non_null = try builder.pop_value(at)
                let matched_block = if !alternate {
                    builder.continuation(none, at, false, alloc.vec.from_array([DataType.BorrowedBytes]))
                } else { builder.continuation(none, at) }
                let else_target = builder.continuation(none, else_node.span)
                let else_edge = builder.edge(else_target)
                let matched_edge = if !alternate {
                    builder.emit_value(Operation.RawToByteSlice(value.slot), DataType.BorrowedBytes, at)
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
            let (positive, negative) = match value.value_type {
                DataType.Outcome(outcome) => (outcome.ok.value_type(), present(outcome.err.value_type())),
                DataType.Optional(payload) => (payload.value_type(), none),
                _ => throw LoweringError.Inconsistent(at)
            }
            let matched_payload = if alternate { negative } else { present(positive) }
            let unmatched_payload = if alternate { present(positive) } else { negative }
            let matched_root = if value.root.is_present(), let present(ty) = matched_payload, owns_value(checked, ty) { builder.new_root(ty).root } else { none }
            let else_root = if value.root.is_present(), let present(ty) = unmatched_payload, owns_value(checked, ty) { builder.new_root(ty).root } else { none }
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
            match value.value_type {
                DataType.Outcome(outcome) => {
                    if let present(root) = value.root {
                        builder.close(Terminator.SwitchOwnedOutcome(outcome, root, success_root, failure_root, take succeeded, take failed))
                    } else { builder.close(Terminator.SwitchOutcome(outcome, value.slot, take succeeded, take failed)) }
                },
                DataType.Optional(payload) => {
                    if let present(root) = value.root {
                        let present(destination) = success_root else { throw LoweringError.Inconsistent(at) }
                        builder.close(Terminator.SwitchOwnedOptional(payload, root, destination, take succeeded, take failed))
                    } else { builder.close(Terminator.SwitchOptional(payload, value.slot, take succeeded, take failed)) }
                },
                _ => throw LoweringError.Inconsistent(at)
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
            let end = parsed.nodes[pattern_id.index as usize].children.end
            if let present(source_root) = value.root {
                let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                var owned_fields = List<usize?>()
                for position in first..end {
                    let fidx = (position - first) as usize
                    let child_id = parsed.children[position as usize]
                    let ty = if fidx < vtypes.len() { vtypes[fidx] }
                        else if let present(field) = expressions.expression(child_id), let present(t) = value_type(field) { t }
                        else { throw LoweringError.Inconsistent(at) }
                    if owns_value(checked, ty) {
                        owned_fields.push(builder.new_root(ty).root)
                    } else {
                        owned_fields.push(none)
                        builder.blocks[matched_block].parameters.push(ty)
                    }
                }
                let saved_fields = owned_fields.as_slice().to_vec()
                builder.close(Terminator.BranchOwnedVariant(owner, ordinal, source_root, take owned_fields, take yes, take no))
                builder.work.push(Work.Unit(at))
                for position in first..end {
                    let offset = (position - first) as usize
                    let child_id = parsed.children[position as usize]
                    let field_at = parsed.nodes[child_id.index as usize].span
                    let present(field) = expressions.expression(child_id) else { throw LoweringError.Inconsistent(field_at) }
                    let slot = if let present(Binding.Local(slot)) = field.binding { present(slot) } else { none }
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
                var has_nested = false
                for position in first..end {
                    let child_id = parsed.children[position as usize]
                    let slot = if let present(field) = expressions.expression(child_id), let present(Binding.Local(s)) = field.binding { present(s) } else { none }
                    let cnode = parsed.nodes[child_id.index as usize]
                    if slot.is_none() && !cnode.kind.is(NodeKind.PatternWildcard) { has_nested = true; break }
                }
                if has_nested {
                    let mark = builder.locals.len()
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pattern_id, value, present(else_target), mark, present(body_root))
                    let after_match = builder.continuation(none, at)
                    let to_after = builder.edge(after_match)
                    builder.close(Terminator.Jump(take to_after))
                    builder.work.push(Work.Unit(at))
                    builder.work.push(Work.Enter(after_match))
                    builder.work.push(Work.Evaluate(else_block))
                    builder.work.push(Work.Enter(else_target))
                    return
                }
                let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                for position in first..end {
                    let fidx = (position - first) as usize
                    let child_id = parsed.children[position as usize]
                    let ty = if let present(field) = expressions.expression(child_id), let present(t) = value_type(field) { t }
                        else if fidx < vtypes.len() { vtypes[fidx] }
                        else { throw LoweringError.Inconsistent(at) }
                    builder.blocks[matched_block].parameters.push(ty)
                }
                builder.close(Terminator.BranchVariant(owner, ordinal, value.slot, take yes, take no))
                builder.work.push(Work.Unit(at))
                for position in first..end {
                    let child_id = parsed.children[position as usize]
                    let field_at = parsed.nodes[child_id.index as usize].span
                    let slot = if let present(field) = expressions.expression(child_id), let present(Binding.Local(s)) = field.binding { present(s) } else { none }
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
        _ => {
            let pnode = parsed.nodes[pattern_id.index as usize]
            if pnode.kind.is(NodeKind.PatternOr) {
                let matched_block = builder.continuation(none, at)
                let else_target = builder.continuation(none, else_node.span)
                builder.values.push(value)
                try dispatch_pattern(mut builder, parsed, expressions, checked, pattern_id, matched_block, else_target)
                builder.work.push(Work.Unit(at))
                builder.work.push(Work.Enter(matched_block))
                builder.work.push(Work.Evaluate(else_block))
                builder.work.push(Work.Enter(else_target))
                return
            }
            throw LoweringError.Inconsistent(at)
        }
    }
}

pub parent fn lower_pattern_work(mut builder: Builder, task: Work, read source: SourceFile,
    read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    read signature: frontend.Function): Unit throws LoweringError {
    match task {
        Work.BindPayload(id, at) => {
            let payload = try builder.pop_value(at)
            let stored = if expressions.local_is_addressed(id) && payload.value_type.stored_type().is_none() && payload.value_type.as_place().is_present() {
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
                present(Binding.Local(slot)) => {
                    let addressable = value.root.is_none() && value.value_type.as_place().is_present()
                    let stored = if expressions.local_is_addressed(slot) && addressable {
                        try builder.address(value, at)
                        try builder.pop_value(at)
                    } else { value }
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
        _ => { throw LoweringError.Inconsistent(Span(0, 0, 0)) }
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

pub parent fn dispatch_pattern(mut builder: Builder, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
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
            for pos in first..end {
                let fidx = (pos - first) as usize
                let fid = parsed.children[pos as usize]
                let fty = if let present(ff) = expressions.expression(fid), let present(t) = value_type(ff) { t }
                    else if fidx < variant_types.len() { variant_types[fidx] }
                    else { throw LoweringError.Inconsistent(at) }
                builder.blocks[accept].parameters.push(fty)
            }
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

pub parent fn lower_pattern_test(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    condition_id: NodeId, span: Span): Unit throws LoweringError {
    let saved_mark = builder.locals.len()
    let condition_node = parsed.nodes[condition_id.index as usize]
    let pattern = child(parsed, condition_node, 0usize)
    let item = parsed.nodes[pattern.index as usize]
    let input = try builder.pop_value(span)
    if let present(cond_fact) = expressions.expression(condition_id),
        let present(Binding.OptionalPattern(binding_index)) = cond_fact.binding {
        let DataType.Optional(payload) = input.value_type else { throw LoweringError.Inconsistent(span) }
        let joined = builder.continuation(present(DataType.Scalar(Scalar.Bool)), span)
        let matched = builder.continuation(present(payload.value_type()), span)
        let missed = builder.continuation(none, span)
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
            while builder.locals.len() > saved_mark { let _ = builder.locals.pop() }
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            let yes = builder.edge(joined)
            builder.close(Terminator.Jump(take yes))
        } else if item.children.end - item.children.begin >= 2u32 {
            let sub_id = child(parsed, item, 1usize)
            let sub_node = parsed.nodes[sub_id.index as usize]
            if sub_node.kind.is(NodeKind.PatternTuple) {
                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub_id, data)
                while builder.locals.len() > saved_mark { let _ = builder.locals.pop() }
                builder.emit(Operation.Boolean(true), Scalar.Bool, span)
                let yes = builder.edge(joined)
                builder.close(Terminator.Jump(take yes))
            } else if let present(sf) = expressions.expression(sub_id),
                let present(Binding.PayloadPattern(ordinal, first)) = sf.binding,
                let present(owner) = sf.enumeration {
                let sub_end = sub_node.children.end
                let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                let inner_ok = builder.continuation(none, sub_node.span)
                let yes_edge = builder.edge(inner_ok)
                for pp in first..sub_end {
                    let fidx = (pp - first) as usize
                    let cid = parsed.children[pp as usize]
                    let cty = if let present(cf) = expressions.expression(cid), let present(t) = value_type(cf) { t }
                        else if fidx < vtypes.len() { vtypes[fidx] }
                        else { throw LoweringError.Inconsistent(sub_node.span) }
                    builder.blocks[inner_ok].parameters.push(cty)
                }
                let inner_miss = builder.continuation(none, sub_node.span)
                let no_edge = builder.edge(inner_miss)
                builder.close(Terminator.BranchVariant(owner, ordinal, data.slot, take yes_edge, take no_edge))
                builder.enter(inner_miss)
                builder.emit(Operation.Boolean(false), Scalar.Bool, span)
                let jno = builder.edge(joined)
                builder.close(Terminator.Jump(take jno))
                builder.enter(inner_ok)
                var popped = with_capacity<Value>((sub_end - first) as usize)
                for _ in first..sub_end { popped.push(try builder.pop_value(sub_node.span)) }
                popped.reverse()
                builder.emit(Operation.Boolean(true), Scalar.Bool, span)
                let jyes = builder.edge(joined)
                builder.close(Terminator.Jump(take jyes))
            } else if let present(sf) = expressions.expression(sub_id),
                let present(Binding.PatternVariant(bits)) = sf.binding,
                let present(owner) = sf.enumeration {
                builder.emit(Operation.EnumTest(owner, bits, data.slot), Scalar.Bool, sub_node.span)
                let jres = builder.edge(joined)
                builder.close(Terminator.Jump(take jres))
            } else {
                builder.emit(Operation.Boolean(true), Scalar.Bool, span)
                let yes = builder.edge(joined)
                builder.close(Terminator.Jump(take yes))
            }
        } else {
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            let yes = builder.edge(joined)
            builder.close(Terminator.Jump(take yes))
        }
        builder.enter(joined)
        return
    }
    let count = pattern_count(item)
    for index in 0u32..count {
        let id = pattern_alternative(parsed, pattern, item, index)
        if parsed.nodes[id.index as usize].kind.is(NodeKind.PatternWildcard) {
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            return
        }
    }
    if count == 1u32 {
        if let present(pf) = expressions.expression(pattern),
            let present(Binding.PayloadPattern(ordinal, first)) = pf.binding,
            let present(owner) = pf.enumeration, input.root.is_none() {
            let p_end = item.children.end
            let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
            let joined = builder.continuation(present(DataType.Scalar(Scalar.Bool)), span)
            let matched = builder.continuation(none, span)
            let yes_edge = builder.edge(matched)
            for pp in first..p_end {
                let fidx = (pp - first) as usize
                let cid = parsed.children[pp as usize]
                let cty = if let present(cf) = expressions.expression(cid), let present(t) = value_type(cf) { t }
                    else if fidx < vtypes.len() { vtypes[fidx] }
                    else { throw LoweringError.Inconsistent(span) }
                builder.blocks[matched].parameters.push(cty)
            }
            let missed = builder.continuation(none, span)
            let no_edge = builder.edge(missed)
            builder.close(Terminator.BranchVariant(owner, ordinal, input.slot, take yes_edge, take no_edge))
            builder.enter(missed)
            builder.emit(Operation.Boolean(false), Scalar.Bool, span)
            let jno = builder.edge(joined)
            builder.close(Terminator.Jump(take jno))
            builder.enter(matched)
            for _ in first..p_end { let _ = try builder.pop_value(span) }
            builder.emit(Operation.Boolean(true), Scalar.Bool, span)
            let jyes = builder.edge(joined)
            builder.close(Terminator.Jump(take jyes))
            builder.enter(joined)
            return
        }
        builder.emit(try enum_test(expressions, pattern, input.slot, span), Scalar.Bool, span)
        return
    }
    let joined = builder.continuation(present(DataType.Scalar(Scalar.Bool)), span)
    let matched = builder.continuation(none, span)
    builder.values.push(input)
    let missed = builder.continuation(none, span)
    try dispatch_pattern(mut builder, parsed, expressions, checked, pattern, matched, missed)
    builder.enter(missed)
    let _ = try builder.pop_value(span)
    builder.emit(Operation.Boolean(false), Scalar.Bool, span)
    let no = builder.edge(joined)
    builder.close(Terminator.Jump(take no))
    builder.enter(matched)
    builder.emit(Operation.Boolean(true), Scalar.Bool, span)
    let yes = builder.edge(joined)
    builder.close(Terminator.Jump(take yes))
    builder.enter(joined)
}

pub parent fn field_data_type(field: FieldType, span: Span): DataType throws LoweringError {
    match field {
        FieldType.Scalar(scalar) => DataType.Scalar(scalar),
        FieldType.Array(array) => DataType.Array(array),
        FieldType.Product(target) => DataType.Product(target),
        FieldType.Enumeration(target) => DataType.Enumeration(target),
        FieldType.StaticBytes => DataType.StaticBytes,
        FieldType.StaticText => DataType.StaticText,
        FieldType.RegionSlice(pointee, 0usize) => {
            let present(element) = SliceElement.from_pointee(pointee) else { throw LoweringError.Inconsistent(span) }
            SliceBacking.Anonymous.view(element)
        },
        FieldType.Optional(payload) => DataType.Optional(payload),
        FieldType.Outcome(outcome) => DataType.Outcome(outcome),
        FieldType.Callable(id) => DataType.Callable(id),
        FieldType.ByteSlicePointer(access) => DataType.ByteSlicePointer(access),
        FieldType.ThinPointer(access, pointee) => DataType.Pointer(mettle_types.ThinPointer(access, pointee)),
        _ => { throw LoweringError.Inconsistent(span) }
    }
}

pub parent fn split_owned_product(mut builder: Builder, read checked: List<CheckedModule>, product: ProductId,
    source_root: usize, span: Span): List<Value> throws LoweringError {
    let fields = read checked[product.module_index].products[product.index].fields
    var types = with_capacity<DataType>(fields.len())
    var needs_borrow = false
    for field in fields.as_slice() {
        let ty = try field_data_type(field.field_type, span)
        if !owns_value(checked, ty) { needs_borrow = true }
        types.push(ty)
    }
    let borrowed = if needs_borrow {
        builder.emit_value(Operation.BorrowOwned(source_root, false), DataType.ReadProductPlace(product), span)
        present((try builder.pop_value(span)).slot)
    } else { none }
    var results = with_capacity<Value>(types.len())
    var destinations = with_capacity<usize?>(types.len())
    for index in 0usize..types.len() {
        let ty = types[index]
        if owns_value(checked, ty) {
            let dest = builder.new_root(ty)
            let dest_root = dest.root
            destinations.push(dest_root)
            results.push(dest)
        } else {
            let present(place) = borrowed else { throw LoweringError.Inconsistent(span) }
            builder.emit_value(Operation.LoadField(product, index, place), ty, span)
            let loaded = try builder.pop_value(span)
            destinations.push(none)
            results.push(loaded)
        }
    }
    builder.blocks[builder.current].instructions.push(Instruction(Operation.SplitOwned(product, source_root, take destinations), span))
    results
}

pub parent fn nested_miss_edge(mut builder: Builder, missed_blk: usize?, mark: usize, at: Span): Edge {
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

pub parent fn collect_pattern_bindings(read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    pat_id: NodeId, mut slots: List<usize>, mut types: List<DataType>, read_mode: bool,
    scope_node: NodeId? = none, expected_ty: DataType? = none): Unit {
    let pnode = parsed.nodes[pat_id.index as usize]
    if pnode.kind.is(NodeKind.PatternWildcard) { return }
    if pnode.kind.is(NodeKind.PatternOr) {
        if pnode.children.end > pnode.children.begin {
            collect_pattern_bindings(source, parsed, expressions, checked, child(parsed, pnode, 0usize), mut slots, mut types, read_mode, scope_node, expected_ty)
        }
        return
    }
    if let present(pf) = expressions.expression(pat_id) {
        match pf.binding {
            present(Binding.Local(slot)) => {
                let ty_opt = if let present(t) = value_type(pf) { present(t) } else { expected_ty }
                if let present(ty) = ty_opt {
                    var seen = false
                    for s in slots.as_slice() { if s == slot { seen = true; break } }
                    if !seen {
                        let stored_ty = if read_mode && owns_value(checked, ty) { ty.as_read_place().or(ty) } else { ty }
                        slots.push(slot)
                        types.push(stored_ty)
                    }
                }
                return
            },
            present(Binding.OptionalPattern(present(slot))) | present(Binding.TaggedPattern(_, present(slot))) => {
                let ty = if let present(DataType.Optional(payload)) = value_type(pf) {
                    payload.value_type()
                } else if let present(DataType.Outcome(outcome)) = value_type(pf) {
                    if let present(Binding.TaggedPattern(true, _)) = pf.binding { outcome.err.value_type() } else { outcome.ok.value_type() }
                } else if let present(t) = value_type(pf) { t }
                else if let present(DataType.Optional(payload)) = expected_ty { payload.value_type() }
                else if let present(DataType.Outcome(outcome)) = expected_ty {
                    if let present(Binding.TaggedPattern(true, _)) = pf.binding { outcome.err.value_type() } else { outcome.ok.value_type() }
                } else if let present(t) = expected_ty { t } else { return }
                var seen = false
                for s in slots.as_slice() { if s == slot { seen = true; break } }
                if !seen {
                    let stored_ty = if read_mode && owns_value(checked, ty) { ty.as_read_place().or(ty) } else { ty }
                    slots.push(slot)
                    types.push(stored_ty)
                }
                return
            },
            present(Binding.OptionalPattern(none)) | present(Binding.TaggedPattern(_, none)) => {
                if pnode.children.end - pnode.children.begin >= 2u32 {
                    let sub_ty: DataType? = if let present(DataType.Optional(payload)) = expected_ty { present(payload.value_type()) }
                        else if let present(DataType.Outcome(outcome)) = expected_ty {
                            if let present(Binding.TaggedPattern(true, _)) = pf.binding { present(outcome.err.value_type()) } else { present(outcome.ok.value_type()) }
                        } else if let present(DataType.ByteSlicePointer(_)) = expected_ty { present(DataType.BorrowedBytes) }
                        else { none }
                    collect_pattern_bindings(source, parsed, expressions, checked, child(parsed, pnode, 1usize), mut slots, mut types, read_mode, scope_node, sub_ty)
                }
                return
            },
            present(Binding.PayloadPattern(ordinal, first)) => {
                let end = pnode.children.end
                let vtypes_opt = if let present(owner) = pf.enumeration { present(owner) } else { none }
                for pos in first..end {
                    let cid = parsed.children[pos as usize]
                    let fidx = (pos - first) as usize
                    let fty: DataType? = if let present(owner) = vtypes_opt, fidx < checked[owner.module_index].enumerations[owner.index].variants[ordinal].types.len() {
                        present(checked[owner.module_index].enumerations[owner.index].variants[ordinal].types[fidx])
                    } else { none }
                    if let present(cf) = expressions.expression(cid), let present(Binding.Local(slot)) = cf.binding {
                        let ty_opt = if let present(t) = value_type(cf) { present(t) } else { fty }
                        if let present(ty) = ty_opt {
                            var seen = false
                            for s in slots.as_slice() { if s == slot { seen = true; break } }
                            if !seen {
                                let stored_ty = if read_mode && owns_value(checked, ty) { ty.as_read_place().or(ty) } else { ty }
                                slots.push(slot)
                                types.push(stored_ty)
                            }
                        }
                    } else {
                        collect_pattern_bindings(source, parsed, expressions, checked, cid, mut slots, mut types, read_mode, scope_node, fty)
                    }
                }
                return
            },
            present(Binding.TuplePattern) => {
                let prod_opt = if let present(DataType.Product(p)) = expected_ty { present(p) } else { none }
                for pos in pnode.children.begin..pnode.children.end {
                    let ci = (pos - pnode.children.begin) as usize
                    let cty: DataType? = if let present(p) = prod_opt, ci < checked[p.module_index].products[p.index].fields.len() {
                        match capture field_data_type(checked[p.module_index].products[p.index].fields[ci].field_type, pnode.span) {
                            success(dt) => present(dt),
                            failure(_) => none
                        }
                    } else { none }
                    collect_pattern_bindings(source, parsed, expressions, checked, parsed.children[pos as usize], mut slots, mut types, read_mode, scope_node, cty)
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
                let stored_ty = if read_mode && owns_value(checked, ty) { ty.as_read_place().or(ty) } else { ty }
                slots.push(slot)
                types.push(stored_ty)
            }
        }
        return
    }
    if pnode.kind.is(NodeKind.PatternVariant) {
        if let present(DataType.Optional(payload)) = expected_ty, pnode.children.end - pnode.children.begin >= 2u32 {
            collect_pattern_bindings(source, parsed, expressions, checked, child(parsed, pnode, 1usize), mut slots, mut types, read_mode, scope_node, present(payload.value_type()))
            return
        }
        if let present(DataType.Outcome(outcome)) = expected_ty, pnode.children.end - pnode.children.begin >= 2u32 {
            let tag = parsed.nodes[child(parsed, pnode, 0usize).index as usize].span
            let is_err = read source.bytes.as_slice()[tag.begin as usize..tag.end as usize] == b"failure"
            let inner_ty = if is_err { outcome.err.value_type() } else { outcome.ok.value_type() }
            collect_pattern_bindings(source, parsed, expressions, checked, child(parsed, pnode, 1usize), mut slots, mut types, read_mode, scope_node, present(inner_ty))
            return
        }
        if let present(DataType.ByteSlicePointer(_)) = expected_ty, pnode.children.end - pnode.children.begin >= 2u32 {
            collect_pattern_bindings(source, parsed, expressions, checked, child(parsed, pnode, 1usize), mut slots, mut types, read_mode, scope_node, present(DataType.BorrowedBytes))
            return
        }
        let enum_owner: EnumId? = match expected_ty {
            present(DataType.Enumeration(o)) | present(DataType.ReadEnumPlace(o)) => present(o),
            _ => none
        }
        if let present(owner) = enum_owner, let present((ord, first)) = resolve_pattern_variant(source, parsed, checked, owner, pnode) {
            let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ord].types
            for pos in first..pnode.children.end {
                let fidx = (pos - first) as usize
                let fty = if fidx < vtypes.len() { present(vtypes[fidx]) } else { none }
                collect_pattern_bindings(source, parsed, expressions, checked, parsed.children[pos as usize], mut slots, mut types, read_mode, scope_node, fty)
            }
            return
        }
        for pos in pnode.children.begin..pnode.children.end {
            collect_pattern_bindings(source, parsed, expressions, checked, parsed.children[pos as usize], mut slots, mut types, read_mode, scope_node, none)
        }
        return
    }
    if pnode.kind.is(NodeKind.PatternTuple) {
        let prod_opt = if let present(DataType.Product(p)) = expected_ty { present(p) } else { none }
        for pos in pnode.children.begin..pnode.children.end {
            let ci = (pos - pnode.children.begin) as usize
            let cty: DataType? = if let present(p) = prod_opt, ci < checked[p.module_index].products[p.index].fields.len() {
                match capture field_data_type(checked[p.module_index].products[p.index].fields[ci].field_type, pnode.span) {
                    success(dt) => present(dt),
                    failure(_) => none
                }
            } else { none }
            collect_pattern_bindings(source, parsed, expressions, checked, parsed.children[pos as usize], mut slots, mut types, read_mode, scope_node, cty)
        }
    }
}

pub parent fn lower_nested_pattern(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, pat_id: NodeId, value: Value, missed_blk: usize?, mark: usize,
    scope_node: NodeId? = none): Unit throws LoweringError {
    let pnode = parsed.nodes[pat_id.index as usize]
    let at = pnode.span
    if pnode.kind.is(NodeKind.PatternWildcard) {
        if value.root.is_present() { builder.drop_value(value, at) }
        return
    }
    if pnode.kind.is(NodeKind.PatternOr) {
        let sub_n = pattern_count(pnode)
        let read_mode = value.value_type.is_read_place()
        var or_slots = List<usize>()
        var or_types = List<DataType>()
        collect_pattern_bindings(source, parsed, expressions, checked, pat_id, mut or_slots, mut or_types, read_mode, scope_node, present(value.value_type))
        let inner_mark = builder.locals.len()
        var param_types = List<DataType>()
        var param_slots = List<usize>()
        var owned_roots = List<(usize, usize)>()
        for bi in 0usize..or_slots.len() {
            let ty = or_types[bi]
            if !read_mode && owns_value(checked, ty) {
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
                let stored = if bv.root.is_none() && expressions.local_is_addressed(param_slots[bi]) && bv.value_type.stored_type().is_none() && bv.value_type.as_place().is_present() {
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
                let stored = if value.root.is_none() && expressions.local_is_addressed(slot) && value.value_type.stored_type().is_none() && value.value_type.as_place().is_present() {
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
                if let DataType.ByteSlicePointer(access) = value.value_type {
                    let ptr_ty = mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
                    builder.emit_value(Operation.Ext(ExtOp.make(25u8, DataType.Pointer(ptr_ty), value.slot)), DataType.Pointer(ptr_ty), at)
                    let raw_ptr = try builder.pop_value(at)
                    builder.emit_value(Operation.NullPointer(ptr_ty), DataType.Pointer(ptr_ty), at)
                    let null_ptr = try builder.pop_value(at)
                    builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, at)
                    let is_non_null = try builder.pop_value(at)
                    let yes_blk = builder.continuation(none, at, false, alloc.vec.from_array([DataType.BorrowedBytes]))
                    let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                    builder.emit_value(Operation.RawToByteSlice(value.slot), DataType.BorrowedBytes, at)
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
                let DataType.Optional(payload) = value.value_type else { throw LoweringError.Inconsistent(at) }
                let pay_ty = payload.value_type()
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
                if let DataType.Optional(payload) = value.value_type {
                    let pay_ty = payload.value_type()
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
                let end = pnode.children.end
                let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
                if let DataType.ReadEnumPlace(_) = value.value_type {
                    var field_types = with_capacity<DataType>((end - first) as usize)
                    for pos in first..end {
                        let fidx = (pos - first) as usize
                        let cid = parsed.children[pos as usize]
                        let fty = if fidx < vtypes.len() {
                            let ft = vtypes[fidx]
                            if owns_value(checked, ft) { ft.as_read_place().or(ft) } else { ft }
                        } else if let present(cf) = expressions.expression(cid), let present(t) = value_type(cf) {
                            if owns_value(checked, t) { t.as_read_place().or(t) } else { t }
                        } else { throw LoweringError.Inconsistent(at) }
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
                    for pos in first..end {
                        let off = (pos - first) as usize
                        let cid = parsed.children[pos as usize]
                        let fv = if off == 0usize { popped[0usize] } else {
                            let v = builder.locals[base_idx + off - 1usize].value
                            builder.locals[base_idx + off - 1usize].value.root = none
                            v
                        }
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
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
                    for pos in first..end {
                        let fidx = (pos - first) as usize
                        let cid = parsed.children[pos as usize]
                        if fidx < vtypes.len() && owns_value(checked, vtypes[fidx]),
                            let present(cf) = expressions.expression(cid),
                            let present(t) = value_type(cf), !owns_value(checked, t) {
                            any_borrowed = true
                            break
                        }
                    }
                    if any_borrowed {
                        builder.emit_value(Operation.BorrowOwned(src_root, false), DataType.ReadEnumPlace(owner), at)
                        let borrowed_enum = try builder.pop_value(at)
                        var field_types = with_capacity<DataType>((end - first) as usize)
                        for pos in first..end {
                            let fidx = (pos - first) as usize
                            let cid = parsed.children[pos as usize]
                            let fty = if fidx < vtypes.len() {
                                let ft = vtypes[fidx]
                                if owns_value(checked, ft) { ft.as_read_place().or(ft) } else { ft }
                            } else if let present(cf) = expressions.expression(cid), let present(t) = value_type(cf) {
                                if owns_value(checked, t) { t.as_read_place().or(t) } else { t }
                            } else { throw LoweringError.Inconsistent(at) }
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
                        for pos in first..end {
                            let off = (pos - first) as usize
                            let cid = parsed.children[pos as usize]
                            let fv = if off == 0usize { popped[0usize] } else {
                                let v = builder.locals[base_idx + off - 1usize].value
                                builder.locals[base_idx + off - 1usize].value.root = none
                                v
                            }
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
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
                    for pos in first..end {
                        let fidx = (pos - first) as usize
                        let cid = parsed.children[pos as usize]
                        let fty = if fidx < vtypes.len() { vtypes[fidx] }
                            else if let present(cf) = expressions.expression(cid), let present(t) = value_type(cf) { t }
                            else { throw LoweringError.Inconsistent(at) }
                        if owns_value(checked, fty) { owned_fields.push(builder.new_root(fty).root) }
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
                    var all_vals = with_capacity<Value>((end - first) as usize)
                    var ni = 0usize
                    for off in 0usize..saved_fields.len() {
                        if let present(r) = saved_fields[off] { all_vals.push(Value(0usize, builder.owned[r].value_type, present(r))) }
                        else { let v = popped_non_owned[ni]; all_vals.push(v); ni += 1usize }
                    }
                    let base_idx = builder.locals.len()
                    for pi in 1usize..all_vals.len() { let av = all_vals[pi]; builder.locals.push(LocalValue(1000000000usize, av)) }
                    for pos in first..end {
                        let off = (pos - first) as usize
                        let cid = parsed.children[pos as usize]
                        let fv = if off == 0usize { all_vals[0usize] } else {
                            let v = builder.locals[base_idx + off - 1usize].value
                            builder.locals[base_idx + off - 1usize].value.root = none
                            v
                        }
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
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
                    for pos in first..end {
                        let fidx = (pos - first) as usize
                        let cid = parsed.children[pos as usize]
                        let fty = if let present(cf) = expressions.expression(cid), let present(t) = value_type(cf) { t }
                            else if fidx < vtypes.len() { vtypes[fidx] }
                            else { throw LoweringError.Inconsistent(at) }
                        builder.blocks[inner_blk].parameters.push(fty)
                    }
                    builder.close(Terminator.BranchVariant(owner, ordinal, value.slot, take yes_e, take no_e))
                    builder.enter(inner_blk)
                    let fcount = (end - first) as usize
                    var popped = with_capacity<Value>(fcount)
                    for _ in first..end { popped.push(try builder.pop_value(at)) }
                    popped.reverse()
                    let base_idx = builder.locals.len()
                    for pi in 1usize..fcount { builder.locals.push(LocalValue(1000000000usize, popped[pi])) }
                    for pos in first..end {
                        let off = (pos - first) as usize
                        let cid = parsed.children[pos as usize]
                        let fv = if off == 0usize { popped[0usize] } else {
                            let v = builder.locals[base_idx + off - 1usize].value
                            builder.locals[base_idx + off - 1usize].value.root = none
                            v
                        }
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, missed_blk, mark, scope_node)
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
    if pnode.kind.is(NodeKind.Name), let present(sid) = scope_node {
        let sp = read source.bytes.as_slice()[at.begin as usize..at.end as usize]
        if let present(slot) = find_local_slot_in_subtree(source, parsed, expressions, builder, sid, sp, at.end) {
            let stored = if value.root.is_none() && expressions.local_is_addressed(slot) && value.value_type.stored_type().is_none() && value.value_type.as_place().is_present() {
                try builder.address(value, at)
                try builder.pop_value(at)
            } else { value }
            try builder.bind(expressions, slot, stored, at)
            return
        }
    }
    if pnode.kind.is(NodeKind.Boolean), let DataType.Scalar(Scalar.Bool) = value.value_type {
        let bval = source.bytes[at.begin as usize] == b't'
        builder.emit(Operation.Boolean(bval), Scalar.Bool, at)
        let lit = try builder.pop_value(at)
        builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, value.slot, lit.slot), Scalar.Bool, at)
        let cond = try builder.pop_value(at)
        let yes_blk = builder.continuation(none, at)
        let yes_e = builder.edge(yes_blk)
        let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
        builder.close(Terminator.Branch(cond.slot, take yes_e, take no_e))
        builder.enter(yes_blk)
        return
    }
    if (pnode.kind.is(NodeKind.Integer) || pnode.kind.is(NodeKind.Character) || pnode.kind.is(NodeKind.Byte) || pnode.kind.is(NodeKind.PatternLiteral)),
        let DataType.Scalar(sc) = value.value_type {
        let lit_id = if pnode.kind.is(NodeKind.PatternLiteral) && pnode.children.end > pnode.children.begin { child(parsed, pnode, 0usize) } else { pat_id }
        if let present(lf) = expressions.expression(lit_id), let present(bits) = lf.integer {
            builder.emit(Operation.Integer(sc, bits), sc, at)
            let lit = try builder.pop_value(at)
            builder.emit(Operation.Compare(Comparison.Equal, sc, value.slot, lit.slot), Scalar.Bool, at)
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
        if let DataType.ByteSlicePointer(access) = value.value_type {
            let is_none_pat = pnode.kind.is(NodeKind.None) || (pnode.children.end - pnode.children.begin == 1u32)
            let ptr_ty = mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, DataType.Pointer(ptr_ty), value.slot)), DataType.Pointer(ptr_ty), at)
            let raw_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.NullPointer(ptr_ty), DataType.Pointer(ptr_ty), at)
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
            let yes_blk = builder.continuation(none, at, false, alloc.vec.from_array([DataType.BorrowedBytes]))
            builder.emit_value(Operation.RawToByteSlice(value.slot), DataType.BorrowedBytes, at)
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
        if let DataType.Optional(payload) = value.value_type {
            let pay_ty = payload.value_type()
            let is_none_pat = pnode.kind.is(NodeKind.None) || (pnode.children.end - pnode.children.begin == 1u32)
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
        if let DataType.Outcome(outcome) = value.value_type, pnode.children.end - pnode.children.begin >= 2u32 {
            let tag = parsed.nodes[child(parsed, pnode, 0usize).index as usize].span
            let is_err = read source.bytes.as_slice()[tag.begin as usize..tag.end as usize] == b"failure"
            let ok_ty = outcome.ok.value_type()
            let err_ty = outcome.err.value_type()
            let want_ty = if is_err { err_ty } else { ok_ty }
            let drop_ty = if is_err { ok_ty } else { err_ty }
            if let present(src_root) = value.root {
                let ok_root = if owns_value(checked, ok_ty) { builder.new_root(ok_ty).root } else { none }
                let err_root = if owns_value(checked, err_ty) { builder.new_root(err_ty).root } else { none }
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
        let enum_owner: EnumId? = match value.value_type {
            DataType.Enumeration(o) | DataType.ReadEnumPlace(o) => present(o),
            _ => none
        }
        if let present(owner) = enum_owner, let present((ordinal, first)) = resolve_pattern_variant(source, parsed, checked, owner, pnode) {
            let end = pnode.children.end
            let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
            let no_e = nested_miss_edge(mut builder, missed_blk, mark, at)
            if vtypes.is_empty() {
                let bits = checked[owner.module_index].enumerations[owner.index].variants[ordinal].discriminant_bits
                builder.emit(Operation.EnumTest(owner, bits, value.slot), Scalar.Bool, at)
                let cond = try builder.pop_value(at)
                let yes_blk = builder.continuation(none, at)
                let yes_e = builder.edge(yes_blk)
                builder.close(Terminator.Branch(cond.slot, take yes_e, take no_e))
                builder.enter(yes_blk)
                return
            }
            if let DataType.ReadEnumPlace(_) = value.value_type {
                var field_types = with_capacity<DataType>(vtypes.len())
                for fidx in 0usize..vtypes.len() {
                    let ft = vtypes[fidx]
                    field_types.push(if owns_value(checked, ft) { ft.as_read_place().or(ft) } else { ft })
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
                    if owns_value(checked, fty) { owned_fields.push(builder.new_root(fty).root) }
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
    if pnode.kind.is(NodeKind.PatternVariant), let DataType.Product(prod_id) = value.value_type {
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
                    let ft = try field_data_type(checked[prod_id.module_index].products[prod_id.index].fields[fi].field_type, at)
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

pub parent fn lower_tuple_pattern(mut builder: Builder, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    id: NodeId, input: Value, missed_blk: usize? = none, mark: usize = 0usize, scope_node: NodeId? = none): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let (product, is_place) = match input.value_type {
        DataType.Product(p) => (p, false),
        DataType.ReadProductPlace(p) | DataType.ProductPlace(p) => (p, true),
        _ => throw LoweringError.Inconsistent(item.span)
    }
    if let present(pattern) = expressions.expression(id) {
        let present(Binding.TuplePattern) = pattern.binding else { throw LoweringError.Inconsistent(item.span) }
        if let present(ty) = value_type(pattern) {
            let in_ty = input.value_type
            let actual_ty = if let present(st) = in_ty.stored_type() { st } else { in_ty }
            if !ty.is(actual_ty) && !ty.is(in_ty) { throw LoweringError.Inconsistent(item.span) }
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
                        let stored = if expressions.local_is_addressed(slot) && value.root.is_none() && value.value_type.stored_type().is_none() && value.value_type.as_place().is_present() {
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
        let elem_ty = if let present(field) = expressions.expression(element), let present(t) = value_type(field) { t }
            else { try field_data_type(checked[product.module_index].products[product.index].fields[index].field_type, condition.span) }
        let base_elem = if let present(st) = elem_ty.stored_type() { st } else { elem_ty }
        if is_place {
            if owns_value(checked, base_elem), let present(rp) = base_elem.as_read_place() {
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
                    let stored = if expressions.local_is_addressed(slot) && value.value_type.stored_type().is_none() && value.value_type.as_place().is_present() {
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
