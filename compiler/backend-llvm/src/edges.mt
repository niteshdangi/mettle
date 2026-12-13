import alloc.string.{ String, new }
import alloc.vec.{ List, with_capacity }
import mettle_foundation.Span
import mettle_ir.{ Arithmetic, Block, Function, Operation, Program, Terminator }
import mettle_types.{ DataType, Scalar }
import super.{ EmitError, OverflowChecks, append_data_type, append_format, append_product_to_fat_ptr, append_value,
    check_product_to_fat_ptr, is_unit_type, needs_place_deref, needs_place_spill, reachable_blocks, slot_data_type, underlying_place_value, value_at }

copy type Incoming { block: usize; alternate: bool }
pub parent type BlockInfo { pub parent base: usize; last_guard: usize?; incoming: List<Incoming>; pub parent reachable: bool }

pub parent fn plan_blocks(read function: Function, checks: OverflowChecks): (List<BlockInfo>, bool, bool) {
    let reachable = reachable_blocks(function)
    var blocks = with_capacity<BlockInfo>(function.blocks.len())
    var base = 0usize
    var arithmetic_panic = false
    var bounds_panic = false
    for block_id in 0usize..function.blocks.len() {
        let block = read function.blocks[block_id]
        let is_reachable = reachable[block_id]
        var last_guard: usize? = none
        if is_reachable {
            for index in 0usize..block.instructions.len() {
                match read block.instructions[index].operation {
                    Operation.Arithmetic(operation, scalar, _, _) => if !scalar.is_float() {
                        match (operation, checks) {
                            (Arithmetic.Divide, _) | (Arithmetic.Remainder, _) | (_, OverflowChecks.On) =>
                                { last_guard = present(base + index); arithmetic_panic = true },
                            _ => {}
                        }
                    },
                    Operation.Shift(_, _, _, _, _) => {
                        if let OverflowChecks.On = checks {
                            last_guard = present(base + index)
                            arithmetic_panic = true
                        }
                    },
                    Operation.SliceIndex(_, _, _, _, _) | Operation.SliceRange(_, _, _, _, _) | Operation.StaticArrayIndex(_, _, _) | Operation.IndexArray(_, _, _, _) =>
                        { last_guard = present(base + index); bounds_panic = true },
                    _ => {}
                }
            }
        }
        blocks.push(BlockInfo(base, last_guard, List<Incoming>(), is_reachable))
        base += block.instructions.len()
    }
    for id in 0usize..function.blocks.len() {
        if !reachable[id] { continue }
        match read function.blocks[id].terminator {
            Terminator.Return(_) | Terminator.Raise(_) | Terminator.Abort | Terminator.Panic(_) | Terminator.CallNever(_, _, _, _) => {},
            Terminator.Jump(edge) => { if edge.block < blocks.len() { blocks[edge.block].incoming.push(Incoming(id, false)) } },
            Terminator.Branch(_, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.SwitchOwnedOutcome(_, _, _, _, yes, no) | Terminator.SwitchOptional(_, _, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) | Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) | Terminator.BranchReadVariant(_, _, _, yes, no) | Terminator.BranchOptionalCell(_, _, yes, no) => {
                if yes.block < blocks.len() { blocks[yes.block].incoming.push(Incoming(id, false)) }
                if no.block < blocks.len() { blocks[no.block].incoming.push(Incoming(id, true)) }
            },
            Terminator.Invoke(_, _, succeeded, failed, _) => {
                if let present(edge) = succeeded.as_view(), edge.block < blocks.len() { blocks[edge.block].incoming.push(Incoming(id, false)) }
                if failed.block < blocks.len() { blocks[failed.block].incoming.push(Incoming(id, true)) }
            },
        }
    }
    (take blocks, arithmetic_panic, bounds_panic)
}

fn append_incoming_value(mut out: String, read program: Program, read function: Function, read block: Block, source: usize, base: usize,
    alternate: bool, index: usize, target_count: usize, expected: DataType, span: Span): Unit throws EmitError {
    let slot: usize? = match read block.terminator {
        Terminator.Jump(edge) => if index < edge.arguments.len() { present(edge.arguments[index]) } else { none },
        Terminator.Branch(_, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) => {
            let edge = if alternate { read no } else { read yes }
            if index < edge.arguments.len() { present(edge.arguments[index]) } else { none }
        },
        Terminator.BranchReadVariant(_, _, _, yes, no) | Terminator.BranchOptionalCell(_, _, yes, no) => {
            if alternate {
                if index < no.arguments.len() { present(no.arguments[index]) } else { none }
            } else {
                let fields = if target_count >= yes.arguments.len() { target_count - yes.arguments.len() } else { 0usize }
                if index < fields {
                    append_format(mut out, f"%variant.field.{source}.{index}")
                    return
                }
                let offset = index - fields
                if offset < yes.arguments.len() { present(yes.arguments[offset]) } else { none }
            }
        },
        Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) => {
            if !alternate && index >= yes.arguments.len() {
                let field = index - yes.arguments.len()
                append_format(mut out, f"%variant.field.{source}.{field}")
                return
            }
            let edge = if alternate { read no } else { read yes }
            if index < edge.arguments.len() { present(edge.arguments[index]) } else { none }
        },
        Terminator.SwitchOutcome(_, _, succeeded, failed) | Terminator.SwitchOwnedOutcome(_, _, _, _, succeeded, failed) | Terminator.SwitchOptional(_, _, succeeded, failed) => {
            let edge = if alternate { read failed } else { read succeeded }
            if index == edge.arguments.len() {
                let field = if alternate { "error" } else { "success" }
                append_format(mut out, f"%invoke.{field}.{source}")
                return
            }
            if index < edge.arguments.len() { present(edge.arguments[index]) } else { none }
        },
        Terminator.Invoke(_, _, succeeded, failed, _) => {
            let edge = if alternate { read failed } else if let present(e) = succeeded.as_view() { e } else { read failed }
            if index == edge.arguments.len() {
                let field = if alternate { "error" } else { "success" }
                append_format(mut out, f"%invoke.{field}.{source}")
                return
            }
            if index < edge.arguments.len() { present(edge.arguments[index]) } else { none }
        },
        _ => none
    }
    if let present(s) = slot {
        if needs_place_deref(program, function, block, expected, s) {
            let alt = alternate as u32
            append_format(mut out, f"%edge.deref.{source}.{alt}.{index}")
        } else if needs_place_spill(program, function, block, expected, s) {
            if let present(place) = underlying_place_value(program, function, block, source, base, s) {
                append_value(mut out, place)
            } else {
                let alt = alternate as u32
                append_format(mut out, f"%edge.spill.{source}.{alt}.{index}")
            }
        } else if (try check_product_to_fat_ptr(program, function, block, expected, s, span)).is_present() {
            let alt = alternate as u32
            append_format(mut out, f"%edge.fat.{source}.{alt}.{index}")
        } else {
            append_value(mut out, value_at(program, block, source, base, s))
        }
    }
    else { throw EmitError.InvalidIr(span) }
}

fn append_edge_derefs(mut out: String, mut allocas: String, read program: Program, read function: Function, read block: Block,
    block_id: usize, base: usize, read edge: mettle_ir.Edge, alternate: bool, prefix_count: usize): Unit throws EmitError {
    if edge.block >= function.blocks.len() { return }
    let target_params = read function.blocks[edge.block].parameters
    let alt = alternate as u32
    for arg_idx in 0usize..edge.arguments.len() {
        let param_idx = prefix_count + arg_idx
        if param_idx >= target_params.len() { break }
        let expected = target_params[param_idx]
        if is_unit_type(expected) { continue }
        let slot = edge.arguments[arg_idx]
        if needs_place_deref(program, function, block, expected, slot) {
            append_format(mut out, f"  %edge.deref.{block_id}.{alt}.{param_idx} = load ")
            append_data_type(mut out, program, expected)
            out.push_str(", ptr ")
            append_value(mut out, value_at(program, block, block_id, base, slot))
            out.push('\n')
        } else if needs_place_spill(program, function, block, expected, slot) {
            if underlying_place_value(program, function, block, block_id, base, slot).is_none() {
                let actual_ty = slot_data_type(program, function, block, slot)
                append_format(mut allocas, f"  %edge.spill.{block_id}.{alt}.{param_idx} = alloca ")
                append_data_type(mut allocas, program, actual_ty)
                allocas.push_str("\n")
                out.push_str("  store ")
                append_data_type(mut out, program, actual_ty)
                out.push_str(" ")
                append_value(mut out, value_at(program, block, block_id, base, slot))
                append_format(mut out, f", ptr %edge.spill.{block_id}.{alt}.{param_idx}\n")
            }
        } else if let present(conv) = try check_product_to_fat_ptr(program, function, block, expected, slot, Span(0, 0, 0)) {
            var tag = new()
            append_format(mut tag, f"edge.fat.{block_id}.{alt}.{param_idx}")
            append_product_to_fat_ptr(mut out, mut allocas, program, conv, value_at(program, block, block_id, base, slot), tag.as_text())
        }
    }
}

pub parent fn append_terminator_edge_derefs(mut out: String, mut allocas: String, read program: Program, read function: Function, read block: Block,
    block_id: usize, base: usize): Unit throws EmitError {
    match read block.terminator {
        Terminator.Jump(edge) => try append_edge_derefs(mut out, mut allocas, program, function, block, block_id, base, edge, false, 0usize),
        Terminator.Branch(_, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) | Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.SwitchOwnedOutcome(_, _, _, _, yes, no) | Terminator.SwitchOptional(_, _, yes, no) => {
            try append_edge_derefs(mut out, mut allocas, program, function, block, block_id, base, yes, false, 0usize)
            try append_edge_derefs(mut out, mut allocas, program, function, block, block_id, base, no, true, 0usize)
        },
        Terminator.BranchReadVariant(_, _, _, yes, no) | Terminator.BranchOptionalCell(_, _, yes, no) => {
            let fields = if yes.block < function.blocks.len() {
                let target_count = function.blocks[yes.block].parameters.len()
                if target_count >= yes.arguments.len() { target_count - yes.arguments.len() } else { 0usize }
            } else { 0usize }
            try append_edge_derefs(mut out, mut allocas, program, function, block, block_id, base, yes, false, fields)
            try append_edge_derefs(mut out, mut allocas, program, function, block, block_id, base, no, true, 0usize)
        },
        Terminator.Invoke(_, _, succeeded, failed, _) => {
            if let present(edge) = succeeded.as_view() {
                try append_edge_derefs(mut out, mut allocas, program, function, block, block_id, base, edge, false, 0usize)
            }
            try append_edge_derefs(mut out, mut allocas, program, function, block, block_id, base, failed, true, 0usize)
        },
        _ => {}
    }
}

pub parent fn append_phis(mut out: String, read program: Program, read function: Function, read blocks: List<BlockInfo>,
    block_id: usize): Unit throws EmitError {
    let info = read blocks[block_id]
    if info.incoming.is_empty() { return }
    let block = read function.blocks[block_id]
    for index in 0usize..block.parameters.len() {
        let value_type = block.parameters[index]
        if is_unit_type(value_type) { continue }
        append_format(mut out, f"  %arg{block_id}.{index} = phi ")
        append_data_type(mut out, program, value_type)
        out.push_str(" ")
        var first = true
        for incoming in info.incoming.as_slice() {
            if !first { out.push_str(", ") }
            first = false
            let source = incoming.block
            let predecessor = read function.blocks[source]
            let plan = read blocks[source]
            out.push_str("[ ")
            try append_incoming_value(mut out, program, function, predecessor, source, plan.base, incoming.alternate, index, block.parameters.len(), value_type, block.span)
            match read predecessor.terminator {
                Terminator.SwitchOwnedOutcome(_, _, _, _, _, _) | Terminator.Invoke(mettle_ir.InvokeTarget.DirectOwned(_, _, _), _, _, _, _) => {
                    let arm = if incoming.alternate { "error" } else { "success" }
                    append_format(mut out, f", %owned.{arm}.{source} ]")
                },
                Terminator.SwitchOwnedOptional(_, _, _, _, _) if !incoming.alternate =>
                    append_format(mut out, f", %owned.success.{source} ]"),
                Terminator.SwitchOptional(_, _, _, _) if !incoming.alternate =>
                    append_format(mut out, f", %optional.ready.{source} ]"),
                Terminator.BranchVariant(_, _, _, _, _) | Terminator.BranchOwnedVariant(_, _, _, _, _, _) | Terminator.BranchReadVariant(_, _, _, _, _) | Terminator.BranchOptionalCell(_, _, _, _) if !incoming.alternate =>
                    append_format(mut out, f", %variant.ready.{source} ]"),
                _ => if let present(guard) = plan.last_guard {
                    append_format(mut out, f", %checked{guard} ]")
                } else {
                    append_format(mut out, f", %b{source} ]")
                }
            }
        }
        out.push_str("\n")
    }
}
