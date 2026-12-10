import alloc.hash_map.Set
import alloc.string.{ String, new }
import alloc.vec.List
import core.fmt.Message
import mettle_foundation.Span
import mettle_ir.{ ArrayArgument, Assembly, Arithmetic, Bitwise, Block, Comparison, ExtOp, Function, FunctionId, Operation, Program,
    Shift, Terminator, VerifiedProgram, enumeration, nominal_product }
import mettle_types.{ AssemblyOperand, AssemblyPiece, DataType, EnumId, InlineHint, ProductId, Scalar, ScalarArray, TypeIdentity }

module link
module cleanup
module calls
module instructions
module terminators
module edges

import instructions.append_instructions
import terminators.append_terminator
import edges.{ append_phis, plan_blocks }
import calls.{ append_c_declaration, append_c_parameter, append_c_result, append_c_symbol, append_definition, append_product_array_type }

import cleanup.{ append_cell_replace, append_drop_address, append_enum_drop, append_optional_drop, append_owned_wrapper, append_product_drop, append_root_addresses, append_root_drop }
pub import link.{ LinkError, compile_object, link_executable }

pub copy enum OverflowChecks { On, Off }

pub copy enum EmitError {
    MissingCallerSite(Span),
    CheckedOverflow(Arithmetic, Span),
    UnsupportedArithmetic(Arithmetic, Span)
}

pub copy type CallerSite { pub span: Span; pub line: usize; pub column: usize }

type CallerArguments<region r> {
    sites: read [CallerSite] from r
    next: usize
}

extend<region r> CallerArguments<region r> {
    mut fn append(mut out: String, span: Span, forward: bool): Unit throws EmitError {
        if forward { out.push_str("%caller"); return }
        let index = self.next
        if index >= self.sites.len() { throw EmitError.MissingCallerSite(span) }
        let expected = self.sites[index].span
        if expected.source != span.source || expected.begin != span.begin {
            throw EmitError.MissingCallerSite(span)
        }
        self.next += 1usize
        append_format(mut out, f"@mettle.caller.site.{index}")
    }
}

fn lookup_function(read program: Program, id: FunctionId): (read Function from program)? {
    if id.module_index >= program.modules.len() { return none }
    let functions = read program.modules[id.module_index].functions
    if id.index >= functions.len() { return none }
    present(read functions[id.index])
}

fn product_field_type(read program: Program, id: ProductId, member: usize): DataType {
    if let present(item) = mettle_ir.nominal_product(program, id), member < item.fields.len() {
        item.fields[member]
    } else {
        DataType.Scalar(Scalar.U8)
    }
}

fn array_byte_size(array: mettle_types.ScalarArray): u64 {
    if let present(layout) = array.hosted_layout() { layout.size } else { 0u64 }
}

fn reachable_blocks(read function: Function): List<bool> {
    var visited = List<bool>()
    visited.resize(function.blocks.len(), false)
    if function.blocks.is_empty() { return visited }
    var pending = alloc.vec.from_array([0usize])
    while let present(id) = pending.pop() {
        if id >= visited.len() || visited[id] { continue }
        visited[id] = true
        match read function.blocks[id].terminator {
            Terminator.Return(_) | Terminator.Raise(_) | Terminator.Abort | Terminator.Panic(_) | Terminator.CallNever(_, _, _, _) => {},
            Terminator.Jump(edge) => pending.push(edge.block),
            Terminator.Branch(_, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.SwitchOwnedOutcome(_, _, _, _, yes, no) | Terminator.SwitchOptional(_, _, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) | Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) | Terminator.BranchReadVariant(_, _, _, yes, no) | Terminator.BranchOptionalCell(_, _, yes, no) => {
                pending.push(no.block)
                pending.push(yes.block)
            },
            Terminator.Invoke(_, _, succeeded, failed, _) => {
                pending.push(failed.block)
                if let present(edge) = succeeded.as_view() { pending.push(edge.block) }
            }
        }
    }
    visited
}

pub fn caller_spans(read verified: VerifiedProgram): List<Span> {
    let program = verified.program()
    var spans = List<Span>()
    for module_ir in program.modules.as_slice() {
        for function in module_ir.functions.as_slice() {
            if function.track_caller || function.blocks.is_empty() { continue }
            let reachable = reachable_blocks(function)
            for block_id in 0usize..function.blocks.len() {
                if !reachable[block_id] { continue }
                let block = read function.blocks[block_id]
                for instruction in block.instructions.as_slice() {
                    match read instruction.operation {
                        Operation.CallerLocation(_) => spans.push(instruction.span),
                        Operation.Call(target, _) | Operation.CaptureCall(target, _) | Operation.CallWithArrays(target, _, _) => {
                            if let present(callee) = lookup_function(program, target), callee.track_caller { spans.push(instruction.span) }
                        },
                        _ => {}
                    }
                }
                match read block.terminator {
                    Terminator.CallNever(target, _, _, span) | Terminator.Invoke(mettle_ir.InvokeTarget.Direct(target) | mettle_ir.InvokeTarget.DirectOwned(target, _, _), _, _, _, span) => {
                        if let present(callee) = lookup_function(program, target), callee.track_caller { spans.push(span) }
                    },
                    _ => {}
                }
            }
        }
    }
    if let present(entry) = program.entry, let present(function) = lookup_function(program, entry) {
        if function.track_caller { spans.push(function.span) }
    }
    spans
}

copy enum Value {
    Integer(u128), Boolean(bool), Parameter(usize), Address(FunctionId), OwnedRoot(usize), BlockParameter(usize, usize), Register(usize), Subscript(usize),
    SliceEnd(usize), FieldAddress(usize, usize), StaticAddress(usize), Unit, ZeroInitializer, NullPointer, Invoked(usize), Boxed(usize), SwitchDeref(usize),
    Coerced(usize, u8)
}

fn llvm_type(scalar: Scalar): read Text from static {
    match scalar {
        Scalar.I32 | Scalar.U32 | Scalar.Char => "i32",
        Scalar.I8 | Scalar.U8 => "i8",
        Scalar.I16 | Scalar.U16 => "i16",
        Scalar.I64 | Scalar.Isize | Scalar.U64 | Scalar.Usize => "i64",
        Scalar.I128 | Scalar.U128 => "i128",
        Scalar.F32 => "float",
        Scalar.F64 => "double",
        Scalar.Bool => "i1",
        Scalar.Unit | Scalar.Never => "void"
    }
}

fn llvm_float_name(scalar: Scalar): read Text from static {
    if scalar.is(Scalar.F32) { "f32" } else { "f64" }
}

fn append_hex_u64(mut out: String, value: u64): Unit {
    out.push_str("0x")
    let hex = b"0123456789abcdef"
    var shift = 60u32
    loop {
        let nibble = ((value >> shift) & 0xfu64) as usize
        out.push(hex[nibble] as char)
        if shift == 0u32 { break }
        shift -= 4u32
    }
}

fn append_float_constant(mut out: String, scalar: Scalar, bits: u128): Unit {
    let double_bits = if scalar.is(Scalar.F32) {
        (f32.from_bits(bits as u32) as f64).to_bits()
    } else { bits as u64 }
    append_hex_u64(mut out, double_bits)
}

fn append_format(mut out: String, message: format Message): Unit {
    match capture out.write_fmt(message) {
        success(_) => {},
        failure(_) => core.panic.panic("LLVM IR formatting failed")
    }
}

fn append_identity_symbol(mut out: String, identity: TypeIdentity): Unit {
    let (tag, owner, index) = identity.key()
    append_format(mut out, f"@mettle.type_id.{tag}.{owner}.{index}")
}

fn append_product_type(mut out: String, id: ProductId): Unit {
    let module_index = id.module_index
    let index = id.index
    append_format(mut out, f"%mettle.product.{module_index}.{index}")
}

fn append_enum_type(mut out: String, id: EnumId): Unit {
    let module_index = id.module_index
    let index = id.index
    append_format(mut out, f"%mettle.enum.{module_index}.{index}")
}

fn append_data_type(mut out: String, read program: Program, value_type: DataType): Unit {
    match value_type {
        DataType.Scalar(Scalar.Unit) | DataType.Scalar(Scalar.Never) => out.push_str("{}"),
        DataType.Scalar(scalar) => out.push_str(llvm_type(scalar)),
        DataType.Array(array) => {
            let count = array.count
            let ty = llvm_type(array.element)
            append_format(mut out, f"[{count} x {ty}]")
        },
        DataType.ArrayPlace(_) | DataType.ReadArrayPlace(_) => out.push_str("ptr"),
        DataType.ReadAtomicPointer(_) | DataType.ReadOptionalCell(_) | DataType.RawOptionalCell(_) => out.push_str("ptr"),
        DataType.AtomicOrdering => out.push_str("i32"),
        DataType.Product(id) | DataType.RegionProduct(id, _) => {
            if let present(item) = mettle_ir.nominal_product(program, id), item.byte_tail {
                out.push_str("{ ptr, i64 }")
            } else {
                append_product_type(mut out, id)
            }
        },
        DataType.Enumeration(id) => {
            if let present(item) = enumeration(program, id) {
                if item.variants.is_empty() { out.push_str(llvm_type(item.representation.tag().or(Scalar.I32))) }
                else { append_enum_type(mut out, id) }
            } else { out.push_str("i32") }
        },
        DataType.StaticBytes | DataType.BorrowedBytes | DataType.MutableBytes(_) | DataType.ExclusiveByteDescriptor(_, _) | DataType.TrackedSlice(_, _) | DataType.BorrowedProducts(_) | DataType.StaticText | DataType.BorrowedText | DataType.NamedText(_) | DataType.ReadByteProduct(_) | DataType.RawBytePointer(_) | DataType.ByteSlicePointer(_) =>
            out.push_str("{ ptr, i64 }"),
        DataType.ProductPlace(id) | DataType.ReadProductPlace(id) => {
            if let present(item) = mettle_ir.nominal_product(program, id), item.byte_tail {
                out.push_str("{ ptr, i64 }")
            } else {
                out.push_str("ptr")
            }
        },
        DataType.Callable(_) | DataType.Pointer(_) | DataType.ScalarPlace(_) | DataType.ReadScalarPlace(_) | DataType.ReadEnumPlace(_) =>
            out.push_str("ptr"),
        DataType.Outcome(outcome) =>
            append_result_type(mut out, program, outcome.ok.value_type(), present(outcome.err.value_type())),
        DataType.Optional(payload) => {
            out.push_str("{ i32, ")
            append_data_type(mut out, program, payload.value_type())
            out.push_str(" }")
        },
    }
}

fn append_result_type(mut out: String, read program: Program, result: DataType, error: DataType? = none): Unit {
    if let present(error) = error {
        out.push_str("{ i1, ")
        if result.is_scalar(Scalar.Never) { out.push_str("{}") }
        else { append_data_type(mut out, program, result) }
        out.push_str(", ")
        append_data_type(mut out, program, error)
        out.push_str(" }")
    } else if result.is_scalar(Scalar.Unit) || result.is_scalar(Scalar.Never) { out.push_str("void") }
    else { append_data_type(mut out, program, result) }
}

fn append_value(mut out: String, value: Value): Unit {
    match value {
        Value.Integer(number) => append_format(mut out, f"{number}"),
        Value.Boolean(true) => out.push_str("true"),
        Value.Boolean(false) => out.push_str("false"),
        Value.Address(target) => {
            let module_index = target.module_index
            let index = target.index
            append_format(mut out, f"@mettle.{module_index}.{index}")
        },
        Value.Parameter(index) => append_format(mut out, f"%p{index}"),
        Value.BlockParameter(block, index) => append_format(mut out, f"%arg{block}.{index}"),
        Value.Register(index) => append_format(mut out, f"%v{index}"),
        Value.Boxed(index) => append_format(mut out, f"%boxed{index}"),
        Value.Subscript(index) => append_format(mut out, f"%subscript{index}"),
        Value.SliceEnd(index) => append_format(mut out, f"%end{index}"),
        Value.FieldAddress(index, member) => append_format(mut out, f"%field{index}.{member}"),
        Value.StaticAddress(index) => append_format(mut out, f"@mettle.static.{index}"),
        Value.ZeroInitializer => out.push_str("zeroinitializer"),
        Value.NullPointer => out.push_str("null"),
        Value.OwnedRoot(root) => append_format(mut out, f"%root{root}"),
        Value.Invoked(block) => append_format(mut out, f"%invoke.{block}"),
        Value.SwitchDeref(block) => append_format(mut out, f"%sw.deref.{block}"),
        Value.Coerced(index, which) => append_format(mut out, f"%coerce.{index}.{which}"),
        Value.Unit => out.push_str("zeroinitializer")
    }
}

fn append_operands(mut out: String, left: Value, right: Value): Unit {
    append_value(mut out, left)
    out.push_str(", ")
    append_value(mut out, right)
}

fn append_guard(mut out: String, index: usize, read panic_label: Text): Unit {
    append_format(mut out, f"  br i1 %bad{index}, label %{panic_label}, label %checked{index}\n")
    append_format(mut out, f"checked{index}:\n")
}

fn append_division(mut out: String, index: usize, operation: Arithmetic, scalar: Scalar,
    left: Value, right: Value): Unit {
    let ty = llvm_type(scalar)
    let signed = scalar.is_signed()
    let divide = if let Arithmetic.Divide = operation { true } else { false }
    let opcode = if signed { if divide { "sdiv" } else { "srem" } }
        else { if divide { "udiv" } else { "urem" } }
    if signed {
        let minimum = 1u128 << (scalar.integer_width() - 1u32)
        append_format(mut out, f"  %zero{index} = icmp eq {ty} ")
        append_value(mut out, right)
        append_format(mut out, f", 0\n  %min{index} = icmp eq {ty} ")
        append_value(mut out, left)
        append_format(mut out, f", {minimum}\n  %negone{index} = icmp eq {ty} ")
        append_value(mut out, right)
        append_format(mut out, f", -1\n  %edge{index} = and i1 %min{index}, %negone{index}\n")
        append_format(mut out, f"  %bad{index} = or i1 %zero{index}, %edge{index}\n")
    } else {
        append_format(mut out, f"  %bad{index} = icmp eq {ty} ")
        append_value(mut out, right)
        out.push_str(", 0\n")
    }
    append_guard(mut out, index, "panic")
    append_format(mut out, f"  %v{index} = {opcode} {ty} ")
    append_operands(mut out, left, right)
    out.push_str("\n")
}

fn append_arithmetic(mut out: String, index: usize, operation: Arithmetic, scalar: Scalar,
    left: Value, right: Value, checks: OverflowChecks): Unit {
    if scalar.is_float() {
        let opcode = match operation {
            Arithmetic.Add => "fadd",
            Arithmetic.Subtract => "fsub",
            Arithmetic.Multiply => "fmul",
            Arithmetic.Divide => "fdiv",
            Arithmetic.Remainder => "frem"
        }
        let ty = llvm_type(scalar)
        append_format(mut out, f"  %v{index} = {opcode} {ty} ")
        append_operands(mut out, left, right)
        out.push_str("\n")
        return
    }
    let opcode = match operation {
        Arithmetic.Add => "add",
        Arithmetic.Subtract => "sub",
        Arithmetic.Multiply => "mul",
        Arithmetic.Divide | Arithmetic.Remainder =>
            { return append_division(mut out, index, operation, scalar, left, right) }
    }
    let ty = llvm_type(scalar)
    if let OverflowChecks.On = checks {
        let sign = if scalar.is_signed() { "s" } else { "u" }
        append_format(mut out, f"  %pair{index} = call {{ {ty}, i1 }} @llvm.{sign}{opcode}.with.overflow.{ty}({ty} ")
        append_value(mut out, left)
        append_format(mut out, f", {ty} ")
        append_value(mut out, right)
        append_format(mut out, f")\n  %bad{index} = extractvalue {{ {ty}, i1 }} %pair{index}, 1\n")
        append_guard(mut out, index, "panic")
        append_format(mut out, f"  %v{index} = extractvalue {{ {ty}, i1 }} %pair{index}, 0\n")
        return
    }
    append_format(mut out, f"  %v{index} = {opcode} {ty} ")
    append_operands(mut out, left, right)
    out.push_str("\n")
}

fn append_shift(mut out: String, index: usize, shift: Shift, scalar: Scalar, count: Scalar,
    left: Value, right: Value, checks: OverflowChecks): Unit {
    let ty = llvm_type(scalar)
    let count_ty = llvm_type(count)
    let width = scalar.integer_width()
    let count_width = count.integer_width()
    var masked = false
    if let OverflowChecks.On = checks {
        append_format(mut out, f"  %bad{index} = icmp uge {count_ty} ")
        append_value(mut out, right)
        append_format(mut out, f", {width}\n")
        append_guard(mut out, index, "panic")
    } else {
        let mask = width - 1u32
        append_format(mut out, f"  %mask{index} = and {count_ty} ")
        append_value(mut out, right)
        append_format(mut out, f", {mask}\n")
        masked = true
    }
    if width != count_width {
        let convert = if width > count_width { "zext" } else { "trunc" }
        append_format(mut out, f"  %count{index} = {convert} {count_ty} ")
        if masked { append_format(mut out, f"%mask{index}") }
        else { append_value(mut out, right) }
        append_format(mut out, f" to {ty}\n")
    }
    let opcode = match shift {
        Shift.Left => "shl",
        Shift.Right => if scalar.is_signed() { "ashr" } else { "lshr" }
    }
    append_format(mut out, f"  %v{index} = {opcode} {ty} ")
    append_value(mut out, left)
    out.push_str(", ")
    if width != count_width { append_format(mut out, f"%count{index}") }
    else if masked { append_format(mut out, f"%mask{index}") }
    else { append_value(mut out, right) }
    out.push_str("\n")
}

fn unit_comparison(comparison: Comparison): bool {
    match comparison {
        Comparison.Equal | Comparison.LessEqual | Comparison.GreaterEqual => true,
        Comparison.NotEqual | Comparison.Less | Comparison.Greater => false
    }
}

fn append_compare(mut out: String, index: usize, comparison: Comparison, scalar: Scalar,
    left: Value, right: Value): Unit {
    let ty = llvm_type(scalar)
    if scalar.is_float() {
        let predicate: read Text = match comparison {
            Comparison.Equal => "oeq",
            Comparison.NotEqual => "une",
            Comparison.Less => "olt",
            Comparison.LessEqual => "ole",
            Comparison.Greater => "ogt",
            Comparison.GreaterEqual => "oge"
        }
        append_format(mut out, f"  %v{index} = fcmp {predicate} {ty} ")
        append_operands(mut out, left, right)
        out.push_str("\n")
        return
    }
    let signed = scalar.is_signed()
    let predicate: read Text = match comparison {
        Comparison.Equal => "eq",
        Comparison.NotEqual => "ne",
        Comparison.Less => if signed { "slt" } else { "ult" },
        Comparison.LessEqual => if signed { "sle" } else { "ule" },
        Comparison.Greater => if signed { "sgt" } else { "ugt" },
        Comparison.GreaterEqual => if signed { "sge" } else { "uge" }
    }
    append_format(mut out, f"  %v{index} = icmp {predicate} {ty} ")
    append_operands(mut out, left, right)
    out.push_str("\n")
}

fn value_at(read block: Block, block_id: usize, base: usize, index: usize): Value {
    let parameters = block.parameters.len()
    var slot = index
    while slot >= parameters {
        let instruction = slot - parameters
        if instruction >= block.instructions.len() { return Value.ZeroInitializer }
        match read block.instructions[instruction].operation {
            Operation.ProjectOptionalCell(operand) | Operation.ProjectByteTail(_, operand) | Operation.ByteFromRef(operand) | Operation.ByteTransmute(_, operand) | Operation.ByteReborrow(_, operand) | Operation.TextBytes(operand) | Operation.ByteSliceReborrow(_, operand, _, _) | Operation.ByteSliceToRaw(_, operand) | Operation.RawToByteSlice(operand) => {
                if operand >= slot { return Value.ZeroInitializer }
                slot = operand
            },
            Operation.Ext(ext) => {
                if ext.kind == 3u8 {
                    if ext.a >= slot { return Value.ZeroInitializer }
                    slot = ext.a
                }
                else if ext.kind == 23u8 { return Value.Address(FunctionId(ext.mod_idx, ext.type_idx)) }
                else if ext.kind == 6u8 || ext.kind == 7u8 || ext.kind == 17u8 || ext.kind == 19u8 || ext.kind == 24u8 || (ext.kind == 5u8 && ext.decode_type().is_scalar(Scalar.Unit)) { return Value.Unit }
                else { return Value.Register(base + instruction) }
            },
            Operation.Integer(_, number) => { return Value.Integer(number) },
            Operation.AtomicOrder(order) => { return Value.Integer(order as u32 as u128) },
            Operation.Boolean(flag) => { return Value.Boolean(flag) },
            Operation.NullPointer(_) => { return Value.NullPointer },
            Operation.Unit | Operation.InlineAssembly(_) | Operation.StoreStorage(_, _) | Operation.InitOwned(_, _) | Operation.DropOwned(_) | Operation.SplitOwned(_, _, _) | Operation.StoreOptionalField(_, _, _, _) | Operation.DropOptionalField(_, _, _) | Operation.ReplaceOptionalCell(_, _, _) => { return Value.Unit },
            Operation.BlackBox(ty, _) => {
                if ty.is_scalar(Scalar.Unit) { return Value.Unit }
                if let DataType.Array(_) = ty { return Value.Register(base + instruction) }
                return Value.Boxed(base + instruction)
            },
            Operation.BorrowOwned(root, _) => { return Value.OwnedRoot(root) },
            Operation.ConstructOptional(_, none) => { return Value.ZeroInitializer },
            Operation.Parameter(parameter) => { return Value.Parameter(parameter) },
            Operation.FunctionAddress(target, _) => { return Value.Address(target) },
            Operation.StaticAddress(id) => { return Value.StaticAddress(id.index) },
            Operation.Compare(comparison, scalar, _, _) => {
                if scalar.is(Scalar.Unit) { return Value.Boolean(unit_comparison(comparison)) }
                return Value.Register(base + instruction)
            },
            Operation.Construct(_, arguments) => {
                if arguments.is_empty() { return Value.ZeroInitializer }
                return Value.Register(base + instruction)
            },
            Operation.AssemblyOutput(source, _) => {
                if source < parameters || source - parameters >= block.instructions.len() { return Value.ZeroInitializer }
                let assembly = source - parameters
                let count = match read block.instructions[assembly].operation { Operation.InlineAssembly(asm) => asm.outputs.len(), _ => 1usize }
                return Value.Register(base + (if count == 1usize { assembly } else { instruction }))
            },
            _ => { return Value.Register(base + instruction) }
        }
    }
    Value.BlockParameter(block_id, slot)
}

fn is_byte_tail_product(read program: Program, id: ProductId): bool {
    if let present(item) = mettle_ir.nominal_product(program, id) { item.byte_tail } else { false }
}

fn is_llvm_ptr_type(read program: Program, value_type: DataType): bool {
    match value_type {
        DataType.ArrayPlace(_) | DataType.ReadArrayPlace(_) | DataType.ReadAtomicPointer(_) | DataType.ReadOptionalCell(_) | DataType.RawOptionalCell(_) | DataType.Callable(_) | DataType.Pointer(_) | DataType.ScalarPlace(_) | DataType.ReadScalarPlace(_) | DataType.ReadEnumPlace(_) => true,
        DataType.ProductPlace(id) | DataType.ReadProductPlace(id) => !is_byte_tail_product(program, id),
        _ => false
    }
}

fn is_llvm_fat_ptr_type(read program: Program, value_type: DataType): bool {
    match value_type {
        DataType.StaticBytes | DataType.BorrowedBytes | DataType.MutableBytes(_) | DataType.ExclusiveByteDescriptor(_, _) | DataType.TrackedSlice(_, _) | DataType.BorrowedProducts(_) | DataType.StaticText | DataType.BorrowedText | DataType.NamedText(_) | DataType.ReadByteProduct(_) | DataType.RawBytePointer(_) | DataType.ByteSlicePointer(_) => true,
        DataType.Product(id) | DataType.RegionProduct(id, _) | DataType.ProductPlace(id) | DataType.ReadProductPlace(id) => is_byte_tail_product(program, id),
        _ => false
    }
}

fn is_llvm_ptr_slot(read program: Program, read function: Function, read block: Block, index: usize): bool {
    let count = block.parameters.len()
    var slot = index
    while slot >= count {
        let instruction = slot - count
        if instruction >= block.instructions.len() { return false }
        match read block.instructions[instruction].operation {
            Operation.ProjectOptionalCell(operand) | Operation.ProjectByteTail(_, operand) | Operation.ByteFromRef(operand) | Operation.ByteTransmute(_, operand) | Operation.ByteReborrow(_, operand) | Operation.TextBytes(operand) | Operation.ByteSliceReborrow(_, operand, _, _) | Operation.ByteSliceToRaw(_, operand) | Operation.RawToByteSlice(operand) => {
                if operand >= slot { return false }
                slot = operand
            },
            Operation.Ext(ext) => {
                if ext.kind == 3u8 {
                    if ext.a >= slot { return false }
                    slot = ext.a
                } else if ext.kind == 0u8 || ext.kind == 4u8 || ext.kind == 20u8 || ext.kind == 21u8 || ext.kind == 23u8 || ext.kind == 25u8 {
                    return true
                } else if ext.kind == 5u8 {
                    return is_llvm_ptr_type(program, ext.decode_type())
                } else { return false }
            },
            Operation.Parameter(p) => { return p < function.parameters.len() && is_llvm_ptr_type(program, function.parameters[p]) },
            Operation.LocalStorage(_, _) | Operation.ConstructStorage(_, _) | Operation.BorrowOwned(_, _) | Operation.BorrowOptionalField(_, _, _) | Operation.ProjectStorage(_, _, _) | Operation.FinishResult | Operation.IndexArray(_, _, _, _) | Operation.StaticAddress(_) | Operation.NullPointer(_) | Operation.PointerAdd(_, _, _) | Operation.PointerCast(_, _) | Operation.AtomicLoad(_, _) | Operation.FunctionAddress(_, _) | Operation.ConstructArray(_, _) | Operation.IntegerBigEndianBytes(_, _) | Operation.RepeatArray(_, _) => { return true },
            Operation.SliceIndex(_, _, _, element, writable) => {
                return writable || element.is_read_place() || (if let DataType.RawOptionalCell(_) = element { true } else { false })
            },
            Operation.ReadResultField(id, member) => { return product_field_type(program, id, member).scalar().is_none() },
            Operation.LoadField(id, member, _) => {
                let field_ty = product_field_type(program, id, member)
                if let DataType.Array(_) = field_ty { return true }
                if mettle_ir.is_owned(program, field_ty) { return true }
                return is_llvm_ptr_type(program, field_ty)
            },
            Operation.Project(id, member, _) => { return is_llvm_ptr_type(program, product_field_type(program, id, member)) },
            Operation.LoadStorage(place) => {
                let ty = storage_type(program, function, block, place)
                if let DataType.Array(_) = ty { return true }
                return is_llvm_ptr_type(program, ty)
            },
            Operation.MoveOwned(root) => { return root < function.owned.len() && is_llvm_ptr_type(program, function.owned[root].value_type) },
            Operation.Call(target, _) | Operation.CallVariadic(target, _, _) | Operation.RawWitnessCall(target, _, _) | Operation.CaptureCall(target, _) | Operation.CallWithArrays(target, _, _) => {
                if let present(callee) = lookup_function(program, target) {
                    return callee.constructed_result().is_present() || (callee.error.is_none() && is_llvm_ptr_type(program, callee.result))
                }
                return false
            },
            Operation.BlackBox(ty, _) => {
                if let DataType.Array(_) = ty { return true }
                return is_llvm_ptr_type(program, ty)
            },
            _ => { return false }
        }
    }
    is_llvm_ptr_type(program, block.parameters[slot])
}

fn is_llvm_fat_ptr_slot(read program: Program, read function: Function, read block: Block, index: usize): bool {
    let count = block.parameters.len()
    var slot = index
    while slot >= count {
        let instruction = slot - count
        if instruction >= block.instructions.len() { return false }
        match read block.instructions[instruction].operation {
            Operation.ProjectOptionalCell(operand) | Operation.ProjectByteTail(_, operand) | Operation.ByteFromRef(operand) | Operation.ByteTransmute(_, operand) | Operation.ByteReborrow(_, operand) | Operation.TextBytes(operand) | Operation.ByteSliceReborrow(_, operand, _, _) | Operation.ByteSliceToRaw(_, operand) | Operation.RawToByteSlice(operand) => {
                if operand >= slot { return false }
                slot = operand
            },
            Operation.Ext(ext) => {
                if ext.kind == 3u8 {
                    if ext.a >= slot { return false }
                    slot = ext.a
                } else if ext.kind == 8u8 {
                    return true
                } else if ext.kind == 5u8 {
                    return is_llvm_fat_ptr_type(program, ext.decode_type())
                } else { return false }
            },
            Operation.Parameter(p) => { return p < function.parameters.len() && is_llvm_fat_ptr_type(program, function.parameters[p]) },
            Operation.StaticView(_, _) | Operation.StaticArrayView(_) | Operation.ByteArrayView(_, _, _, _, _) | Operation.SliceRange(_, _, _, _, _) | Operation.StackSlice(_, _, _) | Operation.SliceLiteral(_, _) => { return true },
            Operation.LoadField(id, member, _) | Operation.Project(id, member, _) => { return is_llvm_fat_ptr_type(program, product_field_type(program, id, member)) },
            Operation.LoadStorage(place) => { return is_llvm_fat_ptr_type(program, storage_type(program, function, block, place)) },
            Operation.MoveOwned(root) => { return root < function.owned.len() && is_llvm_fat_ptr_type(program, function.owned[root].value_type) },
            Operation.Call(target, _) | Operation.CallVariadic(target, _, _) | Operation.RawWitnessCall(target, _, _) | Operation.CaptureCall(target, _) | Operation.CallWithArrays(target, _, _) => {
                if let present(callee) = lookup_function(program, target) {
                    return callee.constructed_result().is_none() && callee.error.is_none() && is_llvm_fat_ptr_type(program, callee.result)
                }
                return false
            },
            Operation.BlackBox(ty, _) => { return is_llvm_fat_ptr_type(program, ty) },
            _ => { return false }
        }
    }
    is_llvm_fat_ptr_type(program, block.parameters[slot])
}

fn slot_is_i32(read block: Block, read parameters: List<DataType>, slot: usize): bool {
    let count = block.parameters.len()
    if slot < count {
        return block.parameters[slot].is_scalar(Scalar.I32) || block.parameters[slot].is_scalar(Scalar.U32)
    }
    let instruction = slot - count
    if instruction >= block.instructions.len() { return false }
    match read block.instructions[instruction].operation {
        Operation.Parameter(p) => p < parameters.len() && (parameters[p].is_scalar(Scalar.I32) || parameters[p].is_scalar(Scalar.U32)),
        Operation.Arithmetic(_, sc, _, _) | Operation.WrappingSub(sc, _, _) | Operation.WrappingAdd(sc, _, _) | Operation.WrappingMul(sc, _, _) | Operation.RotateRight(sc, _, _) | Operation.Bitwise(_, sc, _, _) | Operation.Shift(_, sc, _, _, _) | Operation.Cast(_, sc, _) => sc.is(Scalar.I32) || sc.is(Scalar.U32),
        Operation.TrailingZeros(_, _) => true,
        _ => false
    }
}

fn slot_data_type(read program: Program, read function: Function, read block: Block, index: usize): DataType {
    let count = block.parameters.len()
    var slot = index
    while slot >= count {
        let instruction = slot - count
        if instruction >= block.instructions.len() { return DataType.Scalar(Scalar.Unit) }
        match read block.instructions[instruction].operation {
            Operation.ProjectOptionalCell(operand) | Operation.ProjectByteTail(_, operand) | Operation.ByteFromRef(operand) | Operation.ByteTransmute(_, operand) | Operation.ByteReborrow(_, operand) | Operation.TextBytes(operand) | Operation.ByteSliceReborrow(_, operand, _, _) | Operation.ByteSliceToRaw(_, operand) | Operation.RawToByteSlice(operand) => {
                if operand >= slot { return DataType.Scalar(Scalar.Unit) }
                slot = operand
            },
            Operation.PointerCast(target, _) => {
                return DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, mettle_types.Pointee.Scalar(target)))
            },
            Operation.FunctionAddress(_, contract) => { return DataType.Callable(contract) },
            Operation.Ext(ext) => {
                if ext.kind == 3u8 {
                    if ext.a >= slot { return DataType.Scalar(Scalar.Unit) }
                    slot = ext.a
                } else if ext.kind == 5u8 || ext.kind == 8u8 || ext.kind == 0u8 || ext.kind == 25u8 {
                    return ext.decode_type()
                } else if ext.kind == 1u8 {
                    return DataType.Scalar(Scalar.Usize)
                } else if ext.kind == 2u8 {
                    return DataType.Scalar(Scalar.Bool)
                } else if ext.kind >= 9u8 && ext.kind <= 11u8 {
                    return DataType.Optional(mettle_types.CopyPayload.Scalar(ext.scalar))
                } else if (ext.kind >= 12u8 && ext.kind <= 14u8) || ext.kind == 16u8 || ext.kind == 22u8 {
                    return DataType.Scalar(ext.scalar)
                } else if ext.kind == 15u8 {
                    return DataType.Scalar(if ext.flags == 0u8 || ext.flags == 1u8 { Scalar.U32 } else { ext.scalar })
                } else if ext.kind == 26u8 {
                    if ext.flags == 1u8 {
                        return DataType.Optional(mettle_types.CopyPayload.ReadEnumeration(EnumId(ext.mod_idx, ext.type_idx)))
                    }
                    return DataType.Optional(mettle_types.CopyPayload.ReadProduct(ProductId(ext.mod_idx, ext.type_idx)))
                } else {
                    return DataType.Scalar(Scalar.Unit)
                }
            },
            Operation.Parameter(p) => { return if p < function.parameters.len() { function.parameters[p] } else { DataType.Scalar(Scalar.Unit) } },
            Operation.Integer(s, _) | Operation.Float(s, _) | Operation.Arithmetic(_, s, _, _) | Operation.WrappingSub(s, _, _) | Operation.WrappingAdd(s, _, _) | Operation.WrappingMul(s, _, _) | Operation.RotateRight(s, _, _) | Operation.Bitwise(_, s, _, _) | Operation.Shift(_, s, _, _, _) | Operation.Negate(s, _) | Operation.Cast(_, s, _) | Operation.PointerReadUnaligned(s, _) => { return DataType.Scalar(s) },
            Operation.Boolean(_) | Operation.Compare(_, _, _, _) | Operation.EnumTest(_, _, _) | Operation.PointerEqual(_, _, _) | Operation.OwnedOptionalPresent(_) => { return DataType.Scalar(Scalar.Bool) },
            Operation.TrailingZeros(_, _) => { return DataType.Scalar(Scalar.U32) },
            Operation.TypeIdentity(_) | Operation.SliceLength(_) => { return DataType.Scalar(Scalar.Usize) },
            Operation.AtomicOrder(_) => { return DataType.AtomicOrdering },
            Operation.EnumVariant(id, _) | Operation.ConstructVariant(id, _, _) => { return DataType.Enumeration(id) },
            Operation.Construct(id, _) | Operation.CallerLocation(id) | Operation.ByteParts(id, _) => { return DataType.Product(id) },
            Operation.ConstructStorage(id, _) => { return DataType.ProductPlace(id) },
            Operation.LocalStorage(ty, _) => { return ty.as_place().or(ty) },
            Operation.ProjectStorage(id, member, _) => {
                let fty = product_field_type(program, id, member)
                return fty.as_place().or(fty)
            },
            Operation.ConstructArray(arr, _) | Operation.RepeatArray(arr, _) => { return DataType.Array(arr) },
            Operation.IntegerBigEndianBytes(sc, _) => {
                return DataType.Array(ScalarArray(Scalar.U8, (sc.integer_width() / 8u32) as usize))
            },
            Operation.ConstructOutcome(o, _, _) => { return DataType.Outcome(o) },
            Operation.ConstructOptional(p, _) => { return DataType.Optional(p) },
            Operation.StaticView(_, _) | Operation.StaticArrayView(_) | Operation.ByteArrayView(_, _, _, _, _) | Operation.SliceRange(_, _, _, _, _) | Operation.StackSlice(_, _, _) | Operation.SliceLiteral(_, _) => { return DataType.BorrowedBytes },
            Operation.SliceIndex(_, _, _, element, false) => { return element },
            Operation.LoadField(id, member, _) | Operation.Project(id, member, _) => { return product_field_type(program, id, member) },
            Operation.LoadStorage(place) => { return storage_type(program, function, block, place) },
            Operation.MoveOwned(root) => { return if root < function.owned.len() { function.owned[root].value_type } else { DataType.Scalar(Scalar.Unit) } },
            Operation.BlackBox(ty, _) => { return ty },
            Operation.StaticArrayIndex(array, _, _) => {
                return if array < program.static_arrays.len() { DataType.Scalar(program.static_arrays[array].element) } else { DataType.Scalar(Scalar.Unit) }
            },
            Operation.CaptureCall(target, _) => {
                if let present(callee) = lookup_function(program, target), let present(error) = callee.error,
                    let present(ok_p) = callee.result.effect_payload(), let present(err_p) = error.effect_payload() {
                    return DataType.Outcome(mettle_types.OutcomeType(ok_p, err_p))
                }
                return DataType.Scalar(Scalar.Unit)
            },
            Operation.Call(target, _) | Operation.CallVariadic(target, _, _) | Operation.RawWitnessCall(target, _, _) | Operation.CallWithArrays(target, _, _) => {
                if let present(callee) = lookup_function(program, target) { return callee.result }
                return DataType.Scalar(Scalar.Unit)
            },
            Operation.IndirectCall(_, contract, _, _) => {
                if contract < program.callables.len() {
                    let sig = read program.callables[contract]
                    return if let present(o) = sig.outcome { DataType.Outcome(o) } else { DataType.Scalar(sig.result) }
                }
                return DataType.Scalar(Scalar.Unit)
            },
            Operation.AssemblyOutput(source, output) => {
                if source >= count && source - count < block.instructions.len() {
                    match read block.instructions[source - count].operation {
                        Operation.InlineAssembly(asm) => {
                            if output < asm.outputs.len() { return DataType.Scalar(asm.outputs[output].0) }
                        },
                        _ => {}
                    }
                }
                return DataType.Scalar(Scalar.Unit)
            },
            _ => { return DataType.Scalar(Scalar.Unit) }
        }
    }
    block.parameters[slot]
}

fn underlying_place_value(read program: Program, read function: Function, read block: Block, block_id: usize, base: usize, index: usize): Value? {
    let count = block.parameters.len()
    var slot = index
    while slot >= count {
        let instruction = slot - count
        if instruction >= block.instructions.len() { return none }
        match read block.instructions[instruction].operation {
            Operation.ProjectOptionalCell(operand) | Operation.ProjectByteTail(_, operand) | Operation.ByteFromRef(operand) | Operation.ByteTransmute(_, operand) | Operation.ByteReborrow(_, operand) | Operation.TextBytes(operand) | Operation.ByteSliceReborrow(_, operand, _, _) | Operation.ByteSliceToRaw(_, operand) | Operation.RawToByteSlice(operand) => {
                if operand >= slot { return none }
                slot = operand
            },
            Operation.Ext(ext) => {
                if ext.kind == 3u8 {
                    if ext.a >= slot { return none }
                    slot = ext.a
                } else if ext.kind == 5u8 {
                    if is_llvm_ptr_slot(program, function, block, ext.a) {
                        return present(value_at(block, block_id, base, ext.a))
                    }
                    return none
                } else { return none }
            },
            Operation.LoadStorage(place) => {
                if is_llvm_ptr_slot(program, function, block, place) {
                    return present(value_at(block, block_id, base, place))
                }
                return none
            },
            Operation.LoadField(id, member, operand) => {
                if !is_llvm_fat_ptr_slot(program, function, block, operand) && !mettle_ir.is_owned(program, product_field_type(program, id, member)) {
                    return present(Value.FieldAddress(base + instruction, member))
                }
                return none
            },
            Operation.MoveOwned(root) => {
                if root < function.owned.len() { return present(Value.OwnedRoot(root)) }
                return none
            },
            _ => { return none }
        }
    }
    none
}

copy enum FatPtrConversion { Product(ProductId, usize), ArrayPtr(usize), ArrayValue(ScalarArray), BoxProduct(ProductId) }

fn needs_place_deref(read program: Program, read function: Function, read block: Block, expected: DataType, slot: usize): bool {
    if expected.is_scalar(Scalar.Unit) || expected.is_scalar(Scalar.Never) { return false }
    if is_llvm_ptr_type(program, expected) { return false }
    if is_llvm_fat_ptr_type(program, expected) {
        match slot_data_type(program, function, block, slot) {
            DataType.Array(_) | DataType.ArrayPlace(_) | DataType.ReadArrayPlace(_) => { return false },
            _ => {}
        }
    }
    is_llvm_ptr_slot(program, function, block, slot)
}

fn needs_place_spill(read program: Program, read function: Function, read block: Block, expected: DataType, slot: usize): bool {
    is_llvm_ptr_type(program, expected) && !is_llvm_ptr_slot(program, function, block, slot)
}

fn product_to_fat_ptr_kind(read program: Program, read function: Function, read block: Block, expected: DataType, slot: usize): FatPtrConversion? {
    if !is_llvm_fat_ptr_type(program, expected) { return none }
    let actual = slot_data_type(program, function, block, slot)
    let arr_opt: ScalarArray? = match actual {
        DataType.Array(arr) => present(arr),
        DataType.ArrayPlace(arr) => present(arr),
        DataType.ReadArrayPlace(arr) => present(arr),
        _ => none
    }
    if let present(arr) = arr_opt {
        if is_llvm_ptr_slot(program, function, block, slot) { return present(FatPtrConversion.ArrayPtr(arr.count)) }
        return present(FatPtrConversion.ArrayValue(arr))
    }
    if is_llvm_fat_ptr_slot(program, function, block, slot) || is_llvm_ptr_slot(program, function, block, slot) { return none }
    let root_pid = match actual {
        DataType.Product(id) => id,
        DataType.RegionProduct(id, _) => id,
        _ => { return none }
    }
    var cur = root_pid
    var depth = 0usize
    while depth < 8usize {
        let present(item) = mettle_ir.nominal_product(program, cur) else { return none }
        if item.byte_tail { return none }
        for m in 0usize..item.fields.len() {
            if is_llvm_fat_ptr_type(program, item.fields[m]) { return present(FatPtrConversion.Product(root_pid, depth * 1024usize + m + 1usize)) }
        }
        if item.fields.len() >= 2usize && is_llvm_ptr_type(program, item.fields[0usize]) &&
            item.fields[1usize].is_scalar(Scalar.Usize) {
            return present(FatPtrConversion.Product(root_pid, depth * 1024usize))
        }
        if item.fields.len() == 1usize {
            let next_pid = match item.fields[0usize] {
                DataType.Product(id) => id,
                DataType.RegionProduct(id, _) => id,
                _ => { return none }
            }
            cur = next_pid
            depth += 1usize
        } else {
            return present(FatPtrConversion.BoxProduct(root_pid))
        }
    }
    present(FatPtrConversion.BoxProduct(root_pid))
}

fn append_product_to_fat_ptr(mut out: String, read program: Program, conv: FatPtrConversion, value: Value, read tag: Text): Unit {
    match conv {
        FatPtrConversion.Product(pid, encoded) => {
            let depth = encoded / 1024usize
            let mode = encoded % 1024usize
            if mode > 0usize {
                let member = mode - 1usize
                append_format(mut out, f"  %{tag} = extractvalue ")
                append_product_type(mut out, pid)
                out.push_str(" ")
                append_value(mut out, value)
                for _ in 0usize..depth { out.push_str(", 0") }
                append_format(mut out, f", {member}\n")
            } else {
                append_format(mut out, f"  %{tag}.p = extractvalue ")
                append_product_type(mut out, pid)
                out.push_str(" ")
                append_value(mut out, value)
                for _ in 0usize..depth { out.push_str(", 0") }
                append_format(mut out, f", 0\n  %{tag}.l = extractvalue ")
                append_product_type(mut out, pid)
                out.push_str(" ")
                append_value(mut out, value)
                for _ in 0usize..depth { out.push_str(", 0") }
                append_format(mut out, f", 1\n  %{tag}.0 = insertvalue {{ ptr, i64 }} zeroinitializer, ptr %{tag}.p, 0\n  %{tag} = insertvalue {{ ptr, i64 }} %{tag}.0, i64 %{tag}.l, 1\n")
            }
        },
        FatPtrConversion.ArrayPtr(count) => {
            append_format(mut out, f"  %{tag}.0 = insertvalue {{ ptr, i64 }} zeroinitializer, ptr ")
            append_value(mut out, value)
            append_format(mut out, f", 0\n  %{tag} = insertvalue {{ ptr, i64 }} %{tag}.0, i64 {count}, 1\n")
        },
        FatPtrConversion.ArrayValue(arr) => {
            let count = arr.count
            append_format(mut out, f"  %{tag}.arr = alloca ")
            append_data_type(mut out, program, DataType.Array(arr))
            out.push_str("\n  store ")
            append_data_type(mut out, program, DataType.Array(arr))
            out.push_str(" ")
            append_value(mut out, value)
            append_format(mut out, f", ptr %{tag}.arr\n  %{tag}.0 = insertvalue {{ ptr, i64 }} zeroinitializer, ptr %{tag}.arr, 0\n  %{tag} = insertvalue {{ ptr, i64 }} %{tag}.0, i64 {count}, 1\n")
        },
        FatPtrConversion.BoxProduct(pid) => {
            append_format(mut out, f"  %{tag}.box = alloca ")
            append_product_type(mut out, pid)
            out.push_str("\n  store ")
            append_product_type(mut out, pid)
            out.push_str(" ")
            append_value(mut out, value)
            append_format(mut out, f", ptr %{tag}.box\n  %{tag}.0 = insertvalue {{ ptr, i64 }} zeroinitializer, ptr %{tag}.box, 0\n  %{tag} = insertvalue {{ ptr, i64 }} %{tag}.0, i64 0, 1\n")
        }
    }
}

fn storage_type(read program: Program, read function: Function, read block: Block, index: usize): DataType {
    let count = block.parameters.len()
    if index < count {
        if let present(ty) = block.parameters[index].stored_type() { return ty }
        return DataType.Scalar(Scalar.U8)
    }
    let instruction = index - count
    if instruction >= block.instructions.len() { return DataType.Scalar(Scalar.U8) }
    match read block.instructions[instruction].operation {
        Operation.LocalStorage(value, _) => value,
        Operation.ConstructStorage(id, _) => DataType.Product(id),
        Operation.BorrowOwned(root, _) => if root < function.owned.len() { function.owned[root].value_type } else { DataType.Scalar(Scalar.U8) },
        Operation.BorrowOptionalField(id, member, _) => {
            if let DataType.Optional(payload) = product_field_type(program, id, member) { payload.value_type() }
            else { DataType.Scalar(Scalar.U8) }
        },
        Operation.ReadResultField(id, member) => product_field_type(program, id, member),
        Operation.Parameter(parameter) => if parameter < function.parameters.len() { function.parameters[parameter].stored_type().or(DataType.Scalar(Scalar.U8)) } else { DataType.Scalar(Scalar.U8) },
        Operation.BlackBox(ty, _) => ty.stored_type().or(DataType.Scalar(Scalar.U8)),
        Operation.Call(target, _) | Operation.CallWithArrays(target, _, _) =>
            if let present(callee) = lookup_function(program, target) { callee.result.stored_type().or(DataType.Scalar(Scalar.U8)) } else { DataType.Scalar(Scalar.U8) },
        Operation.StaticAddress(id) => {
            if id.index < program.statics.len(), let mettle_types.StaticInitializer.Scalar(scalar, _) = program.statics[id.index].initializer {
                DataType.Scalar(scalar)
            } else { DataType.Scalar(Scalar.U8) }
        },
        Operation.ProjectStorage(id, member, _) => product_field_type(program, id, member),
        Operation.IndexArray(array, _, _, _) => DataType.Scalar(array.element),
        Operation.SliceIndex(_, _, _, element, true) => element,
        Operation.Ext(ext) => {
            let dt = ext.decode_type()
            if let present(st) = dt.stored_type() { st }
            else if let DataType.Pointer(pt) = dt {
                pt.pointee.value_type()
            } else { dt }
        },
        _ => DataType.Scalar(Scalar.U8)
    }
}

fn append_function_result_type(mut out: String, read program: Program, read function: Function): Unit {
    if function.constructed_result().is_present() { out.push_str("void") }
    else { append_result_type(mut out, program, function.result, function.error) }
}

fn append_result_slot(mut out: String, id: ProductId): Unit {
    out.push_str("ptr sret(")
    append_product_type(mut out, id)
    out.push_str(") ")
}

fn append_native_parameters(mut out: String, read program: Program, read function: Function, foreign: bool = false): bool {
    var first = true
    if let present(id) = function.constructed_result() {
        append_result_slot(mut out, id)
        out.push_str("%result.slot")
        first = false
    }
    for index in 0usize..function.parameters.len() {
        let parameter = function.parameters[index]
        if parameter.is_scalar(Scalar.Unit) { continue }
        if !first { out.push_str(", ") }
        first = false
        if foreign { append_c_parameter(mut out, program, parameter) }
        else { append_data_type(mut out, program, parameter) }
        append_format(mut out, f" %p{index}")
    }
    if function.track_caller {
        if !first { out.push_str(", ") }
        out.push_str("ptr %caller")
        return false
    }
    first
}

fn returns_construction(read function: Function, read block: Block, slot: usize): bool {
    if function.constructed_result().is_none() { return false }
    match read block.terminator {
        Terminator.Return(result) => result == slot,
        _ => false
    }
}

fn append_function<region r>(mut out: String, read program: Program, id: FunctionId,
    read function: Function, checks: OverflowChecks, mut callers: CallerArguments<region r>,
    mut cttz_widths: Set<u32>, mut rotate_widths: Set<u32>, mut float_casts: Set<(u32, u32)>, mut identities: Set<(usize, usize, usize)>, mut repeat_types: Set<u32>,
    mut array_copy: bool, mut atomic_load: bool, mut atomic_compare_exchange: bool,
    mut cell_replacements: Set<(usize, usize)>, mut opt_drops: Set<(u8, usize, usize)>): (bool, bool, bool) throws EmitError {
    var storage = List<(usize, DataType)>()
    var array_storage = List<(usize, usize, usize, ProductId)>()
    var slice_storage = List<(usize, usize, mettle_types.SliceElement)>()
    var uses_overflow = false
    let (blocks, arithmetic_panic, bounds_panic) = plan_blocks(function, checks)
    for block_id in 0usize..function.blocks.len() {
        if !blocks[block_id].reachable { continue }
        let block = read function.blocks[block_id]
        let instructions = read block.instructions
        let base = blocks[block_id].base
        for offset in 0usize..instructions.len() {
            match read instructions[offset].operation {
                Operation.AtomicLoad(_, _) => { atomic_load = true },
                Operation.AtomicCompareExchange(_, _, _, _, _) => { atomic_compare_exchange = true },
                Operation.ReplaceOptionalCell(id, _, _) => { let _ = cell_replacements.insert((id.module_index, id.index)) },
                Operation.StaticView(bytes, _) =>
                    append_byte_global(mut out, id, base + offset, bytes.as_slice()),
                Operation.TypeIdentity(identity) => {
                    if identities.insert(identity.key()) {
                        append_identity_symbol(mut out, identity)
                        out.push_str(" = private constant i8 0\n")
                    }
                },
                Operation.LocalStorage(value, _) => {
                    storage.push((base + offset, value))
                    if let DataType.Array(_) = value { array_copy = true }
                },
                Operation.BlackBox(value, _) => {
                    storage.push((base + offset, value))
                    if let DataType.Array(_) = value { array_copy = true }
                },
                Operation.ConstructStorage(id, _) => {
                    if !returns_construction(function, block, block.parameters.len() + offset) {
                        storage.push((base + offset, DataType.Product(id)))
                    }
                    if let present(item) = mettle_ir.nominal_product(program, id) {
                        for field in item.fields.as_slice() {
                            if let DataType.Array(_) = field { array_copy = true; break }
                        }
                    }
                },
                Operation.InitializeResultField(id, member, _) => {
                    if let DataType.Array(_) = product_field_type(program, id, member) {
                        array_copy = true
                    }
                },
                Operation.LoadField(id, member, _) => {
                    let field = product_field_type(program, id, member)
                    if let DataType.Array(_) = field {
                        storage.push((base + offset, field))
                        array_copy = true
                    }
                },
                Operation.LoadStorage(place) => {
                    let value = storage_type(program, function, function.blocks[block_id], place)
                    if let DataType.Array(_) = value {
                        storage.push((base + offset, value))
                        array_copy = true
                    }
                },
                Operation.StoreStorage(place, _) => {
                    if let DataType.Array(_) = storage_type(program, function, function.blocks[block_id], place) {
                        array_copy = true
                    }
                },
                Operation.ConstructArray(array, _) => storage.push((base + offset, DataType.Array(array))),
                Operation.IntegerBigEndianBytes(scalar, _) => storage.push((base + offset,
                    DataType.Array(mettle_types.ScalarArray(Scalar.U8, (scalar.integer_width() / 8u32) as usize)))),
                Operation.RepeatArray(array, _) => {
                    storage.push((base + offset, DataType.Array(array)))
                    if array.count != 0usize {
                        if repeat_types.insert(array.element as u32) { append_array_fill(mut out, array.element) }
                    }
                },
                Operation.StackSlice(_, element, operands) =>
                    array_storage.push((base + offset, 0usize, operands.len(), element)),
                Operation.SliceLiteral(element, operands) =>
                    slice_storage.push((base + offset, operands.len(), element)),
                Operation.Call(target, _) => {
                    if let present(callee) = lookup_function(program, target), let present(result) = callee.constructed_result() {
                        storage.push((base + offset, DataType.Product(result)))
                    }
                },
                Operation.CallWithArrays(target, _, arrays) => {
                    if let present(callee) = lookup_function(program, target), let present(result) = callee.constructed_result() {
                        storage.push((base + offset, DataType.Product(result)))
                    }
                    for array in arrays.as_slice() {
                        array_storage.push((base + offset, array.position, array.values.len(), array.element))
                    }
                },
                Operation.TrailingZeros(scalar, _) => {
                    if cttz_widths.insert(scalar.integer_width()) {
                        let ty = llvm_type(scalar)
                        append_format(mut out, f"declare {ty} @llvm.cttz.{ty}({ty}, i1 immarg)\n")
                    }
                },
                Operation.RotateRight(scalar, _, _) => {
                    if rotate_widths.insert(scalar.integer_width()) {
                        let ty = llvm_type(scalar)
                        append_format(mut out, f"declare {ty} @llvm.fshr.{ty}({ty}, {ty}, {ty})\n")
                    }
                },
                Operation.Ext(ext) => {
                    if ext.kind == 16u8 {
                        if rotate_widths.insert(ext.scalar.integer_width() + 1000u32) {
                            let ty = llvm_type(ext.scalar)
                            append_format(mut out, f"declare {ty} @llvm.fshl.{ty}({ty}, {ty}, {ty})\n")
                        }
                    } else if ext.kind == 15u8 {
                        let key = (ext.flags as u32 + 2u32) * 1000u32 + ext.scalar.integer_width()
                        if rotate_widths.insert(key) {
                            let ty = llvm_type(ext.scalar)
                            if ext.flags == 0u8 { append_format(mut out, f"declare {ty} @llvm.ctpop.{ty}({ty})\n") }
                            else if ext.flags == 1u8 { append_format(mut out, f"declare {ty} @llvm.ctlz.{ty}({ty}, i1 immarg)\n") }
                            else if ext.flags == 2u8 && ext.scalar.integer_width() > 8u32 { append_format(mut out, f"declare {ty} @llvm.bswap.{ty}({ty})\n") }
                            else if ext.flags == 3u8 { append_format(mut out, f"declare {ty} @llvm.bitreverse.{ty}({ty})\n") }
                        }
                    } else if ext.kind == 7u8 {
                        if ext.flags == 2u8 {
                            if rotate_widths.insert(9998u32) {
                                out.push_str("declare void @llvm.memset.p0.i64(ptr, i8, i64, i1 immarg)\n")
                            }
                        } else if ext.flags != 0u8 {
                            if rotate_widths.insert(9999u32) {
                                out.push_str("declare void @llvm.memmove.p0.p0.i64(ptr, ptr, i64, i1 immarg)\n")
                            }
                        } else { array_copy = true }
                    } else if ext.kind >= 9u8 && ext.kind <= 14u8 {
                        uses_overflow = true
                    } else if ext.kind == 19u8 {
                        let target_ty = ext.decode_type()
                        if let DataType.Optional(payload) = target_ty, mettle_ir.is_owned(program, payload.value_type()) {
                            match payload {
                                mettle_types.CopyPayload.Product(pid) => { let _ = opt_drops.insert((0u8, pid.module_index, pid.index)) },
                                mettle_types.CopyPayload.Enumeration(eid) => { let _ = opt_drops.insert((1u8, eid.module_index, eid.index)) },
                                _ => {}
                            }
                        }
                    }
                },
                Operation.Cast(source, target, _) => {
                    if source.is_float() && !target.is_float() {
                        let key = (source as u32, target as u32)
                        if float_casts.insert(key) {
                            let from = llvm_type(source)
                            let to = llvm_type(target)
                            let src = llvm_float_name(source)
                            let kind = if target.is_signed() { "si" } else { "ui" }
                            append_format(mut out, f"declare {to} @llvm.fpto{kind}.sat.{to}.{src}({from})\n")
                        }
                    }
                },
                _ => {}
            }
        }
    }
    let owned = !function.owned.is_empty()
    if owned { append_owned_wrapper(mut out, program, id, function) }
    let first = append_definition(mut out, program, id, function, owned)
    if owned {
        if !first { out.push_str(", ") }
        out.push_str("ptr %frame")
    }
    out.push_str(") uwtable")
    if function.result.is_scalar(Scalar.Never) && function.error.is_none() { out.push_str(" noreturn") }
    match function.inline_hint {
        InlineHint.Default => (),
        InlineHint.Hint => out.push_str(" inlinehint"),
        InlineHint.Always => out.push_str(" alwaysinline"),
        InlineHint.Never => out.push_str(" noinline")
    }
    out.push_str(" {\n")
    var can_abort = false
    for block_id in 0usize..function.blocks.len() {
        let info = read blocks[block_id]
        if !info.reachable { continue }
        let block = read function.blocks[block_id]
        append_format(mut out, f"b{block_id}:\n")
        if block_id == 0usize {
            if owned { append_root_addresses(mut out, id, function) }
            for (index, position, count, element) in array_storage.as_slice() {
                append_format(mut out, f"  %array.{index}.{position} = alloca ")
                append_product_array_type(mut out, count, element)
                out.push_str("\n")
            }
            for (index, count, element) in slice_storage.as_slice() {
                let alloc_count = if count == 0usize { 1usize } else { count }
                append_format(mut out, f"  %sarray.{index} = alloca [{alloc_count} x ")
                append_data_type(mut out, program, element.value_type())
                out.push_str("]\n")
            }
            for (index, value) in storage.as_slice() {
                append_format(mut out, f"  %v{index} = alloca ")
                append_data_type(mut out, program, value)
                out.push_str("\n")
            }
        }
        append_phis(mut out, program, function, blocks, block_id)
        try append_instructions(mut out, program, id, function, block, block_id, info.base, checks, mut callers)
        try append_terminator(mut out, program, function, block, block_id, info.base, mut callers)
        match read block.terminator {
            Terminator.Abort => { can_abort = true },
            _ => {}
        }
    }
    if arithmetic_panic {
        out.push_str("panic:\n  call void @mettle_rt_panic(i32 1)\n  unreachable\n")
    }
    if bounds_panic {
        out.push_str("bounds:\n  call void @mettle_rt_panic(i32 2)\n  unreachable\n")
    }
    out.push_str("}\n\n")
    (arithmetic_panic || bounds_panic, uses_overflow, can_abort)
}

fn append_byte_global(mut out: String, function: FunctionId, index: usize, read bytes: [u8]): Unit {
    let module_index = function.module_index
    let function_index = function.index
    let length = bytes.len()
    append_format(mut out, f"@mettle.bytes.{module_index}.{function_index}.{index} = private constant [{length} x i8] ")
    append_byte_initializer(mut out, bytes)
}

fn append_array_global(mut out: String, index: usize, read array: mettle_ir.StaticArray): Unit {
    let elements = array.values.as_slice()
    let length = elements.len()
    let ty = llvm_type(array.element)
    append_format(mut out, f"@mettle.array.{index} = private ")
    if !array.static_storage { out.push_str("unnamed_addr ") }
    append_format(mut out, f"constant [{length} x {ty}] ")
    if elements.is_empty() {
        out.push_str("zeroinitializer\n")
        return
    }
    out.push('[')
    for position in 0usize..length {
        if position != 0usize { out.push_str(", ") }
        let bits = elements[position]
        if array.element.is_float() {
            append_format(mut out, f"{ty} ")
            append_float_constant(mut out, array.element, bits)
        } else {
            append_format(mut out, f"{ty} {bits}")
        }
    }
    out.push_str("]\n")
}

fn append_array_fill(mut out: String, element: Scalar): Unit {
    let ty = llvm_type(element)
    let id = element as u32
    append_format(mut out, f"define internal void @mettle.array.fill.{id}(ptr %base, i64 %count, {ty} %value) alwaysinline {{\n")
    out.push_str("entry:\n  br label %loop\nloop:\n  %i = phi i64 [ 0, %entry ], [ %next, %loop ]\n")
    append_format(mut out, f"  %slot = getelementptr inbounds {ty}, ptr %base, i64 %i\n  store {ty} %value, ptr %slot\n")
    out.push_str("  %next = add i64 %i, 1\n  %done = icmp eq i64 %next, %count\n  br i1 %done, label %exit, label %loop\nexit:\n  ret void\n}\n")
}

fn append_array_copy(mut out: String, target: Value, source: Value, bytes: u64): Unit {
    if bytes == 0u64 { return }
    out.push_str("  call void @llvm.memcpy.p0.p0.i64(ptr ")
    append_value(mut out, target)
    out.push_str(", ptr ")
    append_value(mut out, source)
    append_format(mut out, f", i64 {bytes}, i1 false)\n")
}

fn append_byte_initializer(mut out: String, read bytes: [u8]): Unit {
    if bytes.is_empty() {
        out.push_str("zeroinitializer\n")
    } else {
        out.push_str("c\"")
        for byte in bytes { append_hex_byte(mut out, byte) }
        out.push_str("\"\n")
    }
}

fn append_hex_byte(mut out: String, byte: u8): Unit {
    let hex = ['0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F']
    out.push('\\')
    out.push(hex[(byte >> 4u8) as usize])
    out.push(hex[(byte & 15u8) as usize])
}

fn append_assembly_type(mut out: String, read assembly: Assembly): Unit {
    let count = assembly.outputs.len()
    if count != 1usize { out.push_str("{ ") }
    for output in 0usize..count {
        if output != 0usize { out.push_str(", ") }
        out.push_str(llvm_type(assembly.outputs[output].0))
    }
    if count != 1usize { out.push_str(" }") }
}

fn append_assembly(mut out: String, read block: Block, block_id: usize, base: usize, index: usize,
    read assembly: Assembly): Unit {
    let count = assembly.outputs.len()
    append_format(mut out, f"  %v{index} = call ")
    append_assembly_type(mut out, assembly)
    out.push_str(" asm ")
    if !assembly.options.pure { out.push_str("sideeffect ") }
    if !assembly.options.nostack { out.push_str("alignstack ") }
    out.push_str("inteldialect \"")
    for piece in assembly.template.as_slice() {
        match piece {
            AssemblyPiece.Byte(byte) => {
                if byte == b'$' { out.push_str("$$") } else { append_hex_byte(mut out, byte) }
            },
            AssemblyPiece.Operand(operand, modifier) => {
                let (constraint, vector) = match operand {
                    AssemblyOperand.Input(input) => (count + input, assembly.inputs[input].2.is_vector()),
                    AssemblyOperand.Output(output) => (output, assembly.outputs[output].1.is_vector())
                }
                out.push_str("${")
                append_format(mut out, f"{constraint}")
                if vector { out.push_str(":x}") }
                else if modifier == b'e' { out.push_str(":k}") }
                else { out.push_str(":q}") }
            }
        }
    }
    out.push_str("\", \"")
    var early = List<bool>()
    early.resize(count, false)
    for (_, _, _, target) in assembly.inputs.as_slice() {
        if let present(output) = target { early[output] = true }
    }
    for output in 0usize..count {
        if output != 0usize { out.push(',') }
        out.push('=')
        if early[output] { out.push('&') }
        out.push(if assembly.outputs[output].1.is_vector() { 'x' } else { 'r' })
    }
    for (_, _, register, target) in assembly.inputs.as_slice() {
        out.push(',')
        if let present(output) = target { append_format(mut out, f"{output}") }
        else { out.push(if register.is_vector() { 'x' } else { 'r' }) }
    }
    if !assembly.options.preserves_flags { out.push_str(",~{dirflag},~{fpsr},~{flags}") }
    if !assembly.options.nomem { out.push_str(",~{memory}") }
    out.push_str("\"(")
    for input in 0usize..assembly.inputs.len() {
        let (slot, scalar, _, _) = assembly.inputs[input]
        if input != 0usize { out.push_str(", ") }
        out.push_str(llvm_type(scalar))
        out.push(' ')
        append_value(mut out, value_at(block, block_id, base, slot))
    }
    out.push_str(") nounwind")
    if assembly.options.nomem { out.push_str(" memory(none)") }
    out.push('\n')
}

fn atomic_order_name(order: mettle_types.AtomicOrdering): read Text from static {
    match order {
        mettle_types.AtomicOrdering.Relaxed => "monotonic",
        mettle_types.AtomicOrdering.Release => "release",
        mettle_types.AtomicOrdering.Acquire => "acquire",
        mettle_types.AtomicOrdering.AcqRel => "acq_rel",
        mettle_types.AtomicOrdering.SeqCst => "seq_cst"
    }
}

fn append_atomic_compare_exchange(mut out: String): Unit {
    let success_orders = [mettle_types.AtomicOrdering.Relaxed, mettle_types.AtomicOrdering.Release,
        mettle_types.AtomicOrdering.Acquire, mettle_types.AtomicOrdering.AcqRel, mettle_types.AtomicOrdering.SeqCst]
    let failure_orders = [mettle_types.AtomicOrdering.Relaxed, mettle_types.AtomicOrdering.Acquire, mettle_types.AtomicOrdering.SeqCst]
    out.push_str("define private { i1, ptr, ptr } @mettle.atomic.compare_exchange(ptr %address, ptr %expected, ptr %desired, i32 %success, i32 %failure) uwtable {\nentry:\n")
    out.push_str("  %success.valid = icmp ult i32 %success, 5\n  %failure.valid = icmp ult i32 %failure, 5\n")
    out.push_str("  %valid = and i1 %success.valid, %failure.valid\n  br i1 %valid, label %dispatch, label %invalid\n")
    out.push_str("dispatch:\n  %row = mul i32 %success, 5\n  %key = add i32 %row, %failure\n  switch i32 %key, label %invalid [\n")
    for on_success in success_orders {
        for on_failure in failure_orders {
            let key = (on_success as u32) * 5u32 + (on_failure as u32)
            append_format(mut out, f"    i32 {key}, label %order{key}\n")
        }
    }
    out.push_str("  ]\n")
    for on_success in success_orders {
        for on_failure in failure_orders {
            let key = (on_success as u32) * 5u32 + (on_failure as u32)
            let joined = match (on_success, on_failure) {
                (_, mettle_types.AtomicOrdering.SeqCst) => mettle_types.AtomicOrdering.SeqCst,
                (mettle_types.AtomicOrdering.Relaxed, mettle_types.AtomicOrdering.Acquire) => mettle_types.AtomicOrdering.Acquire,
                (mettle_types.AtomicOrdering.Release, mettle_types.AtomicOrdering.Acquire) => mettle_types.AtomicOrdering.AcqRel,
                _ => on_success
            }
            let success_name = atomic_order_name(joined)
            let failure_name = atomic_order_name(on_failure)
            append_format(mut out, f"order{key}:\n  %pair{key} = cmpxchg ptr %address, ptr %expected, ptr %desired {success_name} {failure_name}, align 8\n  br label %done\n")
        }
    }
    out.push_str("done:\n  %pair = phi { ptr, i1 } ")
    var first = true
    for on_success in success_orders {
        for on_failure in failure_orders {
            if !first { out.push_str(", ") }
            first = false
            let key = (on_success as u32) * 5u32 + (on_failure as u32)
            append_format(mut out, f"[ %pair{key}, %order{key} ]")
        }
    }
    out.push_str("\n  %old = extractvalue { ptr, i1 } %pair, 0\n  %matched = extractvalue { ptr, i1 } %pair, 1\n")
    out.push_str("  %failed = xor i1 %matched, true\n  %tag = insertvalue { i1, ptr, ptr } poison, i1 %failed, 0\n")
    out.push_str("  %ok = insertvalue { i1, ptr, ptr } %tag, ptr %old, 1\n  %result = insertvalue { i1, ptr, ptr } %ok, ptr %old, 2\n")
    out.push_str("  ret { i1, ptr, ptr } %result\ninvalid:\n  call void @mettle_rt_panic(i32 1)\n  unreachable\n}\n\n")
}

pub fn emit_ir(read verified: VerifiedProgram, checks: OverflowChecks,
    read paths: List<List<u8>>, read sites: List<CallerSite>): String throws EmitError {
    let program = verified.program()
    var out = new()
    var callers = CallerArguments(sites.as_slice(), 0usize)
    out.push_str("%mettle.caller.location = type { ptr, i64, i64, i64 }\n")
    if !sites.is_empty() {
        for index in 0usize..paths.len() {
            let bytes = paths[index].as_slice()
            if bytes.is_empty() { continue }
            let length = bytes.len()
            append_format(mut out, f"@mettle.caller.file.{index} = private unnamed_addr constant [{length} x i8] ")
            append_byte_initializer(mut out, bytes)
        }
        for index in 0usize..sites.len() {
            let site = sites[index]
            let source = site.span.source as usize
            if source >= paths.len() || paths[source].is_empty() || site.line == 0usize || site.column == 0usize {
                throw EmitError.MissingCallerSite(site.span)
            }
            let length = paths[source].len()
            let line = site.line
            let column = site.column
            append_format(mut out, f"@mettle.caller.site.{index} = private unnamed_addr constant %mettle.caller.location {{ ptr @mettle.caller.file.{source}, i64 {length}, i64 {line}, i64 {column} }}\n")
        }
    }
    var can_panic = false
    var message_panic = false
    var has_overflow = false
    var has_drop_glue = false
    var has_frame = false
    var can_abort = false
    var imports = Set<List<u8>>()
    for module_ir in program.modules.as_slice() {
        for function in module_ir.functions.as_slice() {
            if !function.blocks.is_empty(), let present(symbol) = function.c_symbol.as_view() {
                let _ = imports.insert(symbol.name.as_slice().to_vec())
            }
        }
    }
    var cttz_widths = Set<u32>()
    var rotate_widths = Set<u32>()
    var float_casts = Set<(u32, u32)>()
    var repeat_types = Set<u32>()
    var array_copy = false
    var atomic_load = false
    var atomic_compare_exchange = false
    var cell_replacements = Set<(usize, usize)>()
    var opt_drops = Set<(u8, usize, usize)>()
    for index in 0usize..program.static_arrays.len() {
        append_array_global(mut out, index, program.static_arrays[index])
    }
    for index in 0usize..program.statics.len() {
        match program.statics[index].initializer {
            mettle_types.StaticInitializer.Scalar(scalar, bits) => {
                let ty = llvm_type(scalar)
                if scalar.is_float() {
                    append_format(mut out, f"@mettle.static.{index} = private constant {ty} ")
                    append_float_constant(mut out, scalar, bits)
                    out.push('\n')
                } else {
                    append_format(mut out, f"@mettle.static.{index} = private constant {ty} {bits}\n")
                }
            },
            mettle_types.StaticInitializer.AtomicNull(_) =>
                append_format(mut out, f"@mettle.static.{index} = private global ptr null, align 8\n"),
            mettle_types.StaticInitializer.EmptyOptionalCell(id) => {
                append_format(mut out, f"@mettle.static.{index} = private global ")
                append_data_type(mut out, program, DataType.Optional(mettle_types.CopyPayload.Product(id)))
                out.push_str(" zeroinitializer\n")
            },
        }
    }
    var identities = Set<(usize, usize, usize)>()
    for module_index in 0usize..program.modules.len() {
        for index in 0usize..program.modules[module_index].products.len() {
            let id = ProductId(module_index, index)
            let present(item) = mettle_ir.nominal_product(program, id) else { continue }
            if item.byte_tail { continue }
            append_product_type(mut out, id)
            out.push_str(" = type {")
            for member in 0usize..item.fields.len() {
                if member != 0usize { out.push_str(", ") }
                append_data_type(mut out, program, item.fields[member])
            }
            out.push_str("}\n")
        }
        for index in 0usize..program.modules[module_index].enumerations.len() {
            let id = EnumId(module_index, index)
            let present(item) = enumeration(program, id) else { continue }
            if item.variants.is_empty() { continue }
            append_enum_type(mut out, id)
            out.push_str(" = type {i32")
            for variant in item.variants.as_slice() {
                for field in variant.types.as_slice() {
                    out.push_str(", ")
                    append_data_type(mut out, program, field)
                }
            }
            out.push_str("}\n")
        }
    }
    var referenced_empty = Set<(usize, usize)>()
    var referenced_c_addr = Set<(usize, usize)>()
    for module_ir in program.modules.as_slice() {
        for function in module_ir.functions.as_slice() {
            if function.blocks.is_empty() { continue }
            for block in function.blocks.as_slice() {
                for instruction in block.instructions.as_slice() {
                    let addr_target: FunctionId? = match read instruction.operation {
                        Operation.FunctionAddress(id, _) => present(id),
                        Operation.Ext(ext) => if ext.kind == 23u8 { present(FunctionId(ext.mod_idx, ext.type_idx)) } else { none },
                        _ => none
                    }
                    if let present(id) = addr_target, let present(callee) = lookup_function(program, id), callee.c_symbol.is_present() {
                        let _ = referenced_c_addr.insert((id.module_index, id.index))
                    }
                    let target: FunctionId? = match read instruction.operation {
                        Operation.Call(id, _) | Operation.CallVariadic(id, _, _) | Operation.RawWitnessCall(id, _, _) | Operation.CaptureCall(id, _) | Operation.CallWithArrays(id, _, _) | Operation.FunctionAddress(id, _) => present(id),
                        Operation.Ext(ext) => if ext.kind == 23u8 { present(FunctionId(ext.mod_idx, ext.type_idx)) } else { none },
                        _ => none
                    }
                    if let present(id) = target, let present(callee) = lookup_function(program, id), callee.blocks.is_empty() && callee.c_symbol.is_none() {
                        let _ = referenced_empty.insert((id.module_index, id.index))
                    }
                }
                let term_target: FunctionId? = match read block.terminator {
                    Terminator.CallNever(id, _, _, _) | Terminator.Invoke(mettle_ir.InvokeTarget.Direct(id) | mettle_ir.InvokeTarget.DirectOwned(id, _, _), _, _, _, _) => present(id),
                    Terminator.Panic(_) => { message_panic = true; none },
                    _ => none
                }
                if let present(id) = term_target, let present(callee) = lookup_function(program, id), callee.blocks.is_empty() && callee.c_symbol.is_none() {
                    let _ = referenced_empty.insert((id.module_index, id.index))
                }
            }
        }
    }
    for module_index in 0usize..program.modules.len() {
        let module_ir = read program.modules[module_index]
        for index in 0usize..module_ir.functions.len() {
            let function = read module_ir.functions[index]
            if referenced_c_addr.contains((module_index, index)), let present(symbol) = function.c_symbol.as_view() {
                out.push_str("define internal ")
                append_c_result(mut out, program, function.result)
                append_format(mut out, f" @mettle.{module_index}.{index}(")
                let _ = append_native_parameters(mut out, program, function, true)
                out.push_str(") uwtable {\nentry:\n")
                let is_void = function.result.is_scalar(Scalar.Unit) || function.result.is_scalar(Scalar.Never)
                if is_void { out.push_str("  call void ") }
                else {
                    out.push_str("  %r = call ")
                    append_c_result(mut out, program, function.result)
                    out.push_str(" ")
                }
                append_c_symbol(mut out, symbol.name)
                out.push_str("(")
                for pi in 0usize..function.parameters.len() {
                    if pi > 0usize { out.push_str(", ") }
                    append_c_parameter(mut out, program, function.parameters[pi])
                    append_format(mut out, f" %p{pi}")
                }
                out.push_str(")\n")
                if is_void { out.push_str("  ret void\n}\n\n") }
                else {
                    out.push_str("  ret ")
                    append_c_result(mut out, program, function.result)
                    out.push_str(" %r\n}\n\n")
                }
            }
            if function.blocks.is_empty() {
                if let present(symbol) = function.c_symbol.as_view(), imports.insert(symbol.name.as_slice().to_vec()) {
                    append_c_declaration(mut out, program, function, symbol)
                } else if function.c_symbol.is_none() && referenced_empty.contains((module_index, index)) {
                    let _ = append_definition(mut out, program, FunctionId(module_index, index), function, false)
                    out.push_str(") uwtable {\nentry:\n  call void @mettle_rt_panic(i32 1)\n  unreachable\n}\n\n")
                    can_panic = true
                }
                continue
            }
            has_frame = has_frame || !function.owned.is_empty()
            let (panics, overflow_ops, aborts) = try append_function(mut out, program, FunctionId(module_index, index),
                function, checks, mut callers, mut cttz_widths, mut rotate_widths, mut float_casts, mut identities, mut repeat_types, mut array_copy,
                mut atomic_load, mut atomic_compare_exchange, mut cell_replacements, mut opt_drops)
            can_panic = can_panic || panics
            has_overflow = has_overflow || overflow_ops
            can_abort = can_abort || aborts
        }
    }
    for owner in 0usize..program.modules.len() {
        let products = read program.modules[owner].products
        for index in 0usize..products.len() {
            let id = ProductId(owner, index)
            if let present(item) = nominal_product(program, id), !item.copyable && !item.byte_tail {
                has_drop_glue = true
                append_product_drop(mut out, program, id, item)
                if cell_replacements.contains((owner, index)) { append_cell_replace(mut out, program, id) }
                if opt_drops.contains((0u8, owner, index)) {
                    append_format(mut out, f"define internal void @mettle.drop.opt.product.{owner}.{index}(ptr %object, i32 %unwinding) uwtable {{\nentry:\n")
                    append_optional_drop(mut out, program, mettle_types.CopyPayload.Product(id), 0usize)
                    out.push_str("done:\n  ret void\n}\n\n")
                }
            }
        }
    }
    for owner in 0usize..program.modules.len() {
        let enumerations = read program.modules[owner].enumerations
        for index in 0usize..enumerations.len() {
            if let present(item) = enumerations[index].as_view(), !item.copyable {
                has_drop_glue = true
                let eid = EnumId(owner, index)
                append_enum_drop(mut out, program, eid)
                if opt_drops.contains((1u8, owner, index)) {
                    append_format(mut out, f"define internal void @mettle.drop.opt.enum.{owner}.{index}(ptr %object, i32 %unwinding) uwtable {{\nentry:\n")
                    append_optional_drop(mut out, program, mettle_types.CopyPayload.Enumeration(eid), 0usize)
                    out.push_str("done:\n  ret void\n}\n\n")
                }
            }
        }
    }
    if has_drop_glue { out.push_str("declare void @mettle_rt_cleanup(ptr, ptr, i32)\n") }
    if !cell_replacements.is_empty() { out.push_str("declare void @mettle_rt_replace(ptr, ptr, ptr)\n") }
    if array_copy { out.push_str("declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1 immarg)\n") }
    if has_frame {
        out.push_str("declare i32 @__gxx_personality_v0(...)\n")
        out.push_str("declare void @mettle_rt_unwind_begin() nounwind\n")
        out.push_str("declare void @mettle_rt_unwind_end() nounwind\n")
    }
    if atomic_load {
        can_panic = true
        out.push_str("define private ptr @mettle.atomic.load(ptr %address, i32 %order) uwtable {\nentry:\n")
        out.push_str("  switch i32 %order, label %invalid [i32 0, label %relaxed i32 2, label %acquire i32 4, label %seqcst]\n")
        out.push_str("relaxed:\n  %r = load atomic ptr, ptr %address monotonic, align 8\n  ret ptr %r\n")
        out.push_str("acquire:\n  %a = load atomic ptr, ptr %address acquire, align 8\n  ret ptr %a\n")
        out.push_str("seqcst:\n  %s = load atomic ptr, ptr %address seq_cst, align 8\n  ret ptr %s\n")
        out.push_str("invalid:\n  call void @mettle_rt_panic(i32 1)\n  unreachable\n}\n\n")
    }
    if atomic_compare_exchange {
        can_panic = true
        append_atomic_compare_exchange(mut out)
    }
    if can_abort { out.push_str("declare void @llvm.trap()\n\n") }
    if has_overflow || (can_panic && (if let OverflowChecks.On = checks { true } else { false })) {
        for scalar in [Scalar.I8, Scalar.I16, Scalar.I32, Scalar.I64, Scalar.I128, Scalar.U8, Scalar.U16, Scalar.U32, Scalar.U64, Scalar.U128] {
            let ty = llvm_type(scalar)
            let sign = if scalar.is_signed() { "s" } else { "u" }
            for opcode in ["add", "sub", "mul"] {
                append_format(mut out, f"declare {{ {ty}, i1 }} @llvm.{sign}{opcode}.with.overflow.{ty}({ty}, {ty})\n")
            }
        }
    }
    if can_panic {
        out.push_str("declare void @mettle_rt_panic(i32) noreturn\n")
    }
    if message_panic {
        out.push_str("declare void @mettle_rt_panic_message(ptr, i64, ptr, i64, i64, i64) noreturn\n")
    }
    let present(entry) = program.entry else { return take out }
    let module_index = entry.module_index
    let function_index = entry.index
    let present(entry_function) = lookup_function(program, entry) else { return take out }
    var argument = new()
    if entry_function.track_caller {
        argument.push_str("ptr ")
        try callers.append(mut argument, entry_function.span, false)
    }
    let operand = argument.as_text()
    if can_panic || message_panic || has_frame {
        out.push_str("declare i32 @mettle_rt_main(ptr, ptr)\n\n")
        out.push_str("define internal void @mettle.entry(ptr %slot) uwtable {\nentry:\n")
        append_format(mut out, f"  %result = call i32 @mettle.{module_index}.{function_index}({operand})\n")
        out.push_str("  store i32 %result, ptr %slot\n  ret void\n}\n\n")
        out.push_str("define i32 @main() uwtable {\nentry:\n  %slot = alloca i32\n")
        out.push_str("  store i32 0, ptr %slot\n  %status = call i32 @mettle_rt_main(ptr %slot, ptr @mettle.entry)\n")
        out.push_str("  %result = load i32, ptr %slot\n  %failed = icmp ne i32 %status, 0\n")
        out.push_str("  %exit = select i1 %failed, i32 %status, i32 %result\n  ret i32 %exit\n}\n")
    } else {
        out.push_str("define i32 @main() {\nentry:\n")
        append_format(mut out, f"  %result = call i32 @mettle.{module_index}.{function_index}({operand})\n")
        out.push_str("  ret i32 %result\n}\n")
    }
    out
}
