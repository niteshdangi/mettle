import alloc.string.{ String, new }
import alloc.vec.List
import alloc.hash_map.Map
import nylon_foundation.Span
import nylon_ir.{ ArrayArgument, Block, Function, FunctionId, Program }
import nylon_types.{ DataType, ProductId, Scalar }
import super.{ CallerArguments, EmitError, append_data_type, append_format, append_function_result_type, append_native_parameters, append_product_to_fat_ptr, append_product_type, append_result_slot, append_result_type, append_value, check_product_to_fat_ptr, data_layout, data_scalar, is_never_type, is_unit_type, llvm_type, lookup_function, needs_place_deref, needs_place_spill, slot_data_type, underlying_place_value, value_at }

pub parent fn c_indirect_aggregate(read program: Program, value_type: DataType): ProductId? {
    let present(id) = program.types.product_of(value_type) else { return none }
    var layouts = Map<(usize, usize, usize), (u64, u64)>()
    if data_layout(program, value_type, mut layouts).0 > 16u64 { present(id) } else { none }
}

pub parent fn c_indirect_parameters(read program: Program, read function: Function): bool {
    for parameter in function.parameters.as_slice() {
        if c_indirect_aggregate(program, parameter).is_present() { return true }
    }
    false
}

fn c_extension(scalar: Scalar): read Text from static {
    let width = scalar.integer_width()
    if scalar.is(Scalar.Bool) || ((width == 8u32 || width == 16u32) && !scalar.is_signed()) { "zeroext" }
    else if width == 8u32 || width == 16u32 { "signext" }
    // SysV x86-64 passes both 128-bit C integers as an unextended LLVM i128.
    else { "" }
}

pub parent fn append_c_result(mut out: String, read program: Program, value_type: DataType): Unit {
    if c_indirect_aggregate(program, value_type).is_present() { out.push_str("void"); return }
    if let present(scalar) = data_scalar(value_type) {
        let extension = c_extension(scalar)
        if !extension.is_empty() { out.push_str(extension); out.push_str(" ") }
    }
    append_result_type(mut out, program, value_type)
}

pub parent fn append_c_parameter(mut out: String, read program: Program, value_type: DataType): Unit {
    if let present(id) = c_indirect_aggregate(program, value_type) {
        out.push_str("ptr byval(")
        append_product_type(mut out, id)
        out.push_str(")")
        return
    }
    append_data_type(mut out, program, value_type)
    if let present(scalar) = data_scalar(value_type) {
        let extension = c_extension(scalar)
        if !extension.is_empty() { out.push_str(" "); out.push_str(extension) }
    }
}

pub parent fn append_c_symbol(mut out: String, read symbol: List<u8>): Unit {
    out.push_str("@")
    out.push_str(core.text.from_utf8(symbol.as_slice()).or_panic())
}

pub parent fn append_definition(mut out: String, read program: Program, id: FunctionId, read function: Function,
    frame_body: bool): bool {
    let owner = id.module_index
    let index = id.index
    if !frame_body, let present(symbol) = function.c_symbol.as_view() {
        out.push_str("define ")
        append_c_result(mut out, program, function.result)
        out.push_str(" ")
        append_c_symbol(mut out, symbol.name)
        out.push_str("(")
        return append_native_parameters(mut out, program, function, true)
    }
    out.push_str("define internal ")
    append_function_result_type(mut out, program, function)
    if frame_body { append_format(mut out, f" @nylon.body.{owner}.{index}(") }
    else { append_format(mut out, f" @nylon.{owner}.{index}(") }
    append_native_parameters(mut out, program, function)
}

fn append_c_formals(mut out: String, read program: Program, read function: Function, variadic: bool,
    declaration: bool): Unit {
    out.push_str("(")
    var first = true
    if let present(id) = c_indirect_aggregate(program, function.result) {
        append_result_slot(mut out, id)
        first = false
    }
    for parameter in function.parameters.as_slice() {
        if is_unit_type(parameter) { continue }
        if !first { out.push_str(", ") }
        first = false
        if declaration || c_indirect_aggregate(program, parameter).is_present() { append_c_parameter(mut out, program, parameter) }
        else { append_data_type(mut out, program, parameter) }
    }
    if variadic {
        if !first { out.push_str(", ") }
        out.push_str("...")
    }
    out.push_str(")")
}

pub parent fn append_c_declaration(mut out: String, read program: Program, read function: Function, read symbol: nylon_types.CSymbol): Unit {
    out.push_str("declare ")
    append_c_result(mut out, program, function.result)
    out.push_str(" ")
    append_c_symbol(mut out, symbol.name)
    append_c_formals(mut out, program, function, symbol.variadic, true)
    if !symbol.unwind { out.push_str(" nounwind") }
    if is_never_type(function.result) { out.push_str(" noreturn") }
    out.push_str("\n")
}

pub parent fn append_product_array_type(mut out: String, count: usize, element: ProductId): Unit {
    append_format(mut out, f"[{count} x ")
    append_product_type(mut out, element)
    out.push_str("]")
}

pub parent fn append_array_stores(mut out: String, read program: Program, read function: Function, read block: Block, block_id: usize, base: usize,
    index: usize, position: usize, product: ProductId, read values: List<usize>): Unit {
    let count = values.len()
    let expected = program.types.product_data(product)
    for element in 0usize..count {
        let slot = values[element]
        let deref = needs_place_deref(program, function, block, expected, slot)
        if deref {
            append_format(mut out, f"  %item.deref.{index}.{position}.{element} = load ")
            append_product_type(mut out, product)
            out.push_str(", ptr ")
            append_value(mut out, value_at(program, block, block_id, base, slot))
            out.push('\n')
        }
        append_format(mut out, f"  %item.{index}.{position}.{element} = getelementptr ")
        append_product_array_type(mut out, count, product)
        append_format(mut out, f", ptr %array.{index}.{position}, i64 0, i64 {element}\n  store ")
        append_product_type(mut out, product)
        out.push_str(" ")
        if deref { append_format(mut out, f"%item.deref.{index}.{position}.{element}") }
        else { append_value(mut out, value_at(program, block, block_id, base, slot)) }
        append_format(mut out, f", ptr %item.{index}.{position}.{element}\n")
    }
    append_format(mut out, f"  %array.ptr.{index}.{position} = insertvalue {{ ptr, i64 }} zeroinitializer, ptr %array.{index}.{position}, 0\n")
}

pub parent fn append_call<region r>(mut out: String, mut allocas: String, read program: Program, read caller: Function, read block: Block, block_id: usize,
    base: usize, target: FunctionId, read arguments: List<usize>, result_index: usize?, span: Span,
    tracking: bool, mut callers: CallerArguments<region r>, read arrays: List<ArrayArgument> = List<ArrayArgument>(),
    read variadic: List<DataType> = List<DataType>()): Unit throws EmitError {
    let present(callee) = lookup_function(program, target) else { throw EmitError.InvalidIr(span) }
    let call_index = if let present(index) = result_index { index } else { base + block.instructions.len() }
    let c_result = if callee.c_symbol.is_present() { c_indirect_aggregate(program, callee.result) } else { none }
    if let present(id) = c_result {
        append_format(mut allocas, f"  %call.result.{block_id}.{call_index} = alloca ")
        append_product_type(mut allocas, id)
        allocas.push_str("\n")
    }
    for array in arrays.as_slice() {
        let position = array.position
        let count = array.values.len()
        append_array_stores(mut out, program, caller, block, block_id, base, call_index, position, array.element, array.values)
        append_format(mut out, f"  %array.view.{call_index}.{position} = insertvalue {{ ptr, i64 }} %array.ptr.{call_index}.{position}, i64 {count}, 1\n")
    }
    var deref_positions = List<u8>()
    var pre_array_index = 0usize
    var pre_arg_index = 0usize
    for position in 0usize..callee.parameters.len() {
        let parameter = callee.parameters[position]
        let is_arr = pre_array_index < arrays.len() && arrays[pre_array_index].position == position
        if is_arr {
            pre_array_index += 1usize
            deref_positions.push(0u8)
            continue
        }
        if pre_arg_index >= arguments.len() {
            deref_positions.push(0u8)
            continue
        }
        let slot = arguments[pre_arg_index]
        pre_arg_index += 1usize
        if needs_place_deref(program, caller, block, parameter, slot) {
            append_format(mut out, f"  %call.deref.{block_id}.{call_index}.{position} = load ")
            append_data_type(mut out, program, parameter)
            out.push_str(", ptr ")
            append_value(mut out, value_at(program, block, block_id, base, slot))
            out.push('\n')
            deref_positions.push(1u8)
        } else if needs_place_spill(program, caller, block, parameter, slot) {
            if underlying_place_value(program, caller, block, block_id, base, slot).is_present() {
                deref_positions.push(2u8)
            } else {
                let actual_ty = slot_data_type(program, caller, block, slot)
                append_format(mut allocas, f"  %call.spill.{block_id}.{call_index}.{position} = alloca ")
                append_data_type(mut allocas, program, actual_ty)
                allocas.push_str("\n")
                out.push_str("  store ")
                append_data_type(mut out, program, actual_ty)
                out.push_str(" ")
                append_value(mut out, value_at(program, block, block_id, base, slot))
                append_format(mut out, f", ptr %call.spill.{block_id}.{call_index}.{position}\n")
                deref_positions.push(3u8)
            }
        } else if let present(conv) = try check_product_to_fat_ptr(program, caller, block, parameter, slot, span) {
            var tag = new()
            append_format(mut tag, f"call.fat.{block_id}.{call_index}.{position}")
            append_product_to_fat_ptr(mut out, mut allocas, program, conv, value_at(program, block, block_id, base, slot), tag.as_text())
            deref_positions.push(4u8)
        } else {
            deref_positions.push(0u8)
        }
        if callee.c_symbol.is_present(), c_indirect_aggregate(program, parameter).is_present() {
            append_format(mut allocas, f"  %call.abi.{block_id}.{call_index}.{position} = alloca ")
            append_data_type(mut allocas, program, parameter)
            allocas.push_str("\n")
            out.push_str("  store ")
            append_data_type(mut out, program, parameter)
            out.push_str(" ")
            if deref_positions[position] == 1u8 { append_format(mut out, f"%call.deref.{block_id}.{call_index}.{position}") }
            else { append_value(mut out, value_at(program, block, block_id, base, slot)) }
            append_format(mut out, f", ptr %call.abi.{block_id}.{call_index}.{position}\n")
            deref_positions[position] = 5u8
        }
    }
    let target_module = target.module_index
    let target_function = target.index
    let construction = callee.constructed_result(program.types)
    for position in 0usize..variadic.len() {
        if let present(scalar) = data_scalar(variadic[position]), callee.parameters.len() + position < arguments.len() {
            if scalar.is(Scalar.F32) {
                append_format(mut out, f"  %vararg.{block_id}.{call_index}.{position} = fpext float ")
                append_value(mut out, value_at(program, block, block_id, base, arguments[callee.parameters.len() + position]))
                out.push_str(" to double\n")
            } else if !scalar.is_float() && !scalar.is(Scalar.Char) && !scalar.is(Scalar.Unit) && !scalar.is(Scalar.Never) && scalar.integer_width() < 32u32 {
                let opcode = if scalar.is_signed() { "sext" } else { "zext" }
                let ty = llvm_type(scalar)
                append_format(mut out, f"  %vararg.{block_id}.{call_index}.{position} = {opcode} {ty} ")
                append_value(mut out, value_at(program, block, block_id, base, arguments[callee.parameters.len() + position]))
                out.push_str(" to i32\n")
            }
        }
    }
    let array_result = result_index.is_present() && construction.is_none() && callee.error.is_none() &&
        program.types.array_of(callee.result).is_present()
    if array_result {
        append_format(mut out, f"  %v{call_index}.val = ")
    } else if result_index.is_present() && construction.is_none() && c_result.is_none() &&
        (callee.error.is_present() || !is_unit_type(callee.result)) {
        append_format(mut out, f"  %v{call_index} = ")
    } else if callee.error.is_present() {
        append_format(mut out, f"  %invoke.{block_id} = ")
    } else { out.push_str("  ") }
    out.push_str("call ")
    if let present(symbol) = callee.c_symbol.as_view() {
        append_c_result(mut out, program, callee.result)
        if symbol.variadic {
            out.push_str(" ")
            append_c_formals(mut out, program, callee, true, false)
        }
        out.push_str(" ")
        append_c_symbol(mut out, symbol.name)
        out.push_str("(")
    } else {
        append_function_result_type(mut out, program, callee)
        append_format(mut out, f" @nylon.{target_module}.{target_function}(")
    }
    var first_argument = true
    if let present(id) = c_result {
        append_result_slot(mut out, id)
        append_format(mut out, f"%call.result.{block_id}.{call_index}")
        first_argument = false
    } else if let present(id) = construction {
        append_result_slot(mut out, id)
        append_format(mut out, f"%v{call_index}")
        first_argument = false
    }
    var array_index = 0usize
    var argument_index = 0usize
    for position in 0usize..callee.parameters.len() {
        let parameter = callee.parameters[position]
        let array = array_index < arrays.len() && arrays[array_index].position == position
        let operand: usize? = if array {
            array_index += 1usize
            none
        } else if argument_index < arguments.len() {
            let slot = arguments[argument_index]
            argument_index += 1usize
            present(slot)
        } else { none }
        if is_unit_type(parameter) { continue }
        if !first_argument { out.push_str(", ") }
        first_argument = false
        if callee.c_symbol.is_present() { append_c_parameter(mut out, program, parameter) }
        else { append_data_type(mut out, program, parameter) }
        out.push_str(" ")
        if array { append_format(mut out, f"%array.view.{call_index}.{position}") }
        else if let present(slot) = operand {
            if deref_positions[position] == 5u8 { append_format(mut out, f"%call.abi.{block_id}.{call_index}.{position}") }
            else if deref_positions[position] == 1u8 { append_format(mut out, f"%call.deref.{block_id}.{call_index}.{position}") }
            else if deref_positions[position] == 2u8 {
                let present(place) = underlying_place_value(program, caller, block, block_id, base, slot) else { throw EmitError.InvalidIr(span) }
                append_value(mut out, place)
            }
            else if deref_positions[position] == 3u8 { append_format(mut out, f"%call.spill.{block_id}.{call_index}.{position}") }
            else if deref_positions[position] == 4u8 { append_format(mut out, f"%call.fat.{block_id}.{call_index}.{position}") }
            else { append_value(mut out, value_at(program, block, block_id, base, slot)) }
        }
        else { throw EmitError.InvalidIr(span) }
    }
    for position in 0usize..variadic.len() {
        if !first_argument { out.push_str(", ") }
        first_argument = false
        let value_type = variadic[position]
        if let present(scalar) = data_scalar(value_type), scalar.is(Scalar.F32), callee.parameters.len() + position < arguments.len() {
            append_format(mut out, f"double %vararg.{block_id}.{call_index}.{position}")
        } else if let present(scalar) = data_scalar(value_type), !scalar.is_float() && !scalar.is(Scalar.Char) && !scalar.is(Scalar.Unit) && !scalar.is(Scalar.Never) && scalar.integer_width() < 32u32, callee.parameters.len() + position < arguments.len() {
            append_format(mut out, f"i32 %vararg.{block_id}.{call_index}.{position}")
        } else {
            append_data_type(mut out, program, value_type)
            out.push_str(" ")
            if argument_index + position < arguments.len() {
                append_value(mut out, value_at(program, block, block_id, base, arguments[argument_index + position]))
            } else { throw EmitError.InvalidIr(span) }
        }
    }
    if callee.track_caller {
        if !first_argument { out.push_str(", ") }
        out.push_str("ptr ")
        try callers.append(mut out, span, tracking)
    }
    out.push_str(")")
    if let present(symbol) = callee.c_symbol.as_view(), !symbol.unwind { out.push_str(" nounwind") }
    out.push_str("\n")
    if let present(id) = c_result, let present(index) = result_index {
        append_format(mut out, f"  %v{index} = load ")
        append_product_type(mut out, id)
        append_format(mut out, f", ptr %call.result.{block_id}.{call_index}\n")
    }
    if array_result {
        append_format(mut allocas, f"  %v{call_index} = alloca ")
        append_data_type(mut allocas, program, callee.result)
        allocas.push_str("\n")
        out.push_str("  store ")
        append_data_type(mut out, program, callee.result)
        append_format(mut out, f" %v{call_index}.val, ptr %v{call_index}\n")
    }
}

pub parent fn append_indirect_call(mut out: String, mut allocas: String, read program: Program, read caller: Function, read block: Block, block_id: usize,
    base: usize, target: usize, id: usize, read arguments: List<usize>, result_index: usize?, span: Span): Unit throws EmitError {
    if id >= program.callables.len() { throw EmitError.InvalidIr(span) }
    let contract = read program.callables[id]
    if arguments.len() != contract.parameters.len() { throw EmitError.InvalidIr(span) }
    let result = if let present(o) = contract.outcome {
        let present(data) = program.types.find_outcome_data(o) else { throw EmitError.InvalidIr(span) }
        data
    } else { contract.result }
    let error = if let present(payload) = contract.error { present(program.types.copy_value_type(payload)) } else { none }
    let call_index = if let present(index) = result_index { index } else { base + block.instructions.len() }
    let c_result = if contract.c_abi { c_indirect_aggregate(program, result) } else { none }
    if let present(id) = c_result {
        append_format(mut allocas, f"  %icall.result.{block_id}.{call_index} = alloca ")
        append_product_type(mut allocas, id)
        allocas.push_str("\n")
    }
    var deref_positions = List<u8>()
    for position in 0usize..contract.parameters.len() {
        let parameter = contract.parameters[position]
        if position < arguments.len() {
            let slot = arguments[position]
            if needs_place_deref(program, caller, block, parameter, slot) {
                append_format(mut out, f"  %icall.deref.{block_id}.{call_index}.{position} = load ")
                append_data_type(mut out, program, parameter)
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, slot))
                out.push('\n')
                deref_positions.push(1u8)
            } else if needs_place_spill(program, caller, block, parameter, slot) {
                if underlying_place_value(program, caller, block, block_id, base, slot).is_present() {
                    deref_positions.push(2u8)
                } else {
                    let actual_ty = slot_data_type(program, caller, block, slot)
                    append_format(mut allocas, f"  %icall.spill.{block_id}.{call_index}.{position} = alloca ")
                    append_data_type(mut allocas, program, actual_ty)
                    allocas.push_str("\n")
                    out.push_str("  store ")
                    append_data_type(mut out, program, actual_ty)
                    out.push_str(" ")
                    append_value(mut out, value_at(program, block, block_id, base, slot))
                    append_format(mut out, f", ptr %icall.spill.{block_id}.{call_index}.{position}\n")
                    deref_positions.push(3u8)
                }
            } else if let present(conv) = try check_product_to_fat_ptr(program, caller, block, parameter, slot, span) {
                var tag = new()
                append_format(mut tag, f"icall.fat.{block_id}.{call_index}.{position}")
                append_product_to_fat_ptr(mut out, mut allocas, program, conv, value_at(program, block, block_id, base, slot), tag.as_text())
                deref_positions.push(4u8)
            } else { deref_positions.push(0u8) }
            if contract.c_abi && c_indirect_aggregate(program, parameter).is_present() {
                append_format(mut allocas, f"  %icall.abi.{block_id}.{call_index}.{position} = alloca ")
                append_data_type(mut allocas, program, parameter)
                allocas.push_str("\n")
                out.push_str("  store ")
                append_data_type(mut out, program, parameter)
                out.push_str(" ")
                if deref_positions[position] == 1u8 { append_format(mut out, f"%icall.deref.{block_id}.{call_index}.{position}") }
                else { append_value(mut out, value_at(program, block, block_id, base, slot)) }
                append_format(mut out, f", ptr %icall.abi.{block_id}.{call_index}.{position}\n")
                deref_positions[position] = 5u8
            }
        } else { deref_positions.push(0u8) }
    }
    if let present(index) = result_index, c_result.is_none() && (error.is_present() || !is_unit_type(result)) {
        append_format(mut out, f"  %v{index} = ")
    } else if error.is_present() && c_result.is_none() {
        append_format(mut out, f"  %invoke.{block_id} = ")
    } else { out.push_str("  ") }
    out.push_str("call ")
    if contract.c_abi { append_c_result(mut out, program, result) }
    else { append_result_type(mut out, program, result, error) }
    out.push_str(" ")
    append_value(mut out, value_at(program, block, block_id, base, target))
    out.push_str("(")
    var first = true
    if let present(id) = c_result {
        append_result_slot(mut out, id)
        append_format(mut out, f"%icall.result.{block_id}.{call_index}")
        first = false
    }
    for position in 0usize..contract.parameters.len() {
        let parameter = contract.parameters[position]
        if is_unit_type(parameter) { continue }
        if !first { out.push_str(", ") }
        first = false
        if contract.c_abi { append_c_parameter(mut out, program, parameter) }
        else { append_data_type(mut out, program, parameter) }
        out.push_str(" ")
        if position < arguments.len() {
            let slot = arguments[position]
            if deref_positions[position] == 5u8 { append_format(mut out, f"%icall.abi.{block_id}.{call_index}.{position}") }
            else if deref_positions[position] == 1u8 { append_format(mut out, f"%icall.deref.{block_id}.{call_index}.{position}") }
            else if deref_positions[position] == 2u8 {
                let present(place) = underlying_place_value(program, caller, block, block_id, base, slot) else { throw EmitError.InvalidIr(span) }
                append_value(mut out, place)
            }
            else if deref_positions[position] == 3u8 { append_format(mut out, f"%icall.spill.{block_id}.{call_index}.{position}") }
            else if deref_positions[position] == 4u8 { append_format(mut out, f"%icall.fat.{block_id}.{call_index}.{position}") }
            else { append_value(mut out, value_at(program, block, block_id, base, slot)) }
        }
        else { throw EmitError.InvalidIr(span) }
    }
    out.push_str(")")
    if contract.c_abi && !contract.c_unwind { out.push_str(" nounwind") }
    out.push_str("\n")
    if let present(id) = c_result, let present(index) = result_index {
        append_format(mut out, f"  %v{index} = load ")
        append_product_type(mut out, id)
        append_format(mut out, f", ptr %icall.result.{block_id}.{call_index}\n")
    }
}

// Erased dispatch (port of bootstrap/lowering/erasure.cpp): load method `method` from the table half
// of the erased view and call it with the data half as receiver.
pub parent fn append_erased_call(mut out: String, mut allocas: String, read program: Program, read caller: Function, read block: Block, block_id: usize,
    base: usize, subject: usize, shape: usize, method: usize, read arguments: List<usize>, index: usize, invoked: bool = false): Unit throws EmitError {
    // `invoked`: the call ends its block as an invoke, so its tagged result is `%invoke.{block_id}`.
    if shape >= program.erased.len() || method >= program.erased[shape].methods.len() { throw EmitError.InvalidIr(block.span) }
    let signature = read program.erased[shape].methods[method]
    if arguments.len() != signature.parameters.len() { throw EmitError.InvalidIr(block.span) }
    append_format(mut out, f"  %ecall.data.{index} = extractvalue {{ ptr, ptr }} ")
    append_value(mut out, value_at(program, block, block_id, base, subject))
    append_format(mut out, f", 0\n  %ecall.table.{index} = extractvalue {{ ptr, ptr }} ")
    append_value(mut out, value_at(program, block, block_id, base, subject))
    append_format(mut out, f", 1\n  %ecall.slot.{index} = getelementptr ptr, ptr %ecall.table.{index}, i64 {method}\n")
    append_format(mut out, f"  %ecall.fn.{index} = load ptr, ptr %ecall.slot.{index}\n")
    var deref_positions = List<u8>()
    for position in 0usize..signature.parameters.len() {
        let parameter = signature.parameters[position]
        let slot = arguments[position]
        if needs_place_deref(program, caller, block, parameter, slot) {
            append_format(mut out, f"  %ecall.deref.{index}.{position} = load ")
            append_data_type(mut out, program, parameter)
            out.push_str(", ptr ")
            append_value(mut out, value_at(program, block, block_id, base, slot))
            out.push('\n')
            deref_positions.push(1u8)
        } else if needs_place_spill(program, caller, block, parameter, slot) {
            if underlying_place_value(program, caller, block, block_id, base, slot).is_present() {
                deref_positions.push(2u8)
            } else {
                let actual_ty = slot_data_type(program, caller, block, slot)
                append_format(mut allocas, f"  %ecall.spill.{index}.{position} = alloca ")
                append_data_type(mut allocas, program, actual_ty)
                allocas.push_str("\n")
                out.push_str("  store ")
                append_data_type(mut out, program, actual_ty)
                out.push_str(" ")
                append_value(mut out, value_at(program, block, block_id, base, slot))
                append_format(mut out, f", ptr %ecall.spill.{index}.{position}\n")
                deref_positions.push(3u8)
            }
        } else { deref_positions.push(0u8) }
    }
    let error = if invoked { signature.error } else { none }
    if error.is_present() { append_format(mut out, f"  %invoke.{block_id} = ") }
    else if is_unit_type(signature.result) { out.push_str("  ") } else { append_format(mut out, f"  %v{index} = ") }
    out.push_str("call ")
    append_result_type(mut out, program, signature.result, error)
    append_format(mut out, f" %ecall.fn.{index}(ptr %ecall.data.{index}")
    for position in 0usize..signature.parameters.len() {
        let parameter = signature.parameters[position]
        if is_unit_type(parameter) { continue }
        out.push_str(", ")
        append_data_type(mut out, program, parameter)
        out.push_str(" ")
        let slot = arguments[position]
        if deref_positions[position] == 1u8 { append_format(mut out, f"%ecall.deref.{index}.{position}") }
        else if deref_positions[position] == 2u8 {
            let present(place) = underlying_place_value(program, caller, block, block_id, base, slot) else { throw EmitError.InvalidIr(block.span) }
            append_value(mut out, place)
        }
        else if deref_positions[position] == 3u8 { append_format(mut out, f"%ecall.spill.{index}.{position}") }
        else { append_value(mut out, value_at(program, block, block_id, base, slot)) }
    }
    out.push_str(")\n")
}
