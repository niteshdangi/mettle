import alloc.string.{ String, new }
import nylon_ir.{ Block, Function, Operation, Program, Terminator, enumeration }
import nylon_types.{ DataType, Scalar }
import super.{ CallerArguments, EmitError, Value, append_data_type, append_enum_type, append_format, append_variant_type, append_product_to_fat_ptr, append_product_type, append_result_type, append_value, check_product_to_fat_ptr, enum_scalar_storage, enum_tag, invalid_ir, is_byte_tail_product, is_llvm_ptr_slot, is_llvm_ptr_type, is_unit_type, llvm_type, lookup_function, needs_place_deref, needs_place_spill, require_optional, require_outcome, slot_data_type, underlying_place_value, value_at }
import super.calls.{ append_call, append_erased_call, append_indirect_call }
import super.edges.append_terminator_edge_derefs

fn append_effect_return(mut out: String, read program: Program, result: DataType, error: DataType,
    value: Value, block: usize, raised: bool): Unit {
    let payload = if raised { error } else { result }
    if raised {
        append_format(mut out, f"  %raise.{block} = insertvalue ")
        append_result_type(mut out, program, result, present(error))
        out.push_str(" zeroinitializer, i1 true, 0\n")
    }
    if !is_unit_type(payload) {
        append_format(mut out, f"  %outcome.{block} = insertvalue ")
        append_result_type(mut out, program, result, present(error))
        if raised { append_format(mut out, f" %raise.{block}") }
        else { out.push_str(" zeroinitializer") }
        out.push_str(", ")
        append_data_type(mut out, program, payload)
        out.push_str(" ")
        append_value(mut out, value)
        let field = if raised { 2usize } else { 1usize }
        append_format(mut out, f", {field}\n")
    }
    out.push_str("  ret ")
    append_result_type(mut out, program, result, present(error))
    if !is_unit_type(payload) { append_format(mut out, f" %outcome.{block}\n") }
    else if raised { append_format(mut out, f" %raise.{block}\n") }
    else { out.push_str(" zeroinitializer\n") }
}

fn append_tagged_dispatch(mut out: String, read program: Program, result: DataType, error: DataType,
    tagged: Value, block: usize, succeeded: usize?, failed: usize,
    success_root: usize? = none, failure_root: usize? = none): Unit {
    let rooted = success_root.is_present() || failure_root.is_present()
    if rooted {
        if succeeded.is_present() {
            append_format(mut out, f"  %invoke.tag.{block} = extractvalue ")
            append_result_type(mut out, program, result, present(error))
            out.push_str(" ")
            append_value(mut out, tagged)
            append_format(mut out, f", 0\n  br i1 %invoke.tag.{block}, label %owned.error.{block}, label %owned.success.{block}\n")
        } else { append_format(mut out, f"  br label %owned.error.{block}\n") }
    }
    for (field, payload) in [(1usize, result), (2usize, error)] {
        let is_ok = field == 1usize
        let name = if is_ok { "success" } else { "error" }
        let edge = if is_ok { succeeded } else { present(failed) }
        let present(next) = edge else { continue }
        if rooted { append_format(mut out, f"owned.{name}.{block}:\n") }
        if !is_unit_type(payload) {
            append_format(mut out, f"  %invoke.{name}.{block} = extractvalue ")
            append_result_type(mut out, program, result, present(error))
            out.push_str(" ")
            append_value(mut out, tagged)
            append_format(mut out, f", {field}\n")
        }
        let destination = if is_ok { success_root } else { failure_root }
        if let present(root) = destination {
            append_edge_owner(mut out, program, payload, is_ok, block, root)
        }
        if rooted { append_format(mut out, f"  br label %b{next}\n") }
    }
    if rooted { return }
    if let present(yes) = succeeded {
        append_format(mut out, f"  %invoke.tag.{block} = extractvalue ")
        append_result_type(mut out, program, result, present(error))
        out.push_str(" ")
        append_value(mut out, tagged)
        out.push_str(", 0\n")
        append_format(mut out, f"  br i1 %invoke.tag.{block}, label %b{failed}, label %b{yes}\n")
    } else { append_format(mut out, f"  br label %b{failed}\n") }
}

fn append_edge_owner(mut out: String, read program: Program, payload: DataType, is_ok: bool,
    block: usize, root: usize): Unit {
    let arm = if is_ok { "success" } else { "error" }
    out.push_str("  store ")
    append_data_type(mut out, program, payload)
    append_format(mut out, f" %invoke.{arm}.{block}, ptr %root{root}\n  store i1 true, ptr %live{root}\n")
}

pub parent fn append_terminator<region r>(mut out: String, mut allocas: String, read program: Program, read signature: Function,
    read block: Block, block_id: usize, base: usize,
    mut callers: CallerArguments<region r>): Unit throws EmitError {
    let result = signature.result
    let tracking = signature.track_caller
    try append_terminator_edge_derefs(mut out, mut allocas, program, signature, block, block_id, base)
    match read block.terminator {
        Terminator.Abort => {
            let assembly_noreturn = if block.instructions.is_empty() { false } else {
                match read block.instructions[block.instructions.len() - 1usize].operation {
                    Operation.InlineAssembly(assembly) => assembly.options.noreturn,
                    _ => false
                }
            }
            if !assembly_noreturn { out.push_str("  call void @llvm.trap()\n") }
            out.push_str("  unreachable\n")
        },
        Terminator.Panic(message) => {
            let view = value_at(program, block, block_id, base, message)
            let panic_span = if !block.instructions.is_empty() { block.instructions[block.instructions.len() - 1usize].span } else { block.span }
            append_format(mut out, f"  %panic.message.{block_id} = extractvalue {{ ptr, i64 }} ")
            append_value(mut out, view)
            append_format(mut out, f", 0\n  %panic.length.{block_id} = extractvalue {{ ptr, i64 }} ")
            append_value(mut out, view)
            append_format(mut out, f", 1\n  %panic.loc.{block_id} = load %nylon.caller.location, ptr ")
            try callers.append(mut out, panic_span, tracking)
            append_format(mut out, f"\n  %panic.file.{block_id} = extractvalue %nylon.caller.location %panic.loc.{block_id}, 0\n")
            append_format(mut out, f"  %panic.file_len.{block_id} = extractvalue %nylon.caller.location %panic.loc.{block_id}, 1\n")
            append_format(mut out, f"  %panic.line.{block_id} = extractvalue %nylon.caller.location %panic.loc.{block_id}, 2\n")
            append_format(mut out, f"  %panic.col.{block_id} = extractvalue %nylon.caller.location %panic.loc.{block_id}, 3\n")
            append_format(mut out, f"  call void @nylon_rt_panic_message(ptr %panic.message.{block_id}, i64 %panic.length.{block_id}, ptr %panic.file.{block_id}, i64 %panic.file_len.{block_id}, i64 %panic.line.{block_id}, i64 %panic.col.{block_id})\n  unreachable\n")
        },
        Terminator.CallNever(target, arguments, variadic, span) => {
            try append_call(mut out, mut allocas, program, signature, block, block_id, base, target, arguments, none, span, tracking, mut callers, variadic: variadic)
            out.push_str("  unreachable\n")
        },
        Terminator.Invoke(target, arguments, succeeded, failed, span) => {
            let yes = if let present(edge) = succeeded.as_view() { present(edge.block) } else { none }
            let effect_pair: (DataType, DataType)? = match target {
                nylon_ir.InvokeTarget.Direct(id) | nylon_ir.InvokeTarget.DirectOwned(id, _, _) => {
                    try append_call(mut out, mut allocas, program, signature, block, block_id, base, id, arguments, none, span, tracking, mut callers)
                    if let present(callee) = lookup_function(program, id), let present(error) = callee.error {
                        present((callee.result, error))
                    } else { none }
                },
                nylon_ir.InvokeTarget.Indirect(operand, contract) => {
                    try append_indirect_call(mut out, mut allocas, program, signature, block, block_id, base, operand, contract, arguments, none, span)
                    if contract < program.callables.len(), let present(error) = program.callables[contract].error {
                        let sig = read program.callables[contract]
                        let res = if let present(o) = sig.outcome { try require_outcome(program, o, span) } else { sig.result }
                        present((res, program.types.copy_value_type(error)))
                    } else { none }
                },
                nylon_ir.InvokeTarget.Erased(subject, method) => {
                    let present(shape) = program.types.erased_of(slot_data_type(program, signature, block, subject)) else { throw EmitError.InvalidIr(span) }
                    if shape >= program.erased.len() || method >= program.erased[shape].methods.len() { throw EmitError.InvalidIr(span) }
                    try append_erased_call(mut out, mut allocas, program, signature, block, block_id, base, subject, shape, method, arguments,
                        base + block.instructions.len(), true)
                    let slot_sig = read program.erased[shape].methods[method]
                    if let present(error) = slot_sig.error { present((slot_sig.result, error)) } else { none }
                }
            }
            let present((result, error)) = effect_pair else {
                let target_blk = if let present(yb) = yes { yb } else { failed.block }
                append_format(mut out, f"  br label %b{target_blk}\n")
                return
            }
            let (ok_root, err_root) = if let nylon_ir.InvokeTarget.DirectOwned(_, ok, err) = target { (ok, err) } else { (none, none) }
            append_tagged_dispatch(mut out, program, result, error, Value.Invoked(block_id), block_id, yes, failed.block, ok_root, err_root)
        },
        Terminator.SwitchOutcome(outcome, value, succeeded, failed) => {
            let tagged = if is_llvm_ptr_slot(program, signature, block, value) {
                append_format(mut out, f"  %sw.deref.{block_id} = load ")
                append_data_type(mut out, program, try require_outcome(program, outcome, block.span))
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, value))
                out.push('\n')
                Value.SwitchDeref(block_id)
            } else { value_at(program, block, block_id, base, value) }
            append_tagged_dispatch(mut out, program, program.types.effect_value_type(outcome.ok), program.types.effect_value_type(outcome.err),
                tagged, block_id, present(succeeded.block), failed.block)
        },
        Terminator.SwitchOwnedOutcome(outcome, root, success_root, failure_root, succeeded, failed) => {
            append_format(mut out, f"  %invoke.tag.{block_id} = load i1, ptr %root{root}\n")
            append_format(mut out, f"  store i1 false, ptr %live{root}\n")
            append_format(mut out, f"  br i1 %invoke.tag.{block_id}, label %owned.error.{block_id}, label %owned.success.{block_id}\n")
            for arm in 0usize..2usize {
                let is_ok = arm == 0usize
                let arm_label = if is_ok { "success" } else { "error" }
                let payload = if is_ok { program.types.effect_value_type(outcome.ok) } else { program.types.effect_value_type(outcome.err) }
                let target = if is_ok { success_root } else { failure_root }
                let target_block = if is_ok { succeeded.block } else { failed.block }
                append_format(mut out, f"owned.{arm_label}.{block_id}:\n")
                if !is_unit_type(payload) {
                    let field = arm + 1usize
                    append_format(mut out, f"  %owned.payload.{arm_label}.{block_id} = getelementptr ")
                    append_data_type(mut out, program, try require_outcome(program, outcome, block.span))
                    append_format(mut out, f", ptr %root{root}, i32 0, i32 {field}\n  %invoke.{arm_label}.{block_id} = load ")
                    append_data_type(mut out, program, payload)
                    append_format(mut out, f", ptr %owned.payload.{arm_label}.{block_id}\n")
                    if let present(destination) = target {
                        append_edge_owner(mut out, program, payload, is_ok, block_id, destination)
                    }
                }
                append_format(mut out, f"  br label %b{target_block}\n")
            }
        },
        Terminator.SwitchOwnedOptional(payload, root, destination, yes, no) => {
            let yes_block = yes.block
            let no_block = no.block
            append_format(mut out, f"  %invoke.tag.{block_id} = load i32, ptr %root{root}\n  store i1 false, ptr %live{root}\n")
            append_format(mut out, f"  %optional.present.{block_id} = icmp eq i32 %invoke.tag.{block_id}, 1\n")
            append_format(mut out, f"  br i1 %optional.present.{block_id}, label %owned.success.{block_id}, label %b{no_block}\nowned.success.{block_id}:\n")
            append_format(mut out, f"  %owned.payload.success.{block_id} = getelementptr ")
            append_data_type(mut out, program, try require_optional(program, payload, block.span))
            append_format(mut out, f", ptr %root{root}, i32 0, i32 1\n  %invoke.success.{block_id} = load ")
            let ty = program.types.copy_value_type(payload)
            append_data_type(mut out, program, ty)
            append_format(mut out, f", ptr %owned.payload.success.{block_id}\n")
            append_edge_owner(mut out, program, ty, true, block_id, destination)
            append_format(mut out, f"  br label %b{yes_block}\n")
        },
        Terminator.SwitchOptional(payload, value, yes, no) => {
            let optional = try require_optional(program, payload, block.span)
            let raw_val = value_at(program, block, block_id, base, value)
            let deref = is_llvm_ptr_slot(program, signature, block, value)
            if deref {
                append_format(mut out, f"  %sw.deref.{block_id} = load ")
                append_data_type(mut out, program, optional)
                out.push_str(", ptr ")
                append_value(mut out, raw_val)
                out.push('\n')
            }
            let opt_val = if deref { Value.SwitchDeref(block_id) } else { raw_val }
            append_format(mut out, f"  %invoke.tag.{block_id} = extractvalue ")
            append_data_type(mut out, program, optional)
            out.push_str(" ")
            append_value(mut out, opt_val)
            out.push_str(", 0\n")
            let yes_block = yes.block
            let no_block = no.block
            append_format(mut out, f"  %optional.present.{block_id} = icmp eq i32 %invoke.tag.{block_id}, 1\n")
            append_format(mut out, f"  br i1 %optional.present.{block_id}, label %optional.ready.{block_id}, label %b{no_block}\noptional.ready.{block_id}:\n")
            if !is_unit_type(program.types.copy_value_type(payload)) {
                append_format(mut out, f"  %invoke.success.{block_id} = extractvalue ")
                append_data_type(mut out, program, optional)
                out.push_str(" ")
                append_value(mut out, opt_val)
                out.push_str(", 1\n")
            }
            append_format(mut out, f"  br label %b{yes_block}\n")
        },
        Terminator.BranchVariant(id, ordinal, operand, yes, no) => {
            let failed = no.block
            let succeeded = yes.block
            let present(item) = enumeration(program, id) else { throw invalid_ir(block.span) }
            if ordinal >= item.variants.len() { throw invalid_ir(block.span) }
            let variant = read item.variants[ordinal]
            let deref = is_llvm_ptr_slot(program, signature, block, operand)
            let value = value_at(program, block, block_id, base, operand)
            let owner = id.module_index
            let item_index = id.index
            let tag = llvm_type(enum_tag(program, id))
            let bits = program.types.enum_discriminant(id, ordinal)
            if deref {
                append_format(mut out, f"  %variant.tag.{block_id} = load {tag}, ptr ")
                append_value(mut out, value)
                out.push('\n')
            } else if enum_scalar_storage(program, id) {
                append_format(mut out, f"  %variant.tag.{block_id} = add {tag} 0, ")
                append_value(mut out, value)
                out.push('\n')
            } else {
                // Payload fields are read through the variant's struct type, so the value goes to memory.
                append_format(mut out, f"  %variant.tag.{block_id} = extractvalue ")
                append_enum_type(mut out, id)
                out.push_str(" ")
                append_value(mut out, value)
                out.push_str(", 0\n  store ")
                append_enum_type(mut out, id)
                out.push_str(" ")
                append_value(mut out, value)
                append_format(mut out, f", ptr %enum.tmp.{owner}.{item_index}\n")
            }
            append_format(mut out, f"  %variant.active.{block_id} = icmp eq {tag} %variant.tag.{block_id}, {bits}\n")
            append_format(mut out, f"  br i1 %variant.active.{block_id}, label %variant.ready.{block_id}, label %b{failed}\n")
            append_format(mut out, f"variant.ready.{block_id}:\n")
            for member in 0usize..variant.types.len() {
                if is_unit_type(variant.types[member]) { continue }
                let field = member + 2usize
                append_format(mut out, f"  %variant.at.{block_id}.{member} = getelementptr ")
                append_variant_type(mut out, id, ordinal)
                out.push_str(", ptr ")
                if deref { append_value(mut out, value) }
                else { append_format(mut out, f"%enum.tmp.{owner}.{item_index}") }
                append_format(mut out, f", i32 0, i32 {field}\n  %variant.field.{block_id}.{member} = load ")
                append_data_type(mut out, program, variant.types[member])
                append_format(mut out, f", ptr %variant.at.{block_id}.{member}\n")
            }
            append_format(mut out, f"  br label %b{succeeded}\n")
        },
        Terminator.BranchOwnedVariant(id, ordinal, source, fields, yes, no) => {
            let failed = no.block
            let succeeded = yes.block
            let present(item) = enumeration(program, id) else { throw invalid_ir(block.span) }
            if ordinal >= item.variants.len() { throw invalid_ir(block.span) }
            let variant = read item.variants[ordinal]
            let tag = llvm_type(enum_tag(program, id))
            let bits = program.types.enum_discriminant(id, ordinal)
            append_format(mut out, f"  %variant.tag.{block_id} = load {tag}, ptr %root{source}\n")
            append_format(mut out, f"  %variant.active.{block_id} = icmp eq {tag} %variant.tag.{block_id}, {bits}\n")
            append_format(mut out, f"  br i1 %variant.active.{block_id}, label %variant.ready.{block_id}, label %b{failed}\n")
            append_format(mut out, f"variant.ready.{block_id}:\n")
            append_format(mut out, f"  store i1 false, ptr %live{source}\n")
            var copy_index = 0usize
            let limit = if fields.len() < variant.types.len() { fields.len() } else { variant.types.len() }
            for member in 0usize..limit {
                let field = member + 2usize
                let ty = variant.types[member]
                if let present(destination) = fields[member] {
                    append_format(mut out, f"  %variant.src.{block_id}.{member} = getelementptr ")
                    append_variant_type(mut out, id, ordinal)
                    append_format(mut out, f", ptr %root{source}, i32 0, i32 {field}\n  %variant.val.{block_id}.{member} = load ")
                    append_data_type(mut out, program, ty)
                    append_format(mut out, f", ptr %variant.src.{block_id}.{member}\n  store ")
                    append_data_type(mut out, program, ty)
                    append_format(mut out, f" %variant.val.{block_id}.{member}, ptr %root{destination}\n  store i1 true, ptr %live{destination}\n")
                } else {
                    if !is_unit_type(ty) {
                        let param_idx = yes.arguments.len() + copy_index
                        let by_ref = succeeded < signature.blocks.len() && param_idx < signature.blocks[succeeded].parameters.len() &&
                            is_llvm_ptr_type(program, signature.blocks[succeeded].parameters[param_idx]) && !is_llvm_ptr_type(program, ty)
                        if by_ref {
                            append_format(mut out, f"  %variant.field.{block_id}.{copy_index} = getelementptr ")
                            append_variant_type(mut out, id, ordinal)
                            append_format(mut out, f", ptr %root{source}, i32 0, i32 {field}\n")
                        } else {
                            append_format(mut out, f"  %variant.src.{block_id}.{member} = getelementptr ")
                            append_variant_type(mut out, id, ordinal)
                            append_format(mut out, f", ptr %root{source}, i32 0, i32 {field}\n  %variant.field.{block_id}.{copy_index} = load ")
                            append_data_type(mut out, program, ty)
                            append_format(mut out, f", ptr %variant.src.{block_id}.{member}\n")
                        }
                    }
                    copy_index += 1usize
                }
            }
            append_format(mut out, f"  br label %b{succeeded}\n")
        },
        Terminator.BranchReadVariant(id, ordinal, operand, yes, no) => {
            let failed = no.block
            let succeeded = yes.block
            let present(item) = enumeration(program, id) else { throw invalid_ir(block.span) }
            if ordinal >= item.variants.len() { throw invalid_ir(block.span) }
            let variant = read item.variants[ordinal]
            let address = value_at(program, block, block_id, base, operand)
            let tag = llvm_type(enum_tag(program, id))
            let bits = program.types.enum_discriminant(id, ordinal)
            append_format(mut out, f"  %variant.tag.{block_id} = load {tag}, ptr ")
            append_value(mut out, address)
            out.push_str("\n")
            append_format(mut out, f"  %variant.active.{block_id} = icmp eq {tag} %variant.tag.{block_id}, {bits}\n")
            append_format(mut out, f"  br i1 %variant.active.{block_id}, label %variant.ready.{block_id}, label %b{failed}\n")
            append_format(mut out, f"variant.ready.{block_id}:\n")
            for member in 0usize..variant.types.len() {
                let ty = variant.types[member]
                if is_unit_type(ty) { continue }
                let by_ref = if succeeded < signature.blocks.len() && member < signature.blocks[succeeded].parameters.len() {
                    let parameter = signature.blocks[succeeded].parameters[member]
                    (if let present(stored) = program.types.stored_type(parameter), !program.types.is_read_place(parameter) { stored.is(ty) } else { false }) ||
                        (is_llvm_ptr_type(program, parameter) && !is_llvm_ptr_type(program, ty))
                } else if let present(place_ty) = program.types.as_read_place(ty) {
                    nylon_ir.is_owned(program, ty) && is_llvm_ptr_type(program, place_ty)
                } else { false }
                let name = if by_ref { "field" } else { "address" }
                append_format(mut out, f"  %variant.{name}.{block_id}.{member} = getelementptr ")
                append_variant_type(mut out, id, ordinal)
                out.push_str(", ptr ")
                append_value(mut out, address)
                let field = member + 2usize
                append_format(mut out, f", i32 0, i32 {field}\n")
                if !by_ref {
                    append_format(mut out, f"  %variant.field.{block_id}.{member} = load ")
                    append_data_type(mut out, program, ty)
                    append_format(mut out, f", ptr %variant.address.{block_id}.{member}\n")
                }
            }
            append_format(mut out, f"  br label %b{succeeded}\n")
        },
        Terminator.BranchOptionalCell(id, operand, yes, no) => {
            let address = value_at(program, block, block_id, base, operand)
            let failed = no.block
            let succeeded = yes.block
            append_format(mut out, f"  %variant.tag.{block_id} = load i32, ptr ")
            append_value(mut out, address)
            append_format(mut out, f"\n  %variant.active.{block_id} = icmp eq i32 %variant.tag.{block_id}, 1\n")
            append_format(mut out, f"  br i1 %variant.active.{block_id}, label %variant.ready.{block_id}, label %b{failed}\n")
            let by_ref = if succeeded < signature.blocks.len() && !signature.blocks[succeeded].parameters.is_empty() {
                is_llvm_ptr_type(program, signature.blocks[succeeded].parameters[0usize])
            } else {
                !is_byte_tail_product(program, id)
            }
            if by_ref {
                append_format(mut out, f"variant.ready.{block_id}:\n  %variant.field.{block_id}.0 = getelementptr ")
                append_data_type(mut out, program, try require_optional(program, nylon_types.CopyPayload.Product(id), block.span))
                out.push_str(", ptr ")
                append_value(mut out, address)
                append_format(mut out, f", i32 0, i32 1\n  br label %b{succeeded}\n")
            } else {
                append_format(mut out, f"variant.ready.{block_id}:\n  %variant.address.{block_id}.0 = getelementptr ")
                append_data_type(mut out, program, try require_optional(program, nylon_types.CopyPayload.Product(id), block.span))
                out.push_str(", ptr ")
                append_value(mut out, address)
                append_format(mut out, f", i32 0, i32 1\n  %variant.field.{block_id}.0 = load ")
                append_data_type(mut out, program, program.types.product_data(id))
                append_format(mut out, f", ptr %variant.address.{block_id}.0\n  br label %b{succeeded}\n")
            }
        },
        Terminator.Raise(raised) => {
            let present(error) = signature.error else {
                out.push_str("  unreachable\n")
                return
            }
            if needs_place_deref(program, signature, block, error, raised) {
                append_format(mut out, f"  %raise.deref.{block_id} = load ")
                append_data_type(mut out, program, error)
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, raised))
                out.push('\n')
                append_format(mut out, f"  %raise.{block_id} = insertvalue ")
                append_result_type(mut out, program, result, present(error))
                out.push_str(" zeroinitializer, i1 true, 0\n")
                append_format(mut out, f"  %outcome.{block_id} = insertvalue ")
                append_result_type(mut out, program, result, present(error))
                append_format(mut out, f" %raise.{block_id}, ")
                append_data_type(mut out, program, error)
                append_format(mut out, f" %raise.deref.{block_id}, 2\n  ret ")
                append_result_type(mut out, program, result, present(error))
                append_format(mut out, f" %outcome.{block_id}\n")
                return
            }
            append_effect_return(mut out, program, result, error, value_at(program, block, block_id, base, raised), block_id, true)
        },
        Terminator.Return(returned) => {
            if let present(id) = signature.constructed_result(program.types) {
                if !is_llvm_ptr_slot(program, signature, block, returned) {
                    out.push_str("  store ")
                    append_product_type(mut out, id)
                    out.push_str(" ")
                    append_value(mut out, value_at(program, block, block_id, base, returned))
                    out.push_str(", ptr %result.slot\n")
                }
                out.push_str("  ret void\n")
                return
            }
            if let present(error) = signature.error {
                if needs_place_deref(program, signature, block, result, returned) {
                    append_format(mut out, f"  %ret.deref.{block_id} = load ")
                    append_data_type(mut out, program, result)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, returned))
                    out.push('\n')
                    append_format(mut out, f"  %outcome.{block_id} = insertvalue ")
                    append_result_type(mut out, program, result, present(error))
                    out.push_str(" zeroinitializer, ")
                    append_data_type(mut out, program, result)
                    append_format(mut out, f" %ret.deref.{block_id}, 1\n  ret ")
                    append_result_type(mut out, program, result, present(error))
                    append_format(mut out, f" %outcome.{block_id}\n")
                    return
                }
                if needs_place_spill(program, signature, block, result, returned) {
                    let place_val = underlying_place_value(program, signature, block, block_id, base, returned)
                    let ret_val = if let present(pv) = place_val { pv } else {
                        let actual_ty = slot_data_type(program, signature, block, returned)
                        append_format(mut allocas, f"  %coerce.{block_id}.2 = alloca ")
                        append_data_type(mut allocas, program, actual_ty)
                        allocas.push_str("\n")
                        out.push_str("  store ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str(" ")
                        append_value(mut out, value_at(program, block, block_id, base, returned))
                        append_format(mut out, f", ptr %coerce.{block_id}.2\n")
                        Value.Coerced(block_id, 2u8)
                    }
                    append_effect_return(mut out, program, result, error, ret_val, block_id, false)
                    return
                }
                if let present(conv) = try check_product_to_fat_ptr(program, signature, block, result, returned, block.span) {
                    var tag = new()
                    append_format(mut tag, f"coerce.{block_id}.3")
                    append_product_to_fat_ptr(mut out, mut allocas, program, conv, value_at(program, block, block_id, base, returned), tag.as_text())
                    append_effect_return(mut out, program, result, error, Value.Coerced(block_id, 3u8), block_id, false)
                    return
                }
                append_effect_return(mut out, program, result, error, value_at(program, block, block_id, base, returned), block_id, false)
                return
            }
            if needs_place_deref(program, signature, block, result, returned) {
                append_format(mut out, f"  %ret.deref.{block_id} = load ")
                append_data_type(mut out, program, result)
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, returned))
                out.push_str("\n  ret ")
                append_result_type(mut out, program, result)
                append_format(mut out, f" %ret.deref.{block_id}\n")
                return
            }
            if needs_place_spill(program, signature, block, result, returned) {
                let place_val = underlying_place_value(program, signature, block, block_id, base, returned)
                if let present(pv) = place_val {
                    out.push_str("  ret ")
                    append_result_type(mut out, program, result)
                    out.push_str(" ")
                    append_value(mut out, pv)
                    out.push('\n')
                    return
                }
                let actual_ty = slot_data_type(program, signature, block, returned)
                append_format(mut allocas, f"  %ret.spill.{block_id} = alloca ")
                append_data_type(mut allocas, program, actual_ty)
                allocas.push_str("\n")
                out.push_str("  store ")
                append_data_type(mut out, program, actual_ty)
                out.push_str(" ")
                append_value(mut out, value_at(program, block, block_id, base, returned))
                append_format(mut out, f", ptr %ret.spill.{block_id}\n  ret ")
                append_result_type(mut out, program, result)
                append_format(mut out, f" %ret.spill.{block_id}\n")
                return
            }
            if let present(conv) = try check_product_to_fat_ptr(program, signature, block, result, returned, block.span) {
                var tag = new()
                append_format(mut tag, f"ret.fat.{block_id}")
                append_product_to_fat_ptr(mut out, mut allocas, program, conv, value_at(program, block, block_id, base, returned), tag.as_text())
                out.push_str("  ret ")
                append_result_type(mut out, program, result)
                append_format(mut out, f" %ret.fat.{block_id}\n")
                return
            }
            out.push_str("  ret ")
            append_result_type(mut out, program, result)
            if !is_unit_type(result) {
                out.push_str(" ")
                append_value(mut out, value_at(program, block, block_id, base, returned))
            }
            out.push_str("\n")
        },
        Terminator.Jump(edge) => {
            let target = edge.block
            append_format(mut out, f"  br label %b{target}\n")
        },
        Terminator.Branch(condition, yes, no) => {
            let true_block = yes.block
            let false_block = no.block
            let deref = needs_place_deref(program, signature, block, DataType.from_scalar(Scalar.Bool), condition)
            if deref {
                append_format(mut out, f"  %br.deref.{block_id} = load i1, ptr ")
                append_value(mut out, value_at(program, block, block_id, base, condition))
                out.push('\n')
            }
            out.push_str("  br i1 ")
            if deref { append_format(mut out, f"%br.deref.{block_id}") }
            else { append_value(mut out, value_at(program, block, block_id, base, condition)) }
            append_format(mut out, f", label %b{true_block}, label %b{false_block}\n")
        }
    }
}
