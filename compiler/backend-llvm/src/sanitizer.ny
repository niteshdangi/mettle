import alloc.string.String
import alloc.vec.List
import nylon_foundation.Span
import nylon_ir.{ Arithmetic, FunctionId, Operation, Program, VerifiedProgram }
import nylon_types.Scalar
import super.{ CallerSite, OverflowChecks, Value, append_format, append_value, llvm_type, reachable_blocks }

pub fn sanitizer_spans(read verified: VerifiedProgram, checks: OverflowChecks): List<Span> {
    let program = verified.program()
    var spans = List<Span>()
    for module_ir in program.modules.as_slice() {
        for function in module_ir.functions.as_slice() {
            let reachable = reachable_blocks(function)
            for block_id in 0usize..function.blocks.len() {
                if !reachable[block_id] { continue }
                for instruction in function.blocks[block_id].instructions.as_slice() {
                    let needed = match read instruction.operation {
                        Operation.Arithmetic(Arithmetic.Divide | Arithmetic.Remainder, scalar, _, _) => scalar.integer_width() != 0u32,
                        Operation.Shift(_, scalar, count, _, _) => if let OverflowChecks.On = checks {
                            scalar.integer_width() != 0u32 && count.integer_width() != 0u32
                        } else { false },
                        _ => false
                    }
                    if needed && instruction.span.has_source() { spans.push(instruction.span) }
                }
            }
        }
    }
    spans
}

fn scalar_name(scalar: Scalar): read Text from static {
    match scalar {
        Scalar.I8 => "i8", Scalar.I16 => "i16", Scalar.I32 => "i32", Scalar.I64 => "i64",
        Scalar.I128 => "i128", Scalar.Isize => "isize", Scalar.U8 => "u8", Scalar.U16 => "u16",
        Scalar.U32 => "u32", Scalar.U64 => "u64", Scalar.U128 => "u128", Scalar.Usize => "usize",
        _ => "unknown"
    }
}

fn append_string(mut out: String, read bytes: [u8]): Unit {
    out.push_str("c\"")
    let hex = ['0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F']
    for byte in bytes {
        out.push('\\')
        out.push(hex[(byte >> 4u8) as usize])
        out.push(hex[(byte & 15u8) as usize])
    }
    out.push_str("\\00\"")
}

fn append_type(mut out: String, scalar: Scalar): Unit {
    let id = scalar as u32
    let name = scalar_name(scalar)
    let width = scalar.integer_width()
    let power = if width == 8u32 { 3u32 } else if width == 16u32 { 4u32 }
        else if width == 32u32 { 5u32 } else if width == 64u32 { 6u32 } else { 7u32 }
    let info = power * 2u32 + (scalar.is_signed() as u32)
    let length = name.as_bytes().len() + 3usize
    append_format(mut out, f"@nylon.ubsan.type.{id} = private unnamed_addr constant {{ i16, i16, [{length} x i8] }} {{ i16 0, i16 {info}, [{length} x i8] ")
    var bytes = b"'".to_vec()
    bytes.extend_from_slice(name.as_bytes())
    bytes.push(b'\'')
    append_string(mut out, bytes.as_slice())
    out.push_str(" }\n")
}

fn site_for(read sites: List<CallerSite>, span: Span): CallerSite? {
    for site in sites.as_slice() {
        if site.span.source == span.source && site.span.begin == span.begin && site.span.end == span.end {
            return present(site)
        }
    }
    none
}

fn append_site(mut out: String, function: FunctionId, index: usize, span: Span, scalar: Scalar, count: Scalar?,
    read paths: List<List<u8>>, read sites: List<CallerSite>): Unit {
    let module_index = function.module_index
    let item = function.index
    let id = scalar as u32
    let shift = count.is_present()
    out.push_str("@nylon.ubsan.site.")
    append_format(mut out, f"{module_index}.{item}.{index} = private unnamed_addr constant {{ {{ ptr, i32, i32 }}, ptr")
    if shift { out.push_str(", ptr") }
    out.push_str(" } { { ptr, i32, i32 } { ptr ")
    let source = span.source as usize
    if let present(site) = site_for(sites, span), source < paths.len(), !paths[source].is_empty() {
        append_format(mut out, f"@nylon.ubsan.file.{source}, i32 {site.line}, i32 {site.column} }}")
    } else {
        out.push_str("@nylon.ubsan.unknown, i32 0, i32 0 }")
    }
    append_format(mut out, f", ptr @nylon.ubsan.type.{id}")
    if let present(rhs) = count {
        let rhs_id = rhs as u32
        append_format(mut out, f", ptr @nylon.ubsan.type.{rhs_id}")
    }
    out.push_str(" }\n")
}

pub parent fn declarations(mut out: String, read program: Program, checks: OverflowChecks,
    read paths: List<List<u8>>, read sites: List<CallerSite>): Unit {
    var division = false
    var shift = false
    for module_ir in program.modules.as_slice() {
        for function in module_ir.functions.as_slice() {
            let reachable = reachable_blocks(function)
            for block_id in 0usize..function.blocks.len() {
                if !reachable[block_id] { continue }
                for instruction in function.blocks[block_id].instructions.as_slice() {
                    match read instruction.operation {
                        Operation.Arithmetic(Arithmetic.Divide | Arithmetic.Remainder, scalar, _, _) => {
                            if scalar.integer_width() != 0u32 { division = true }
                        },
                        Operation.Shift(_, scalar, count, _, _) => {
                            if let OverflowChecks.On = checks, scalar.integer_width() != 0u32, count.integer_width() != 0u32 { shift = true }
                        },
                        _ => {}
                    }
                }
            }
        }
    }
    if !division && !shift { return }
    out.push_str("@nylon.ubsan.unknown = private unnamed_addr constant [10 x i8] c\"<unknown>\\00\"\n")
    for index in 0usize..paths.len() {
        let bytes = paths[index].as_slice()
        if bytes.is_empty() { continue }
        let length = bytes.len() + 1usize
        append_format(mut out, f"@nylon.ubsan.file.{index} = private unnamed_addr constant [{length} x i8] ")
        append_string(mut out, bytes)
        out.push('\n')
    }
    for scalar in [Scalar.I8, Scalar.I16, Scalar.I32, Scalar.I64, Scalar.I128, Scalar.Isize,
        Scalar.U8, Scalar.U16, Scalar.U32, Scalar.U64, Scalar.U128, Scalar.Usize] {
        append_type(mut out, scalar)
    }
    if division { out.push_str("declare void @__ubsan_handle_divrem_overflow(ptr, i64, i64)\n") }
    if shift { out.push_str("declare void @__ubsan_handle_shift_out_of_bounds(ptr, i64, i64)\n") }
    for module_index in 0usize..program.modules.len() {
        for item in 0usize..program.modules[module_index].functions.len() {
            let function = read program.modules[module_index].functions[item]
            let reachable = reachable_blocks(function)
            var base = 0usize
            for block_id in 0usize..function.blocks.len() {
                let block = read function.blocks[block_id]
                for offset in 0usize..block.instructions.len() {
                    let instruction = read block.instructions[offset]
                    if reachable[block_id] {
                        match read instruction.operation {
                            Operation.Arithmetic(Arithmetic.Divide | Arithmetic.Remainder, scalar, _, _) => {
                                if scalar.integer_width() != 0u32 { append_site(mut out, FunctionId(module_index, item), base + offset, instruction.span, scalar, none, paths, sites) }
                            },
                            Operation.Shift(_, scalar, count, _, _) => {
                                if let OverflowChecks.On = checks, scalar.integer_width() != 0u32, count.integer_width() != 0u32 {
                                    append_site(mut out, FunctionId(module_index, item), base + offset, instruction.span, scalar, present(count), paths, sites)
                                }
                            },
                            _ => {}
                        }
                    }
                }
                base += block.instructions.len()
            }
        }
    }
}

fn value_handle(mut out: String, mut allocas: String, index: usize, part: usize, scalar: Scalar, value: Value): Unit {
    let ty = llvm_type(scalar)
    let width = scalar.integer_width()
    if width == 128u32 {
        append_format(mut allocas, f"  %ubsan.slot.{index}.{part} = alloca {ty}\n")
        append_format(mut out, f"  store {ty} ")
        append_value(mut out, value)
        append_format(mut out, f", ptr %ubsan.slot.{index}.{part}\n  %ubsan.value.{index}.{part} = ptrtoint ptr %ubsan.slot.{index}.{part} to i64\n")
    } else if width == 64u32 {
        append_format(mut out, f"  %ubsan.value.{index}.{part} = add i64 0, ")
        append_value(mut out, value)
        out.push('\n')
    } else {
        let opcode = if scalar.is_signed() { "sext" } else { "zext" }
        append_format(mut out, f"  %ubsan.value.{index}.{part} = {opcode} {ty} ")
        append_value(mut out, value)
        out.push_str(" to i64\n")
    }
}

pub parent fn division(mut out: String, mut allocas: String, function: FunctionId, index: usize,
    scalar: Scalar, left: Value, right: Value): Unit {
    let ty = llvm_type(scalar)
    append_format(mut out, f"  %ubsan.zero.{index} = icmp eq {ty} ")
    append_value(mut out, right)
    out.push_str(", 0\n")
    if scalar.is_signed() {
        let minimum = 1u128 << (scalar.integer_width() - 1u32)
        append_format(mut out, f"  %ubsan.min.{index} = icmp eq {ty} ")
        append_value(mut out, left)
        append_format(mut out, f", {minimum}\n  %ubsan.neg.{index} = icmp eq {ty} ")
        append_value(mut out, right)
        append_format(mut out, f", -1\n  %ubsan.edge.{index} = and i1 %ubsan.min.{index}, %ubsan.neg.{index}\n")
        append_format(mut out, f"  %ubsan.bad.{index} = or i1 %ubsan.zero.{index}, %ubsan.edge.{index}\n")
    } else { append_format(mut out, f"  %ubsan.bad.{index} = add i1 0, %ubsan.zero.{index}\n") }
    append_format(mut out, f"  br i1 %ubsan.bad.{index}, label %ubsan.report.{index}, label %ubsan.done.{index}\nubsan.report.{index}:\n")
    value_handle(mut out, mut allocas, index, 0usize, scalar, left)
    value_handle(mut out, mut allocas, index, 1usize, scalar, right)
    let module_index = function.module_index
    let item = function.index
    append_format(mut out, f"  call void @__ubsan_handle_divrem_overflow(ptr @nylon.ubsan.site.{module_index}.{item}.{index}, i64 %ubsan.value.{index}.0, i64 %ubsan.value.{index}.1)\n")
    append_format(mut out, f"  br label %ubsan.done.{index}\nubsan.done.{index}:\n")
}

pub parent fn shift(mut out: String, mut allocas: String, function: FunctionId, index: usize,
    scalar: Scalar, count: Scalar, left: Value, right: Value): Unit {
    let count_ty = llvm_type(count)
    let width = scalar.integer_width()
    append_format(mut out, f"  %ubsan.bad.{index} = icmp uge {count_ty} ")
    append_value(mut out, right)
    append_format(mut out, f", {width}\n  br i1 %ubsan.bad.{index}, label %ubsan.report.{index}, label %ubsan.done.{index}\nubsan.report.{index}:\n")
    value_handle(mut out, mut allocas, index, 0usize, scalar, left)
    value_handle(mut out, mut allocas, index, 1usize, count, right)
    let module_index = function.module_index
    let item = function.index
    append_format(mut out, f"  call void @__ubsan_handle_shift_out_of_bounds(ptr @nylon.ubsan.site.{module_index}.{item}.{index}, i64 %ubsan.value.{index}.0, i64 %ubsan.value.{index}.1)\n")
    append_format(mut out, f"  br label %ubsan.done.{index}\nubsan.done.{index}:\n")
}
