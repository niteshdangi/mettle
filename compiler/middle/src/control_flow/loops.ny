import alloc.vec.{ List }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, SourceFile }
import nylon_frontend as frontend
import nylon_ir.{ Instruction, Operation, Terminator }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import super.super.{ Builder, LoweringError, UnsupportedReason, Value, Work, child, value_type }
import super.super.patterns.{ lower_nested_pattern, lower_tuple_pattern }

internal fn lower_loop_body<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed,
    id: NodeId, condition_id: NodeId?): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    if builder.loops.is_empty() { throw LoweringError.Inconsistent(at) }
    let frame = builder.loops[builder.loops.len() - 1usize]
    if let present(condition_node) = condition_id {
        let condition = try builder.pop_value(at)
        let literal = frontend.literal_condition(source, condition_node)
        if literal != present(true) {
            let present(exit) = frame.exit else { throw LoweringError.Inconsistent(at) }
            if literal == present(false) {
                let edge = builder.edge(exit)
                builder.close(Terminator.Jump(take edge))
                return
            }
            let body_block = builder.continuation(none, at)
            builder.branch(condition.slot, body_block, exit)
            builder.enter(body_block)
        }
    }
    builder.work.push(Work.ContinueLoop(at))
    builder.work.push(Work.Discard(at))
    builder.work.push(Work.Evaluate(parsed.children[(item.children.end - 1u32) as usize]))
}

internal fn lower_while_single<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed,
    read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, clause: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let cnode = parsed.nodes[clause.index as usize]
    let at = cnode.span
    let present(fact) = expressions.expression(clause) else { throw LoweringError.Inconsistent(at) }
    let value = try builder.pop_value(at)
    let frame = builder.loops[builder.loops.len() - 1usize]
    let present(exit) = frame.exit else { throw LoweringError.Inconsistent(at) }
    let missed = try builder.loop_edge(exit, frame, frame.pending, none, at)
    let present(Binding.OptionalPattern(binding_index)) = fact.binding else { throw LoweringError.Inconsistent(at) }
    let present(payload) = builder.types.optional_payload_of(value.value_type) else { throw LoweringError.Inconsistent(at) }
    let pat_node = parsed.nodes[child(parsed, cnode, 0usize).index as usize]
    let sub_opt = if pat_node.children.end - pat_node.children.begin >= 2u32 {
        let sub = child(parsed, pat_node, 1usize)
        if let present(sf) = expressions.expression(sub), let present(Binding.TuplePattern) = sf.binding { present(sub) } else { none }
    } else { none }
    let data = if let present(src_root) = value.root {
        let dest = builder.new_root(builder.types.copy_value_type(payload))
        let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
        let matched = builder.continuation(none, at)
        let taken = builder.edge(matched)
        builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take missed))
        builder.enter(matched)
        dest
    } else {
        let matched = builder.continuation(present(builder.types.copy_value_type(payload)), at)
        let taken = builder.edge(matched)
        builder.close(Terminator.SwitchOptional(payload, value.slot, take taken, take missed))
        builder.enter(matched)
        try builder.pop_value(at)
    }
    if let present(sub) = sub_opt {
        try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(exit), frame.locals, present(id))
    } else if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
    else if pat_node.children.end - pat_node.children.begin >= 2u32 {
        try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(exit), frame.locals, present(id))
    } else if data.root.is_present() { builder.drop_value(data, at) }
    builder.work.push(Work.Discard(item.span))
    builder.work.push(Work.Evaluate(parsed.children[(item.children.end - 1u32) as usize]))
}

internal fn lower_while_clause<region r>(mut builder: Builder<region r>, read parsed: Parsed, read expressions: BodyFacts,
    id: NodeId, position: u32, end: u32): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    if position == end {
        builder.work.push(Work.Discard(item.span))
        builder.work.push(Work.Evaluate(parsed.children[(item.children.end - 1u32) as usize]))
    } else {
        let clause = parsed.children[position as usize]
        let is_opt = if let present(fact) = expressions.expression(clause),
            let present(Binding.OptionalPattern(_)) = fact.binding { true } else { false }
        builder.work.push(Work.WhileGuard(id, position, end))
        if is_opt || parsed.nodes[clause.index as usize].kind.is(NodeKind.Condition) {
            builder.work.push(Work.Evaluate(child(parsed, parsed.nodes[clause.index as usize], 1usize)))
        } else { builder.work.push(Work.Evaluate(clause)) }
    }
}

internal fn lower_while_guard<region r>(mut builder: Builder<region r>, read source: SourceFile, read parsed: Parsed,
    read expressions: BodyFacts, read checked: List<CheckedModule>, id: NodeId, position: u32, end: u32): Unit throws LoweringError {
    let clause = parsed.children[position as usize]
    let at = parsed.nodes[clause.index as usize].span
    let fact_opt = expressions.expression(clause)
    let value = try builder.pop_value(at)
    let literal = frontend.literal_condition(source, clause)
    if literal != present(true) {
        let frame = builder.loops[builder.loops.len() - 1usize]
        let present(exit) = frame.exit else { throw LoweringError.Inconsistent(at) }
        let raw_missed = try builder.loop_edge(exit, frame, frame.pending, none, at)
        var has_clause_owned = false
        for li in frame.locals..builder.locals.len() {
            if builder.locals[li].value.root.is_present() { has_clause_owned = true; break }
        }
        let missed = if has_clause_owned {
            let drop_blk = builder.continuation(none, at)
            let to_drop = builder.edge(drop_blk)
            let prev = builder.current
            var saved_vals = List<Value>()
            for v in builder.values.as_slice() { saved_vals.push(v) }
            var saved_slots = List<usize>()
            for lb in builder.locals.as_slice() { saved_slots.push(lb.value.slot) }
            builder.enter(drop_blk)
            for li in frame.locals..builder.locals.len() {
                builder.drop_value(builder.locals[li].value, at)
            }
            let to_exit = try builder.loop_edge(exit, frame, frame.pending, none, at)
            builder.close(Terminator.Jump(take to_exit))
            for li in 0usize..saved_slots.len() { builder.locals[li].value.slot = saved_slots[li] }
            builder.values = take saved_vals
            builder.current = prev
            take to_drop
        } else { take raw_missed }
        if literal == present(false) {
            builder.close(Terminator.Jump(take missed))
            return
        }
        if let present(fact) = fact_opt, let present(Binding.OptionalPattern(binding_index)) = fact.binding {
            let cnode = parsed.nodes[clause.index as usize]
            let present(payload) = builder.types.optional_payload_of(value.value_type) else { throw LoweringError.Inconsistent(at) }
            let pat_node = parsed.nodes[child(parsed, cnode, 0usize).index as usize]
            let sub_opt = if pat_node.children.end - pat_node.children.begin >= 2u32 {
                let sub = child(parsed, pat_node, 1usize)
                if let present(sf) = expressions.expression(sub), let present(Binding.TuplePattern) = sf.binding { present(sub) } else { none }
            } else { none }
            let data = if let present(src_root) = value.root {
                let dest = builder.new_root(builder.types.copy_value_type(payload))
                let present(dest_root) = dest.root else { throw LoweringError.Inconsistent(at) }
                let matched = builder.continuation(none, at)
                let taken = builder.edge(matched)
                builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take missed))
                builder.enter(matched)
                dest
            } else {
                let matched = builder.continuation(present(builder.types.copy_value_type(payload)), at)
                let taken = builder.edge(matched)
                builder.close(Terminator.SwitchOptional(payload, value.slot, take taken, take missed))
                builder.enter(matched)
                try builder.pop_value(at)
            }
            if let present(sub) = sub_opt {
                try lower_tuple_pattern(mut builder, source, parsed, expressions, checked, sub, data, present(exit), frame.locals, present(id))
            } else if let present(index) = binding_index { try builder.bind(expressions, index, data, at) }
            else if pat_node.children.end - pat_node.children.begin >= 2u32 {
                try lower_nested_pattern(mut builder, source, parsed, expressions, checked, child(parsed, pat_node, 1usize), data, present(exit), frame.locals, present(id))
            } else if data.root.is_present() { builder.drop_value(data, at) }
        } else if parsed.nodes[clause.index as usize].kind.is(NodeKind.Condition) {
            let cnode = parsed.nodes[clause.index as usize]
            let pat = child(parsed, cnode, 0usize)
            try lower_nested_pattern(mut builder, source, parsed, expressions, checked, pat, value, present(missed.block), frame.locals, present(id))
        } else {
            let next = builder.continuation(none, at)
            let taken = builder.edge(next)
            builder.close(Terminator.Branch(value.slot, take taken, take missed))
            builder.enter(next)
        }
    }
    builder.work.push(Work.WhileClause(id, position + 1u32, end))
}

internal fn lower_transfer<region r>(mut builder: Builder<region r>, read parsed: Parsed, read expressions: BodyFacts, id: NodeId): Unit throws LoweringError {
    let item = parsed.nodes[id.index as usize]
    let at = item.span
    let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
    let present(Binding.Loop(target)) = fact.binding else { throw LoweringError.Inconsistent(at) }
    var index = builder.loops.len()
    while index > 0usize && builder.loops[index - 1usize].id != target.index { index -= 1usize }
    if index == 0usize { throw LoweringError.Inconsistent(at) }
    let frame = builder.loops[index - 1usize]
    if item.kind.is(NodeKind.Break) {
        let value = try builder.pop_value(at)
        let present(exit) = frame.exit else { throw LoweringError.Inconsistent(at) }
        if value.root.is_present() {
            let exit_root = builder.blocks[exit].result_root
            if frame.value_exit, let present(owner) = exit_root, let present(dest_root) = owner.root {
                let raw = try builder.take_value(value, at)
                builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(dest_root, raw.slot), at))
                builder.drop_roots(frame.first_root, at)
                let edge = try builder.loop_edge(exit, frame, frame.pending, none, at)
                builder.close(Terminator.Jump(take edge))
                return
            }
            if !frame.value_exit {
                builder.drop_value(value, at)
                builder.drop_roots(frame.first_root, at)
                let edge = try builder.loop_edge(exit, frame, frame.pending, none, at)
                builder.close(Terminator.Jump(take edge))
                return
            }
            throw LoweringError.Unsupported(at, UnsupportedReason.LoopExitFallthrough)
        }
        builder.drop_roots(frame.first_root, at)
        let edge = try builder.loop_edge(exit, frame, frame.pending,
            if frame.value_exit { present(value.slot) } else { none }, at)
        builder.close(Terminator.Jump(take edge))
    } else { try builder.continue_loop(index - 1usize, at) }
}
