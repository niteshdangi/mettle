import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile }
import nylon_frontend as frontend
import nylon_ir.{ Comparison, Edge, ExtOp, Instruction, Operation, StaticId, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ CopyPayload, DataType, EnumId, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.{ Builder, LocalValue, LoweringError, Operator, Value, Work, child, optional_operator, owns_value, value_type }
import super.places.{ storage_place }
import super.patterns.{ collect_pattern_bindings, dispatch_pattern, field_data_type, lower_nested_pattern, lower_tuple_pattern, nested_miss_edge, pattern_alternative, pattern_count, pattern_field_at, pattern_field_nodes, pattern_field_slot, pattern_field_target }

fn is_nested_subpattern(read parsed: Parsed, read expressions: BodyFacts, id: NodeId): bool {
    let id = pattern_field_target(parsed, id)
    let pnode = parsed.nodes[id.index as usize]
    let slot = if let present(field) = expressions.expression(id), let present(Binding.Local(s)) = field.binding { present(s) } else { none }
    slot.is_none() && !pnode.kind.is(NodeKind.PatternWildcard) &&
        (pnode.kind.is(NodeKind.PatternVariant) || pnode.kind.is(NodeKind.PatternTuple) || pnode.kind.is(NodeKind.PatternOr) ||
            pnode.kind.is(NodeKind.PatternRange) || pnode.kind.is(NodeKind.PatternAt) || pnode.kind.is(NodeKind.PatternArray) ||
            pnode.kind.is(NodeKind.None) || pnode.kind.is(NodeKind.Boolean) || pnode.kind.is(NodeKind.Integer) ||
            pnode.kind.is(NodeKind.Byte) || pnode.kind.is(NodeKind.Character) || pnode.kind.is(NodeKind.PatternLiteral) ||
            (if let present(field) = expressions.expression(id) {
                field.integer.is_present() || match field.binding {
                    present(Binding.PayloadPattern(_, _) | Binding.TuplePattern | Binding.OptionalPattern(_) | Binding.PatternVariant(_) | Binding.TaggedPattern(_, _)) => true,
                    _ => false
                }
            } else { false }))
}

fn arm_has_nested_subpattern(read parsed: Parsed, read expressions: BodyFacts, pattern: NodeId, first: u32): bool {
    let end = parsed.nodes[pattern.index as usize].children.end
    for position in first..end {
        if is_nested_subpattern(parsed, expressions, parsed.children[position as usize]) { return true }
    }
    false
}

fn arm_guard(read parsed: Parsed, arm: SyntaxNode): NodeId? {
    if arm.children.end - arm.children.begin != 3u32 { return none }
    let id = child(parsed, arm, 1usize)
    present(if parsed.nodes[id.index as usize].kind.is(NodeKind.Guard) {
        child(parsed, parsed.nodes[id.index as usize], 0usize)
    } else { id })
}

fn drop_pattern_roots<region r>(mut builder: Builder<region r>, missed: usize?, at: Span): Unit {
    var failed = missed
    while let present(block) = failed {
        let present(entry) = builder.guard_restores.get(block) else { break }
        let (restore, root) = *entry
        if let present(r) = root { builder.drop_value(Value(0usize, builder.owned[r].value_type, present(r)), at) }
        failed = present(restore)
    }
}

fn lower_tagged_match<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, item: SyntaxNode,
    given: Value, joined: usize?, read checked: List<CheckedModule>, temporary: usize?): Unit throws LoweringError {
    let input = try builder.root_owned_outcome(given, owns_value(checked, builder.types, given.value_type), item.span)
    let (positive, negative) = if builder.types.byte_slice_pointer_of(input.value_type).is_present() {
        (builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous), none)
    } else if let present((payload, acc)) = builder.types.optional_cell_of(input.value_type), let PointerAccess.Mut = acc {
        var scrut = child(parsed, item, 0usize)
        while parsed.nodes[scrut.index as usize].kind.is(NodeKind.Group) {
            scrut = child(parsed, parsed.nodes[scrut.index as usize], 0usize)
        }
        let mut_cell = if let present(sf) = expressions.expression(scrut),
            let present(CopyPayload.Product(_)) = sf.optional { true } else { false }
        (if mut_cell { builder.types.place(Pointee.Product(payload), PointerAccess.Mut) } else { builder.types.place(Pointee.Product(payload), PointerAccess.Read) }, none)
    } else if let present(outcome) = builder.types.outcome_of(input.value_type) {
        (builder.types.effect_value_type(outcome.ok), present(builder.types.effect_value_type(outcome.err)))
    } else if let present(payload) = builder.types.optional_payload_of(input.value_type) {
        (builder.types.copy_value_type(payload), none)
    } else {
        throw LoweringError.Inconsistent(item.span)
    }
    let arm_total = (item.children.end - item.children.begin - 1u32) as usize
    var simple_two = arm_total == 2usize
    if simple_two {
        for pos in (item.children.begin + 1u32)..item.children.end {
            let a = parsed.nodes[parsed.children[pos as usize].index as usize]
            let pid = child(parsed, a, 0usize)
            if a.children.end - a.children.begin != 2u32 || parsed.nodes[pid.index as usize].kind.is(NodeKind.PatternOr) ||
                expressions.expression(pid).is_none() {
                simple_two = false
                break
            }
            if let present(pf) = expressions.expression(pid) {
                if let present(Binding.TaggedPattern(_, binding)) = pf.binding {
                    if binding.is_none() && parsed.nodes[pid.index as usize].children.end - parsed.nodes[pid.index as usize].children.begin >= 2u32 {
                        let inner = parsed.nodes[child(parsed, parsed.nodes[pid.index as usize], 1usize).index as usize]
                        if inner.kind.is(NodeKind.None) || inner.kind.is(NodeKind.PatternVariant) || inner.kind.is(NodeKind.PatternProduct) ||
                            inner.kind.is(NodeKind.PatternOr) || inner.kind.is(NodeKind.PatternRange) || inner.kind.is(NodeKind.PatternAt) ||
                            inner.kind.is(NodeKind.PatternArray) || inner.kind.is(NodeKind.PatternTuple) {
                            simple_two = false
                            break
                        }
                    }
                } else { simple_two = false; break }
            }
        }
    }
    if !simple_two {
        let mark = builder.locals.len()
        let borrowed = builder.types.byte_slice_pointer_of(input.value_type).is_present() ||
            (if let present((_, acc)) = builder.types.optional_cell_of(input.value_type), let PointerAccess.Mut = acc { true } else { false })
        let pos_root = if input.root.is_present() && owns_value(checked, builder.types, positive) { builder.new_root(positive).root } else { none }
        let neg_root = if input.root.is_present(), let present(nt) = negative, owns_value(checked, builder.types, nt) { builder.new_root(nt).root } else { none }
        let pos_blk = if borrowed { builder.continuation(none, item.span, false, alloc.vec.from_array([positive])) }
            else { builder.continuation(if pos_root.is_present() { none } else { present(positive) }, item.span) }
        let neg_blk = builder.continuation(if neg_root.is_present() { none } else { negative }, item.span)
        let neg_edge = builder.edge(neg_blk)
        if let present(access) = builder.types.byte_slice_pointer_of(input.value_type) {
            let ptr_ty = nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
            let ptr_dt = builder.types.thin_pointer(ptr_ty)
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, input.slot)), ptr_dt, item.span)
            let raw_ptr = try builder.pop_value(item.span)
            builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, item.span)
            let null_ptr = try builder.pop_value(item.span)
            builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, item.span)
            let is_non_null = try builder.pop_value(item.span)
            let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            builder.emit_value(Operation.RawToByteSlice(input.slot), slice_ty, item.span)
            let view_v = try builder.pop_value(item.span)
            let base_e = builder.edge(pos_blk)
            var full = alloc.vec.from_array([view_v.slot])
            for ex in base_e.arguments.as_slice() { full.push(ex) }
            builder.close(Terminator.Branch(is_non_null.slot, Edge(pos_blk, take full), take neg_edge))
        } else if let present((payload, acc)) = builder.types.optional_cell_of(input.value_type), let PointerAccess.Mut = acc {
            let pos_edge = builder.edge(pos_blk)
            builder.close(Terminator.BranchOptionalCell(payload, input.slot, take pos_edge, take neg_edge))
        } else if let present(outcome) = builder.types.outcome_of(input.value_type) {
            let pos_edge = builder.edge(pos_blk)
            if let present(root) = input.root {
                builder.close(Terminator.SwitchOwnedOutcome(outcome, root, pos_root, neg_root, take pos_edge, take neg_edge))
            } else { builder.close(Terminator.SwitchOutcome(outcome, input.slot, take pos_edge, take neg_edge)) }
        } else if let present(payload) = builder.types.optional_payload_of(input.value_type) {
            let pos_edge = builder.edge(pos_blk)
            if let present(root) = input.root {
                let present(dest) = pos_root else { throw LoweringError.Inconsistent(item.span) }
                builder.close(Terminator.SwitchOwnedOptional(payload, root, dest, take pos_edge, take neg_edge))
            } else { builder.close(Terminator.SwitchOptional(payload, input.slot, take pos_edge, take neg_edge)) }
        } else {
            throw LoweringError.Inconsistent(item.span)
        }
        var deferred = List<(NodeId, usize, List<usize>, List<(usize, usize)>, NodeId?, usize?, List<(usize, usize)>, usize?)>()
        if let present(block) = joined { builder.work.push(Work.Enter(block)) }
        if borrowed { builder.enter(pos_blk, 1usize) } else { builder.enter(pos_blk) }
        var pos_val = if let present(pr) = pos_root { Value(0usize, positive, present(pr)) } else { try builder.pop_value(item.span) }
        var pos_done = false
        for position in (item.children.begin + 1u32)..item.children.end {
            if pos_done { break }
            let arm_id = parsed.children[position as usize]
            let arm = parsed.nodes[arm_id.index as usize]
            let arm_count = arm.children.end - arm.children.begin
            let pattern_id = child(parsed, arm, 0usize)
            let branch_id = child(parsed, arm, (arm_count - 1u32) as usize)
            let guard = arm_guard(parsed, arm)
            let pnode = parsed.nodes[pattern_id.index as usize]
            if pnode.kind.is(NodeKind.PatternWildcard) || pnode.kind.is(NodeKind.Name) {
                var w_slots = List<usize>()
                var w_types = List<DataType>()
                var w_vals = List<usize>()
                var w_owned = List<(usize, usize)>()
                var w_guard_owned = List<(usize, usize)>()
                var w_drop: usize? = none
                let next = if guard.is_present() { present(builder.continuation(none, arm.span)) } else { none }
                if let present(pf) = expressions.expression(pattern_id), let present(Binding.Local(slot)) = pf.binding {
                    let bound_whole = if let present(payload) = builder.types.optional_payload_of(input.value_type) {
                        if let present(r) = pos_val.root {
                            builder.emit_value(Operation.MoveOwned(r), pos_val.value_type, arm.span)
                            let mv = try builder.pop_value(arm.span)
                            builder.emit_value(Operation.ConstructOptional(payload, present(mv.slot)), input.value_type, arm.span)
                            try builder.protect(input.value_type, arm.span)
                            try builder.pop_value(arm.span)
                        } else {
                            builder.emit_value(Operation.ConstructOptional(payload, present(pos_val.slot)), input.value_type, arm.span)
                            try builder.pop_value(arm.span)
                        }
                    } else if let present(outcome) = builder.types.outcome_of(input.value_type) {
                        if let present(r) = pos_val.root {
                            builder.emit_value(Operation.MoveOwned(r), pos_val.value_type, arm.span)
                            let mv = try builder.pop_value(arm.span)
                            builder.emit_value(Operation.ConstructOutcome(outcome, false, mv.slot), input.value_type, arm.span)
                            try builder.protect(input.value_type, arm.span)
                            try builder.pop_value(arm.span)
                        } else {
                            builder.emit_value(Operation.ConstructOutcome(outcome, false, pos_val.slot), input.value_type, arm.span)
                            try builder.pop_value(arm.span)
                        }
                    } else { pos_val }
                    if let present(r) = bound_whole.root {
                        if guard.is_present() {
                            let borrowed = try builder.read_value(bound_whole, arm.span)
                            let copied_slot = slot
                            w_slots.push(slot); w_types.push(borrowed.value_type); w_vals.push(borrowed.slot)
                            w_guard_owned.push((copied_slot, r))
                        } else { w_owned.push((slot, r)) }
                    }
                    else { let pt = bound_whole.value_type; let ps = bound_whole.slot; w_slots.push(slot); w_types.push(pt); w_vals.push(ps) }
                } else if pos_val.root.is_present() {
                    if guard.is_present() { w_drop = pos_val.root }
                    else { builder.drop_value(Value(pos_val.slot, pos_val.value_type, pos_val.root), arm.span) }
                }
                let blk = builder.continuation(none, arm.span, false, take w_types)
                let base_je = builder.edge(blk)
                var full_args = take w_vals
                for ex in base_je.arguments.as_slice() { full_args.push(ex) }
                builder.close(Terminator.Jump(Edge(blk, take full_args)))
                deferred.push((branch_id, blk, take w_slots, take w_owned, guard, next, take w_guard_owned, w_drop))
                if let present(n) = next { builder.enter(n) } else { pos_done = true }
                if pos_done { break }
                continue
            }
            let alt_count = pattern_count(pnode)
            var matched_pos = false
            var pos_or_slots = List<usize>()
            var pos_or_types = List<DataType>()
            var pos_or_blk: usize? = none
            if alt_count > 1u32 && guard.is_none() {
                collect_pattern_bindings(source, parsed, expressions, checked, mut builder.types, pattern_id, mut pos_or_slots, mut pos_or_types, borrowed, present(arm_id), present(input.value_type))
                var any_owned = false
                if !borrowed {
                    for ot in pos_or_types.as_slice() {
                        if owns_value(checked, builder.types, ot) { any_owned = true; break }
                    }
                }
                if !pos_or_slots.is_empty() && !any_owned {
                    pos_or_blk = present(builder.continuation(none, arm.span, false, take pos_or_types))
                }
            }
            for ai in 0u32..alt_count {
                let sub_pat_id = pattern_alternative(parsed, pattern_id, pnode, ai)
                let sub_pat_node = parsed.nodes[sub_pat_id.index as usize]
                let is_pos_alt = if let present(pf) = expressions.expression(sub_pat_id),
                    let present(Binding.TaggedPattern(alt, _)) = pf.binding { !alt }
                    else if let present(pf) = expressions.expression(sub_pat_id),
                        let present(Binding.OptionalPattern(_)) = pf.binding { true }
                    else if sub_pat_node.kind.is(NodeKind.PatternVariant) && sub_pat_node.children.end - sub_pat_node.children.begin >= 2u32 {
                        let tag_sp = parsed.nodes[child(parsed, sub_pat_node, 0usize).index as usize].span
                        let tag_bytes = read source.bytes.as_slice()[tag_sp.begin as usize..tag_sp.end as usize]
                        tag_bytes != b"failure" && tag_bytes != b"none"
                    } else { false }
                if !is_pos_alt { continue }
                matched_pos = true
                let inner_id = child(parsed, sub_pat_node, 1usize)
                let inner_node = parsed.nodes[inner_id.index as usize]
                let unconditional = inner_node.kind.is(NodeKind.PatternWildcard) ||
                    (if let present(pf) = expressions.expression(sub_pat_id), let present(Binding.TaggedPattern(_, present(_)) | Binding.OptionalPattern(present(_))) = pf.binding { true } else { false }) ||
                    (if let present(inf) = expressions.expression(inner_id), let present(Binding.Local(_)) = inf.binding { true } else { false }) ||
                    inner_node.kind.is(NodeKind.Name)
                let push_pos = (!unconditional || guard.is_present()) && pos_val.root.is_none()
                if push_pos { builder.values.push(Value(pos_val.slot, pos_val.value_type, none)) }
                let next_try = if unconditional && guard.is_none() { none } else { present(builder.continuation(none, sub_pat_node.span)) }
                var pos_guard_owned = List<(usize, usize)>()
                var pos_drop: usize? = none
                if inner_node.kind.is(NodeKind.PatternWildcard) {
                    if pos_val.root.is_present() {
                        if guard.is_present() { pos_drop = pos_val.root }
                        else { builder.drop_value(Value(pos_val.slot, pos_val.value_type, pos_val.root), arm.span) }
                    }
                } else if let present(pf) = expressions.expression(sub_pat_id),
                    let present(Binding.TaggedPattern(_, present(slot)) | Binding.OptionalPattern(present(slot))) = pf.binding {
                    try builder.bind(expressions, slot, Value(pos_val.slot, pos_val.value_type, pos_val.root), arm.span)
                } else if let present(inf) = expressions.expression(inner_id),
                    let present(Binding.TuplePattern) = inf.binding {
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, inner_id, Value(pos_val.slot, pos_val.value_type, pos_val.root), next_try, mark, present(arm_id))
                } else if let present(inf) = expressions.expression(inner_id),
                    let present(Binding.Local(slot)) = inf.binding {
                    try builder.bind(expressions, slot, Value(pos_val.slot, pos_val.value_type, pos_val.root), arm.span)
                } else {
                    var handled_outcome = false
                    if let present(root) = pos_val.root {
                        if let present(outcome) = builder.types.outcome_of(pos_val.value_type) {
                            if let present(next) = next_try {
                                if inner_node.kind.is(NodeKind.PatternVariant) &&
                                    inner_node.children.end - inner_node.children.begin >= 2u32 {
                                    let tag = parsed.nodes[child(parsed, inner_node, 0usize).index as usize].span
                                    let is_err = read source.bytes.as_slice()[tag.begin as usize..tag.end as usize] == b"failure"
                                    let ok_ty = builder.types.effect_value_type(outcome.ok)
                                    let err_ty = builder.types.effect_value_type(outcome.err)
                                    let want_ty = if is_err { err_ty } else { ok_ty }
                                    let drop_ty = if is_err { ok_ty } else { err_ty }
                                    let ok_root = if owns_value(checked, builder.types, ok_ty) { builder.new_root(ok_ty).root } else { none }
                                    let err_root = if owns_value(checked, builder.types, err_ty) { builder.new_root(err_ty).root } else { none }
                                    let want_root = if is_err { err_root } else { ok_root }
                                    let drop_root = if is_err { ok_root } else { err_root }
                                    let yes_blk = builder.continuation(if want_root.is_present() { none } else { present(want_ty) }, inner_node.span)
                                    let no_blk = builder.continuation(if drop_root.is_present() { none } else { present(drop_ty) }, inner_node.span)
                                    let yes_e = builder.edge(yes_blk)
                                    let no_e = builder.edge(no_blk)
                                    if is_err {
                                        builder.close(Terminator.SwitchOwnedOutcome(outcome, root, ok_root, err_root, take no_e, take yes_e))
                                    } else {
                                        builder.close(Terminator.SwitchOwnedOutcome(outcome, root, ok_root, err_root, take yes_e, take no_e))
                                    }
                                    builder.enter(no_blk)
                                    let other_v = if let present(dr) = drop_root {
                                        builder.emit_value(Operation.MoveOwned(dr), drop_ty, inner_node.span)
                                        try builder.pop_value(inner_node.span)
                                    } else {
                                        try builder.pop_value(inner_node.span)
                                    }
                                    builder.emit_value(Operation.ConstructOutcome(outcome, !is_err, other_v.slot), pos_val.value_type, inner_node.span)
                                    let rebuilt = try builder.pop_value(inner_node.span)
                                    builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, rebuilt.slot), inner_node.span))
                                    let miss_e = nested_miss_edge(mut builder, present(next), mark, inner_node.span)
                                    builder.close(Terminator.Jump(take miss_e))
                                    builder.enter(yes_blk)
                                    let inner_val = if let present(wr) = want_root { Value(0usize, want_ty, present(wr)) } else { try builder.pop_value(inner_node.span) }
                                    let sub_id = child(parsed, inner_node, 1usize)
                                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sub_id, inner_val, none, mark, present(arm_id))
                                    handled_outcome = true
                                }
                            }
                        }
                    }
                    if !handled_outcome {
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, inner_id, Value(pos_val.slot, pos_val.value_type, pos_val.root), next_try, mark, present(arm_id))
                    }
                }
                if guard.is_none() { drop_pattern_roots(mut builder, next_try, arm.span) }
                if push_pos { let _ = builder.values.pop() }
                if let present(join_or) = pos_or_blk {
                    var full_args = List<usize>()
                    for bslot in pos_or_slots.as_slice() {
                        let bpos = try builder.local_position(bslot, arm.span)
                        full_args.push(builder.locals[bpos].value.slot)
                    }
                    builder.leave_scope(mark, arm.span, false)
                    let base_edge = builder.edge(join_or)
                    for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                    builder.close(Terminator.Jump(Edge(join_or, take full_args)))
                } else {
                    var arm_slots = List<usize>()
                    var arm_types = List<DataType>()
                    var arm_vals = List<usize>()
                    var arm_owned = List<(usize, usize)>()
                    for li in mark..builder.locals.len() {
                        if let present(r) = builder.locals[li].value.root {
                            let owned_root = r + 0usize
                            if guard.is_present() {
                                let local_value = Value(builder.locals[li].value.slot, builder.locals[li].value.value_type, builder.locals[li].value.root)
                                let borrowed = try builder.read_value(local_value, arm.span)
                                arm_slots.push(builder.locals[li].id); arm_types.push(borrowed.value_type); arm_vals.push(borrowed.slot)
                                pos_guard_owned.push((builder.locals[li].id, owned_root))
                            } else { arm_owned.push((builder.locals[li].id, owned_root)) }
                        } else {
                            arm_slots.push(builder.locals[li].id)
                            arm_types.push(builder.locals[li].value.value_type)
                            arm_vals.push(builder.locals[li].value.slot)
                        }
                    }
                    builder.leave_scope(mark, arm.span, false)
                    let blk = builder.continuation(none, arm.span, false, take arm_types)
                    let base_edge = builder.edge(blk)
                    var full_args = take arm_vals
                    for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                    builder.close(Terminator.Jump(Edge(blk, take full_args)))
                    deferred.push((branch_id, blk, take arm_slots, take arm_owned, guard, next_try, take pos_guard_owned, pos_drop))
                }
                if let present(nt) = next_try {
                    builder.enter(nt)
                    if push_pos { pos_val = try builder.pop_value(arm.span) }
                } else { pos_done = true; break }
            }
            if let present(join_or) = pos_or_blk, matched_pos {
                deferred.push((branch_id, join_or, take pos_or_slots, List<(usize, usize)>(), none, none, List<(usize, usize)>(), none))
            }
            if !matched_pos { continue }
        }
        if !pos_done {
            if pos_val.root.is_present() { builder.drop_value(Value(pos_val.slot, pos_val.value_type, pos_val.root), item.span) }
            builder.close(Terminator.Abort)
        }
        builder.enter(neg_blk)
        var neg_val = if let present(nr) = neg_root { present(Value(0usize, negative.or_panic(), present(nr))) }
            else if negative.is_present() { present(try builder.pop_value(item.span)) }
            else { none }
        var neg_done = false
        for position in (item.children.begin + 1u32)..item.children.end {
            if neg_done { break }
            let arm_id = parsed.children[position as usize]
            let arm = parsed.nodes[arm_id.index as usize]
            let arm_count = arm.children.end - arm.children.begin
            let pattern_id = child(parsed, arm, 0usize)
            let branch_id = child(parsed, arm, (arm_count - 1u32) as usize)
            let guard = arm_guard(parsed, arm)
            let pnode = parsed.nodes[pattern_id.index as usize]
            if pnode.kind.is(NodeKind.PatternWildcard) || pnode.kind.is(NodeKind.Name) || pnode.kind.is(NodeKind.None) ||
                (pnode.kind.is(NodeKind.PatternVariant) && pnode.children.end - pnode.children.begin == 1u32) {
                var neg_slots = List<usize>()
                var neg_types = List<DataType>()
                var neg_vals = List<usize>()
                var neg_owned = List<(usize, usize)>()
                var neg_guard_owned = List<(usize, usize)>()
                var neg_drop: usize? = none
                let next = if guard.is_present() { present(builder.continuation(none, arm.span)) } else { none }
                if let present(pf) = expressions.expression(pattern_id), let present(Binding.Local(slot)) = pf.binding {
                    if let present(nv) = neg_val {
                        let bound_whole = if let present(outcome) = builder.types.outcome_of(input.value_type) {
                            if let present(r) = nv.root {
                                builder.emit_value(Operation.MoveOwned(r), nv.value_type, arm.span)
                                let mv = try builder.pop_value(arm.span)
                                builder.emit_value(Operation.ConstructOutcome(outcome, true, mv.slot), input.value_type, arm.span)
                                try builder.protect(input.value_type, arm.span)
                                try builder.pop_value(arm.span)
                            } else {
                                builder.emit_value(Operation.ConstructOutcome(outcome, true, nv.slot), input.value_type, arm.span)
                                try builder.pop_value(arm.span)
                            }
                        } else { nv }
                        if let present(r) = bound_whole.root {
                            if guard.is_present() {
                                let borrowed = try builder.read_value(bound_whole, arm.span)
                                let copied_slot = slot
                                neg_slots.push(slot); neg_types.push(borrowed.value_type); neg_vals.push(borrowed.slot)
                                neg_guard_owned.push((copied_slot, r))
                            } else { neg_owned.push((slot, r)) }
                        }
                        else { neg_slots.push(slot); neg_types.push(bound_whole.value_type); neg_vals.push(bound_whole.slot) }
                    } else if let present(payload) = builder.types.optional_payload_of(input.value_type) {
                        builder.emit_value(Operation.ConstructOptional(payload, none), input.value_type, arm.span)
                        if owns_value(checked, builder.types, input.value_type) { try builder.protect(input.value_type, arm.span) }
                        let none_val = try builder.pop_value(arm.span)
                        if let present(r) = none_val.root { neg_owned.push((slot, r)) }
                        else { neg_slots.push(slot); neg_types.push(none_val.value_type); neg_vals.push(none_val.slot) }
                    }
                } else if let present(nv) = neg_val, nv.root.is_present() {
                    if guard.is_present() { neg_drop = nv.root }
                    else { builder.drop_value(nv, arm.span) }
                }
                let blk = builder.continuation(none, arm.span, false, take neg_types)
                let base_edge = builder.edge(blk)
                var full_args = take neg_vals
                for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                builder.close(Terminator.Jump(Edge(blk, take full_args)))
                builder.leave_scope(mark, arm.span, false)
                deferred.push((branch_id, blk, take neg_slots, take neg_owned, guard, next, take neg_guard_owned, neg_drop))
                if let present(n) = next { builder.enter(n) } else { neg_done = true }
                if neg_done { break }
                continue
            }
            let alt_count = pattern_count(pnode)
            for ai in 0u32..alt_count {
                let sub_pat_id = pattern_alternative(parsed, pattern_id, pnode, ai)
                let sub_pat_node = parsed.nodes[sub_pat_id.index as usize]
                let is_neg_alt = if let present(pf) = expressions.expression(sub_pat_id),
                    let present(Binding.TaggedPattern(true, _)) = pf.binding { true }
                    else if sub_pat_node.kind.is(NodeKind.None) || (sub_pat_node.kind.is(NodeKind.PatternVariant) && sub_pat_node.children.end - sub_pat_node.children.begin == 1u32) { true }
                    else if sub_pat_node.kind.is(NodeKind.PatternVariant) && sub_pat_node.children.end - sub_pat_node.children.begin >= 2u32 {
                        let tag_sp = parsed.nodes[child(parsed, sub_pat_node, 0usize).index as usize].span
                        read source.bytes.as_slice()[tag_sp.begin as usize..tag_sp.end as usize] == b"failure"
                    } else { false }
                if !is_neg_alt { continue }
                if let present(nv) = neg_val {
                    if sub_pat_node.children.end - sub_pat_node.children.begin >= 2u32 {
                        let inner_id = child(parsed, sub_pat_node, 1usize)
                        let inner_node = parsed.nodes[inner_id.index as usize]
                        let unconditional = inner_node.kind.is(NodeKind.PatternWildcard) ||
                            (if let present(pf) = expressions.expression(sub_pat_id), let present(Binding.TaggedPattern(true, present(_))) = pf.binding { true } else { false }) ||
                            (if let present(inf) = expressions.expression(inner_id), let present(Binding.Local(_)) = inf.binding { true } else { false }) ||
                            inner_node.kind.is(NodeKind.Name)
                        let push_neg = (!unconditional || guard.is_present()) && nv.root.is_none()
                        if push_neg { builder.values.push(Value(nv.slot, nv.value_type, none)) }
                        let next_try = if unconditional && guard.is_none() { none } else { present(builder.continuation(none, sub_pat_node.span)) }
                        var neg_guard_owned = List<(usize, usize)>()
                        var neg_drop: usize? = none
                        if inner_node.kind.is(NodeKind.PatternWildcard) {
                            if nv.root.is_present() {
                                if guard.is_present() { neg_drop = nv.root }
                                else { builder.drop_value(nv, arm.span) }
                            }
                        } else if let present(pf) = expressions.expression(sub_pat_id),
                            let present(Binding.TaggedPattern(true, present(slot))) = pf.binding {
                            try builder.bind(expressions, slot, nv, arm.span)
                        } else if let present(inf) = expressions.expression(inner_id),
                            let present(Binding.Local(slot)) = inf.binding {
                            try builder.bind(expressions, slot, nv, arm.span)
                        } else {
                            var handled_outcome = false
                            if let present(root) = nv.root {
                                if let present(outcome) = builder.types.outcome_of(nv.value_type) {
                                    if let present(next) = next_try {
                                        if inner_node.kind.is(NodeKind.PatternVariant) &&
                                            inner_node.children.end - inner_node.children.begin >= 2u32 {
                                            let tag = parsed.nodes[child(parsed, inner_node, 0usize).index as usize].span
                                            let is_err = read source.bytes.as_slice()[tag.begin as usize..tag.end as usize] == b"failure"
                                            let ok_ty = builder.types.effect_value_type(outcome.ok)
                                            let err_ty = builder.types.effect_value_type(outcome.err)
                                            let want_ty = if is_err { err_ty } else { ok_ty }
                                            let drop_ty = if is_err { ok_ty } else { err_ty }
                                            let ok_root = if owns_value(checked, builder.types, ok_ty) { builder.new_root(ok_ty).root } else { none }
                                            let err_root = if owns_value(checked, builder.types, err_ty) { builder.new_root(err_ty).root } else { none }
                                            let want_root = if is_err { err_root } else { ok_root }
                                            let drop_root = if is_err { ok_root } else { err_root }
                                            let yes_blk = builder.continuation(if want_root.is_present() { none } else { present(want_ty) }, inner_node.span)
                                            let no_blk = builder.continuation(if drop_root.is_present() { none } else { present(drop_ty) }, inner_node.span)
                                            let yes_e = builder.edge(yes_blk)
                                            let no_e = builder.edge(no_blk)
                                            if is_err {
                                                builder.close(Terminator.SwitchOwnedOutcome(outcome, root, ok_root, err_root, take no_e, take yes_e))
                                            } else {
                                                builder.close(Terminator.SwitchOwnedOutcome(outcome, root, ok_root, err_root, take yes_e, take no_e))
                                            }
                                            builder.enter(no_blk)
                                            let other_v = if let present(dr) = drop_root {
                                                builder.emit_value(Operation.MoveOwned(dr), drop_ty, inner_node.span)
                                                try builder.pop_value(inner_node.span)
                                            } else {
                                                try builder.pop_value(inner_node.span)
                                            }
                                            builder.emit_value(Operation.ConstructOutcome(outcome, !is_err, other_v.slot), nv.value_type, inner_node.span)
                                            let rebuilt = try builder.pop_value(inner_node.span)
                                            builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(root, rebuilt.slot), inner_node.span))
                                            let miss_e = nested_miss_edge(mut builder, present(next), mark, inner_node.span)
                                            builder.close(Terminator.Jump(take miss_e))
                                            builder.enter(yes_blk)
                                            let inner_val = if let present(wr) = want_root { Value(0usize, want_ty, present(wr)) } else { try builder.pop_value(inner_node.span) }
                                            let sub_id = child(parsed, inner_node, 1usize)
                                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sub_id, inner_val, none, mark, present(arm_id))
                                            handled_outcome = true
                                        }
                                    }
                                }
                            }
                            if !handled_outcome {
                                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, inner_id, nv, next_try, mark, present(arm_id))
                            }
                        }
                        if guard.is_none() { drop_pattern_roots(mut builder, next_try, arm.span) }
                        if push_neg { let _ = builder.values.pop() }
                        var neg_slots = List<usize>()
                        var neg_types = List<DataType>()
                        var neg_vals = List<usize>()
                        var neg_owned = List<(usize, usize)>()
                        for li in mark..builder.locals.len() {
                            if let present(r) = builder.locals[li].value.root {
                                let owned_root = r + 0usize
                                if guard.is_present() {
                                    let local_value = Value(builder.locals[li].value.slot, builder.locals[li].value.value_type, builder.locals[li].value.root)
                                    let borrowed = try builder.read_value(local_value, arm.span)
                                    neg_slots.push(builder.locals[li].id); neg_types.push(borrowed.value_type); neg_vals.push(borrowed.slot)
                                    neg_guard_owned.push((builder.locals[li].id, owned_root))
                                } else { neg_owned.push((builder.locals[li].id, owned_root)) }
                            } else {
                                neg_slots.push(builder.locals[li].id)
                                neg_types.push(builder.locals[li].value.value_type)
                                neg_vals.push(builder.locals[li].value.slot)
                            }
                        }
                        builder.leave_scope(mark, arm.span, false)
                        let blk = builder.continuation(none, arm.span, false, take neg_types)
                        let base_edge = builder.edge(blk)
                        var full_args = take neg_vals
                        for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                        builder.close(Terminator.Jump(Edge(blk, take full_args)))
                        deferred.push((branch_id, blk, take neg_slots, take neg_owned, guard, next_try, take neg_guard_owned, neg_drop))
                        if let present(nt) = next_try {
                            builder.enter(nt)
                            if push_neg { neg_val = present(try builder.pop_value(arm.span)) }
                        } else { neg_done = true; break }
                        continue
                    }
                    if nv.root.is_present() { builder.drop_value(nv, arm.span) }
                }
                let blk = builder.continuation(none, arm.span)
                let base_edge = builder.edge(blk)
                builder.close(Terminator.Jump(take base_edge))
                builder.leave_scope(mark, arm.span, false)
                deferred.push((branch_id, blk, List<usize>(), List<(usize, usize)>(), none, none, List<(usize, usize)>(), none))
                neg_done = true
                break
            }
        }
        if !neg_done {
            if let present(nv) = neg_val, nv.root.is_present() { builder.drop_value(nv, item.span) }
            builder.close(Terminator.Abort)
        }
        let borrowed_result = if let present(join) = joined, builder.blocks[join].result_root.is_none(),
            !builder.blocks[join].parameters.is_empty() {
            let rt = builder.blocks[join].parameters[builder.blocks[join].parameters.len() - 1usize]
            builder.types.is_read_place(rt) || builder.types.stored_type(rt).is_present() || builder.types.is_byte_view_data(rt) || builder.types.is_text_data(rt) || builder.types.slice_of(rt).is_present() ||
                builder.types.pointer_of(rt).is_present() || builder.types.byte_slice_pointer_of(rt).is_present() ||
                builder.types.read_byte_product_of(rt).is_present() ||
                builder.types.region_product_of(rt).is_present() || builder.types.mutable_bytes_of(rt).is_present()
        } else { false }
        while let present((branch_id, blk, slots, owned_slots, guard, missed, guard_owned, guard_drop)) = deferred.pop() {
            if let present(join) = joined { builder.work.push(Work.Jump(join)) }
            if let present(root) = temporary { builder.work.push(Work.DropRoot(root, item.span)) }
            builder.work.push(if borrowed_result { Work.LeaveScopeKeep(mark) } else { Work.LeaveScope(mark, item.span) })
            if let present(g) = guard, let present(m) = missed {
                let bindings = if guard_owned.is_empty() { none } else {
                    let index = builder.guard_bindings.len()
                    var bindings_copy = List<(usize, usize)>()
                    for (slot, root) in guard_owned.as_slice() { bindings_copy.push((slot, root)) }
                    builder.guard_bindings.push(take bindings_copy)
                    present(index)
                }
                builder.work.push(Work.GuardBranch(branch_id, m, none, mark, parsed.nodes[g.index as usize].span, 0usize, guard_drop, none, bindings))
                builder.work.push(Work.Evaluate(g))
            } else {
                builder.work.push(Work.Evaluate(branch_id))
            }
            for (slot, root) in owned_slots.as_slice() { builder.work.push(Work.BindOwnedPayload(present(slot), root, item.span)) }
            let prefix = slots.len()
            for slot in slots.as_slice() { builder.work.push(Work.BindPayload(slot, item.span)) }
            builder.work.push(if prefix == 0usize { Work.Enter(blk) } else { Work.EnterReadArm(blk, prefix) })
        }
        return
    }
    var succeeded: Edge? = none
    var failed: Edge? = none
    var success_root: usize? = none
    var failure_root: usize? = none
    var success_blk: usize? = none
    let borrowed_result = if let present(join) = joined, builder.blocks[join].result_root.is_none(),
        !builder.blocks[join].parameters.is_empty() {
        let rt = builder.blocks[join].parameters[builder.blocks[join].parameters.len() - 1usize]
        builder.types.is_read_place(rt) || builder.types.stored_type(rt).is_present() || builder.types.is_byte_view_data(rt) || builder.types.is_text_data(rt) || builder.types.slice_of(rt).is_present() ||
            builder.types.pointer_of(rt).is_present() || builder.types.byte_slice_pointer_of(rt).is_present() ||
            builder.types.read_byte_product_of(rt).is_present() ||
            builder.types.region_product_of(rt).is_present() || builder.types.mutable_bytes_of(rt).is_present()
    } else { false }
    if let present(block) = joined { builder.work.push(Work.Enter(block)) }
    let mark = builder.locals.len()
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm_id = parsed.children[position as usize]
        let arm = parsed.nodes[arm_id.index as usize]
        let pattern_id = child(parsed, arm, 0usize)
        let present(pattern) = expressions.expression(pattern_id) else { throw LoweringError.Inconsistent(arm.span) }
        let present(Binding.TaggedPattern(alternate, binding_index)) = pattern.binding else { throw LoweringError.Inconsistent(arm.span) }
        let payload = if alternate { negative } else { present(positive) }
        let root = if input.root.is_present(), let present(ty) = payload, owns_value(checked, builder.types, ty) { builder.new_root(ty).root } else { none }
        let borrowed = !alternate && (builder.types.byte_slice_pointer_of(input.value_type).is_present() ||
            (if let present((_, acc)) = builder.types.optional_cell_of(input.value_type), let PointerAccess.Mut = acc { true } else { false }))
        let block = if borrowed { builder.continuation(none, arm.span, false, alloc.vec.from_array([positive])) }
            else { builder.continuation(if root.is_present() { none } else { payload }, arm.span) }
        if alternate { failed = present(builder.edge(block)); failure_root = root }
        else { succeeded = present(builder.edge(block)); success_root = root; success_blk = present(block) }
        if let present(join) = joined { builder.work.push(Work.Jump(join)) }
        if let present(root) = temporary { builder.work.push(Work.DropRoot(root, item.span)) }
        builder.work.push(if borrowed_result { Work.LeaveScopeKeep(mark) } else { Work.LeaveScope(mark, arm.span) })
        builder.work.push(Work.Evaluate(child(parsed, arm, 1usize)))
        if payload.is_present() {
            let subpattern = child(parsed, parsed.nodes[pattern_id.index as usize], 1usize)
            let tuple = if let present(fact) = expressions.expression(subpattern),
                let present(Binding.TuplePattern) = fact.binding { true } else { false }
            let nested = !tuple && binding_index.is_none() &&
                !parsed.nodes[subpattern.index as usize].kind.is(NodeKind.PatternWildcard)
            if tuple {
                if borrowed || binding_index.is_present() { throw LoweringError.Inconsistent(arm.span) }
                if let present(index) = root { builder.work.push(Work.BindOwnedTuplePattern(subpattern, index)) }
                else { builder.work.push(Work.BindTuplePattern(subpattern)) }
            } else if nested {
                if let present(index) = root, builder.types.enumeration_of(payload.or_panic()).is_present(),
                    parsed.nodes[subpattern.index as usize].kind.is(NodeKind.PatternVariant) {
                    builder.work.push(Work.DropRoot(index, arm.span))
                }
                builder.work.push(Work.BindNestedPattern(subpattern, none, root, mark, present(arm_id)))
            } else {
                builder.work.push(if let present(index) = root { Work.BindOwnedPayload(binding_index, index, arm.span) }
                    else if let present(index) = binding_index { Work.BindPayload(index, arm.span) } else { Work.Discard(arm.span) })
            }
        }
        builder.work.push(if borrowed { Work.EnterReadArm(block, 1usize) } else { Work.Enter(block) })
    }
    let present(succeeded) = take succeeded else { throw LoweringError.Inconsistent(item.span) }
    let present(failed) = take failed else { throw LoweringError.Inconsistent(item.span) }
    if let present(access) = builder.types.byte_slice_pointer_of(input.value_type) {
        let ptr_ty = nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
        let ptr_dt = builder.types.thin_pointer(ptr_ty)
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, input.slot)), ptr_dt, item.span)
        let raw_ptr = try builder.pop_value(item.span)
        builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, item.span)
        let null_ptr = try builder.pop_value(item.span)
        builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, item.span)
        let is_non_null = try builder.pop_value(item.span)
        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        builder.emit_value(Operation.RawToByteSlice(input.slot), slice_ty, item.span)
        let view_v = try builder.pop_value(item.span)
        let sblk = success_blk.or_panic()
        let base_e = builder.edge(sblk)
        var full = alloc.vec.from_array([view_v.slot])
        for ex in base_e.arguments.as_slice() { full.push(ex) }
        builder.close(Terminator.Branch(is_non_null.slot, Edge(sblk, take full), take failed))
    } else if let present((payload, acc)) = builder.types.optional_cell_of(input.value_type), let PointerAccess.Mut = acc {
        builder.close(Terminator.BranchOptionalCell(payload, input.slot, take succeeded, take failed))
    } else if let present(outcome) = builder.types.outcome_of(input.value_type) {
        if let present(root) = input.root {
            builder.close(Terminator.SwitchOwnedOutcome(outcome, root, success_root, failure_root, take succeeded, take failed))
        } else { builder.close(Terminator.SwitchOutcome(outcome, input.slot, take succeeded, take failed)) }
    } else if let present(payload) = builder.types.optional_payload_of(input.value_type) {
        if let present(root) = input.root {
            let present(destination) = success_root else { throw LoweringError.Inconsistent(item.span) }
            builder.close(Terminator.SwitchOwnedOptional(payload, root, destination, take succeeded, take failed))
        } else {
            builder.close(Terminator.SwitchOptional(payload, input.slot, take succeeded, take failed))
        }
    } else {
        throw LoweringError.Inconsistent(item.span)
    }
}

pub parent fn optional_cell_address<region r>(mut builder: Builder<region r>, source: frontend.CellSource, payload: ProductId, span: Span): Unit {
    let address = match source {
        frontend.CellSource.Static(index) => Operation.StaticAddress(StaticId(index)),
        frontend.CellSource.Parameter(index) => Operation.Parameter(index)
    }
    builder.emit_value(take address, builder.types.optional_cell(payload, PointerAccess.Read), span)
}

pub parent fn optional_cell_pointer<region r>(mut builder: Builder<region r>, source: frontend.CellSource, payload: ProductId, span: Span): Value throws LoweringError {
    optional_cell_address(mut builder, source, payload, span)
    let address = try builder.pop_value(span)
    let cell_ty = builder.types.optional_cell(payload, PointerAccess.Mut)
    builder.emit_value(Operation.ProjectOptionalCell(address.slot), cell_ty, span)
    try builder.pop_value(span)
}

fn branch_read_enum<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, owner: EnumId,
    ordinal: usize, operand: usize, take yes: Edge, take no: Edge, span: Span): Unit throws LoweringError {
    let definition = read checked[owner.module_index].enumerations[owner.index]
    if definition.has_payloads {
        builder.close(Terminator.BranchReadVariant(owner, ordinal, operand, take yes, take no))
    } else {
        builder.emit(Operation.EnumTest(owner, definition.variants[ordinal].discriminant_bits, operand), Scalar.Bool, span)
        let condition = try builder.pop_value(span)
        builder.close(Terminator.Branch(condition.slot, take yes, take no))
    }
}

fn read_arm<region r>(mut builder: Builder<region r>, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>,
    owner: EnumId, ordinal: usize, pattern: NodeId, first: u32, span: Span, mutable: bool): (usize, usize) throws LoweringError {
    let item = parsed.nodes[pattern.index as usize]
    let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
    let named = item.kind.is(NodeKind.PatternProduct)
    let count = vtypes.len()
    var parameters = with_capacity<DataType>(count + builder.locals.len() + builder.values.len())
    for fidx in 0usize..count {
        let id = if named { if let present(id) = pattern_field_at(parsed, expressions, pattern, first, fidx) { id } else { pattern } }
            else { parsed.children[first as usize + fidx] }
        let ty = if fidx < vtypes.len() {
            let ft = vtypes[fidx]
            if mutable, let present(place) = builder.types.as_place(ft) { place }
            else if owns_value(checked, builder.types, ft) { builder.types.borrowed_field(ft) } else { ft }
        } else if let present(field) = expressions.expression(id), let present(t) = value_type(mut builder.types, field) {
            if owns_value(checked, builder.types, t) { builder.types.borrowed_field(t) } else { t }
        } else { throw LoweringError.Inconsistent(span) }
        parameters.push(ty)
    }
    (builder.continuation(none, span, false, take parameters), count)
}

fn lower_tuple_match<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, item: SyntaxNode, input: Value, tuple_id: ProductId, joined: usize?): Unit throws LoweringError {
    let fields = read checked[tuple_id.module_index].products[tuple_id.index].fields
    let arity = fields.len()
    let base_vals = builder.values.len()
    for ci in 0usize..arity {
        let fty = try field_data_type(mut builder.types, fields[ci].field_type, item.span)
        builder.emit_value(Operation.Project(tuple_id, ci, input.slot), fty, item.span)
    }
    try lower_tuple_match_values(mut builder, source, parsed, expressions, checked, item, arity, base_vals, joined)
}

fn lower_tuple_match_values<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read checked: List<CheckedModule>, item: SyntaxNode, arity: usize, base_vals: usize, joined: usize?): Unit throws LoweringError {
    let mark = builder.locals.len()
    var arms = List<(NodeId, usize, NodeId?, usize?, List<usize>)>()
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm_id = parsed.children[position as usize]
        let arm = parsed.nodes[arm_id.index as usize]
        let arm_count = arm.children.end - arm.children.begin
        let pattern = child(parsed, arm, 0usize)
        let branch_id = child(parsed, arm, (arm_count - 1u32) as usize)
        let guard_id = if arm_count == 3u32 {
            let g = child(parsed, arm, 1usize)
            present(if parsed.nodes[g.index as usize].kind.is(NodeKind.Guard) {
                child(parsed, parsed.nodes[g.index as usize], 0usize)
            } else { g })
        } else { none }
        let last = position + 1u32 == item.children.end
        let pnode = parsed.nodes[pattern.index as usize]
        if pnode.kind.is(NodeKind.PatternWildcard) {
            if guard_id.is_none() {
                builder.values.truncate(base_vals)
                let matched = builder.continuation(none, arm.span)
                let edge = builder.edge(matched)
                builder.close(Terminator.Jump(take edge))
                arms.push((branch_id, matched, none, none, List<usize>()))
                break
            }
            let matched = builder.continuation(none, arm.span)
            let missed_w = builder.continuation(none, arm.span)
            let edge = builder.edge(matched)
            builder.close(Terminator.Jump(take edge))
            arms.push((branch_id, matched, guard_id, present(missed_w), List<usize>()))
            builder.enter(missed_w)
            if last { builder.close(Terminator.Abort) }
            continue
        }
        let alt_count = pattern_count(pnode)
        let missed = builder.continuation(none, arm.span)
        for ai in 0u32..alt_count {
            let alt_id = pattern_alternative(parsed, pattern, pnode, ai)
            let anode = parsed.nodes[alt_id.index as usize]
            let alt_last = ai + 1u32 == alt_count
            let alt_miss = if alt_last { missed } else { builder.continuation(none, anode.span) }
            if anode.kind.is(NodeKind.PatternWildcard) {
                if guard_id.is_none() {
                    builder.values.truncate(base_vals)
                    let matched = builder.continuation(none, arm.span)
                    let edge = builder.edge(matched)
                    builder.close(Terminator.Jump(take edge))
                    arms.push((branch_id, matched, none, none, List<usize>()))
                    break
                }
                let matched = builder.continuation(none, arm.span)
                let edge = builder.edge(matched)
                builder.close(Terminator.Jump(take edge))
                arms.push((branch_id, matched, guard_id, present(alt_miss), List<usize>()))
                if !alt_last { builder.enter(alt_miss) }
                continue
            }
            if !anode.kind.is(NodeKind.PatternTuple) || (anode.children.end - anode.children.begin) as usize != arity {
                throw LoweringError.Inconsistent(anode.span)
            }
            var saved_locals = List<LocalValue>()
            for ci in 0usize..arity {
                let sp_id = child(parsed, anode, ci)
                let sp_node = parsed.nodes[sp_id.index as usize]
                let comp = builder.values[base_vals + ci]
                if sp_node.kind.is(NodeKind.PatternWildcard) { continue }
                if let present(payload) = builder.types.optional_payload_of(comp.value_type) {
                    let is_none = sp_node.kind.is(NodeKind.None) ||
                        (sp_node.kind.is(NodeKind.PatternVariant) && sp_node.children.end - sp_node.children.begin == 1u32)
                    if is_none {
                        let cont = builder.continuation(none, sp_node.span)
                        let yes_drop = builder.continuation(present(builder.types.copy_value_type(payload)), sp_node.span)
                        let yes_edge = builder.edge(yes_drop)
                        let no_edge = builder.edge(cont)
                        builder.close(Terminator.SwitchOptional(payload, comp.slot, take yes_edge, take no_edge))
                        builder.enter(yes_drop)
                        let _ = try builder.pop_value(sp_node.span)
                        saved_locals.clear()
                        while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) }
                        let miss_edge = builder.edge(alt_miss)
                        while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                        builder.close(Terminator.Jump(take miss_edge))
                        builder.enter(cont)
                        continue
                    }
                    if sp_node.kind.is(NodeKind.PatternVariant) && sp_node.children.end - sp_node.children.begin == 2u32 {
                        let inner_id = child(parsed, sp_node, 1usize)
                        let cont = builder.continuation(present(builder.types.copy_value_type(payload)), sp_node.span)
                        let yes_edge = builder.edge(cont)
                        saved_locals.clear()
                        while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) }
                        let no_edge = builder.edge(alt_miss)
                        while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                        builder.close(Terminator.SwitchOptional(payload, comp.slot, take yes_edge, take no_edge))
                        builder.enter(cont)
                        let inner_val = try builder.pop_value(sp_node.span)
                        if let present(sp_f) = expressions.expression(sp_id),
                            let present(Binding.TaggedPattern(false, present(slot)) | Binding.OptionalPattern(present(slot))) = sp_f.binding {
                            try builder.bind(expressions, slot, inner_val, sp_node.span)
                        } else if let present(in_f) = expressions.expression(inner_id), let present(Binding.Local(slot)) = in_f.binding {
                            try builder.bind(expressions, slot, inner_val, sp_node.span)
                        } else if let present(in_f) = expressions.expression(inner_id), let present(Binding.TuplePattern) = in_f.binding {
                            try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, inner_id, inner_val, present(alt_miss), mark, present(arm_id))
                        } else if !parsed.nodes[inner_id.index as usize].kind.is(NodeKind.PatternWildcard) {
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, inner_id, inner_val, present(alt_miss), mark, present(arm_id))
                        }
                        continue
                    }
                }
                if sp_node.kind.is(NodeKind.PatternOr) {
                    let sub_n = pattern_count(sp_node)
                    var or_slots = List<usize>()
                    var or_types = List<DataType>()
                    let first_sub = pattern_alternative(parsed, sp_id, sp_node, 0u32)
                    if let present(f0) = expressions.expression(first_sub),
                        let present(Binding.PayloadPattern(ord0, first0)) = f0.binding,
                        let present(own0) = f0.enumeration {
                        let fn0 = parsed.nodes[first_sub.index as usize]
                        let vt0 = read checked[own0.module_index].enumerations[own0.index].variants[ord0].types
                        for pp in first0..fn0.children.end {
                            let fidx = (pp - first0) as usize
                            let cid = parsed.children[pp as usize]
                            if let present(cf) = expressions.expression(cid), let present(Binding.Local(s)) = cf.binding {
                                let cty = if let present(t) = value_type(mut builder.types, cf) { t } else if fidx < vt0.len() { vt0[fidx] } else { throw LoweringError.Inconsistent(sp_node.span) }
                                or_slots.push(s)
                                or_types.push(cty)
                            }
                        }
                    }
                    if !or_slots.is_empty() {
                        let cont = builder.continuation(none, sp_node.span, false, take or_types)
                        for si in 0u32..sub_n {
                            let sub_id = pattern_alternative(parsed, sp_id, sp_node, si)
                            let sub_last = si + 1u32 == sub_n
                            let sub_next = if sub_last { alt_miss } else { builder.continuation(none, sp_node.span) }
                            let cur_comp = builder.values[base_vals + ci]
                            let present(sub_f) = expressions.expression(sub_id) else { throw LoweringError.Inconsistent(sp_node.span) }
                            if let present(Binding.PatternVariant(bits)) = sub_f.binding, let present(owner) = sub_f.enumeration {
                                builder.emit(Operation.EnumTest(owner, bits, cur_comp.slot), Scalar.Bool, sp_node.span)
                                let ok = try builder.pop_value(sp_node.span)
                                let yes = builder.edge(cont)
                                saved_locals.clear()
                                if sub_last { while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) } }
                                let no = builder.edge(sub_next)
                                while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                                builder.close(Terminator.Branch(ok.slot, take yes, take no))
                            } else if let present(Binding.PayloadPattern(ordinal, first)) = sub_f.binding, let present(owner) = sub_f.enumeration {
                                let sub_n_node = parsed.nodes[sub_id.index as usize]
                                let sub_end = sub_n_node.children.end
                                let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                                let acc = builder.continuation(none, sp_node.span)
                                let yes = builder.edge(acc)
                                for field in vtypes.as_slice() { builder.blocks[acc].parameters.push(field) }
                                saved_locals.clear()
                                if sub_last { while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) } }
                                let no = builder.edge(sub_next)
                                while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                                builder.close(Terminator.BranchVariant(owner, ordinal, cur_comp.slot, take yes, take no))
                                builder.enter(acc)
                                var popped = with_capacity<Value>((sub_end - first) as usize)
                                for _ in first..sub_end { popped.push(try builder.pop_value(sp_node.span)) }
                                popped.reverse()
                                var lead_args = List<usize>()
                                for pp in first..sub_end {
                                    let cid = parsed.children[pp as usize]
                                    if let present(cf) = expressions.expression(cid), let present(Binding.Local(_)) = cf.binding {
                                        lead_args.push(popped[(pp - first) as usize].slot)
                                    }
                                }
                                let base_e = builder.edge(cont)
                                for ex in base_e.arguments.as_slice() { lead_args.push(ex) }
                                builder.close(Terminator.Jump(Edge(cont, take lead_args)))
                            } else {
                                let yes = builder.edge(cont)
                                builder.close(Terminator.Jump(take yes))
                                break
                            }
                            if !sub_last { builder.enter(sub_next) }
                        }
                        let prefix = or_slots.len()
                        if prefix == 0usize { builder.enter(cont) }
                        else {
                            builder.enter(cont, prefix)
                            var bound_vals = with_capacity<Value>(prefix)
                            for _ in 0usize..prefix { bound_vals.push(try builder.pop_value(sp_node.span)) }
                            bound_vals.reverse()
                            for bi in 0usize..prefix { try builder.bind(expressions, or_slots[bi], bound_vals[bi], sp_node.span) }
                        }
                    } else {
                        let comp_val = builder.values[base_vals + ci]
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sp_id, comp_val, present(alt_miss), mark, present(arm_id))
                    }
                    continue
                }
                if sp_node.kind.is(NodeKind.PatternRange) || sp_node.kind.is(NodeKind.PatternAt) || sp_node.kind.is(NodeKind.PatternArray) {
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sp_id, comp, present(alt_miss), mark, present(arm_id))
                    continue
                }
                let present(sf) = expressions.expression(sp_id) else { throw LoweringError.Inconsistent(sp_node.span) }
                if let present(Binding.Local(slot)) = sf.binding {
                    try builder.bind(expressions, slot, comp, sp_node.span)
                    continue
                }
                if let present(Binding.PatternVariant(bits)) = sf.binding, let present(owner) = sf.enumeration {
                    builder.emit(Operation.EnumTest(owner, bits, comp.slot), Scalar.Bool, sp_node.span)
                    let ok = try builder.pop_value(sp_node.span)
                    let cont = builder.continuation(none, sp_node.span)
                    let yes = builder.edge(cont)
                    saved_locals.clear()
                    while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) }
                    let no = builder.edge(alt_miss)
                    while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                    builder.close(Terminator.Branch(ok.slot, take yes, take no))
                    builder.enter(cont)
                    continue
                }
                if let present(Binding.PayloadPattern(ordinal, first)) = sf.binding, let present(owner) = sf.enumeration {
                    let end = sp_node.children.end
                    let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
                    let cont = builder.continuation(none, sp_node.span)
                    let yes = builder.edge(cont)
                    for field in vtypes.as_slice() { builder.blocks[cont].parameters.push(field) }
                    saved_locals.clear()
                    while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) }
                    let no = builder.edge(alt_miss)
                    while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                    builder.close(Terminator.BranchVariant(owner, ordinal, comp.slot, take yes, take no))
                    builder.enter(cont)
                    var popped = with_capacity<Value>((end - first) as usize)
                    for _ in first..end { popped.push(try builder.pop_value(sp_node.span)) }
                    popped.reverse()
                    for pp in first..end {
                        let cid = parsed.children[pp as usize]
                        let fv = popped[(pp - first) as usize]
                        if let present(cf) = expressions.expression(cid), let present(Binding.Local(slot)) = cf.binding {
                            try builder.bind(expressions, slot, fv, sp_node.span)
                        } else if !parsed.nodes[cid.index as usize].kind.is(NodeKind.PatternWildcard) {
                            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, cid, fv, present(alt_miss), mark, present(arm_id))
                        }
                    }
                    continue
                }
                if let present(bits) = sf.integer, let present(sc) = comp.value_type.scalar() {
                    let literal = if sc.is(Scalar.Bool) { Operation.Boolean(bits != 0u128) }
                        else { Operation.Integer(sc, bits) }
                    builder.emit(literal, sc, sp_node.span)
                    let lit = try builder.pop_value(sp_node.span)
                    builder.emit(Operation.Compare(Comparison.Equal, sc, comp.slot, lit.slot), Scalar.Bool, sp_node.span)
                    let ok = try builder.pop_value(sp_node.span)
                    let cont = builder.continuation(none, sp_node.span)
                    let yes = builder.edge(cont)
                    saved_locals.clear()
                    while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) }
                    let no = builder.edge(alt_miss)
                    while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                    builder.close(Terminator.Branch(ok.slot, take yes, take no))
                    builder.enter(cont)
                    continue
                }
                if sp_node.kind.is(NodeKind.Boolean), comp.value_type.is_scalar(Scalar.Bool) {
                    let bval = if let present(bits) = sf.integer { bits != 0u128 } else { false }
                    builder.emit(Operation.Boolean(bval), Scalar.Bool, sp_node.span)
                    let lit = try builder.pop_value(sp_node.span)
                    builder.emit(Operation.Compare(Comparison.Equal, Scalar.Bool, comp.slot, lit.slot), Scalar.Bool, sp_node.span)
                    let ok = try builder.pop_value(sp_node.span)
                    let cont = builder.continuation(none, sp_node.span)
                    let yes = builder.edge(cont)
                    saved_locals.clear()
                    while builder.locals.len() > mark { saved_locals.push(builder.locals.pop().or_panic()) }
                    let no = builder.edge(alt_miss)
                    while let present(lb) = saved_locals.pop() { builder.locals.push(take lb) }
                    builder.close(Terminator.Branch(ok.slot, take yes, take no))
                    builder.enter(cont)
                    continue
                }
                throw LoweringError.Inconsistent(sp_node.span)
            }
            if guard_id.is_none() { builder.values.truncate(base_vals) }
            var arm_slots = List<usize>()
            var arm_types = List<DataType>()
            var arm_vals = List<usize>()
            for li in mark..builder.locals.len() {
                arm_slots.push(builder.locals[li].id)
                arm_types.push(builder.locals[li].value.value_type)
                arm_vals.push(builder.locals[li].value.slot)
            }
            builder.leave_scope(mark, arm.span, false)
            let matched = builder.continuation(none, arm.span, false, take arm_types)
            let base_edge = builder.edge(matched)
            var full_args = take arm_vals
            for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
            builder.close(Terminator.Jump(Edge(matched, take full_args)))
            arms.push((branch_id, matched, guard_id, if guard_id.is_present() { present(alt_miss) } else { none }, take arm_slots))
            if !alt_last { builder.enter(alt_miss) }
        }
        builder.enter(missed)
        if last { builder.close(Terminator.Abort) }
    }
    if let present(block) = joined { builder.work.push(Work.Enter(block)) }
    while let present((branch, blk, guard_opt, missed_opt, arm_slots)) = arms.pop() {
        if let present(guard_expr) = guard_opt, let present(missed_blk) = missed_opt {
            builder.work.push(Work.GuardBranch(branch, missed_blk, joined, mark, parsed.nodes[guard_expr.index as usize].span, arity, none, none, none))
            builder.work.push(Work.Evaluate(guard_expr))
        } else {
            if let present(join) = joined { builder.work.push(Work.Jump(join)) }
            builder.work.push(Work.LeaveScope(mark, item.span))
            builder.work.push(Work.Evaluate(branch))
        }
        let prefix = arm_slots.len()
        for slot in arm_slots.as_slice() {
            builder.work.push(Work.BindPayload(slot, item.span))
        }
        builder.work.push(if prefix == 0usize { Work.Enter(blk) } else { Work.EnterReadArm(blk, prefix) })
    }
}

pub parent fn lower_match<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read signature: frontend.Function, id: NodeId, read checked: List<CheckedModule>): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let span = item.span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(span) }
    let scrutinee = child(parsed, item, 0usize)
    let scrutinee_node = parsed.nodes[scrutinee.index as usize]
    if scrutinee_node.kind.is(NodeKind.Tuple) && expressions.expression(scrutinee).is_none() {
        let arity = (scrutinee_node.children.end - scrutinee_node.children.begin) as usize
        var comps = with_capacity<Value>(arity)
        for _ in 0usize..arity { comps.push(try builder.pop_value(span)) }
        comps.reverse()
        let base_vals = builder.values.len()
        let fact_vt = value_type(mut builder.types, fact)
        let joined = if let present(result) = fact_vt {
            let owned = owns_value(checked, builder.types, result)
            present(builder.continuation(present(result), span, owned))
        } else { none }
        for v in comps.as_slice() { builder.values.push(v) }
        return try lower_tuple_match_values(mut builder, source, parsed, expressions, checked, item, arity, base_vals, joined)
    }
    let present(subject) = expressions.expression(scrutinee) else { throw LoweringError.Inconsistent(span) }
    let readonly = if let present(Binding.ReadMatchPlace(place)) = subject.binding { present(place) } else { none }
    let mutable = if let present(Operator.Mut) = optional_operator(source, item) { true } else { false }
    let evaluated = if let present(Binding.ReadOptionalCell(storage, payload)) = subject.binding {
        present(try optional_cell_pointer(mut builder, storage, payload, span))
    } else if readonly.is_none() { present(try builder.pop_value(span)) } else { none }
    let fact_vt = value_type(mut builder.types, fact)
    let joined = if let present(result) = fact_vt {
        let owned = owns_value(checked, builder.types, result)
        present(builder.continuation(present(result), span, owned))
    } else { none }
    var temporary: usize? = none
    let input = if item.operation.is_none(), let present(owner) = evaluated, let present(root) = owner.root {
        var candidate: Value? = none
        if builder.types.enumeration_of(owner.value_type).is_present() {
            candidate = present(try builder.read_value(owner, span))
        } else if let present(CopyPayload.Product(_)) = builder.types.optional_payload_of(owner.value_type), owns_value(checked, builder.types, owner.value_type) {
            try builder.borrow_owned_optional(owner, span)
            candidate = present(try builder.pop_value(span))
        }
        if let present(value) = candidate {
            temporary = present(root)
            for binding in builder.locals.as_slice() {
                if binding.value.root == present(root) { temporary = none; break }
            }
            candidate
        } else { evaluated }
    } else { evaluated }
    if let present(input) = input, (builder.types.byte_slice_pointer_of(input.value_type).is_present() ||
        (if let present((_, acc)) = builder.types.optional_cell_of(input.value_type), let PointerAccess.Mut = acc { true } else { false }) ||
        builder.types.outcome_of(input.value_type).is_present() || builder.types.optional_payload_of(input.value_type).is_present()) {
        return try lower_tagged_match(mut builder, source, parsed, expressions, item, input, joined, checked, temporary)
    }
    if let present(input) = input, let present(tuple_id) = builder.types.product_of(input.value_type), input.root.is_none() {
        return try lower_tuple_match(mut builder, source, parsed, expressions, checked, item, input, tuple_id, joined)
    }
    let is_scalar_or_seq = if let present(input) = input {
        if let present((_, _)) = builder.types.array_place(input.value_type) { true }
        else if builder.types.array_of(input.value_type).is_present() { true }
        else if input.value_type.scalar().is_present() { true }
        else { builder.types.tracked_slice_of(input.value_type).is_present() || builder.types.mutable_bytes_of(input.value_type).is_present() }
    } else { false }
    if is_scalar_or_seq, let present(raw_input) = input {
        let subj = if builder.types.array_of(raw_input.value_type).is_present() {
            try builder.address(raw_input, span)
            try builder.pop_value(span)
        } else { raw_input }
        let subj_ty = subj.value_type
        let subject_position = builder.values.len()
        builder.values.push(subj)
        let mark = builder.locals.len()
        var arms = List<(NodeId, usize, NodeId?, usize?, List<usize>)>()
        for position in (item.children.begin + 1u32)..item.children.end {
            let arm_id = parsed.children[position as usize]
            let arm = parsed.nodes[arm_id.index as usize]
            let arm_count = arm.children.end - arm.children.begin
            let pattern = child(parsed, arm, 0usize)
            let branch_id = child(parsed, arm, (arm_count - 1u32) as usize)
            let guard_id = if arm_count == 3u32 {
                let g = child(parsed, arm, 1usize)
                present(if parsed.nodes[g.index as usize].kind.is(NodeKind.Guard) {
                    child(parsed, parsed.nodes[g.index as usize], 0usize)
                } else { g })
            } else { none }
            let pnode = parsed.nodes[pattern.index as usize]
            let last = position + 1u32 == item.children.end
            if pnode.kind.is(NodeKind.PatternWildcard) {
                if guard_id.is_none() {
                    builder.values.truncate(subject_position)
                    let matched = builder.continuation(none, arm.span)
                    let jump = builder.edge(matched)
                    builder.close(Terminator.Jump(take jump))
                    arms.push((branch_id, matched, none, none, List<usize>()))
                    break
                }
                let matched = builder.continuation(none, arm.span)
                let missed = builder.continuation(none, arm.span)
                let jump = builder.edge(matched)
                builder.close(Terminator.Jump(take jump))
                arms.push((branch_id, matched, guard_id, present(missed), List<usize>()))
                builder.enter(missed)
                if last { builder.close(Terminator.Abort) }
                continue
            }
            let count = pattern_count(pnode)
            if count == 1u32 {
                let missed = builder.continuation(none, arm.span)
                let cur_subj = builder.values[subject_position]
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pattern, cur_subj, present(missed), mark, present(arm_id))
                if guard_id.is_none() { builder.values.truncate(subject_position) }
                var arm_slots = List<usize>()
                var arm_types = List<DataType>()
                var arm_vals = List<usize>()
                for li in mark..builder.locals.len() {
                    arm_slots.push(builder.locals[li].id)
                    arm_types.push(builder.locals[li].value.value_type)
                    arm_vals.push(builder.locals[li].value.slot)
                }
                builder.leave_scope(mark, arm.span, false)
                let matched = builder.continuation(none, arm.span, false, take arm_types)
                let base_edge = builder.edge(matched)
                var full_args = take arm_vals
                for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                builder.close(Terminator.Jump(Edge(matched, take full_args)))
                arms.push((branch_id, matched, guard_id, if guard_id.is_present() { present(missed) } else { none }, take arm_slots))
                builder.enter(missed)
                if last { builder.close(Terminator.Abort) }
            } else {
                var bound_slots = List<usize>()
                var bound_types = List<DataType>()
                collect_pattern_bindings(source, parsed, expressions, checked, mut builder.types, pattern, mut bound_slots, mut bound_types, false, present(arm_id), present(subj_ty))
                let saved_subj = builder.values[subject_position]
                if guard_id.is_none() { builder.values.truncate(subject_position) }
                let matched = builder.continuation(none, arm.span, false, take bound_types)
                if guard_id.is_none() { builder.values.push(saved_subj) }
                let missed = builder.continuation(none, arm.span)
                for pi in 0u32..count {
                    let alt_id = pattern_alternative(parsed, pattern, pnode, pi)
                    let alt_span = parsed.nodes[alt_id.index as usize].span
                    let alt_last = pi + 1u32 == count
                    let alt_miss = if alt_last { missed } else { builder.continuation(none, alt_span) }
                    let cur_subj = builder.values[subject_position]
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, alt_id, cur_subj, present(alt_miss), mark, present(arm_id))
                    var full_args = List<usize>()
                    for bslot in bound_slots.as_slice() {
                        let bpos = try builder.local_position(bslot, arm.span)
                        full_args.push(builder.locals[bpos].value.slot)
                    }
                    builder.leave_scope(mark, arm.span, false)
                    if guard_id.is_none() { builder.values.truncate(subject_position) }
                    let base_edge = builder.edge(matched)
                    for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                    builder.close(Terminator.Jump(Edge(matched, take full_args)))
                    if !alt_last { builder.enter(alt_miss) }
                }
                arms.push((branch_id, matched, guard_id, if guard_id.is_present() { present(missed) } else { none }, take bound_slots))
                builder.enter(missed)
                if last { builder.close(Terminator.Abort) }
            }
        }
        if let present(block) = joined { builder.work.push(Work.Enter(block)) }
        while let present((branch, target, guard_opt, missed_opt, arm_slots)) = arms.pop() {
            if let present(guard_id) = guard_opt, let present(missed_blk) = missed_opt {
                builder.work.push(Work.GuardBranch(branch, missed_blk, joined, mark, parsed.nodes[guard_id.index as usize].span, 1usize, none, none, none))
                builder.work.push(Work.Evaluate(guard_id))
            } else {
                if let present(block) = joined { builder.work.push(Work.Jump(block)) }
                builder.work.push(Work.LeaveScope(mark, parsed.nodes[branch.index as usize].span))
                builder.work.push(Work.Evaluate(branch))
            }
            let prefix = arm_slots.len()
            for slot in arm_slots.as_slice() {
                builder.work.push(Work.BindPayload(slot, parsed.nodes[branch.index as usize].span))
            }
            builder.work.push(if prefix == 0usize { Work.Enter(target) } else { Work.EnterReadArm(target, prefix) })
        }
        return
    }
    if let present(input) = input { builder.values.push(input) }
    var arms = with_capacity<(NodeId, NodeId, usize, usize, List<usize?>, usize?, NodeId?, usize?, List<usize>, List<(usize, usize)>, bool, (EnumId, usize, usize, NodeId, u32)?)>((item.children.end - item.children.begin - 1u32) as usize)
    let mark = builder.locals.len()
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm_id = parsed.children[position as usize]
        let arm = parsed.nodes[arm_id.index as usize]
        let arm_count = arm.children.end - arm.children.begin
        let pattern = child(parsed, arm, 0usize)
        let branch_id = child(parsed, arm, (arm_count - 1u32) as usize)
        let guard_id = if arm_count == 3u32 {
            let g = child(parsed, arm, 1usize)
            present(if parsed.nodes[g.index as usize].kind.is(NodeKind.Guard) {
                child(parsed, parsed.nodes[g.index as usize], 0usize)
            } else { g })
        } else { none }
        if let present(place) = readonly {
            let alternatives = parsed.nodes[pattern.index as usize]
            let or_pattern = alternatives.kind.is(NodeKind.PatternOr)
            if or_pattern {
                var bound_slots = List<usize>()
                var bound_types = List<DataType>()
                collect_pattern_bindings(source, parsed, expressions, checked, mut builder.types, pattern, mut bound_slots, mut bound_types, true, present(arm_id))
                let matched = builder.continuation(none, arm.span, false, take bound_types)
                let count = pattern_count(alternatives)
                for index in 0u32..count {
                    let alternative = pattern_alternative(parsed, pattern, alternatives, index)
                    if let present(fact) = expressions.expression(alternative),
                        let present(Binding.PayloadPattern(ordinal, first)) = fact.binding,
                        let present(owner) = fact.enumeration {
                        let (target, fields) = try read_arm(mut builder, parsed, expressions, checked, owner, ordinal, alternative, first, arm.span, mutable)
                        let address = try storage_place(mut builder, source, parsed, checked, expressions, signature, place, mutable)
                        let missed = builder.continuation(none, arm.span)
                        let yes = builder.edge(target)
                        let no = builder.edge(missed)
                        try branch_read_enum(mut builder, checked, owner, ordinal, address.slot, take yes, take no, arm.span)
                        builder.enter(target, fields)
                        var popped = with_capacity<Value>(fields)
                        for _ in 0usize..fields { popped.push(try builder.pop_value(arm.span)) }
                        popped.reverse()
                        let base_idx = builder.locals.len()
                        for pi in 1usize..fields { builder.locals.push(LocalValue(1000000000usize, popped[pi])) }
                        let field_nodes = pattern_field_nodes(source, parsed, checked, owner, ordinal, alternative, first)
                        for off in 0usize..field_nodes.len() {
                            let fv = if off == 0usize { popped[0usize] } else {
                                let v = builder.locals[base_idx + off - 1usize].value
                                builder.locals[base_idx + off - 1usize].value.root = none
                                v
                            }
                            if let present(fid) = field_nodes[off] {
                                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, fid, fv, present(missed), mark, present(arm_id))
                            }
                        }
                        if fields > 1usize {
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
                        var full_args = List<usize>()
                        for bslot in bound_slots.as_slice() {
                            let bpos = try builder.local_position(bslot, arm.span)
                            full_args.push(builder.locals[bpos].value.slot)
                        }
                        builder.leave_scope(mark, arm.span, false)
                        let base_edge = builder.edge(matched)
                        for existing in base_edge.arguments.as_slice() { full_args.push(existing) }
                        builder.close(Terminator.Jump(Edge(matched, take full_args)))
                        builder.enter(missed)
                    } else {
                        let edge = builder.edge(matched)
                        builder.close(Terminator.Jump(take edge))
                    }
                }
                let bcount = bound_slots.len()
                arms.push((branch_id, pattern, matched, bcount, List<usize?>(), none, guard_id, if guard_id.is_present() { present(builder.current) } else { none }, take bound_slots, List<(usize, usize)>(), false, none))
                if position + 1u32 == item.children.end && builder.blocks[builder.current].terminator.is_none() {
                    builder.close(Terminator.Abort)
                }
                continue
            }
            if let present(fact) = expressions.expression(pattern),
                let present(Binding.PayloadPattern(ordinal, first)) = fact.binding,
                let present(owner) = fact.enumeration {
                let (target, fields) = try read_arm(mut builder, parsed, expressions, checked, owner, ordinal, pattern, first, arm.span, mutable)
                let address = try storage_place(mut builder, source, parsed, checked, expressions, signature, place, mutable)
                let missed = builder.continuation(none, arm.span)
                let yes = builder.edge(target)
                let no = builder.edge(missed)
                try branch_read_enum(mut builder, checked, owner, ordinal, address.slot, take yes, take no, arm.span)
                arms.push((branch_id, pattern, target, fields, List<usize?>(), none, guard_id, present(missed), List<usize>(), List<(usize, usize)>(), false, none))
                builder.enter(missed)
            } else {
                let target = builder.continuation(none, arm.span)
                let edge = builder.edge(target)
                builder.close(Terminator.Jump(take edge))
                arms.push((branch_id, pattern, target, 0usize, List<usize?>(), none, none, none, List<usize>(), List<(usize, usize)>(), false, none))
            }
            if position + 1u32 == item.children.end && builder.blocks[builder.current].terminator.is_none() {
                builder.close(Terminator.Abort)
            }
            continue
        }
        let input = try builder.pop_value(arm.span)
        if let present(_) = builder.types.read_enumeration_place(input.value_type) {
            let alternatives = parsed.nodes[pattern.index as usize]
            let or_pattern = alternatives.kind.is(NodeKind.PatternOr)
            let last_rd = position + 1u32 == item.children.end
            if or_pattern {
                var bound_slots = List<usize>()
                var bound_types = List<DataType>()
                collect_pattern_bindings(source, parsed, expressions, checked, mut builder.types, pattern, mut bound_slots, mut bound_types, true, present(arm_id), present(input.value_type))
                let matched = builder.continuation(none, arm.span, false, take bound_types)
                let count = pattern_count(alternatives)
                var cur_input = input
                for index in 0u32..count {
                    let alternative = pattern_alternative(parsed, pattern, alternatives, index)
                    if let present(fact) = expressions.expression(alternative),
                        let present(Binding.PayloadPattern(ordinal, first)) = fact.binding,
                        let present(owner) = fact.enumeration {
                        let cur_slot = cur_input.slot
                        let cur_ty = cur_input.value_type
                        builder.values.push(Value(cur_slot, cur_ty, none))
                        let (target, fields) = try read_arm(mut builder, parsed, expressions, checked, owner, ordinal, alternative, first, arm.span, false)
                        let yes = builder.edge(target)
                        let missed = builder.continuation(none, arm.span)
                        let no = builder.edge(missed)
                        let _ = builder.values.pop()
                        try branch_read_enum(mut builder, checked, owner, ordinal, cur_slot, take yes, take no, arm.span)
                        builder.enter(target, fields)
                        var popped = with_capacity<Value>(fields)
                        for _ in 0usize..fields { popped.push(try builder.pop_value(arm.span)) }
                        popped.reverse()
                        let base_idx = builder.locals.len()
                        for pi in 1usize..fields { builder.locals.push(LocalValue(1000000000usize, popped[pi])) }
                        let field_nodes = pattern_field_nodes(source, parsed, checked, owner, ordinal, alternative, first)
                        for off in 0usize..field_nodes.len() {
                            let fv = if off == 0usize { popped[0usize] } else {
                                let v = builder.locals[base_idx + off - 1usize].value
                                builder.locals[base_idx + off - 1usize].value.root = none
                                v
                            }
                            if let present(fid) = field_nodes[off] {
                                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, fid, fv, present(missed), mark, present(arm_id))
                            }
                        }
                        if fields > 1usize {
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
                        let _ = try builder.pop_value(arm.span)
                        var full_args = List<usize>()
                        for bslot in bound_slots.as_slice() {
                            let bpos = try builder.local_position(bslot, arm.span)
                            full_args.push(builder.locals[bpos].value.slot)
                        }
                        builder.leave_scope(mark, arm.span, false)
                        let base_edge = builder.edge(matched)
                        for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                        builder.close(Terminator.Jump(Edge(matched, take full_args)))
                        builder.enter(missed)
                        cur_input = try builder.pop_value(arm.span)
                    } else {
                        let edge = builder.edge(matched)
                        builder.close(Terminator.Jump(take edge))
                    }
                }
                let bcount = bound_slots.len()
                arms.push((branch_id, pattern, matched, bcount, List<usize?>(), none, guard_id, none, take bound_slots, List<(usize, usize)>(), false, none))
                if last_rd && builder.blocks[builder.current].terminator.is_none() {
                    builder.close(Terminator.Abort)
                } else if builder.blocks[builder.current].terminator.is_none() {
                    builder.values.push(cur_input)
                }
                continue
            }
            if let present(fact) = expressions.expression(pattern),
                let present(Binding.PayloadPattern(ordinal, first)) = fact.binding,
                let present(owner) = fact.enumeration {
                let has_nested_rd = arm_has_nested_subpattern(parsed, expressions, pattern, first)
                let can_miss_rd = (guard_id.is_present() || has_nested_rd) && !last_rd
                let cur_slot = input.slot
                let cur_ty = input.value_type
                if can_miss_rd { builder.values.push(Value(cur_slot, cur_ty, none)) }
                let (target, fields) = try read_arm(mut builder, parsed, expressions, checked, owner, ordinal, pattern, first, arm.span, false)
                let yes = builder.edge(target)
                if !can_miss_rd { builder.values.push(Value(cur_slot, cur_ty, none)) }
                let missed = builder.continuation(none, arm.span)
                let no = builder.edge(missed)
                let _ = builder.values.pop()
                try branch_read_enum(mut builder, checked, owner, ordinal, cur_slot, take yes, take no, arm.span)
                arms.push((branch_id, pattern, target, fields, List<usize?>(), none, guard_id, if can_miss_rd { present(missed) } else { none }, List<usize>(), List<(usize, usize)>(), can_miss_rd, none))
                builder.enter(missed)
                let next_in = try builder.pop_value(arm.span)
                if last_rd { builder.close(Terminator.Abort) } else { builder.values.push(next_in) }
            } else {
                let bind_slot = if let present(pf) = expressions.expression(pattern),
                    let present(Binding.Local(s)) = pf.binding { present(s) } else { none }
                if let present(slot) = bind_slot {
                    let target = builder.continuation(none, arm.span, false, alloc.vec.from_array([input.value_type]))
                    let base_edge = builder.edge(target)
                    var full_args = alloc.vec.from_array([input.slot])
                    for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                    builder.close(Terminator.Jump(Edge(target, take full_args)))
                    arms.push((branch_id, pattern, target, 1usize, List<usize?>(), none, none, none, alloc.vec.from_array([slot]), List<(usize, usize)>(), false, none))
                } else {
                    let target = builder.continuation(none, arm.span)
                    let edge = builder.edge(target)
                    builder.close(Terminator.Jump(take edge))
                    arms.push((branch_id, pattern, target, 0usize, List<usize?>(), none, none, none, List<usize>(), List<(usize, usize)>(), false, none))
                }
            }
            continue
        }
        let last = position + 1u32 == item.children.end
        if let present(fact) = expressions.expression(pattern), let present(Binding.PayloadPattern(ordinal, first)) = fact.binding {
            let matched = builder.continuation(none, arm.span)
            let present(owner) = fact.enumeration else { throw LoweringError.Inconsistent(arm.span) }
            let vtypes = read checked[owner.module_index].enumerations[owner.index].variants[ordinal].types
            let input_root = input.root
            let has_nested_arm = arm_has_nested_subpattern(parsed, expressions, pattern, first)
            if let present(source_root) = input_root, !checked[owner.module_index].enumerations[owner.index].has_payloads {
                let can_miss = guard_id.is_present() && !last
                let subject = try builder.read_value(input, arm.span)
                let yes = if can_miss {
                    builder.values.push(input)
                    builder.edge(matched)
                } else {
                    let edge = builder.edge(matched)
                    if !last { builder.values.push(input) }
                    take edge
                }
                let missed = builder.continuation(none, arm.span)
                let no = builder.edge(missed)
                try branch_read_enum(mut builder, checked, owner, ordinal, subject.slot, take yes, take no, arm.span)
                arms.push((branch_id, pattern, matched, 0usize, List<usize?>(), present(source_root), guard_id, if can_miss { present(missed) } else { none }, List<usize>(), List<(usize, usize)>(), can_miss, none))
                builder.enter(missed)
                if last { builder.close(Terminator.Abort) }
            } else if let present(source_root) = input_root {
                var any_owned_field = false
                for fty in vtypes.as_slice() {
                    if owns_value(checked, builder.types, fty) { any_owned_field = true; break }
                }
                if (guard_id.is_present() || has_nested_arm) && !last && (!any_owned_field || guard_id.is_present()) {
                    builder.emit_value(Operation.BorrowOwned(source_root, false), input.value_type, arm.span)
                    let bv = try builder.pop_value(arm.span)
                    let rd_ty = builder.types.place(Pointee.Enumeration(owner), PointerAccess.Read)
                    builder.emit_value(Operation.Ext(ExtOp.make(3u8, rd_ty, bv.slot)), rd_ty, arm.span)
                    let rd_v = try builder.pop_value(arm.span)
                    builder.values.push(input)
                    let (target, fields) = try read_arm(mut builder, parsed, expressions, checked, owner, ordinal, pattern, first, arm.span, false)
                    let yes = builder.edge(target)
                    let missed = builder.continuation(none, arm.span)
                    let no = builder.edge(missed)
                    builder.close(Terminator.BranchReadVariant(owner, ordinal, rd_v.slot, take yes, take no))
                    let consume_info = if any_owned_field { present((owner, ordinal, source_root, pattern, first)) } else { none }
                    let drop_r = if any_owned_field { none } else { present(source_root) }
                    arms.push((branch_id, pattern, target, fields, List<usize?>(), drop_r, guard_id, present(missed), List<usize>(), List<(usize, usize)>(), false, consume_info))
                    // This arm enters through the read arm `target`; `matched` has no predecessor but
                    // every block needs a terminator.
                    builder.blocks[matched].terminator = present(Terminator.Abort)
                    builder.enter(missed)
                } else {
                    let yes = builder.edge(matched)
                    var owned_fields = List<usize?>()
                    for ty in vtypes.as_slice() {
                        if owns_value(checked, builder.types, ty) {
                            owned_fields.push(builder.new_root(ty).root)
                        } else {
                            owned_fields.push(none)
                            builder.blocks[matched].parameters.push(ty)
                        }
                    }
                    if !last { builder.values.push(input) }
                    let missed = builder.continuation(none, arm.span)
                    let no = builder.edge(missed)
                    let saved_fields = owned_fields.as_slice().to_vec()
                    builder.close(Terminator.BranchOwnedVariant(owner, ordinal, source_root, take owned_fields, take yes, take no))
                    arms.push((branch_id, pattern, matched, 0usize, take saved_fields, none, guard_id, if guard_id.is_present() { present(missed) } else { none }, List<usize>(), List<(usize, usize)>(), false, none))
                    builder.enter(missed)
                    if last { builder.close(Terminator.Abort) }
                }
            } else {
                let operand = input.slot
                let can_miss = (guard_id.is_present() || has_nested_arm) && !last
                if can_miss {
                    builder.values.push(input)
                    builder.blocks[matched].parameters.push(builder.types.enumeration_data(owner))
                }
                let yes = builder.edge(matched)
                for field in vtypes.as_slice() { builder.blocks[matched].parameters.push(field) }
                if !can_miss && !last { builder.values.push(Value(operand, builder.types.enumeration_data(owner), none)) }
                let missed = builder.continuation(none, arm.span)
                let no = builder.edge(missed)
                builder.close(Terminator.BranchVariant(owner, ordinal, operand, take yes, take no))
                arms.push((branch_id, pattern, matched, 0usize, List<usize?>(), none, guard_id, if can_miss { present(missed) } else { none }, List<usize>(), List<(usize, usize)>(), can_miss, none))
                builder.enter(missed)
                if last { builder.close(Terminator.Abort) }
            }
        } else if input.root.is_none(), parsed.nodes[pattern.index as usize].kind.is(NodeKind.PatternOr) || parsed.nodes[pattern.index as usize].kind.is(NodeKind.PatternAt),
            let present(owner) = builder.types.enumeration_of(input.value_type) {
            var bound_slots = List<usize>()
            var bound_types = List<DataType>()
            collect_pattern_bindings(source, parsed, expressions, checked, mut builder.types, pattern, mut bound_slots, mut bound_types, false, present(arm_id), present(input.value_type))
            let pnode_or = parsed.nodes[pattern.index as usize]
            let count_or = pattern_count(pnode_or)
            var or_has_nested = false
            for oi in 0u32..count_or {
                let alt_i = pattern_alternative(parsed, pattern, pnode_or, oi)
                if let present(af) = expressions.expression(alt_i),
                    let present(Binding.PayloadPattern(_, first_a)) = af.binding,
                    arm_has_nested_subpattern(parsed, expressions, alt_i, first_a) {
                    or_has_nested = true
                    break
                }
            }
            if !bound_slots.is_empty() || or_has_nested {
                let bcount = bound_slots.len()
                let in_slot = input.slot
                let in_ty = input.value_type
                let join_blk = builder.continuation(none, arm.span, false, take bound_types)
                if !last { builder.values.push(Value(in_slot, in_ty, none)) }
                let missed_all = builder.continuation(none, arm.span)
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pattern, Value(in_slot, in_ty, none), present(missed_all), mark, present(arm_id))
                if !last { let _ = builder.values.pop() }
                var full_args = List<usize>()
                for bslot in bound_slots.as_slice() {
                    let bpos = try builder.local_position(bslot, arm.span)
                    full_args.push(builder.locals[bpos].value.slot)
                }
                builder.leave_scope(mark, arm.span, false)
                let base_edge = builder.edge(join_blk)
                for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                builder.close(Terminator.Jump(Edge(join_blk, take full_args)))
                arms.push((branch_id, pattern, join_blk, bcount, List<usize?>(), none, guard_id, if guard_id.is_present() { present(missed_all) } else { none }, take bound_slots, List<(usize, usize)>(), !last && guard_id.is_present(), none))
                builder.enter(missed_all)
                if last { builder.close(Terminator.Abort) }
            } else {
                let matched = builder.continuation(none, arm.span)
                builder.values.push(input)
                let missed = builder.continuation(none, arm.span)
                try dispatch_pattern(mut builder, parsed, expressions, checked, pattern, matched, missed)
                arms.push((branch_id, pattern, matched, 0usize, List<usize?>(), none, guard_id, if guard_id.is_present() { present(missed) } else { none }, List<usize>(), List<(usize, usize)>(), false, none))
                builder.enter(missed)
                if last { builder.close(Terminator.Abort) }
            }
        } else if let present(source_root) = input.root, parsed.nodes[pattern.index as usize].kind.is(NodeKind.PatternOr),
            let present(owner) = builder.types.enumeration_of(input.value_type) {
            var bound_slots = List<usize>()
            var bound_types = List<DataType>()
            collect_pattern_bindings(source, parsed, expressions, checked, mut builder.types, pattern, mut bound_slots, mut bound_types, false, present(arm_id), present(input.value_type))
            var copy_slots = List<usize>()
            var copy_types = List<DataType>()
            var owned_pairs = List<(usize, usize)>()
            for bi in 0usize..bound_slots.len() {
                let ty = bound_types[bi]
                if owns_value(checked, builder.types, ty) {
                    let r = builder.new_root(ty).root.or_panic()
                    owned_pairs.push((bound_slots[bi], r))
                } else {
                    let bs = bound_slots[bi]
                    copy_slots.push(bs)
                    copy_types.push(ty)
                }
            }
            let bcount = copy_slots.len()
            let in_slot = input.slot
            let in_ty = input.value_type
            let join_blk = builder.continuation(none, arm.span, false, take copy_types)
            if !last { builder.values.push(Value(in_slot, in_ty, present(source_root))) }
            let missed_all = builder.continuation(none, arm.span)
            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pattern, Value(in_slot, in_ty, present(source_root)), present(missed_all), mark, present(arm_id))
            if !last { let _ = builder.values.pop() }
            var full_args = List<usize>()
            for bslot in copy_slots.as_slice() {
                let bpos = try builder.local_position(bslot, arm.span)
                full_args.push(builder.locals[bpos].value.slot)
            }
            for (oslot, dest_r) in owned_pairs.as_slice() {
                let bpos = try builder.local_position(oslot, arm.span)
                let src_v = builder.locals[bpos].value
                let raw = try builder.take_value(src_v, arm.span)
                builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(dest_r, raw.slot), arm.span))
            }
            builder.leave_scope(mark, arm.span, false)
            let base_edge = builder.edge(join_blk)
            for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
            builder.close(Terminator.Jump(Edge(join_blk, take full_args)))
            let drop_r = if checked[owner.module_index].enumerations[owner.index].has_payloads { none } else { present(source_root) }
            arms.push((branch_id, pattern, join_blk, bcount, List<usize?>(), drop_r, guard_id, if guard_id.is_present() { present(missed_all) } else { none }, take copy_slots, take owned_pairs, !last && guard_id.is_present(), none))
            builder.enter(missed_all)
            if last { builder.close(Terminator.Abort) }
        } else if last {
            let bind_slot = if let present(pf) = expressions.expression(pattern),
                let present(Binding.Local(s)) = pf.binding { present(s) } else { none }
            if let present(slot) = bind_slot {
                if let present(r) = input.root {
                    let matched = builder.continuation(none, arm.span)
                    let edge = builder.edge(matched)
                    builder.close(Terminator.Jump(take edge))
                    arms.push((branch_id, pattern, matched, 0usize, List<usize?>(), none, none, none, List<usize>(), alloc.vec.from_array([(slot, r)]), false, none))
                } else {
                    let matched = builder.continuation(none, arm.span, false, alloc.vec.from_array([input.value_type]))
                    let base_edge = builder.edge(matched)
                    var full_args = alloc.vec.from_array([input.slot])
                    for ex in base_edge.arguments.as_slice() { full_args.push(ex) }
                    builder.close(Terminator.Jump(Edge(matched, take full_args)))
                    arms.push((branch_id, pattern, matched, 1usize, List<usize?>(), none, none, none, alloc.vec.from_array([slot]), List<(usize, usize)>(), false, none))
                }
            } else {
                let matched = builder.continuation(none, arm.span)
                let edge = builder.edge(matched)
                builder.close(Terminator.Jump(take edge))
                arms.push((branch_id, pattern, matched, 0usize, List<usize?>(), input.root, none, none, List<usize>(), List<(usize, usize)>(), false, none))
            }
        } else {
            let matched = builder.continuation(none, arm.span)
            builder.values.push(input)
            let missed = builder.continuation(none, arm.span)
            try dispatch_pattern(mut builder, parsed, expressions, checked, pattern, matched, missed)
            arms.push((branch_id, pattern, matched, 0usize, List<usize?>(), none, guard_id, if guard_id.is_present() { present(missed) } else { none }, List<usize>(), List<(usize, usize)>(), false, none))
            builder.enter(missed)
        }
    }
    if let present(block) = joined {
        if let present(root) = temporary { builder.work.push(Work.DropRoot(root, span)) }
        builder.work.push(Work.Enter(block))
    }
    while let present((branch, pattern, block, prefix, owned_fields, drop_root, guard_opt, missed_opt, or_slots, or_owned, pop_scrutinee, consume_enum)) = arms.pop() {
        let pat_span = parsed.nodes[pattern.index as usize].span
        let payload = if or_slots.is_empty() && or_owned.is_empty(), let present(fact) = expressions.expression(pattern),
            let present(Binding.PayloadPattern(_, first)) = fact.binding { present(first) } else { none }
        let has_nested_arm = if let present(first) = payload {
            arm_has_nested_subpattern(parsed, expressions, pattern, first)
        } else { false }
        let defer_drop = drop_root.is_present() && (has_nested_arm || guard_opt.is_present())
        let need_drop = drop_root.is_present()
        let has_bindings = payload.is_present() || !or_slots.is_empty() || !or_owned.is_empty()
        if let present(guard_expr) = guard_opt, let present(missed_blk) = missed_opt {
            builder.work.push(Work.GuardBranch(branch, missed_blk, joined, mark, parsed.nodes[guard_expr.index as usize].span, pop_scrutinee as usize, if need_drop { drop_root } else { none }, consume_enum, none))
            builder.work.push(Work.Evaluate(guard_expr))
        } else {
            if let present(join) = joined { builder.work.push(Work.Jump(join)) }
            if has_bindings { builder.work.push(Work.LeaveScope(mark, pat_span)) }
            builder.work.push(Work.Evaluate(branch))
            if need_drop, let present(root) = drop_root {
                builder.work.push(Work.DropRoot(root, pat_span))
            }
            if pop_scrutinee {
                builder.work.push(Work.Discard(pat_span))
            }
        }
        if !or_slots.is_empty() || !or_owned.is_empty() {
            for (slot, root) in or_owned.as_slice() {
                builder.work.push(Work.BindOwnedPayload(present(slot), root, pat_span))
            }
            for slot in or_slots.as_slice() {
                builder.work.push(Work.BindPayload(slot, pat_span))
            }
        } else if let present(first) = payload {
            let present(fact) = expressions.expression(pattern) else { throw LoweringError.Inconsistent(pat_span) }
            let fields = if let present(owner) = fact.enumeration, let present(Binding.PayloadPattern(ordinal, _)) = fact.binding {
                pattern_field_nodes(source, parsed, checked, owner, ordinal, pattern, first)
            } else {
                var positional = List<NodeId?>()
                for position in first..parsed.nodes[pattern.index as usize].children.end {
                    positional.push(present(parsed.children[position as usize]))
                }
                positional
            }
            if has_nested_arm {
                var staged_slots = List<usize?>()
                var staged_count = 0usize
                for offset in 0usize..fields.len() {
                    let raw = fields[offset]
                    let slot = if let present(id) = raw { pattern_field_slot(parsed, expressions, id) } else { none }
                    let is_owned_f = offset < owned_fields.len() && owned_fields[offset].is_present()
                    if is_owned_f {
                        staged_slots.push(none)
                    } else if (if let present(id) = raw { is_nested_subpattern(parsed, expressions, id) } else { false }) ||
                        slot.is_present() || prefix == 0usize || prefix == fields.len() {
                        staged_slots.push(present(staged_count))
                        staged_count += 1usize
                    } else {
                        staged_slots.push(none)
                    }
                }
                var rev = fields.len()
                while rev > 0usize {
                    rev -= 1usize
                    let offset = rev
                    let raw = fields[offset]
                    let at = if let present(id) = raw { parsed.nodes[id.index as usize].span } else { pat_span }
                    let slot = if let present(id) = raw { pattern_field_slot(parsed, expressions, id) } else { none }
                    let is_nested = if let present(id) = raw { is_nested_subpattern(parsed, expressions, id) } else { false }
                    if is_nested {
                        let id = pattern_field_target(parsed, raw.or_panic())
                        let owned_r = if offset < owned_fields.len() { owned_fields[offset] } else { none }
                        builder.work.push(Work.BindNestedPattern(id, missed_opt, owned_r, mark, present(branch)))
                    } else if offset < owned_fields.len(), let present(root) = owned_fields[offset] {
                        builder.work.push(Work.BindOwnedPayload(slot, root, at))
                    } else if let present(index) = slot {
                        builder.work.push(Work.BindPayload(index, at))
                    } else if prefix == 0usize || prefix == fields.len() {
                        builder.work.push(Work.Discard(at))
                    }
                    if let present(st_idx) = staged_slots[offset] {
                        builder.work.push(Work.LoadStagedPayload(1000000000usize + st_idx, at))
                    }
                }
                if staged_count > 0usize {
                    builder.work.push(Work.StageArmPayloads(staged_count, pat_span))
                }
            } else {
                for offset in 0usize..fields.len() {
                    let raw = fields[offset]
                    let at = if let present(id) = raw { parsed.nodes[id.index as usize].span } else { pat_span }
                    let slot = if let present(id) = raw { pattern_field_slot(parsed, expressions, id) } else { none }
                    if offset < owned_fields.len(), let present(root) = owned_fields[offset] {
                        builder.work.push(Work.BindOwnedPayload(slot, root, at))
                    } else if let present(index) = slot {
                        builder.work.push(Work.BindPayload(index, at))
                    } else if prefix == 0usize || prefix == fields.len() {
                        builder.work.push(Work.Discard(at))
                    }
                }
            }
        }
        if !defer_drop, let present(root) = drop_root { builder.work.push(Work.DropRoot(root, pat_span)) }
        builder.work.push(if prefix == 0usize { Work.Enter(block) } else { Work.EnterReadArm(block, prefix) })
    }
}
