import alloc.string.{ String, new }
import nylon_ir.{ Block, Comparison, Function, FunctionId, Operation, Program, enumeration, product }
import nylon_types.{ CopyPayload, DataType, EnumId, OutcomeType, PointerAccess, ProductId, Scalar, ScalarArray, SliceElement }
import super.super.{ CallerArguments, EmitError, Value, append_array_copy, append_assembly_type, append_compare, append_data_type, append_enum_type, append_format, append_guard, append_variant_type, append_operands, append_product_to_fat_ptr, append_product_type, append_result_type, append_value, array_byte_size, atomic_scalar_bits, check_product_to_fat_ptr, is_llvm_fat_ptr_slot, is_llvm_ptr_slot, is_unit_type, llvm_float_name, llvm_type, needs_place_deref, needs_place_spill, require_product_field_type, returns_construction, slot_data_type, store_array_count, underlying_place_value, value_at }

internal fn emit_atomic_load<region r>(mut out: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, address: usize, order: usize): Unit throws EmitError {
    let index = base + offset
    let instruction = read block.instructions[offset]
    if let present((sc, _)) = program.types.scalar_place(slot_data_type(program, signature, block, address)) {
            let present(bits) = atomic_scalar_bits(sc) else { throw EmitError.InvalidIr(instruction.span) }
            if sc.is(Scalar.Bool) {
                append_format(mut out, f"  %a{index}.r = call i8 @nylon.atomic.load.i8(ptr ")
            } else {
                append_format(mut out, f"  %v{index} = call i{bits} @nylon.atomic.load.i{bits}(ptr ")
            }
            append_value(mut out, value_at(program, block, block_id, base, address))
            out.push_str(", i32 ")
            append_value(mut out, value_at(program, block, block_id, base, order))
            out.push_str(")\n")
            if sc.is(Scalar.Bool) {
                append_format(mut out, f"  %v{index} = trunc i8 %a{index}.r to i1\n")
            }
        } else { match slot_data_type(program, signature, block, address) {
        _ => {
            append_format(mut out, f"  %v{index} = call ptr @nylon.atomic.load(ptr ")
            append_value(mut out, value_at(program, block, block_id, base, address))
            out.push_str(", i32 ")
            append_value(mut out, value_at(program, block, block_id, base, order))
            out.push_str(")\n")
        },
    } }
}

internal fn emit_atomic_compare_exchange<region r>(mut out: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, address: usize, expected: usize, desired: usize, success_order: usize, failure_order: usize): Unit throws EmitError {
    let index = base + offset
    let instruction = read block.instructions[offset]
    if let present((sc, _)) = program.types.scalar_place(slot_data_type(program, signature, block, address)) {
            let present(bits) = atomic_scalar_bits(sc) else { throw EmitError.InvalidIr(instruction.span) }
            if sc.is(Scalar.Bool) {
                append_format(mut out, f"  %a{index}.e = zext i1 ")
                append_value(mut out, value_at(program, block, block_id, base, expected))
                append_format(mut out, f" to i8\n  %a{index}.d = zext i1 ")
                append_value(mut out, value_at(program, block, block_id, base, desired))
                append_format(mut out, f" to i8\n  %a{index}.r = call {{ i1, i8, i8 }} @nylon.atomic.cmpxchg.i8(ptr ")
                append_value(mut out, value_at(program, block, block_id, base, address))
                append_format(mut out, f", i8 %a{index}.e, i8 %a{index}.d, i32 ")
                append_value(mut out, value_at(program, block, block_id, base, success_order))
                out.push_str(", i32 ")
                append_value(mut out, value_at(program, block, block_id, base, failure_order))
                append_format(mut out, f")\n  %a{index}.t = extractvalue {{ i1, i8, i8 }} %a{index}.r, 0\n")
                append_format(mut out, f"  %a{index}.v8 = extractvalue {{ i1, i8, i8 }} %a{index}.r, 1\n")
                append_format(mut out, f"  %a{index}.v = trunc i8 %a{index}.v8 to i1\n")
                append_format(mut out, f"  %a{index}.o0 = insertvalue {{ i1, i1, i1 }} poison, i1 %a{index}.t, 0\n")
                append_format(mut out, f"  %a{index}.o1 = insertvalue {{ i1, i1, i1 }} %a{index}.o0, i1 %a{index}.v, 1\n")
                append_format(mut out, f"  %v{index} = insertvalue {{ i1, i1, i1 }} %a{index}.o1, i1 %a{index}.v, 2\n")
            } else {
                append_format(mut out, f"  %v{index} = call {{ i1, i{bits}, i{bits} }} @nylon.atomic.cmpxchg.i{bits}(ptr ")
                append_value(mut out, value_at(program, block, block_id, base, address))
                append_format(mut out, f", i{bits} ")
                append_value(mut out, value_at(program, block, block_id, base, expected))
                append_format(mut out, f", i{bits} ")
                append_value(mut out, value_at(program, block, block_id, base, desired))
                out.push_str(", i32 ")
                append_value(mut out, value_at(program, block, block_id, base, success_order))
                out.push_str(", i32 ")
                append_value(mut out, value_at(program, block, block_id, base, failure_order))
                out.push_str(")\n")
            }
        } else { match slot_data_type(program, signature, block, address) {
        _ => {
            append_format(mut out, f"  %v{index} = call {{ i1, ptr, ptr }} @nylon.atomic.compare_exchange(ptr ")
            append_value(mut out, value_at(program, block, block_id, base, address))
            out.push_str(", ptr ")
            append_value(mut out, value_at(program, block, block_id, base, expected))
            out.push_str(", ptr ")
            append_value(mut out, value_at(program, block, block_id, base, desired))
            out.push_str(", i32 ")
            append_value(mut out, value_at(program, block, block_id, base, success_order))
            out.push_str(", i32 ")
            append_value(mut out, value_at(program, block, block_id, base, failure_order))
            out.push_str(")\n")
        },
    } }
}

internal fn emit_store_optional_field<region r>(mut out: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, id: ProductId, member: usize, place: usize, operand: usize?): Unit throws EmitError {
    let index = base + offset
    let instruction = read block.instructions[offset]
    let ty = try require_product_field_type(program, id, member, instruction.span)
    let present(payload) = program.types.optional_payload_of(ty) else { throw EmitError.InvalidIr(instruction.span) }
    append_format(mut out, f"  %opt.dst.{index} = getelementptr ")
    append_product_type(mut out, id)
    out.push_str(", ptr ")
    append_value(mut out, value_at(program, block, block_id, base, place))
    append_format(mut out, f", i32 0, i32 {member}\n")
    if let present(value) = operand {
        let inner = program.types.copy_value_type(payload)
        if !is_unit_type(inner) {
            let deref = needs_place_deref(program, signature, block, inner, value)
            if deref {
                append_format(mut out, f"  %opt.val.{index} = load ")
                append_data_type(mut out, program, inner)
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, value))
                out.push('\n')
            }
            append_format(mut out, f"  %opt.pay.{index} = getelementptr ")
            append_data_type(mut out, program, ty)
            append_format(mut out, f", ptr %opt.dst.{index}, i32 0, i32 1\n  store ")
            append_data_type(mut out, program, inner)
            out.push_str(" ")
            if deref { append_format(mut out, f"%opt.val.{index}") }
            else { append_value(mut out, value_at(program, block, block_id, base, value)) }
            append_format(mut out, f", ptr %opt.pay.{index}\n")
        }
        append_format(mut out, f"  store i32 1, ptr %opt.dst.{index}\n")
    } else {
        append_format(mut out, f"  store i32 0, ptr %opt.dst.{index}\n")
    }
}

internal fn emit_load_field<region r>(mut out: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, id: ProductId, member: usize, operand: usize): Unit throws EmitError {
    let index = base + offset
    let instruction = read block.instructions[offset]
    let field_ty = try require_product_field_type(program, id, member, instruction.span)
    if is_llvm_fat_ptr_slot(program, signature, block, operand) {
        append_format(mut out, f"  %v{index} = extractvalue {{ ptr, i64 }} ")
        append_value(mut out, value_at(program, block, block_id, base, operand))
        append_format(mut out, f", {member}\n")
    } else if nylon_ir.is_owned(program, field_ty) {
        append_format(mut out, f"  %v{index} = getelementptr ")
        append_product_type(mut out, id)
        out.push_str(", ptr ")
        append_value(mut out, value_at(program, block, block_id, base, operand))
        append_format(mut out, f", i32 0, i32 {member}\n")
    } else {
        append_format(mut out, f"  %field{index}.{member} = getelementptr ")
        append_product_type(mut out, id)
        out.push_str(", ptr ")
        append_value(mut out, value_at(program, block, block_id, base, operand))
        append_format(mut out, f", i32 0, i32 {member}\n")
        if let present(array) = program.types.array_of(field_ty) {
            append_array_copy(mut out, Value.Register(index), Value.FieldAddress(index, member), try array_byte_size(array, instruction.span))
        } else {
            append_format(mut out, f"  %v{index} = load ")
            append_data_type(mut out, program, field_ty)
            append_format(mut out, f", ptr %field{index}.{member}\n")
        }
    }
}

internal fn emit_black_box<region r>(mut out: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, ty: DataType, operand: usize): Unit throws EmitError {
    let index = base + offset
    let instruction = read block.instructions[offset]
    let value = value_at(program, block, block_id, base, operand)
    let unit = is_unit_type(ty)
    if let present(array) = program.types.array_of(ty) {
        append_array_copy(mut out, Value.Register(index), value, try array_byte_size(array, instruction.span))
    } else if !unit {
        let deref = needs_place_deref(program, signature, block, ty, operand)
        if deref {
            append_format(mut out, f"  %bb.deref.{index} = load ")
            append_data_type(mut out, program, ty)
            out.push_str(", ptr ")
            append_value(mut out, value)
            out.push('\n')
        }
        out.push_str("  store ")
        append_data_type(mut out, program, ty)
        out.push_str(" ")
        if deref { append_format(mut out, f"%bb.deref.{index}") }
        else { append_value(mut out, value) }
        append_format(mut out, f", ptr %v{index}\n")
    }
    append_format(mut out, f"  call void asm sideeffect \"\", \"r,~{{memory}}\"(ptr %v{index}) nounwind\n")
    if program.types.array_of(ty).is_present() {} else if !unit {
        append_format(mut out, f"  %boxed{index} = load ")
        append_data_type(mut out, program, ty)
        append_format(mut out, f", ptr %v{index}\n")
    }
}

internal fn emit_assembly_output<region r>(mut out: String, read block: Block, base: usize, offset: usize, source: usize, output: usize): Unit throws EmitError {
    let index = base + offset
    let instruction = read block.instructions[offset]
    if source < block.parameters.len() || source - block.parameters.len() >= block.instructions.len() {
        throw EmitError.InvalidIr(instruction.span)
    }
    let assembly = source - block.parameters.len()
    match read block.instructions[assembly].operation {
        Operation.InlineAssembly(operation) => {
            if operation.outputs.len() != 1usize {
                let aggregate = base + assembly
                append_format(mut out, f"  %v{index} = extractvalue ")
                append_assembly_type(mut out, operation)
                append_format(mut out, f" %v{aggregate}, {output}\n")
            }
        },
        _ => { throw EmitError.InvalidIr(instruction.span) }
    }
}

internal fn emit_static_array_index<region r>(mut out: String, read program: Program, read block: Block, block_id: usize, base: usize, offset: usize, array: usize, subscript: usize, scalar: Scalar): Unit throws EmitError {
    let index = base + offset
    let instruction = read block.instructions[offset]
    if array >= program.static_arrays.len() { throw EmitError.InvalidIr(instruction.span) }
    let operand = value_at(program, block, block_id, base, subscript)
    let offset = if scalar.is(Scalar.I32) {
        append_format(mut out, f"  %subscript{index} = sext i32 ")
        append_value(mut out, operand)
        out.push_str(" to i64\n")
        Value.Subscript(index)
    } else { operand }
    let data = read program.static_arrays[array]
    let length = data.values.len()
    append_format(mut out, f"  %bad{index} = icmp uge i64 ")
    append_value(mut out, offset)
    append_format(mut out, f", {length}\n")
    append_guard(mut out, index, "bounds")
    let ty = llvm_type(data.element)
    append_format(mut out, f"  %element{index} = getelementptr inbounds [{length} x {ty}], ptr @nylon.array.{array}, i64 0, i64 ")
    append_value(mut out, offset)
    append_format(mut out, f"\n  %v{index} = load {ty}, ptr %element{index}\n")
}

internal fn emit_integer_big_endian_bytes<region r>(mut out: String, read program: Program, read block: Block, block_id: usize, base: usize, offset: usize, scalar: Scalar, operand: usize): Unit throws EmitError {
    let index = base + offset
    let value = value_at(program, block, block_id, base, operand)
    let count = (scalar.integer_width() / 8u32) as usize
    if count == 1usize {
        out.push_str("  store i8 ")
        append_value(mut out, value)
        append_format(mut out, f", ptr %v{index}, align 1\n")
    } else {
        let ty = llvm_type(scalar)
        append_format(mut out, f"  %endian{index} = bitcast {ty} ")
        append_value(mut out, value)
        append_format(mut out, f" to <{count} x i8>\n  %bytes{index} = shufflevector <{count} x i8> %endian{index}, <{count} x i8> poison, <{count} x i32> <")
        for position in 0usize..count {
            if position != 0usize { out.push_str(", ") }
            let lane = count - 1usize - position
            append_format(mut out, f"i32 {lane}")
        }
        append_format(mut out, f">\n  store <{count} x i8> %bytes{index}, ptr %v{index}, align 1\n")
    }
}

internal fn emit_index_array<region r>(mut out: String, read program: Program, read block: Block, block_id: usize, base: usize, offset: usize, array: ScalarArray, operand: usize, subscript: usize, scalar: Scalar): Unit throws EmitError {
    let index = base + offset
    let subscript = value_at(program, block, block_id, base, subscript)
    let offset = if scalar.is(Scalar.I32) {
        append_format(mut out, f"  %subscript{index} = sext i32 ")
        append_value(mut out, subscript)
        out.push_str(" to i64\n")
        Value.Subscript(index)
    } else { subscript }
    let count = array.count
    append_format(mut out, f"  %bad{index} = icmp uge i64 ")
    append_value(mut out, offset)
    append_format(mut out, f", {count}\n")
    append_guard(mut out, index, "bounds")
    append_format(mut out, f"  %v{index} = getelementptr inbounds ")
    append_data_type(mut out, program, program.types.find_array_data(array).or_panic())
    out.push_str(", ptr ")
    append_value(mut out, value_at(program, block, block_id, base, operand))
    out.push_str(", i64 0, i64 ")
    append_value(mut out, offset)
    out.push_str("\n")
}

internal fn emit_slice_length<region r>(mut out: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, operand: usize): Unit throws EmitError {
    let index = base + offset
    let op_ty = slot_data_type(program, signature, block, operand)
    let arr_count: usize? = if let present((arr, _)) = program.types.array_place(op_ty) { present(arr.count) }
        else if let present(arr) = program.types.array_of(op_ty) { present(arr.count) }
        else { store_array_count(program, op_ty) }
    if let present(count) = arr_count {
        append_format(mut out, f"  %v{index} = add i64 0, {count}\n")
    } else if is_llvm_ptr_slot(program, signature, block, operand) {
        append_format(mut out, f"  %slen.deref.{index} = load {{ ptr, i64 }}, ptr ")
        append_value(mut out, value_at(program, block, block_id, base, operand))
        append_format(mut out, f"\n  %v{index} = extractvalue {{ ptr, i64 }} %slen.deref.{index}, 1\n")
    } else {
        append_format(mut out, f"  %v{index} = extractvalue {{ ptr, i64 }} ")
        append_value(mut out, value_at(program, block, block_id, base, operand))
        out.push_str(", 1\n")
    }
}

internal fn emit_byte_parts<region r>(mut out: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, product: ProductId, operand: usize): Unit throws EmitError {
    let index = base + offset
    let raw_desc = value_at(program, block, block_id, base, operand)
    let deref = is_llvm_ptr_slot(program, signature, block, operand)
    if deref {
        append_format(mut out, f"  %bparts.deref.{index} = load {{ ptr, i64 }}, ptr ")
        append_value(mut out, raw_desc)
        out.push('\n')
    }
    append_format(mut out, f"  %byte.data{index} = extractvalue {{ ptr, i64 }} ")
    if deref { append_format(mut out, f"%bparts.deref.{index}") } else { append_value(mut out, raw_desc) }
    append_format(mut out, f", 0\n  %byte.len{index} = extractvalue {{ ptr, i64 }} ")
    if deref { append_format(mut out, f"%bparts.deref.{index}") } else { append_value(mut out, raw_desc) }
    append_format(mut out, f", 1\n  %byte.parts{index} = insertvalue ")
    append_product_type(mut out, product)
    append_format(mut out, f" zeroinitializer, ptr %byte.data{index}, 0\n  %v{index} = insertvalue ")
    append_product_type(mut out, product)
    append_format(mut out, f" %byte.parts{index}, i64 %byte.len{index}, 1\n")
}

internal fn emit_slice_index<region r>(mut out: String, mut allocas: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, operand: usize, subscript: usize, scalar: Scalar, element: DataType, writable: bool): Unit throws EmitError {
    let index = base + offset
    let by_address = writable || program.types.is_read_place(element) ||
        (if let present((_, PointerAccess.Mut)) = program.types.optional_cell_of(element) { true } else { false })
    let stored = if let present((product, PointerAccess.Mut)) = program.types.optional_cell_of(element) {
        program.types.find_optional_data(nylon_types.CopyPayload.Product(product)).or_panic()
    } else { program.types.stored_type(element).or(element) }
    let raw_bytes = value_at(program, block, block_id, base, operand)
    let op_ty = slot_data_type(program, signature, block, operand)
    let arr_info: (DataType, usize, bool)? = if let present((arr, place_access)) = program.types.array_place(op_ty), let PointerAccess.Mut = place_access { present((program.types.find_array_data(arr).or_panic(), arr.count, true)) } else if let present((arr, place_access)) = program.types.array_place(op_ty), let PointerAccess.Read = place_access { present((program.types.find_array_data(arr).or_panic(), arr.count, true)) } else if let present(arr) = program.types.array_of(op_ty) {
        present((op_ty, arr.count, is_llvm_ptr_slot(program, signature, block, operand)))
    } else if let present(count) = store_array_count(program, op_ty) {
        present((op_ty, count, is_llvm_ptr_slot(program, signature, block, operand)))
    } else { none }
    let deref = arr_info.is_none() && is_llvm_ptr_slot(program, signature, block, operand)
    if let present((arr_ty, _, is_place)) = arr_info {
        if !is_place {
            append_format(mut allocas, f"  %sidx.arr.{index} = alloca ")
            append_data_type(mut allocas, program, arr_ty)
            allocas.push_str("\n")
            out.push_str("  store ")
            append_data_type(mut out, program, arr_ty)
            out.push_str(" ")
            append_value(mut out, raw_bytes)
            append_format(mut out, f", ptr %sidx.arr.{index}\n")
        }
    } else if deref {
        append_format(mut out, f"  %sidx.deref.{index} = load {{ ptr, i64 }}, ptr ")
        append_value(mut out, raw_bytes)
        out.push('\n')
    }
    let subscript = value_at(program, block, block_id, base, subscript)
    let offset = if scalar.is(Scalar.I32) {
        append_format(mut out, f"  %subscript{index} = sext i32 ")
        append_value(mut out, subscript)
        out.push_str(" to i64\n")
        Value.Subscript(index)
    } else { subscript }
    if let present((_, count, _)) = arr_info {
        append_format(mut out, f"  %length{index} = add i64 0, {count}")
    } else {
        append_format(mut out, f"  %length{index} = extractvalue {{ ptr, i64 }} ")
        if deref { append_format(mut out, f"%sidx.deref.{index}") } else { append_value(mut out, raw_bytes) }
        out.push_str(", 1")
    }
    if scalar.is(Scalar.I32) { append_format(mut out, f"\n  %outside{index} = icmp uge i64 ") }
    else { append_format(mut out, f"\n  %bad{index} = icmp uge i64 ") }
    append_value(mut out, offset)
    append_format(mut out, f", %length{index}\n")
    if scalar.is(Scalar.I32) {
        append_format(mut out, f"  %negative{index} = icmp slt i64 %subscript{index}, 0\n")
        append_format(mut out, f"  %bad{index} = or i1 %negative{index}, %outside{index}\n")
    }
    append_guard(mut out, index, "bounds")
    if let present((_, _, is_place)) = arr_info {
        if by_address { append_format(mut out, f"  %v{index} = getelementptr inbounds ") }
        else { append_format(mut out, f"  %element{index} = getelementptr inbounds ") }
        append_data_type(mut out, program, stored)
        out.push_str(", ptr ")
        if is_place { append_value(mut out, raw_bytes) } else { append_format(mut out, f"%sidx.arr.{index}") }
        out.push_str(", i64 ")
        append_value(mut out, offset)
        out.push_str("\n")
    } else {
        append_format(mut out, f"  %bytes{index} = extractvalue {{ ptr, i64 }} ")
        if deref { append_format(mut out, f"%sidx.deref.{index}") } else { append_value(mut out, raw_bytes) }
        if by_address { append_format(mut out, f", 0\n  %v{index} = getelementptr inbounds ") }
        else { append_format(mut out, f", 0\n  %element{index} = getelementptr inbounds ") }
        append_data_type(mut out, program, stored)
        append_format(mut out, f", ptr %bytes{index}, i64 ")
        append_value(mut out, offset)
        out.push_str("\n")
    }
    if !by_address {
        append_format(mut out, f"  %v{index} = load ")
        append_data_type(mut out, program, stored)
        append_format(mut out, f", ptr %element{index}\n")
    }
}

internal fn emit_slice_range<region r>(mut out: String, mut allocas: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, operand: usize, lower: usize, upper: usize?, inclusive: bool, element: DataType): Unit throws EmitError {
    let index = base + offset
    let raw_bytes = value_at(program, block, block_id, base, operand)
    let op_ty = slot_data_type(program, signature, block, operand)
    let arr_info: (DataType, usize, bool)? = if let present((arr, place_access)) = program.types.array_place(op_ty), let PointerAccess.Mut = place_access { present((program.types.find_array_data(arr).or_panic(), arr.count, true)) } else if let present((arr, place_access)) = program.types.array_place(op_ty), let PointerAccess.Read = place_access { present((program.types.find_array_data(arr).or_panic(), arr.count, true)) } else if let present(arr) = program.types.array_of(op_ty) {
        present((op_ty, arr.count, is_llvm_ptr_slot(program, signature, block, operand)))
    } else if let present(count) = store_array_count(program, op_ty) {
        present((op_ty, count, is_llvm_ptr_slot(program, signature, block, operand)))
    } else { none }
    let deref = arr_info.is_none() && is_llvm_ptr_slot(program, signature, block, operand)
    if let present((arr_ty, _, is_place)) = arr_info {
        if !is_place {
            append_format(mut allocas, f"  %srng.arr.{index} = alloca ")
            append_data_type(mut allocas, program, arr_ty)
            allocas.push_str("\n")
            out.push_str("  store ")
            append_data_type(mut out, program, arr_ty)
            out.push_str(" ")
            append_value(mut out, raw_bytes)
            append_format(mut out, f", ptr %srng.arr.{index}\n")
        }
    } else if deref {
        append_format(mut out, f"  %srng.deref.{index} = load {{ ptr, i64 }}, ptr ")
        append_value(mut out, raw_bytes)
        out.push('\n')
    }
    let start = value_at(program, block, block_id, base, lower)
    let end = if let present(bound) = upper {
        let limit = value_at(program, block, block_id, base, bound)
        if let present((_, count, _)) = arr_info {
            append_format(mut out, f"  %length{index} = add i64 0, {count}\n  %outside{index} = icmp ")
        } else {
            append_format(mut out, f"  %length{index} = extractvalue {{ ptr, i64 }} ")
            if deref { append_format(mut out, f"%srng.deref.{index}") } else { append_value(mut out, raw_bytes) }
            append_format(mut out, f", 1\n  %outside{index} = icmp ")
        }
        if inclusive { out.push_str("uge i64 ") }
        else { out.push_str("ugt i64 ") }
        append_value(mut out, limit)
        append_format(mut out, f", %length{index}\n")
        if inclusive {
            append_format(mut out, f"  %end{index} = add i64 ")
            append_value(mut out, limit)
            out.push_str(", 1\n")
            Value.SliceEnd(index)
        } else { limit }
    } else {
        if let present((_, count, _)) = arr_info {
            append_format(mut out, f"  %end{index} = add i64 0, {count}\n")
        } else {
            append_format(mut out, f"  %end{index} = extractvalue {{ ptr, i64 }} ")
            if deref { append_format(mut out, f"%srng.deref.{index}") } else { append_value(mut out, raw_bytes) }
            out.push_str(", 1\n")
        }
        Value.SliceEnd(index)
    }
    if upper.is_present() { append_format(mut out, f"  %reversed{index} = icmp ugt i64 ") }
    else { append_format(mut out, f"  %bad{index} = icmp ugt i64 ") }
    append_operands(mut out, start, end)
    out.push_str("\n")
    if upper.is_present() {
        append_format(mut out, f"  %bad{index} = or i1 %outside{index}, %reversed{index}\n")
    }
    append_guard(mut out, index, "bounds")
    append_format(mut out, f"  %size{index} = sub i64 ")
    append_operands(mut out, end, start)
    if let present((_, _, is_place)) = arr_info {
        append_format(mut out, f"\n  %slice{index} = getelementptr ")
        append_data_type(mut out, program, element)
        out.push_str(", ptr ")
        if is_place { append_value(mut out, raw_bytes) } else { append_format(mut out, f"%srng.arr.{index}") }
        out.push_str(", i64 ")
        append_value(mut out, start)
    } else {
        append_format(mut out, f"\n  %bytes{index} = extractvalue {{ ptr, i64 }} ")
        if deref { append_format(mut out, f"%srng.deref.{index}") } else { append_value(mut out, raw_bytes) }
        append_format(mut out, f", 0\n  %slice{index} = getelementptr ")
        append_data_type(mut out, program, element)
        append_format(mut out, f", ptr %bytes{index}, i64 ")
        append_value(mut out, start)
    }
    append_format(mut out, f"\n  %view{index} = insertvalue {{ ptr, i64 }} zeroinitializer, ptr %slice{index}, 0\n")
    append_format(mut out, f"  %v{index} = insertvalue {{ ptr, i64 }} %view{index}, i64 %size{index}, 1\n")
}

internal fn emit_rotate_right<region r>(mut out: String, read program: Program, read block: Block, block_id: usize, base: usize, offset: usize, scalar: Scalar, operand: usize, count: usize): Unit throws EmitError {
    let index = base + offset
    let width = scalar.integer_width()
    let ty = llvm_type(scalar)
    let value = value_at(program, block, block_id, base, operand)
    let amount = value_at(program, block, block_id, base, count)
    if width != 32u32 {
        let opcode = if width < 32u32 { "trunc" } else { "zext" }
        append_format(mut out, f"  %rotate{index} = {opcode} i32 ")
        append_value(mut out, amount)
        append_format(mut out, f" to {ty}\n")
    }
    append_format(mut out, f"  %v{index} = call {ty} @llvm.fshr.{ty}({ty} ")
    append_value(mut out, value)
    append_format(mut out, f", {ty} ")
    append_value(mut out, value)
    append_format(mut out, f", {ty} ")
    if width == 32u32 { append_value(mut out, amount) }
    else { append_format(mut out, f"%rotate{index}") }
    out.push_str(")\n")
}

internal fn emit_cast<region r>(mut out: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, source: Scalar, target: Scalar, operand: usize): Unit throws EmitError {
    let index = base + offset
    var effective_source = source
    var cast_value = value_at(program, block, block_id, base, operand)
    let op_ty = slot_data_type(program, signature, block, operand)
    let enum_id: EnumId? = if let present((eid, place_access)) = program.types.enumeration_place(op_ty), let PointerAccess.Read = place_access { present(eid) } else { program.types.enumeration_of(op_ty) }
    if let present(eid) = enum_id, let present(item) = enumeration(program, eid), !item.variants.is_empty() {
        if is_llvm_ptr_slot(program, signature, block, operand) {
            append_format(mut out, f"  %coerce.{index}.0 = load i32, ptr ")
            append_value(mut out, cast_value)
            out.push('\n')
        } else {
            append_format(mut out, f"  %coerce.{index}.0 = extractvalue ")
            append_enum_type(mut out, eid)
            out.push_str(" ")
            append_value(mut out, cast_value)
            out.push_str(", 0\n")
        }
        effective_source = Scalar.I32
        cast_value = Value.Coerced(index, 0u8)
    } else if is_llvm_ptr_slot(program, signature, block, operand) {
        let from_ty = llvm_type(source)
        append_format(mut out, f"  %coerce.{index}.0 = load {from_ty}, ptr ")
        append_value(mut out, cast_value)
        out.push('\n')
        cast_value = Value.Coerced(index, 0u8)
    }
    let from = llvm_type(effective_source)
    let to = llvm_type(target)
    if effective_source.is_float() && !target.is_float() {
        let kind = if target.is_signed() { "si" } else { "ui" }
        let src = llvm_float_name(effective_source)
        append_format(mut out, f"  %v{index} = call {to} @llvm.fpto{kind}.sat.{to}.{src}({from} ")
        append_value(mut out, cast_value)
        out.push_str(")\n")
    } else {
        let opcode = if effective_source.is_float() && target.is_float() {
            if effective_source.float_width() < target.float_width() { "fpext" }
            else if effective_source.float_width() > target.float_width() { "fptrunc" }
            else { "bitcast" }
        } else if target.is_float() {
            if effective_source.is_signed() { "sitofp" } else { "uitofp" }
        } else if effective_source.numeric_storage_width() > target.numeric_storage_width() { "trunc" }
            else if effective_source.numeric_storage_width() == target.numeric_storage_width() { "bitcast" }
            else if effective_source.is_signed() { "sext" } else { "zext" }
        append_format(mut out, f"  %v{index} = {opcode} {from} ")
        append_value(mut out, cast_value)
        append_format(mut out, f" to {to}\n")
    }
}

internal fn emit_compare<region r>(mut out: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, comparison: Comparison, scalar: Scalar, left: usize, right: usize): Unit throws EmitError {
    let index = base + offset
    if !scalar.is(Scalar.Unit) {
        let ty = llvm_type(scalar)
        var left_val = value_at(program, block, block_id, base, left)
        if is_llvm_fat_ptr_slot(program, signature, block, left) {
            append_format(mut out, f"  %cmp.p.{index}.0 = extractvalue {{ ptr, i64 }} ")
            append_value(mut out, left_val)
            append_format(mut out, f", 0\n  %coerce.{index}.0 = load {ty}, ptr %cmp.p.{index}.0\n")
            left_val = Value.Coerced(index, 0u8)
        } else if is_llvm_ptr_slot(program, signature, block, left) {
            append_format(mut out, f"  %coerce.{index}.0 = load {ty}, ptr ")
            append_value(mut out, left_val)
            out.push('\n')
            left_val = Value.Coerced(index, 0u8)
        }
        var right_val = value_at(program, block, block_id, base, right)
        if is_llvm_fat_ptr_slot(program, signature, block, right) {
            append_format(mut out, f"  %cmp.p.{index}.1 = extractvalue {{ ptr, i64 }} ")
            append_value(mut out, right_val)
            append_format(mut out, f", 0\n  %coerce.{index}.1 = load {ty}, ptr %cmp.p.{index}.1\n")
            right_val = Value.Coerced(index, 1u8)
        } else if is_llvm_ptr_slot(program, signature, block, right) {
            append_format(mut out, f"  %coerce.{index}.1 = load {ty}, ptr ")
            append_value(mut out, right_val)
            out.push('\n')
            right_val = Value.Coerced(index, 1u8)
        }
        append_compare(mut out, index, comparison, scalar, left_val, right_val)
    }
}

internal fn emit_enum_test<region r>(mut out: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, id: EnumId, bits: u128, operand: usize): Unit throws EmitError {
    let index = base + offset
    let instruction = read block.instructions[offset]
    let present(item) = enumeration(program, id) else { throw EmitError.InvalidIr(instruction.span) }
    let value = value_at(program, block, block_id, base, operand)
    let deref = is_llvm_ptr_slot(program, signature, block, operand)
    if item.variants.is_empty() {
        let present(tag_sc) = item.representation.tag() else { throw EmitError.InvalidIr(instruction.span) }
        if deref {
            let tag_ty = llvm_type(tag_sc)
            append_format(mut out, f"  %enum.tag.{index} = load {tag_ty}, ptr ")
            append_value(mut out, value)
            append_format(mut out, f"\n  %v{index} = icmp eq {tag_ty} %enum.tag.{index}, {bits}\n")
        } else {
            append_compare(mut out, index, Comparison.Equal, tag_sc, value, Value.Integer(bits))
        }
    } else {
        if deref {
            append_format(mut out, f"  %enum.tag.{index} = load i32, ptr ")
            append_value(mut out, value)
            out.push('\n')
        } else {
            append_format(mut out, f"  %enum.tag.{index} = extractvalue ")
            append_enum_type(mut out, id)
            out.push_str(" ")
            append_value(mut out, value)
            out.push_str(", 0\n")
        }
        append_format(mut out, f"  %v{index} = icmp eq i32 %enum.tag.{index}, {bits}\n")
    }
}

internal fn emit_construct_variant<region r>(mut out: String, mut allocas: String, read program: Program, function: FunctionId, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, id: EnumId, ordinal: usize, read arguments: List<usize>): Unit throws EmitError {
    let index = base + offset
    let instruction = read block.instructions[offset]
    let present(item) = enumeration(program, id) else { throw EmitError.InvalidIr(instruction.span) }
    if ordinal >= item.variants.len() { throw EmitError.InvalidIr(instruction.span) }
    let variant = read item.variants[ordinal]
    let limit = if arguments.len() < variant.types.len() { arguments.len() } else { variant.types.len() }
    if limit == 0usize {
        append_format(mut out, f"  %v{index} = insertvalue ")
        append_enum_type(mut out, id)
        append_format(mut out, f" zeroinitializer, i32 {ordinal}, 0\n")
    } else {
    append_format(mut out, f"  %variant.init.{index}.0 = insertvalue ")
    append_variant_type(mut out, id, ordinal)
    append_format(mut out, f" zeroinitializer, i32 {ordinal}, 0\n")
    for member in 0usize..limit {
        let ty = variant.types[member]
        let arg_slot = arguments[member]
        let deref = needs_place_deref(program, signature, block, ty, arg_slot)
        let spill = !deref && needs_place_spill(program, signature, block, ty, arg_slot)
        let fat = if !deref && !spill { try check_product_to_fat_ptr(program, signature, block, ty, arg_slot, instruction.span) } else { none }
        let place_val = if spill { underlying_place_value(program, signature, block, block_id, base, arg_slot) } else { none }
        if deref {
            append_format(mut out, f"  %v.deref.{index}.{member} = load ")
            append_data_type(mut out, program, ty)
            out.push_str(", ptr ")
            append_value(mut out, value_at(program, block, block_id, base, arg_slot))
            out.push('\n')
        } else if spill && place_val.is_none() {
            let actual_ty = slot_data_type(program, signature, block, arg_slot)
            append_format(mut allocas, f"  %v.spill.{index}.{member} = alloca ")
            append_data_type(mut allocas, program, actual_ty)
            allocas.push_str("\n")
            out.push_str("  store ")
            append_data_type(mut out, program, actual_ty)
            out.push_str(" ")
            append_value(mut out, value_at(program, block, block_id, base, arg_slot))
            append_format(mut out, f", ptr %v.spill.{index}.{member}\n")
        } else if let present(conv) = fat {
            var tag = new()
            append_format(mut tag, f"v.fat.{index}.{member}")
            append_product_to_fat_ptr(mut out, mut allocas, program, conv, value_at(program, block, block_id, base, arg_slot), tag.as_text())
        }
        let next = member + 1usize
        let position = member + 2usize
        append_format(mut out, f"  %variant.init.{index}.{next} = insertvalue ")
        append_variant_type(mut out, id, ordinal)
        append_format(mut out, f" %variant.init.{index}.{member}, ")
        append_data_type(mut out, program, ty)
        out.push_str(" ")
        if deref { append_format(mut out, f"%v.deref.{index}.{member}") }
        else if let present(pv) = place_val { append_value(mut out, pv) }
        else if spill { append_format(mut out, f"%v.spill.{index}.{member}") }
        else if fat.is_present() { append_format(mut out, f"%v.fat.{index}.{member}") }
        else {
            let value = if is_unit_type(ty) { Value.ZeroInitializer }
                else { value_at(program, block, block_id, base, arg_slot) }
            append_value(mut out, value)
        }
        append_format(mut out, f", {position}\n")
    }
    // Write the variant over a zeroed enum in the function's scratch slot, read the enum back.
    let owner = id.module_index
    let item_index = id.index
    out.push_str("  store ")
    append_enum_type(mut out, id)
    append_format(mut out, f" zeroinitializer, ptr %enum.tmp.{owner}.{item_index}\n  store ")
    append_variant_type(mut out, id, ordinal)
    append_format(mut out, f" %variant.init.{index}.{limit}, ptr %enum.tmp.{owner}.{item_index}\n  %v{index} = load ")
    append_enum_type(mut out, id)
    append_format(mut out, f", ptr %enum.tmp.{owner}.{item_index}\n")
    }
}

internal fn emit_slice_literal<region r>(mut out: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, element: SliceElement, read operands: List<usize>): Unit throws EmitError {
    let index = base + offset
    let count = operands.len()
    let alloc_count = if count == 0usize { 1usize } else { count }
    let elem_ty = program.types.slice_element_value_type(element)
    for pos in 0usize..count {
        let deref = needs_place_deref(program, signature, block, elem_ty, operands[pos])
        if deref {
            append_format(mut out, f"  %sitem.deref.{index}.{pos} = load ")
            append_data_type(mut out, program, elem_ty)
            out.push_str(", ptr ")
            append_value(mut out, value_at(program, block, block_id, base, operands[pos]))
            out.push('\n')
        }
        append_format(mut out, f"  %sitem.{index}.{pos} = getelementptr [{alloc_count} x ")
        append_data_type(mut out, program, elem_ty)
        append_format(mut out, f"], ptr %sarray.{index}, i64 0, i64 {pos}\n  store ")
        append_data_type(mut out, program, elem_ty)
        out.push_str(" ")
        if deref { append_format(mut out, f"%sitem.deref.{index}.{pos}") }
        else if is_unit_type(elem_ty) { out.push_str("zeroinitializer") }
        else { append_value(mut out, value_at(program, block, block_id, base, operands[pos])) }
        append_format(mut out, f", ptr %sitem.{index}.{pos}\n")
    }
    append_format(mut out, f"  %sarray.ptr.{index} = insertvalue {{ ptr, i64 }} zeroinitializer, ptr %sarray.{index}, 0\n")
    append_format(mut out, f"  %v{index} = insertvalue {{ ptr, i64 }} %sarray.ptr.{index}, i64 {count}, 1\n")
}

internal fn emit_construct_outcome<region r>(mut out: String, mut allocas: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, outcome: OutcomeType, failed: bool, value: usize): Unit throws EmitError {
    let index = base + offset
    let instruction = read block.instructions[offset]
    let ok = program.types.effect_value_type(outcome.ok)
    let err = program.types.effect_value_type(outcome.err)
    let payload = if failed { err } else { ok }
    if is_unit_type(payload) {
        let tag = if failed { "true" } else { "false" }
        append_format(mut out, f"  %v{index} = insertvalue ")
        append_result_type(mut out, program, ok, present(err))
        append_format(mut out, f" zeroinitializer, i1 {tag}, 0\n")
    } else {
        let deref = needs_place_deref(program, signature, block, payload, value)
        let spill = !deref && needs_place_spill(program, signature, block, payload, value)
        let fat = if !deref && !spill { try check_product_to_fat_ptr(program, signature, block, payload, value, instruction.span) } else { none }
        let place_val = if spill { underlying_place_value(program, signature, block, block_id, base, value) } else { none }
        if deref {
            append_format(mut out, f"  %out.deref.{index} = load ")
            append_data_type(mut out, program, payload)
            out.push_str(", ptr ")
            append_value(mut out, value_at(program, block, block_id, base, value))
            out.push('\n')
        } else if spill && place_val.is_none() {
            let actual_ty = slot_data_type(program, signature, block, value)
            append_format(mut allocas, f"  %out.spill.{index} = alloca ")
            append_data_type(mut allocas, program, actual_ty)
            allocas.push_str("\n")
            out.push_str("  store ")
            append_data_type(mut out, program, actual_ty)
            out.push_str(" ")
            append_value(mut out, value_at(program, block, block_id, base, value))
            append_format(mut out, f", ptr %out.spill.{index}\n")
        } else if let present(conv) = fat {
            var tag = new()
            append_format(mut tag, f"out.fat.{index}")
            append_product_to_fat_ptr(mut out, mut allocas, program, conv, value_at(program, block, block_id, base, value), tag.as_text())
        }
        if failed {
            append_format(mut out, f"  %tagged{index} = insertvalue ")
            append_result_type(mut out, program, ok, present(err))
            out.push_str(" zeroinitializer, i1 true, 0\n")
        }
        append_format(mut out, f"  %v{index} = insertvalue ")
        append_result_type(mut out, program, ok, present(err))
        if failed { append_format(mut out, f" %tagged{index}, ") }
        else { out.push_str(" zeroinitializer, ") }
        append_data_type(mut out, program, payload)
        out.push_str(" ")
        if deref { append_format(mut out, f"%out.deref.{index}") }
        else if let present(pv) = place_val { append_value(mut out, pv) }
        else if spill { append_format(mut out, f"%out.spill.{index}") }
        else if fat.is_present() { append_format(mut out, f"%out.fat.{index}") }
        else { append_value(mut out, value_at(program, block, block_id, base, value)) }
        let field = if failed { 2usize } else { 1usize }
        append_format(mut out, f", {field}\n")
    }
}

internal fn emit_construct_optional<region r>(mut out: String, mut allocas: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, payload: CopyPayload, value: usize?): Unit throws EmitError {
    let index = base + offset
    let instruction = read block.instructions[offset]
    if let present(slot) = value {
        let optional = program.types.find_optional_data(payload).or_panic()
        let data = program.types.copy_value_type(payload)
        let deref = needs_place_deref(program, signature, block, data, slot)
        let spill = !deref && needs_place_spill(program, signature, block, data, slot)
        let fat = if !deref && !spill { try check_product_to_fat_ptr(program, signature, block, data, slot, instruction.span) } else { none }
        let place_val = if spill { underlying_place_value(program, signature, block, block_id, base, slot) } else { none }
        if deref {
            append_format(mut out, f"  %opt.deref.{index} = load ")
            append_data_type(mut out, program, data)
            out.push_str(", ptr ")
            append_value(mut out, value_at(program, block, block_id, base, slot))
            out.push('\n')
        } else if spill && place_val.is_none() {
            let actual_ty = slot_data_type(program, signature, block, slot)
            append_format(mut allocas, f"  %opt.spill.{index} = alloca ")
            append_data_type(mut allocas, program, actual_ty)
            allocas.push_str("\n")
            out.push_str("  store ")
            append_data_type(mut out, program, actual_ty)
            out.push_str(" ")
            append_value(mut out, value_at(program, block, block_id, base, slot))
            append_format(mut out, f", ptr %opt.spill.{index}\n")
        } else if let present(conv) = fat {
            var tag = new()
            append_format(mut tag, f"opt.fat.{index}")
            append_product_to_fat_ptr(mut out, mut allocas, program, conv, value_at(program, block, block_id, base, slot), tag.as_text())
        }
        if is_unit_type(data) {
            append_format(mut out, f"  %v{index} = insertvalue ")
        } else { append_format(mut out, f"  %tagged{index} = insertvalue ") }
        append_data_type(mut out, program, optional)
        out.push_str(" zeroinitializer, i32 1, 0\n")
        if !is_unit_type(data) {
            append_format(mut out, f"  %v{index} = insertvalue ")
            append_data_type(mut out, program, optional)
            append_format(mut out, f" %tagged{index}, ")
            append_data_type(mut out, program, data)
            out.push_str(" ")
            if deref { append_format(mut out, f"%opt.deref.{index}") }
            else if let present(pv) = place_val { append_value(mut out, pv) }
            else if spill { append_format(mut out, f"%opt.spill.{index}") }
            else if fat.is_present() { append_format(mut out, f"%opt.fat.{index}") }
            else { append_value(mut out, value_at(program, block, block_id, base, slot)) }
            out.push_str(", 1\n")
        }
    }
}

internal fn emit_caller_location<region r>(mut out: String, read signature: Function, read block: Block, base: usize, mut callers: CallerArguments<region r>, offset: usize, id: ProductId): Unit throws EmitError {
    let tracking = signature.track_caller
    let index = base + offset
    let instruction = read block.instructions[offset]
    append_format(mut out, f"  %location{index} = load %nylon.caller.location, ptr ")
    try callers.append(mut out, instruction.span, tracking)
    out.push_str("\n")
    for field in 0usize..4usize {
        append_format(mut out, f"  %location{index}.{field} = extractvalue %nylon.caller.location %location{index}, {field}\n")
    }
    append_format(mut out, f"  %path{index} = insertvalue {{ ptr, i64 }} zeroinitializer, ptr %location{index}.0, 0\n")
    append_format(mut out, f"  %file{index} = insertvalue {{ ptr, i64 }} %path{index}, i64 %location{index}.1, 1\n")
    append_format(mut out, f"  %site{index}.0 = insertvalue ")
    append_product_type(mut out, id)
    append_format(mut out, f" zeroinitializer, {{ ptr, i64 }} %file{index}, 0\n  %site{index}.1 = insertvalue ")
    append_product_type(mut out, id)
    append_format(mut out, f" %site{index}.0, i64 %location{index}.2, 1\n  %v{index} = insertvalue ")
    append_product_type(mut out, id)
    append_format(mut out, f" %site{index}.1, i64 %location{index}.3, 2\n")
}

internal fn emit_construct_storage<region r>(mut out: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, id: ProductId, read arguments: List<usize>): Unit throws EmitError {
    let result = signature.result
    let index = base + offset
    let instruction = read block.instructions[offset]
    if returns_construction(program, signature, block, block.parameters.len() + offset) {
        append_format(mut out, f"  %v{index} = getelementptr i8, ptr %result.slot, i64 0\n")
    }
    let present(item) = nylon_ir.nominal_product(program, id) else { throw EmitError.InvalidIr(instruction.span) }
    let fields = read item.fields
    let limit = if arguments.len() < fields.len() { arguments.len() } else { fields.len() }
    for member in 0usize..limit {
        append_format(mut out, f"  %field{index}.{member} = getelementptr inbounds ")
        append_product_type(mut out, id)
        append_format(mut out, f", ptr %v{index}, i32 0, i32 {member}\n")
        let slot = arguments[member]
        let value = value_at(program, block, block_id, base, slot)
        let field = fields[member]
        if let present(array) = program.types.array_of(field) {
            append_array_copy(mut out, Value.FieldAddress(index, member), value, try array_byte_size(array, instruction.span))
        } else {
            let deref = needs_place_deref(program, signature, block, field, slot)
            if deref {
                append_format(mut out, f"  %cstor.deref.{index}.{member} = load ")
                append_data_type(mut out, program, field)
                out.push_str(", ptr ")
                append_value(mut out, value)
                out.push('\n')
            }
            out.push_str("  store ")
            append_data_type(mut out, program, field)
            out.push_str(" ")
            if deref { append_format(mut out, f"%cstor.deref.{index}.{member}") }
            else { append_value(mut out, value) }
            append_format(mut out, f", ptr %field{index}.{member}\n")
        }
    }
}

internal fn emit_initialize_result_field<region r>(mut out: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, id: ProductId, member: usize, operand: usize): Unit throws EmitError {
    let result = signature.result
    let index = base + offset
    let instruction = read block.instructions[offset]
    append_format(mut out, f"  %field{index}.{member} = getelementptr inbounds ")
    append_product_type(mut out, id)
    append_format(mut out, f", ptr %result.slot, i32 0, i32 {member}\n")
    let field = try require_product_field_type(program, id, member, instruction.span)
    let value = value_at(program, block, block_id, base, operand)
    if let present(array) = program.types.array_of(field) {
        append_array_copy(mut out, Value.FieldAddress(index, member), value, try array_byte_size(array, instruction.span))
    } else {
        let deref = needs_place_deref(program, signature, block, field, operand)
        if deref {
            append_format(mut out, f"  %ires.deref.{index}.{member} = load ")
            append_data_type(mut out, program, field)
            out.push_str(", ptr ")
            append_value(mut out, value)
            out.push('\n')
        }
        out.push_str("  store ")
        append_data_type(mut out, program, field)
        out.push_str(" ")
        if deref { append_format(mut out, f"%ires.deref.{index}.{member}") }
        else { append_value(mut out, value) }
        append_format(mut out, f", ptr %field{index}.{member}\n")
    }
}

internal fn emit_construct<region r>(mut out: String, mut allocas: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, id: ProductId, read arguments: List<usize>): Unit throws EmitError {
    let index = base + offset
    let instruction = read block.instructions[offset]
    let present(item) = nylon_ir.nominal_product(program, id) else { throw EmitError.InvalidIr(instruction.span) }
    let fields = read item.fields
    let limit = if arguments.len() < fields.len() { arguments.len() } else { fields.len() }
    for member in 0usize..limit {
        let value_type = fields[member]
        let arg_slot = arguments[member]
        let load_arr = if program.types.array_of(value_type).is_present() { is_llvm_ptr_slot(program, signature, block, arg_slot) } else { false }
        let deref = load_arr || needs_place_deref(program, signature, block, value_type, arg_slot)
        let spill = !deref && needs_place_spill(program, signature, block, value_type, arg_slot)
        let fat = if !deref && !spill { try check_product_to_fat_ptr(program, signature, block, value_type, arg_slot, instruction.span) } else { none }
        let place_val = if spill { underlying_place_value(program, signature, block, block_id, base, arg_slot) } else { none }
        if deref {
            append_format(mut out, f"  %ctor.load.{index}.{member} = load ")
            append_data_type(mut out, program, value_type)
            out.push_str(", ptr ")
            append_value(mut out, value_at(program, block, block_id, base, arg_slot))
            out.push('\n')
        } else if spill && place_val.is_none() {
            let actual_ty = slot_data_type(program, signature, block, arg_slot)
            append_format(mut allocas, f"  %ctor.spill.{index}.{member} = alloca ")
            append_data_type(mut allocas, program, actual_ty)
            allocas.push_str("\n")
            out.push_str("  store ")
            append_data_type(mut out, program, actual_ty)
            out.push_str(" ")
            append_value(mut out, value_at(program, block, block_id, base, arg_slot))
            append_format(mut out, f", ptr %ctor.spill.{index}.{member}\n")
        } else if let present(conv) = fat {
            var tag = new()
            append_format(mut tag, f"ctor.fat.{index}.{member}")
            append_product_to_fat_ptr(mut out, mut allocas, program, conv, value_at(program, block, block_id, base, arg_slot), tag.as_text())
        }
        if member + 1usize == limit { append_format(mut out, f"  %v{index}") }
        else { append_format(mut out, f"  %field{index}.{member}") }
        out.push_str(" = insertvalue ")
        append_product_type(mut out, id)
        if member == 0usize { out.push_str(" zeroinitializer") }
        else {
            let previous = member - 1usize
            append_format(mut out, f" %field{index}.{previous}")
        }
        out.push_str(", ")
        append_data_type(mut out, program, value_type)
        out.push_str(" ")
        if deref { append_format(mut out, f"%ctor.load.{index}.{member}") }
        else if let present(pv) = place_val { append_value(mut out, pv) }
        else if spill { append_format(mut out, f"%ctor.spill.{index}.{member}") }
        else if fat.is_present() { append_format(mut out, f"%ctor.fat.{index}.{member}") }
        else {
            let value = if is_unit_type(value_type) { Value.ZeroInitializer }
                else { value_at(program, block, block_id, base, arg_slot) }
            append_value(mut out, value)
        }
        append_format(mut out, f", {member}\n")
    }
}

internal fn emit_project<region r>(mut out: String, read program: Program, read signature: Function, read block: Block, block_id: usize, base: usize, offset: usize, id: ProductId, member: usize, operand: usize): Unit throws EmitError {
    let index = base + offset
    let instruction = read block.instructions[offset]
    if is_llvm_ptr_slot(program, signature, block, operand) {
        let field_ty = try require_product_field_type(program, id, member, instruction.span)
        append_format(mut out, f"  %proj.ptr.{index} = getelementptr ")
        append_product_type(mut out, id)
        out.push_str(", ptr ")
        append_value(mut out, value_at(program, block, block_id, base, operand))
        append_format(mut out, f", i32 0, i32 {member}\n  %v{index} = load ")
        append_data_type(mut out, program, field_ty)
        append_format(mut out, f", ptr %proj.ptr.{index}\n")
    } else if is_llvm_fat_ptr_slot(program, signature, block, operand) {
        append_format(mut out, f"  %v{index} = extractvalue {{ ptr, i64 }} ")
        append_value(mut out, value_at(program, block, block_id, base, operand))
        append_format(mut out, f", {member}\n")
    } else {
        append_format(mut out, f"  %v{index} = extractvalue ")
        append_product_type(mut out, id)
        out.push_str(" ")
        append_value(mut out, value_at(program, block, block_id, base, operand))
        append_format(mut out, f", {member}\n")
    }
}
