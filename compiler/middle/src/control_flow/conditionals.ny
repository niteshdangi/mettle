import alloc.vec.{ List, with_capacity }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile }
import nylon_ir.{ Edge, ExtOp, Operation, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.super.{ Builder, LocalValue, LoweringError, Value, Work, child, owns_value, value_type }
import super.super.patterns.{ lower_nested_pattern, lower_tuple_pattern, nested_miss_edge, pattern_alternative, pattern_count }

internal fn lower_if_optional<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed,
    read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, binding_index: usize?): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let input = try builder.pop_value(at)
    let result = value_type(mut builder.types, fact)
    let owned = if let present(ty) = result { owns_value(checked, builder.types, ty) } else { false }
    let cond_node = parsed.nodes[child(parsed, item, 0usize).index as usize]
    let pat_node = parsed.nodes[child(parsed, cond_node, 0usize).index as usize]
    let sub_id = if pat_node.children.end - pat_node.children.begin >= 2u32 { present(child(parsed, pat_node, 1usize)) } else { none }
    let sub_tuple = if let present(sub) = sub_id, let present(sf) = expressions.expression(sub),
        let present(Binding.TuplePattern) = sf.binding { present(sub) } else { none }
    let sub_payload = if let present(sub) = sub_id, let present(sf) = expressions.expression(sub),
        let present(Binding.PayloadPattern(ordinal, first)) = sf.binding,
        let present(owner) = sf.enumeration { present((sub, owner, ordinal, first)) } else { none }
    let alternative = builder.continuation(none, at)
    var owned_dest: Value? = none
    let consequent = if let present((prod, acc)) = builder.types.optional_cell_of(input.value_type), let PointerAccess.Mut = acc {
        let block = builder.continuation(none, at, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
        let taken = builder.edge(block)
        let skipped = builder.edge(alternative)
        builder.close(Terminator.BranchOptionalCell(prod, input.slot, take taken, take skipped))
        block
    } else if let present(payload) = builder.types.optional_payload_of(input.value_type) {
        if let present(src_root) = input.root {
            let dest = builder.new_root(builder.types.copy_value_type(payload))
            let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
            owned_dest = present(dest)
            let block = builder.continuation(none, at)
            let taken = builder.edge(block)
            let skipped = builder.edge(alternative)
            builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take skipped))
            block
        } else {
            let block = builder.continuation(present(builder.types.copy_value_type(payload)), at)
            let taken = builder.edge(block)
            let skipped = builder.edge(alternative)
            builder.close(Terminator.SwitchOptional(payload, input.slot, take taken, take skipped))
            block
        }
    } else if let present(access) = builder.types.byte_slice_pointer_of(input.value_type) {
        let ptr_ty = nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
        let ptr_dt = builder.types.thin_pointer(ptr_ty)
        builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, input.slot)), ptr_dt, at)
        let raw_ptr = try builder.pop_value(at)
        builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, at)
        let null_ptr = try builder.pop_value(at)
        builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, at)
        let is_non_null = try builder.pop_value(at)
        let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
        let block = builder.continuation(none, at, false, alloc.vec.from_array([slice_ty]))
        builder.emit_value(Operation.RawToByteSlice(input.slot), slice_ty, at)
        let view_v = try builder.pop_value(at)
        let base_e = builder.edge(block)
        var full = alloc.vec.from_array([view_v.slot])
        for ex in base_e.arguments.as_slice() { full.push(ex) }
        let skipped = builder.edge(alternative)
        builder.close(Terminator.Branch(is_non_null.slot, Edge(block, take full), take skipped))
        block
    } else { throw LoweringError.Inconsistent(at) }
    let mark = builder.locals.len()
    let joined = if result.is_present() {
        let block = builder.continuation(result, at, owned)
        builder.work.push(Work.Enter(block))
        builder.work.push(Work.Jump(block))
        present(block)
    } else { none }
    let no = if item.children.end - item.children.begin == 3u32 {
        Work.Evaluate(child(parsed, item, 2))
    } else { Work.Unit(at) }
    builder.work.push(no)
    builder.work.push(Work.Enter(alternative))
    if let present(block) = joined { builder.work.push(Work.Jump(block)) }
    builder.work.push(Work.LeaveScope(mark, at))
    builder.work.push(Work.Evaluate(child(parsed, item, 1)))
    if (if let present((_, acc)) = builder.types.optional_cell_of(input.value_type), let PointerAccess.Mut = acc { true } else { false }) ||
        builder.types.byte_slice_pointer_of(input.value_type).is_present() { builder.enter(consequent, 1usize) }
    else { builder.enter(consequent) }
    let data = if let present(od) = owned_dest { od } else { try builder.pop_value(at) }
    if let present(sub) = sub_tuple {
        try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
    } else if let present((sub, _, _, _)) = sub_payload {
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
    } else if let present(index) = binding_index {
        let stored = if data.root.is_none() && expressions.local_is_addressed(index) && builder.types.stored_type(data.value_type).is_none() && builder.types.as_place(data.value_type).is_present() {
            try builder.address(data, at)
            try builder.pop_value(at)
        } else { data }
        try builder.bind(expressions, index, stored, at)
    } else if parsed.nodes[child(parsed, parsed.nodes[child(parsed, item, 0).index as usize], 0usize).index as usize].children.end - parsed.nodes[child(parsed, parsed.nodes[child(parsed, item, 0).index as usize], 0usize).index as usize].children.begin >= 2u32 {
        let pnode = parsed.nodes[child(parsed, parsed.nodes[child(parsed, item, 0).index as usize], 0usize).index as usize]
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pnode, 1usize), data, present(alternative), mark, present(id))
    } else if owned_dest.is_present() { builder.drop_value(data, at) }
}

internal fn lower_if_guard<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, cond_id: NodeId, position: u32, end: u32, alternative: usize, joined: usize?, mark: usize): Unit throws LoweringError {
    let clause = parsed.children[position as usize]
    let cnode = parsed.nodes[clause.index as usize]
    let at = cnode.span
    if cnode.kind.is(NodeKind.Binding) {
        let _ = try builder.pop_value(at)
        builder.work.push(Work.IfClause(id, cond_id, position + 1u32, end, alternative, joined, mark))
        return
    }
    if cnode.kind.is(NodeKind.Condition) {
        let pat = child(parsed, cnode, 0usize)
        let rhs = child(parsed, cnode, 1usize)
        let rnode = parsed.nodes[rhs.index as usize]
        if rnode.kind.is(NodeKind.Tuple) && expressions.expression(rhs).is_none() {
            let arity = (rnode.children.end - rnode.children.begin) as usize
            var comps = with_capacity<Value>(arity)
            for _ in 0usize..arity { comps.push(try builder.pop_value(at)) }
            comps.reverse()
            let pnode = parsed.nodes[pat.index as usize]
            let alt_count = pattern_count(pnode)
            let cont = builder.continuation(none, at)
            let base_vals = builder.values.len()
            for v in comps.as_slice() { builder.values.push(v) }
            let fail_wrap = builder.continuation(none, at)
            for ai in 0u32..alt_count {
                let alt_id = pattern_alternative(parsed, pat, pnode, ai)
                let anode = parsed.nodes[alt_id.index as usize]
                let alt_last = ai + 1u32 == alt_count
                let alt_miss = if alt_last { fail_wrap } else { builder.continuation(none, anode.span) }
                if anode.kind.is(NodeKind.PatternTuple) && (anode.children.end - anode.children.begin) as usize == arity {
                    for ci in 0usize..arity {
                        let sp_id = child(parsed, anode, ci)
                        let comp = builder.values[base_vals + ci]
                        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, sp_id, comp, present(alt_miss), mark, present(id))
                    }
                    builder.values.truncate(base_vals)
                    let je = builder.edge(cont)
                    builder.close(Terminator.Jump(take je))
                    if !alt_last { builder.enter(alt_miss) }
                } else {
                    builder.values.truncate(base_vals)
                    let je = builder.edge(cont)
                    builder.close(Terminator.Jump(take je))
                    break
                }
            }
            builder.enter(fail_wrap)
            builder.values.truncate(base_vals)
            var sv = List<LocalValue>()
            while builder.locals.len() > mark { sv.push(builder.locals.pop().or_panic()) }
            let to_alt = builder.edge(alternative)
            while let present(lb) = sv.pop() { builder.locals.push(take lb) }
            builder.close(Terminator.Jump(take to_alt))
            builder.enter(cont)
            builder.work.push(Work.IfClause(id, cond_id, position + 1u32, end, alternative, joined, mark))
            return
        }
    }
    let fact_opt = expressions.expression(clause)
    let value = try builder.pop_value(at)
    let missed = nested_miss_edge(mut builder, present(alternative), mark, at)
    let alt_target = missed.block
    if let present(fact) = fact_opt, let present(Binding.OptionalPattern(binding_index)) = fact.binding {
        let pat_node = parsed.nodes[child(parsed, cnode, 0usize).index as usize]
        let sub_opt = if pat_node.children.end - pat_node.children.begin >= 2u32 {
            let sub = child(parsed, pat_node, 1usize)
            if parsed.nodes[sub.index as usize].kind.is(NodeKind.PatternTuple) ||
                (if let present(sf) = expressions.expression(sub), let present(Binding.TuplePattern) = sf.binding { true } else { false }) { present(sub) } else { none }
        } else { none }
        if let present((prod, acc)) = builder.types.optional_cell_of(value.value_type), let PointerAccess.Mut = acc {
            let matched = builder.continuation(none, at, false, alloc.vec.from_array([builder.types.place(Pointee.Product(prod), PointerAccess.Read)]))
            let taken = builder.edge(matched)
            builder.close(Terminator.BranchOptionalCell(prod, value.slot, take taken, take missed))
            builder.enter(matched, 1usize)
            let data = try builder.pop_value(at)
            // Bind the payload's sub-pattern too, as lower_if_optional does; otherwise names in
            // `let present((a, b, _)) = owned` are never bound.
            if let present(sub) = sub_opt {
                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
            } else if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
            else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(alternative), mark, present(id))
            }
        } else if let present(access) = builder.types.byte_slice_pointer_of(value.value_type) {
            let ptr_ty = nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
            let ptr_dt = builder.types.thin_pointer(ptr_ty)
            builder.emit_value(Operation.Ext(ExtOp.make(25u8, ptr_dt, value.slot)), ptr_dt, at)
            let raw_ptr = try builder.pop_value(at)
            builder.emit_value(Operation.NullPointer(ptr_ty), ptr_dt, at)
            let null_ptr = try builder.pop_value(at)
            builder.emit(Operation.PointerEqual(false, raw_ptr.slot, null_ptr.slot), Scalar.Bool, at)
            let is_non_null = try builder.pop_value(at)
            let slice_ty = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            let matched = builder.continuation(none, at, false, alloc.vec.from_array([slice_ty]))
            builder.emit_value(Operation.RawToByteSlice(value.slot), slice_ty, at)
            let view_v = try builder.pop_value(at)
            let base_e = builder.edge(matched)
            var full = alloc.vec.from_array([view_v.slot])
            for ex in base_e.arguments.as_slice() { full.push(ex) }
            builder.close(Terminator.Branch(is_non_null.slot, Edge(matched, take full), take missed))
            builder.enter(matched, 1usize)
            let data = try builder.pop_value(at)
            if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
            else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(alternative), mark, present(id))
            }
        } else if let present(payload) = builder.types.optional_payload_of(value.value_type) {
            let pay_ty = builder.types.copy_value_type(payload)
            if let present(source_root) = value.root {
                let dest = builder.new_root(pay_ty)
                let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                let matched = builder.continuation(none, at)
                let taken = builder.edge(matched)
                builder.close(Terminator.SwitchOwnedOptional(payload, source_root, dest_root, take taken, take missed))
                builder.enter(matched)
                if let present(sub) = sub_opt {
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, dest, present(alternative), mark, present(id))
                } else if let present(index) = binding_index {
                    try builder.bind(expressions, index, dest, at)
                } else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), dest, present(alternative), mark, present(id))
                } else { builder.drop_value(dest, at) }
            } else {
                let matched = builder.continuation(present(pay_ty), at)
                let taken = builder.edge(matched)
                builder.close(Terminator.SwitchOptional(payload, value.slot, take taken, take missed))
                builder.enter(matched)
                let data = try builder.pop_value(at)
                if let present(sub) = sub_opt {
                    try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
                } else if let present(index) = binding_index {
                    let stored = if data.root.is_none() && expressions.local_is_addressed(index) && builder.types.stored_type(data.value_type).is_none() && builder.types.as_place(data.value_type).is_present() {
                        try builder.address(data, at)
                        try builder.pop_value(at)
                    } else { data }
                    try builder.bind(expressions, index, stored, at)
                }
                else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                    try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(alternative), mark, present(id))
                }
            }
        } else { throw LoweringError.Inconsistent(at) }
    } else if let present(fact) = fact_opt, let present(Binding.TaggedPattern(alternate, binding_index)) = fact.binding {
        let present(outcome) = builder.types.outcome_of(value.value_type) else { throw LoweringError.Inconsistent(at) }
        let pat_node = parsed.nodes[child(parsed, cnode, 0usize).index as usize]
        let sub_opt = if pat_node.children.end - pat_node.children.begin >= 2u32 {
            let sub = child(parsed, pat_node, 1usize)
            if parsed.nodes[sub.index as usize].kind.is(NodeKind.PatternTuple) ||
                (if let present(sf) = expressions.expression(sub), let present(Binding.TuplePattern) = sf.binding { true } else { false }) { present(sub) } else { none }
        } else { none }
        let pay_ty = if alternate { builder.types.effect_value_type(outcome.err) } else { builder.types.effect_value_type(outcome.ok) }
        let unmatch_ty = if alternate { builder.types.effect_value_type(outcome.ok) } else { builder.types.effect_value_type(outcome.err) }
        if let present(source_root) = value.root {
            let ok_ty = builder.types.effect_value_type(outcome.ok)
            let err_ty = builder.types.effect_value_type(outcome.err)
            let ok_root = if owns_value(checked, builder.types, ok_ty) { builder.new_root(ok_ty).root } else { none }
            let err_root = if owns_value(checked, builder.types, err_ty) { builder.new_root(err_ty).root } else { none }
            let matched_root = if alternate { err_root } else { ok_root }
            let missed_root = if alternate { ok_root } else { err_root }
            let matched = builder.continuation(if matched_root.is_present() { none } else { present(pay_ty) }, at)
            let taken = builder.edge(matched)
            let miss_wrap = builder.continuation(if missed_root.is_present() { none } else { present(unmatch_ty) }, at)
            let miss_edge = builder.edge(miss_wrap)
            if alternate {
                builder.close(Terminator.SwitchOwnedOutcome(outcome, source_root, ok_root, err_root, take miss_edge, take taken))
            } else {
                builder.close(Terminator.SwitchOwnedOutcome(outcome, source_root, ok_root, err_root, take taken, take miss_edge))
            }
            builder.enter(miss_wrap)
            if let present(mr) = missed_root {
                builder.drop_value(Value(0usize, unmatch_ty, present(mr)), at)
            } else {
                let _ = try builder.pop_value(at)
            }
            let to_alt = nested_miss_edge(mut builder, present(alternative), mark, at)
            builder.close(Terminator.Jump(take to_alt))
            builder.enter(matched)
            let data = if let present(mr) = matched_root { Value(0usize, pay_ty, present(mr)) } else { try builder.pop_value(at) }
            if let present(sub) = sub_opt {
                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
            } else if let present(index) = binding_index {
                try builder.bind(expressions, index, data, at)
            } else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(alternative), mark, present(id))
            } else { builder.drop_value(data, at) }
        } else {
            let matched = builder.continuation(present(pay_ty), at)
            let taken = builder.edge(matched)
            let miss_wrap = builder.continuation(present(unmatch_ty), at)
            let miss_edge = builder.edge(miss_wrap)
            if alternate {
                builder.close(Terminator.SwitchOutcome(outcome, value.slot, take miss_edge, take taken))
            } else {
                builder.close(Terminator.SwitchOutcome(outcome, value.slot, take taken, take miss_edge))
            }
            builder.enter(miss_wrap)
            let _ = try builder.pop_value(at)
            let to_alt = nested_miss_edge(mut builder, present(alternative), mark, at)
            builder.close(Terminator.Jump(take to_alt))
            builder.enter(matched)
            let data = try builder.pop_value(at)
            if let present(sub) = sub_opt {
                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(alternative), mark, present(id))
            } else if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
            else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(alternative), mark, present(id))
            }
        }
    } else if cnode.kind.is(NodeKind.Condition) {
        let pat = child(parsed, cnode, 0usize)
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pat, value, present(alternative), mark, present(id))
    } else {
        let next = builder.continuation(none, at)
        let taken = builder.edge(next)
        builder.close(Terminator.Branch(value.slot, take taken, take missed))
        builder.enter(next)
    }
    let _ = alt_target
    builder.work.push(Work.IfClause(id, cond_id, position + 1u32, end, alternative, joined, mark))
}
