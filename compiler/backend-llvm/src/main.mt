import alloc.hash_map.Set
import alloc.string.{ String, new }
import alloc.vec.{ List, with_capacity }
import core.fmt.Message
import mettle_foundation.Span
import mettle_ir.{ ArrayArgument, Assembly, Arithmetic, Bitwise, Block, Comparison, ExtOp, Function, FunctionId, Operation, Program,
    Shift, Terminator, VerifiedProgram, enumeration, product }
import mettle_types.{ AssemblyOperand, AssemblyPiece, DataType, EnumId, InlineHint, ProductId, Scalar, ScalarArray, TypeIdentity }

module link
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
            Terminator.Return(_) | Terminator.Raise(_) | Terminator.Abort | Terminator.CallNever(_, _, _, _) => {},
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

copy type Incoming { block: usize; alternate: bool }
type BlockInfo { base: usize; last_guard: usize?; incoming: List<Incoming>; reachable: bool }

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
            Operation.SliceIndex(_, _, _, _, true) => { return true },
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
                } else {
                    return DataType.Scalar(Scalar.Unit)
                }
            },
            Operation.Parameter(p) => { return if p < function.parameters.len() { function.parameters[p] } else { DataType.Scalar(Scalar.Unit) } },
            Operation.Integer(s, _) | Operation.Float(s, _) | Operation.Arithmetic(_, s, _, _) | Operation.WrappingSub(s, _, _) | Operation.WrappingAdd(s, _, _) | Operation.WrappingMul(s, _, _) | Operation.RotateRight(s, _, _) | Operation.Bitwise(_, s, _, _) | Operation.Shift(_, s, _, _, _) | Operation.Negate(s, _) | Operation.Cast(_, s, _) | Operation.PointerReadUnaligned(s, _) => { return DataType.Scalar(s) },
            Operation.Boolean(_) | Operation.Compare(_, _, _, _) | Operation.EnumTest(_, _, _) | Operation.PointerEqual(_, _, _) => { return DataType.Scalar(Scalar.Bool) },
            Operation.TrailingZeros(_, _) => { return DataType.Scalar(Scalar.U32) },
            Operation.TypeIdentity(_) | Operation.SliceLength(_) => { return DataType.Scalar(Scalar.Usize) },
            Operation.AtomicOrder(_) => { return DataType.AtomicOrdering },
            Operation.EnumVariant(id, _) | Operation.ConstructVariant(id, _, _) => { return DataType.Enumeration(id) },
            Operation.Construct(id, _) | Operation.CallerLocation(id) | Operation.ByteParts(id, _) => { return DataType.Product(id) },
            Operation.ConstructStorage(id, _) => { return DataType.ProductPlace(id) },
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
                match pt.pointee {
                    mettle_types.Pointee.Scalar(s) => DataType.Scalar(s),
                    mettle_types.Pointee.Product(p) => DataType.Product(p),
                    mettle_types.Pointee.Enumeration(e) => DataType.Enumeration(e)
                }
            } else { dt }
        },
        _ => DataType.Scalar(Scalar.U8)
    }
}

fn plan_blocks(read function: Function, checks: OverflowChecks): (List<BlockInfo>, bool, bool) {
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
            Terminator.Return(_) | Terminator.Raise(_) | Terminator.Abort | Terminator.CallNever(_, _, _, _) => {},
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
    alternate: bool, index: usize, target_count: usize, expected: DataType): Unit {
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
        } else if product_to_fat_ptr_kind(program, function, block, expected, s).is_present() {
            let alt = alternate as u32
            append_format(mut out, f"%edge.fat.{source}.{alt}.{index}")
        } else {
            append_value(mut out, value_at(block, source, base, s))
        }
    }
    else { out.push_str("zeroinitializer") }
}

fn append_edge_derefs(mut out: String, read program: Program, read function: Function, read block: Block,
    block_id: usize, base: usize, read edge: mettle_ir.Edge, alternate: bool, prefix_count: usize): Unit {
    if edge.block >= function.blocks.len() { return }
    let target_params = read function.blocks[edge.block].parameters
    let alt = alternate as u32
    for arg_idx in 0usize..edge.arguments.len() {
        let param_idx = prefix_count + arg_idx
        if param_idx >= target_params.len() { break }
        let expected = target_params[param_idx]
        if expected.is_scalar(Scalar.Unit) { continue }
        let slot = edge.arguments[arg_idx]
        if needs_place_deref(program, function, block, expected, slot) {
            append_format(mut out, f"  %edge.deref.{block_id}.{alt}.{param_idx} = load ")
            append_data_type(mut out, program, expected)
            out.push_str(", ptr ")
            append_value(mut out, value_at(block, block_id, base, slot))
            out.push('\n')
        } else if needs_place_spill(program, function, block, expected, slot) {
            if underlying_place_value(program, function, block, block_id, base, slot).is_none() {
                let actual_ty = slot_data_type(program, function, block, slot)
                append_format(mut out, f"  %edge.spill.{block_id}.{alt}.{param_idx} = alloca ")
                append_data_type(mut out, program, actual_ty)
                out.push_str("\n  store ")
                append_data_type(mut out, program, actual_ty)
                out.push_str(" ")
                append_value(mut out, value_at(block, block_id, base, slot))
                append_format(mut out, f", ptr %edge.spill.{block_id}.{alt}.{param_idx}\n")
            }
        } else if let present(conv) = product_to_fat_ptr_kind(program, function, block, expected, slot) {
            var tag = new()
            append_format(mut tag, f"edge.fat.{block_id}.{alt}.{param_idx}")
            append_product_to_fat_ptr(mut out, program, conv, value_at(block, block_id, base, slot), tag.as_text())
        }
    }
}

fn append_terminator_edge_derefs(mut out: String, read program: Program, read function: Function, read block: Block,
    block_id: usize, base: usize): Unit {
    match read block.terminator {
        Terminator.Jump(edge) => append_edge_derefs(mut out, program, function, block, block_id, base, edge, false, 0usize),
        Terminator.Branch(_, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) | Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.SwitchOwnedOutcome(_, _, _, _, yes, no) | Terminator.SwitchOptional(_, _, yes, no) => {
            append_edge_derefs(mut out, program, function, block, block_id, base, yes, false, 0usize)
            append_edge_derefs(mut out, program, function, block, block_id, base, no, true, 0usize)
        },
        Terminator.BranchReadVariant(_, _, _, yes, no) | Terminator.BranchOptionalCell(_, _, yes, no) => {
            let fields = if yes.block < function.blocks.len() {
                let target_count = function.blocks[yes.block].parameters.len()
                if target_count >= yes.arguments.len() { target_count - yes.arguments.len() } else { 0usize }
            } else { 0usize }
            append_edge_derefs(mut out, program, function, block, block_id, base, yes, false, fields)
            append_edge_derefs(mut out, program, function, block, block_id, base, no, true, 0usize)
        },
        Terminator.Invoke(_, _, succeeded, failed, _) => {
            if let present(edge) = succeeded.as_view() {
                append_edge_derefs(mut out, program, function, block, block_id, base, edge, false, 0usize)
            }
            append_edge_derefs(mut out, program, function, block, block_id, base, failed, true, 0usize)
        },
        _ => {}
    }
}

fn append_phis(mut out: String, read program: Program, read function: Function, read blocks: List<BlockInfo>,
    block_id: usize): Unit {
    let info = read blocks[block_id]
    if info.incoming.is_empty() { return }
    let block = read function.blocks[block_id]
    for index in 0usize..block.parameters.len() {
        let value_type = block.parameters[index]
        if let DataType.Scalar(Scalar.Unit) = value_type { continue }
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
            append_incoming_value(mut out, program, function, predecessor, source, plan.base, incoming.alternate, index, block.parameters.len(), value_type)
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

fn append_frame_type(mut out: String, id: FunctionId): Unit {
    let owner = id.module_index
    let index = id.index
    append_format(mut out, f"%mettle.frame.{owner}.{index}")
}

fn append_drop_address(mut out: String, ty: DataType, guarded: bool): Unit {
    let (owner, index, family) = match ty {
        DataType.Product(id) | DataType.ProductPlace(id) => (id.module_index, id.index, "product"),
        DataType.Enumeration(id) => (id.module_index, id.index, "enum"),
        _ => core.panic.panic("missing verified owned aggregate"),
    }
    if guarded { append_format(mut out, f"@mettle.drop.live.{family}.{owner}.{index}") }
    else { append_format(mut out, f"@mettle.drop.{family}.{owner}.{index}") }
}

fn append_root_addresses(mut out: String, id: FunctionId, read function: Function): Unit {
    for root in 0usize..function.owned.len() {
        append_format(mut out, f"  %root{root} = getelementptr ")
        append_frame_type(mut out, id)
        append_format(mut out, f", ptr %frame, i32 0, i32 {root}, i32 0\n  %live{root} = getelementptr ")
        append_frame_type(mut out, id)
        append_format(mut out, f", ptr %frame, i32 0, i32 {root}, i32 1\n")
    }
}

fn append_tagged_drop_address(mut out: String, id: FunctionId, root: usize): Unit {
    let owner = id.module_index
    let index = id.index
    append_format(mut out, f"@mettle.drop.live.tagged.{owner}.{index}.{root}")
}

fn append_optional_drop(mut out: String, read program: Program, payload: mettle_types.CopyPayload, field: usize): Unit {
    if !mettle_ir.is_owned(program, payload.value_type()) {
        out.push_str("  br label %done\n")
        return
    }
    append_format(mut out, f"  %tag.{field} = load i32, ptr ")
    if field == 0usize { out.push_str("%object") } else { append_format(mut out, f"%payload.{field}") }
    append_format(mut out, f"\n  %present.{field} = icmp eq i32 %tag.{field}, 1\n  br i1 %present.{field}, label %drop.{field}, label %done\ndrop.{field}:\n  %member.{field} = getelementptr ")
    append_data_type(mut out, program, DataType.Optional(payload))
    out.push_str(", ptr ")
    if field == 0usize { out.push_str("%object") } else { append_format(mut out, f"%payload.{field}") }
    out.push_str(", i32 0, i32 1\n  call void ")
    append_drop_address(mut out, payload.value_type(), false)
    append_format(mut out, f"(ptr %member.{field}, i32 %unwinding)\n  br label %done\n")
}

fn append_outcome_drop(mut out: String, read program: Program, outcome: mettle_types.OutcomeType): Unit {
    out.push_str("  %failed = load i1, ptr %object\n")
    let ok = outcome.ok.value_type()
    let err = outcome.err.value_type()
    let drop_ok = mettle_ir.is_owned(program, ok)
    let drop_err = mettle_ir.is_owned(program, err)
    let ok_label = if drop_ok { "success" } else { "done" }
    let err_label = if drop_err { "failure" } else { "done" }
    append_format(mut out, f"  br i1 %failed, label %{err_label}, label %{ok_label}\n")
    for arm in 0usize..2usize {
        if !(if arm == 0usize { drop_ok } else { drop_err }) { continue }
        let arm_label = if arm == 0usize { ok_label } else { err_label }
        let field = arm + 1usize
        append_format(mut out, f"{arm_label}:\n  %payload.{field} = getelementptr ")
        append_data_type(mut out, program, DataType.Outcome(outcome))
        append_format(mut out, f", ptr %object, i32 0, i32 {field}\n")
        let payload = if arm == 0usize { ok } else { err }
        if let DataType.Optional(inner) = payload { append_optional_drop(mut out, program, inner, field) }
        else {
            out.push_str("  call void ")
            append_drop_address(mut out, payload, false)
            append_format(mut out, f"(ptr %payload.{field}, i32 %unwinding)\n  br label %done\n")
        }
    }
}

fn append_tagged_root_drop(mut out: String, read program: Program, id: FunctionId, root: usize, ty: DataType): Unit {
    out.push_str("define internal void ")
    append_tagged_drop_address(mut out, id, root)
    out.push_str("(ptr %object, ptr %live, i32 %unwinding) uwtable {\nentry:\n")
    out.push_str("  %active = load i1, ptr %live\n  br i1 %active, label %dispatch, label %done\ndispatch:\n  store i1 false, ptr %live\n")
    match ty {
        DataType.Optional(payload) => append_optional_drop(mut out, program, payload, 0usize),
        DataType.Outcome(outcome) => append_outcome_drop(mut out, program, outcome),
        _ => core.panic.panic("missing verified tagged owner")
    }
    out.push_str("done:\n  ret void\n}\n\n")
}

fn append_root_drop(mut out: String, read program: Program, id: FunctionId, ty: DataType, root: usize, unwinding: bool): Unit {
    if !mettle_ir.is_owned(program, ty) {
        append_format(mut out, f"  store i1 false, ptr %live{root}\n")
        return
    }
    out.push_str("  call void ")
    if let DataType.Outcome(_) | DataType.Optional(_) = ty { append_tagged_drop_address(mut out, id, root) }
    else { append_drop_address(mut out, ty, true) }
    let mode = unwinding as u32
    append_format(mut out, f"(ptr %root{root}, ptr %live{root}, i32 {mode})\n")
}

fn append_cell_replace(mut out: String, read program: Program, id: ProductId): Unit {
    let owner = id.module_index
    let index = id.index
    let optional = DataType.Optional(mettle_types.CopyPayload.Product(id))
    append_format(mut out, f"define internal void @mettle.cell.replace.{owner}.{index}(ptr %dst, ptr %src, ptr %live) uwtable {{\nentry:\n")
    out.push_str("  %ctx = alloca { ptr, ptr, ptr, i1 }\n  store ptr %dst, ptr %ctx\n")
    out.push_str("  %source = getelementptr { ptr, ptr, ptr, i1 }, ptr %ctx, i32 0, i32 1\n  store ptr %src, ptr %source\n")
    out.push_str("  %flag = getelementptr { ptr, ptr, ptr, i1 }, ptr %ctx, i32 0, i32 2\n  store ptr %live, ptr %flag\n")
    out.push_str("  %old = getelementptr { ptr, ptr, ptr, i1 }, ptr %ctx, i32 0, i32 3\n")
    out.push_str("  %tag = load i32, ptr %dst\n  %active = icmp eq i32 %tag, 1\n  store i1 %active, ptr %old\n")
    append_format(mut out, f"  call void @mettle_rt_replace(ptr %ctx, ptr @mettle.cell.drop.{owner}.{index}, ptr @mettle.cell.install.{owner}.{index})\n  ret void\n}}\n\n")

    append_format(mut out, f"define internal void @mettle.cell.drop.{owner}.{index}(ptr %ctx, i32 %unwinding) uwtable {{\nentry:\n")
    out.push_str("  %old = getelementptr { ptr, ptr, ptr, i1 }, ptr %ctx, i32 0, i32 3\n")
    out.push_str("  %active = load i1, ptr %old\n  br i1 %active, label %drop, label %done\ndrop:\n")
    out.push_str("  store i1 false, ptr %old\n  %dst = load ptr, ptr %ctx\n  %payload = getelementptr ")
    append_data_type(mut out, program, optional)
    out.push_str(", ptr %dst, i32 0, i32 1\n  call void ")
    append_drop_address(mut out, DataType.Product(id), false)
    out.push_str("(ptr %payload, i32 %unwinding)\n  br label %done\ndone:\n  ret void\n}\n\n")

    append_format(mut out, f"define internal void @mettle.cell.install.{owner}.{index}(ptr %ctx) nounwind {{\nentry:\n")
    out.push_str("  %dst = load ptr, ptr %ctx\n  %source = getelementptr { ptr, ptr, ptr, i1 }, ptr %ctx, i32 0, i32 1\n")
    out.push_str("  %src = load ptr, ptr %source\n  %tag = load i32, ptr %src\n  %active = icmp eq i32 %tag, 1\n")
    out.push_str("  br i1 %active, label %move, label %publish\nmove:\n  %from = getelementptr ")
    append_data_type(mut out, program, optional)
    out.push_str(", ptr %src, i32 0, i32 1\n  %into = getelementptr ")
    append_data_type(mut out, program, optional)
    out.push_str(", ptr %dst, i32 0, i32 1\n  %payload = load ")
    append_product_type(mut out, id)
    out.push_str(", ptr %from\n  store ")
    append_product_type(mut out, id)
    out.push_str(" %payload, ptr %into\n  br label %publish\npublish:\n  store i32 %tag, ptr %dst\n")
    out.push_str("  %flag = getelementptr { ptr, ptr, ptr, i1 }, ptr %ctx, i32 0, i32 2\n")
    out.push_str("  %live = load ptr, ptr %flag\n  store i1 false, ptr %live\n  ret void\n}\n\n")
}

fn append_owned_wrapper(mut out: String, read program: Program, id: FunctionId, read function: Function): Unit {
    let owner = id.module_index
    let index = id.index
    for root in 0usize..function.owned.len() {
        let ty = function.owned[root].value_type
        if mettle_ir.is_owned(program, ty), let DataType.Outcome(_) | DataType.Optional(_) = ty {
            append_tagged_root_drop(mut out, program, id, root, ty)
        }
    }
    append_frame_type(mut out, id)
    out.push_str(" = type { ")
    for root in 0usize..function.owned.len() {
        if root != 0usize { out.push_str(", ") }
        out.push_str("{ ")
        append_data_type(mut out, program, function.owned[root].value_type)
        out.push_str(", i1 }")
    }
    out.push_str(" }\n")
    append_definition(mut out, program, id, function, false)
    out.push_str(") uwtable personality ptr @__gxx_personality_v0 {\nentry:\n  %frame = alloca ")
    append_frame_type(mut out, id)
    out.push_str("\n")
    append_root_addresses(mut out, id, function)
    for root in 0usize..function.owned.len() {
        let descriptor = function.owned[root]
        if let present(parameter) = descriptor.parameter {
            out.push_str("  store ")
            append_data_type(mut out, program, descriptor.value_type)
            append_format(mut out, f" %p{parameter}, ptr %root{root}\n  store i1 true, ptr %live{root}\n")
        } else { append_format(mut out, f"  store i1 false, ptr %live{root}\n") }
    }
    let never = function.result.is_scalar(Scalar.Never) && function.error.is_none()
    let returns_value = ((!function.result.is_scalar(Scalar.Unit) && !never) || function.error.is_present()) &&
        function.constructed_result().is_none()
    if returns_value { out.push_str("  %result = invoke ") } else { out.push_str("  invoke ") }
    append_function_result_type(mut out, program, function)
    append_format(mut out, f" @mettle.body.{owner}.{index}(")
    if !append_native_parameters(mut out, program, function) { out.push_str(", ") }
    out.push_str("ptr %frame) to label %done unwind label %unwind\ndone:\n")
    if never { out.push_str("  unreachable") } else {
        out.push_str("  ret ")
        append_function_result_type(mut out, program, function)
        if returns_value { out.push_str(" %result") }
    }
    out.push_str("\nunwind:\n  %exception = landingpad { ptr, i32 } cleanup\n  call void @mettle_rt_unwind_begin()\n")
    var root = function.owned.len()
    while root > 0usize {
        root -= 1usize
        append_root_drop(mut out, program, id, function.owned[root].value_type, root, true)
    }
    out.push_str("  call void @mettle_rt_unwind_end()\n  resume { ptr, i32 } %exception\n}\n\n")
}

fn append_guarded_drop(mut out: String, ty: DataType): Unit {
    out.push_str("define internal void ")
    append_drop_address(mut out, ty, true)
    out.push_str("(ptr %object, ptr %live, i32 %unwinding) uwtable {\nentry:\n  %active = load i1, ptr %live\n")
    out.push_str("  br i1 %active, label %drop, label %done\ndrop:\n  store i1 false, ptr %live\n  call void ")
    append_drop_address(mut out, ty, false)
    out.push_str("(ptr %object, i32 %unwinding)\n  br label %done\ndone:\n  ret void\n}\n\n")
}

fn append_product_drop(mut out: String, read program: Program, id: ProductId, read item: mettle_ir.Product): Unit {
    let owner = id.module_index
    let index = id.index
    var fields = List<(usize, DataType)>()
    for member in 0usize..item.fields.len() {
        let value = item.fields[member]
        if mettle_ir.is_owned(program, value) { fields.push((member, value)) }
    }
    for (field, child) in fields.as_slice() {
        if let DataType.Outcome(outcome) = child {
            append_format(mut out, f"define internal void @mettle.drop.product.field.{owner}.{index}.{field}(ptr %object, i32 %unwinding) uwtable {{\nentry:\n")
            append_outcome_drop(mut out, program, outcome)
            out.push_str("done:\n  ret void\n}\n\n")
        } else if let DataType.Optional(payload) = child {
            append_format(mut out, f"define internal void @mettle.drop.product.field.{owner}.{index}.{field}(ptr %object, i32 %unwinding) uwtable {{\nentry:\n")
            append_optional_drop(mut out, program, payload, 0usize)
            out.push_str("done:\n  ret void\n}\n\n")
        }
    }
    append_guarded_drop(mut out, DataType.Product(id))
    out.push_str("define internal void ")
    append_drop_address(mut out, DataType.Product(id), false)
    out.push_str("(ptr %object, i32 %unwinding) uwtable {\nentry:\n")
    if fields.is_empty() && item.destructor.is_none() {
        out.push_str("  ret void\n}\n\n")
        return
    }
    out.push_str("  %context = alloca { ptr, i32 }\n  store ptr %object, ptr %context\n")
    out.push_str("  %state = getelementptr { ptr, i32 }, ptr %context, i32 0, i32 1\n  store i32 0, ptr %state\n")
    append_format(mut out, f"  call void @mettle_rt_cleanup(ptr %context, ptr @mettle.drop.steps.{owner}.{index}, i32 %unwinding)\n")
    out.push_str("  ret void\n}\n\n")
    append_format(mut out, f"define internal void @mettle.drop.steps.{owner}.{index}(ptr %context, i32 %unwinding) uwtable ")
    out.push_str("{\nentry:\n  %object = load ptr, ptr %context\n  %state = getelementptr { ptr, i32 }, ptr %context, i32 0, i32 1\n")
    out.push_str("  %next = load i32, ptr %state\n  switch i32 %next, label %done [\n")
    let first = item.destructor.is_present() as usize
    let count = fields.len() + first
    for step in 0usize..count { append_format(mut out, f"    i32 {step}, label %drop{step}\n") }
    out.push_str("  ]\n")
    for step in 0usize..count {
        let next = step + 1usize
        append_format(mut out, f"drop{step}:\n  store i32 {next}, ptr %state\n")
        if step < first {
            if let present(destructor) = item.destructor, let present(destructor_fn) = lookup_function(program, destructor) {
                let module_index = destructor.module_index
                let function_index = destructor.index
                if !destructor_fn.blocks.is_empty() {
                    append_format(mut out, f"  call void @mettle.{module_index}.{function_index}(ptr %object)\n")
                }
            }
        } else {
            let (field, child) = fields[step - first]
            out.push_str("  %field")
            append_format(mut out, f"{field} = getelementptr ")
            append_product_type(mut out, id)
            append_format(mut out, f", ptr %object, i32 0, i32 {field}\n  call void ")
            if let DataType.Outcome(_) | DataType.Optional(_) = child {
                append_format(mut out, f"@mettle.drop.product.field.{owner}.{index}.{field}")
            } else { append_drop_address(mut out, child, false) }
            append_format(mut out, f"(ptr %field{field}, i32 %unwinding)\n")
        }
        if next < count { append_format(mut out, f"  br label %drop{next}\n") }
        else { out.push_str("  br label %done\n") }
    }
    out.push_str("done:\n  ret void\n}\n\n")
}

fn append_enum_drop(mut out: String, read program: Program, id: EnumId): Unit {
    let owner = id.module_index
    let index = id.index
    let ty = DataType.Enumeration(id)
    let present(item) = enumeration(program, id) else { return }
    for ordinal in 0usize..item.variants.len() {
        let variant = read item.variants[ordinal]
        for offset in 0usize..variant.types.len() {
            let child = variant.types[offset]
            if !mettle_ir.is_owned(program, child) { continue }
            let field = variant.first + offset
            if let DataType.Outcome(outcome) = child {
                append_format(mut out, f"define internal void @mettle.drop.enum.field.{owner}.{index}.{field}(ptr %object, i32 %unwinding) uwtable {{\nentry:\n")
                append_outcome_drop(mut out, program, outcome)
                out.push_str("done:\n  ret void\n}\n\n")
            } else if let DataType.Optional(payload) = child {
                append_format(mut out, f"define internal void @mettle.drop.enum.field.{owner}.{index}.{field}(ptr %object, i32 %unwinding) uwtable {{\nentry:\n")
                append_optional_drop(mut out, program, payload, 0usize)
                out.push_str("done:\n  ret void\n}\n\n")
            }
        }
    }
    append_guarded_drop(mut out, ty)
    out.push_str("define internal void ")
    append_drop_address(mut out, ty, false)
    out.push_str("(ptr %object, i32 %unwinding) uwtable {\nentry:\n")
    out.push_str("  %context = alloca { ptr, i32 }\n  store ptr %object, ptr %context\n")
    out.push_str("  %state = getelementptr { ptr, i32 }, ptr %context, i32 0, i32 1\n  store i32 0, ptr %state\n")
    append_format(mut out, f"  call void @mettle_rt_cleanup(ptr %context, ptr @mettle.drop.enum.steps.{owner}.{index}, i32 %unwinding)\n")
    out.push_str("  ret void\n}\n\n")
    append_format(mut out, f"define internal void @mettle.drop.enum.steps.{owner}.{index}(ptr %context, i32 %unwinding) uwtable ")
    out.push_str("{\nentry:\n  %object = load ptr, ptr %context\n  %state = getelementptr { ptr, i32 }, ptr %context, i32 0, i32 1\n")
    out.push_str("  %next = load i32, ptr %state\n  %tag = load i32, ptr %object\n  switch i32 %tag, label %done [\n")
    var active = List<usize>()
    for ordinal in 0usize..item.variants.len() {
        for ty in item.variants[ordinal].types.as_slice() {
            if mettle_ir.is_owned(program, ty) {
                let variant = ordinal
                active.push(variant)
                append_format(mut out, f"    i32 {ordinal}, label %variant{ordinal}\n")
                break
            }
        }
    }
    out.push_str("  ]\n")
    for ordinal in active.as_slice() {
        let variant = read item.variants[ordinal]
        var fields = List<usize>()
        for offset in 0usize..variant.types.len() {
            if mettle_ir.is_owned(program, variant.types[offset]) { fields.push(offset) }
        }
        append_format(mut out, f"variant{ordinal}:\n  switch i32 %next, label %done [\n")
        for step in 0usize..fields.len() { append_format(mut out, f"    i32 {step}, label %drop{ordinal}.{step}\n") }
        out.push_str("  ]\n")
        for step in 0usize..fields.len() {
            let next = step + 1usize
            let offset = fields[step]
            let field = variant.first + offset
            append_format(mut out, f"drop{ordinal}.{step}:\n  store i32 {next}, ptr %state\n  %field{field} = getelementptr ")
            append_enum_type(mut out, id)
            append_format(mut out, f", ptr %object, i32 0, i32 {field}\n  call void ")
            let child = variant.types[offset]
            if let DataType.Outcome(_) | DataType.Optional(_) = child {
                append_format(mut out, f"@mettle.drop.enum.field.{owner}.{index}.{field}")
            } else { append_drop_address(mut out, child, false) }
            append_format(mut out, f"(ptr %field{field}, i32 %unwinding)\n")
            if next < fields.len() { append_format(mut out, f"  br label %drop{ordinal}.{next}\n") }
            else { out.push_str("  br label %done\n") }
        }
    }
    out.push_str("done:\n  ret void\n}\n\n")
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
        try append_block(mut out, program, id, function, block, block_id, info.base, checks, mut callers)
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

fn c_extension(scalar: Scalar): read Text from static {
    let width = scalar.integer_width()
    if scalar.is(Scalar.Bool) || ((width == 8u32 || width == 16u32) && !scalar.is_signed()) { "zeroext" }
    else if width == 8u32 || width == 16u32 { "signext" }
    else { "" }
}

fn append_c_result(mut out: String, read program: Program, value_type: DataType): Unit {
    if let present(scalar) = value_type.scalar() {
        let extension = c_extension(scalar)
        if !extension.is_empty() { out.push_str(extension); out.push_str(" ") }
    }
    append_result_type(mut out, program, value_type)
}

fn append_c_parameter(mut out: String, read program: Program, value_type: DataType): Unit {
    append_data_type(mut out, program, value_type)
    if let present(scalar) = value_type.scalar() {
        let extension = c_extension(scalar)
        if !extension.is_empty() { out.push_str(" "); out.push_str(extension) }
    }
}

fn append_c_symbol(mut out: String, read symbol: List<u8>): Unit {
    out.push_str("@")
    out.push_str(core.text.from_utf8(symbol.as_slice()).or_panic())
}

fn append_definition(mut out: String, read program: Program, id: FunctionId, read function: Function,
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
    if frame_body { append_format(mut out, f" @mettle.body.{owner}.{index}(") }
    else { append_format(mut out, f" @mettle.{owner}.{index}(") }
    append_native_parameters(mut out, program, function)
}

fn append_c_formals(mut out: String, read program: Program, read function: Function, variadic: bool,
    declaration: bool): Unit {
    out.push_str("(")
    var first = true
    for parameter in function.parameters.as_slice() {
        if parameter.is_scalar(Scalar.Unit) { continue }
        if !first { out.push_str(", ") }
        first = false
        if declaration { append_c_parameter(mut out, program, parameter) }
        else { append_data_type(mut out, program, parameter) }
    }
    if variadic {
        if !first { out.push_str(", ") }
        out.push_str("...")
    }
    out.push_str(")")
}

fn append_c_declaration(mut out: String, read program: Program, read function: Function, read symbol: mettle_types.CSymbol): Unit {
    out.push_str("declare ")
    append_c_result(mut out, program, function.result)
    out.push_str(" ")
    append_c_symbol(mut out, symbol.name)
    append_c_formals(mut out, program, function, symbol.variadic, true)
    if function.result.is_scalar(Scalar.Never) { out.push_str(" noreturn") }
    out.push_str("\n")
}

fn append_product_array_type(mut out: String, count: usize, element: ProductId): Unit {
    append_format(mut out, f"[{count} x ")
    append_product_type(mut out, element)
    out.push_str("]")
}

fn append_array_stores(mut out: String, read program: Program, read function: Function, read block: Block, block_id: usize, base: usize,
    index: usize, position: usize, product: ProductId, read values: List<usize>): Unit {
    let count = values.len()
    let expected = DataType.Product(product)
    for element in 0usize..count {
        let slot = values[element]
        let deref = needs_place_deref(program, function, block, expected, slot)
        if deref {
            append_format(mut out, f"  %item.deref.{index}.{position}.{element} = load ")
            append_product_type(mut out, product)
            out.push_str(", ptr ")
            append_value(mut out, value_at(block, block_id, base, slot))
            out.push('\n')
        }
        append_format(mut out, f"  %item.{index}.{position}.{element} = getelementptr ")
        append_product_array_type(mut out, count, product)
        append_format(mut out, f", ptr %array.{index}.{position}, i64 0, i64 {element}\n  store ")
        append_product_type(mut out, product)
        out.push_str(" ")
        if deref { append_format(mut out, f"%item.deref.{index}.{position}.{element}") }
        else { append_value(mut out, value_at(block, block_id, base, slot)) }
        append_format(mut out, f", ptr %item.{index}.{position}.{element}\n")
    }
    append_format(mut out, f"  %array.ptr.{index}.{position} = insertvalue {{ ptr, i64 }} zeroinitializer, ptr %array.{index}.{position}, 0\n")
}

fn append_call<region r>(mut out: String, read program: Program, read caller: Function, read block: Block, block_id: usize,
    base: usize, target: FunctionId, read arguments: List<usize>, result_index: usize?, span: Span,
    tracking: bool, mut callers: CallerArguments<region r>, read arrays: List<ArrayArgument> = List<ArrayArgument>(),
    read variadic: List<DataType> = List<DataType>()): Unit throws EmitError {
    let present(callee) = lookup_function(program, target) else { return }
    let call_index = if let present(index) = result_index { index } else { base + block.instructions.len() }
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
            append_value(mut out, value_at(block, block_id, base, slot))
            out.push('\n')
            deref_positions.push(1u8)
        } else if needs_place_spill(program, caller, block, parameter, slot) {
            if underlying_place_value(program, caller, block, block_id, base, slot).is_present() {
                deref_positions.push(2u8)
            } else {
                let actual_ty = slot_data_type(program, caller, block, slot)
                append_format(mut out, f"  %call.spill.{block_id}.{call_index}.{position} = alloca ")
                append_data_type(mut out, program, actual_ty)
                out.push_str("\n  store ")
                append_data_type(mut out, program, actual_ty)
                out.push_str(" ")
                append_value(mut out, value_at(block, block_id, base, slot))
                append_format(mut out, f", ptr %call.spill.{block_id}.{call_index}.{position}\n")
                deref_positions.push(3u8)
            }
        } else if let present(conv) = product_to_fat_ptr_kind(program, caller, block, parameter, slot) {
            var tag = new()
            append_format(mut tag, f"call.fat.{block_id}.{call_index}.{position}")
            append_product_to_fat_ptr(mut out, program, conv, value_at(block, block_id, base, slot), tag.as_text())
            deref_positions.push(4u8)
        } else {
            deref_positions.push(0u8)
        }
    }
    let target_module = target.module_index
    let target_function = target.index
    let construction = callee.constructed_result()
    for position in 0usize..variadic.len() {
        if let DataType.Scalar(scalar) = variadic[position], scalar.integer_width() < 32u32, callee.parameters.len() + position < arguments.len() {
            let opcode = if scalar.is_signed() { "sext" } else { "zext" }
            let ty = llvm_type(scalar)
            append_format(mut out, f"  %vararg.{block_id}.{call_index}.{position} = {opcode} {ty} ")
            append_value(mut out, value_at(block, block_id, base, arguments[callee.parameters.len() + position]))
            out.push_str(" to i32\n")
        }
    }
    if result_index.is_present() && construction.is_none() &&
        (callee.error.is_present() || !callee.result.is_scalar(Scalar.Unit)) {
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
        append_format(mut out, f" @mettle.{target_module}.{target_function}(")
    }
    var first_argument = true
    if let present(id) = construction {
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
        if parameter.is_scalar(Scalar.Unit) { continue }
        if !first_argument { out.push_str(", ") }
        first_argument = false
        if callee.c_symbol.is_present() { append_c_parameter(mut out, program, parameter) }
        else { append_data_type(mut out, program, parameter) }
        out.push_str(" ")
        if array { append_format(mut out, f"%array.view.{call_index}.{position}") }
        else if let present(slot) = operand {
            if deref_positions[position] == 1u8 { append_format(mut out, f"%call.deref.{block_id}.{call_index}.{position}") }
            else if deref_positions[position] == 2u8 {
                append_value(mut out, underlying_place_value(program, caller, block, block_id, base, slot).or_panic())
            }
            else if deref_positions[position] == 3u8 { append_format(mut out, f"%call.spill.{block_id}.{call_index}.{position}") }
            else if deref_positions[position] == 4u8 { append_format(mut out, f"%call.fat.{block_id}.{call_index}.{position}") }
            else { append_value(mut out, value_at(block, block_id, base, slot)) }
        }
        else { out.push_str("zeroinitializer") }
    }
    for position in 0usize..variadic.len() {
        if !first_argument { out.push_str(", ") }
        first_argument = false
        let value_type = variadic[position]
        if let DataType.Scalar(scalar) = value_type, scalar.integer_width() < 32u32, callee.parameters.len() + position < arguments.len() {
            append_format(mut out, f"i32 %vararg.{block_id}.{call_index}.{position}")
        } else {
            append_data_type(mut out, program, value_type)
            out.push_str(" ")
            if argument_index + position < arguments.len() {
                append_value(mut out, value_at(block, block_id, base, arguments[argument_index + position]))
            } else { out.push_str("zeroinitializer") }
        }
    }
    if callee.track_caller {
        if !first_argument { out.push_str(", ") }
        out.push_str("ptr ")
        try callers.append(mut out, span, tracking)
    }
    out.push_str(")\n")
}

fn append_indirect_call(mut out: String, read program: Program, read caller: Function, read block: Block, block_id: usize,
    base: usize, target: usize, id: usize, read arguments: List<usize>, result_index: usize?): Unit {
    if id >= program.callables.len() { return }
    let contract = read program.callables[id]
    let result = if let present(o) = contract.outcome { DataType.Outcome(o) } else { DataType.Scalar(contract.result) }
    let error = if let present(payload) = contract.error { present(payload.value_type()) } else { none }
    let call_index = if let present(index) = result_index { index } else { base + block.instructions.len() }
    var deref_positions = List<u8>()
    for position in 0usize..contract.parameters.len() {
        let parameter = contract.parameters[position]
        if position < arguments.len() {
            let slot = arguments[position]
            if needs_place_deref(program, caller, block, parameter, slot) {
                append_format(mut out, f"  %icall.deref.{block_id}.{call_index}.{position} = load ")
                append_data_type(mut out, program, parameter)
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, slot))
                out.push('\n')
                deref_positions.push(1u8)
            } else if needs_place_spill(program, caller, block, parameter, slot) {
                if underlying_place_value(program, caller, block, block_id, base, slot).is_present() {
                    deref_positions.push(2u8)
                } else {
                    let actual_ty = slot_data_type(program, caller, block, slot)
                    append_format(mut out, f"  %icall.spill.{block_id}.{call_index}.{position} = alloca ")
                    append_data_type(mut out, program, actual_ty)
                    out.push_str("\n  store ")
                    append_data_type(mut out, program, actual_ty)
                    out.push_str(" ")
                    append_value(mut out, value_at(block, block_id, base, slot))
                    append_format(mut out, f", ptr %icall.spill.{block_id}.{call_index}.{position}\n")
                    deref_positions.push(3u8)
                }
            } else if let present(conv) = product_to_fat_ptr_kind(program, caller, block, parameter, slot) {
                var tag = new()
                append_format(mut tag, f"icall.fat.{block_id}.{call_index}.{position}")
                append_product_to_fat_ptr(mut out, program, conv, value_at(block, block_id, base, slot), tag.as_text())
                deref_positions.push(4u8)
            } else { deref_positions.push(0u8) }
        } else { deref_positions.push(0u8) }
    }
    if let present(index) = result_index, (error.is_present() || !result.is_scalar(Scalar.Unit)) {
        append_format(mut out, f"  %v{index} = ")
    } else if error.is_present() {
        append_format(mut out, f"  %invoke.{block_id} = ")
    } else { out.push_str("  ") }
    out.push_str("call ")
    append_result_type(mut out, program, result, error)
    out.push_str(" ")
    append_value(mut out, value_at(block, block_id, base, target))
    out.push_str("(")
    var first = true
    for position in 0usize..contract.parameters.len() {
        let parameter = contract.parameters[position]
        if parameter.is_scalar(Scalar.Unit) { continue }
        if !first { out.push_str(", ") }
        first = false
        append_data_type(mut out, program, parameter)
        out.push_str(" ")
        if position < arguments.len() {
            let slot = arguments[position]
            if deref_positions[position] == 1u8 { append_format(mut out, f"%icall.deref.{block_id}.{call_index}.{position}") }
            else if deref_positions[position] == 2u8 {
                append_value(mut out, underlying_place_value(program, caller, block, block_id, base, slot).or_panic())
            }
            else if deref_positions[position] == 3u8 { append_format(mut out, f"%icall.spill.{block_id}.{call_index}.{position}") }
            else if deref_positions[position] == 4u8 { append_format(mut out, f"%icall.fat.{block_id}.{call_index}.{position}") }
            else { append_value(mut out, value_at(block, block_id, base, slot)) }
        }
        else { out.push_str("zeroinitializer") }
    }
    out.push_str(")\n")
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

fn append_effect_return(mut out: String, read program: Program, result: DataType, error: DataType,
    value: Value, block: usize, raised: bool): Unit {
    let payload = if raised { error } else { result }
    if raised {
        append_format(mut out, f"  %raise.{block} = insertvalue ")
        append_result_type(mut out, program, result, present(error))
        out.push_str(" zeroinitializer, i1 true, 0\n")
    }
    if !payload.is_scalar(Scalar.Unit) {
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
    if !payload.is_scalar(Scalar.Unit) { append_format(mut out, f" %outcome.{block}\n") }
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
        if !payload.is_scalar(Scalar.Unit) {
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

fn append_ext_op(mut out: String, read program: Program, read function: Function, read block: Block, block_id: usize,
    base: usize, index: usize, op: ExtOp): Unit {
    let k = op.kind
    let parameters = read function.parameters
    if k == 3u8 || k == 23u8 || k == 24u8 { return }
    if k == 25u8 {
        if is_llvm_ptr_slot(program, function, block, op.a) {
            append_format(mut out, f"  %asptr.deref.{index} = load {{ ptr, i64 }}, ptr ")
            append_value(mut out, value_at(block, block_id, base, op.a))
            append_format(mut out, f"\n  %v{index} = extractvalue {{ ptr, i64 }} %asptr.deref.{index}, 0\n")
        } else {
            append_format(mut out, f"  %v{index} = extractvalue {{ ptr, i64 }} ")
            append_value(mut out, value_at(block, block_id, base, op.a))
            out.push_str(", 0\n")
        }
        return
    }
    if k == 0u8 {
        append_format(mut out, f"  %v{index} = inttoptr i64 ")
        append_value(mut out, value_at(block, block_id, base, op.a))
        out.push_str(" to ptr\n")
        return
    }
    if k == 1u8 {
        append_format(mut out, f"  %v{index} = ptrtoint ptr ")
        append_value(mut out, value_at(block, block_id, base, op.a))
        out.push_str(" to i64\n")
        return
    }
    if k == 2u8 {
        append_format(mut out, f"  %v{index} = icmp eq ptr ")
        append_value(mut out, value_at(block, block_id, base, op.a))
        out.push_str(", null\n")
        return
    }
    if k == 4u8 {
        let elem_ty = op.decode_type()
        append_format(mut out, f"  %v{index} = getelementptr inbounds ")
        if elem_ty.is_scalar(Scalar.Bool) || elem_ty.is_scalar(Scalar.Unit) { out.push_str("i8") }
        else { append_data_type(mut out, program, elem_ty) }
        out.push_str(", ptr ")
        append_value(mut out, value_at(block, block_id, base, op.a))
        if slot_is_i32(block, parameters, op.b) { out.push_str(", i32 ") } else { out.push_str(", i64 ") }
        append_value(mut out, value_at(block, block_id, base, op.b))
        out.push('\n')
        return
    }
    if k == 5u8 {
        let ty = op.decode_type()
        if !ty.is_scalar(Scalar.Unit) {
            if ty.is_scalar(Scalar.Bool) {
                append_format(mut out, f"  %pread{index} = load i8, ptr ")
                append_value(mut out, value_at(block, block_id, base, op.a))
                append_format(mut out, f"\n  %v{index} = trunc i8 %pread{index} to i1\n")
            } else {
                append_format(mut out, f"  %v{index} = load ")
                append_data_type(mut out, program, ty)
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, op.a))
                out.push('\n')
            }
        }
        return
    }
    if k == 6u8 {
        let ty = op.decode_type()
        if !ty.is_scalar(Scalar.Unit) {
            if ty.is_scalar(Scalar.Bool) {
                let deref = needs_place_deref(program, function, block, ty, op.b)
                if deref {
                    append_format(mut out, f"  %pw.deref.{index} = load i1, ptr ")
                    append_value(mut out, value_at(block, block_id, base, op.b))
                    out.push('\n')
                }
                append_format(mut out, f"  %pwrite{index} = zext i1 ")
                if deref { append_format(mut out, f"%pw.deref.{index}") }
                else { append_value(mut out, value_at(block, block_id, base, op.b)) }
                append_format(mut out, f" to i8\n  store i8 %pwrite{index}, ptr ")
                append_value(mut out, value_at(block, block_id, base, op.a))
                out.push('\n')
            } else {
                let deref = needs_place_deref(program, function, block, ty, op.b)
                if deref {
                    append_format(mut out, f"  %pw.deref.{index} = load ")
                    append_data_type(mut out, program, ty)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(block, block_id, base, op.b))
                    out.push('\n')
                }
                out.push_str("  store ")
                append_data_type(mut out, program, ty)
                out.push_str(" ")
                if deref { append_format(mut out, f"%pw.deref.{index}") }
                else { append_value(mut out, value_at(block, block_id, base, op.b)) }
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, op.a))
                out.push('\n')
            }
        }
        return
    }
    if k == 7u8 {
        let elem_ty = op.decode_type()
        if !elem_ty.is_scalar(Scalar.Unit) {
            append_format(mut out, f"  %pcopy.end.{index} = getelementptr ")
            if elem_ty.is_scalar(Scalar.Bool) { out.push_str("i8") }
            else { append_data_type(mut out, program, elem_ty) }
            out.push_str(", ptr null, i64 ")
            append_value(mut out, value_at(block, block_id, base, op.c))
            if op.flags == 2u8 {
                append_format(mut out, f"\n  %pcopy.bytes.{index} = ptrtoint ptr %pcopy.end.{index} to i64\n  call void @llvm.memset.p0.i64(ptr ")
                append_value(mut out, value_at(block, block_id, base, op.a))
                out.push_str(", i8 ")
                append_value(mut out, value_at(block, block_id, base, op.b))
                append_format(mut out, f", i64 %pcopy.bytes.{index}, i1 false)\n")
            } else {
                append_format(mut out, f"\n  %pcopy.bytes.{index} = ptrtoint ptr %pcopy.end.{index} to i64\n  call void @llvm.")
                if op.flags != 0u8 { out.push_str("memmove") } else { out.push_str("memcpy") }
                out.push_str(".p0.p0.i64(ptr ")
                append_value(mut out, value_at(block, block_id, base, op.b))
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, op.a))
                append_format(mut out, f", i64 %pcopy.bytes.{index}, i1 false)\n")
            }
        }
        return
    }
    if k == 8u8 {
        append_format(mut out, f"  %ms.p.{index} = insertvalue {{ ptr, i64 }} undef, ptr ")
        append_value(mut out, value_at(block, block_id, base, op.a))
        append_format(mut out, f", 0\n  %v{index} = insertvalue {{ ptr, i64 }} %ms.p.{index}, i64 ")
        append_value(mut out, value_at(block, block_id, base, op.b))
        out.push_str(", 1\n")
        return
    }
    let scalar = op.scalar
    let ty = llvm_type(scalar)
    if k >= 9u8 && k <= 11u8 {
        let sign = if scalar.is_signed() { "s" } else { "u" }
        let name = if k == 9u8 { "add" } else if k == 10u8 { "sub" } else { "mul" }
        append_format(mut out, f"  %chk.r.{index} = call {{ {ty}, i1 }} @llvm.{sign}{name}.with.overflow.{ty}({ty} ")
        append_value(mut out, value_at(block, block_id, base, op.a))
        append_format(mut out, f", {ty} ")
        append_value(mut out, value_at(block, block_id, base, op.b))
        append_format(mut out, f")\n  %chk.v.{index} = extractvalue {{ {ty}, i1 }} %chk.r.{index}, 0\n  %chk.o.{index} = extractvalue {{ {ty}, i1 }} %chk.r.{index}, 1\n  %chk.t.{index} = select i1 %chk.o.{index}, i32 0, i32 1\n  %chk.p.{index} = insertvalue {{ i32, {ty} }} zeroinitializer, i32 %chk.t.{index}, 0\n  %v{index} = insertvalue {{ i32, {ty} }} %chk.p.{index}, {ty} %chk.v.{index}, 1\n")
        return
    }
    if k >= 12u8 && k <= 14u8 {
        let sign = if scalar.is_signed() { "s" } else { "u" }
        let name = if k == 12u8 { "add" } else if k == 13u8 { "sub" } else { "mul" }
        let max_val = scalar.integer_mask() >> (scalar.is_signed() as u32)
        let sat_val = if k == 13u8 {
            if scalar.is_signed() { 1u128 << (scalar.integer_width() - 1u32) } else { 0u128 }
        } else { max_val }
        append_format(mut out, f"  %sat.r.{index} = call {{ {ty}, i1 }} @llvm.{sign}{name}.with.overflow.{ty}({ty} ")
        append_value(mut out, value_at(block, block_id, base, op.a))
        append_format(mut out, f", {ty} ")
        append_value(mut out, value_at(block, block_id, base, op.b))
        append_format(mut out, f")\n  %sat.v.{index} = extractvalue {{ {ty}, i1 }} %sat.r.{index}, 0\n  %sat.o.{index} = extractvalue {{ {ty}, i1 }} %sat.r.{index}, 1\n  %v{index} = select i1 %sat.o.{index}, {ty} {sat_val}, {ty} %sat.v.{index}\n")
        return
    }
    let width = scalar.integer_width()
    if k == 16u8 {
        let value = value_at(block, block_id, base, op.a)
        let amount = value_at(block, block_id, base, op.b)
        if width != 32u32 {
            let opcode = if width < 32u32 { "trunc" } else { "zext" }
            append_format(mut out, f"  %rotl{index} = {opcode} i32 ")
            append_value(mut out, amount)
            append_format(mut out, f" to {ty}\n")
        }
        append_format(mut out, f"  %v{index} = call {ty} @llvm.fshl.{ty}({ty} ")
        append_value(mut out, value)
        append_format(mut out, f", {ty} ")
        append_value(mut out, value)
        append_format(mut out, f", {ty} ")
        if width == 32u32 { append_value(mut out, amount) }
        else { append_format(mut out, f"%rotl{index}") }
        out.push_str(")\n")
        return
    }
    if k == 17u8 {
        let prod_id = ProductId(op.mod_idx, op.type_idx)
        let member = op.c
        let field_ty = product_field_type(program, prod_id, member)
        if !field_ty.is_scalar(Scalar.Unit) {
            let deref = needs_place_deref(program, function, block, field_ty, op.b)
            if deref {
                append_format(mut out, f"  %sfield.deref.{index} = load ")
                append_data_type(mut out, program, field_ty)
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, op.b))
                out.push('\n')
            }
            append_format(mut out, f"  %sfield{index} = getelementptr ")
            append_product_type(mut out, prod_id)
            out.push_str(", ptr ")
            append_value(mut out, value_at(block, block_id, base, op.a))
            append_format(mut out, f", i32 0, i32 {member}\n  store ")
            append_data_type(mut out, program, field_ty)
            out.push_str(" ")
            if deref { append_format(mut out, f"%sfield.deref.{index}") }
            else { append_value(mut out, value_at(block, block_id, base, op.b)) }
            append_format(mut out, f", ptr %sfield{index}\n")
        }
        return
    }
    if k == 22u8 {
        let (src_ty, dst_ty) = match op.scalar {
            Scalar.F32 => ("i32", "float"),
            Scalar.F64 => ("i64", "double"),
            Scalar.U32 => ("float", "i32"),
            _ => ("double", "i64")
        }
        append_format(mut out, f"  %v{index} = bitcast {src_ty} ")
        append_value(mut out, value_at(block, block_id, base, op.a))
        append_format(mut out, f" to {dst_ty}\n")
        return
    }
    if k == 21u8 {
        let elem_prod = ProductId(op.mod_idx, op.type_idx)
        if is_llvm_ptr_slot(program, function, block, op.a) {
            append_format(mut out, f"  %sptr.deref.{index} = load {{ ptr, i64 }}, ptr ")
            append_value(mut out, value_at(block, block_id, base, op.a))
            append_format(mut out, f"\n  %sptr{index} = extractvalue {{ ptr, i64 }} %sptr.deref.{index}, 0\n  %v{index} = getelementptr ")
        } else {
            append_format(mut out, f"  %sptr{index} = extractvalue {{ ptr, i64 }} ")
            append_value(mut out, value_at(block, block_id, base, op.a))
            append_format(mut out, f", 0\n  %v{index} = getelementptr ")
        }
        if op.flags == 1u8 {
            out.push_str("{ i32, ")
            append_product_type(mut out, elem_prod)
            out.push_str(" }")
        } else {
            append_product_type(mut out, elem_prod)
        }
        out.push_str(", ptr %sptr")
        append_format(mut out, f"{index}")
        if slot_is_i32(block, parameters, op.b) { out.push_str(", i32 ") } else { out.push_str(", i64 ") }
        append_value(mut out, value_at(block, block_id, base, op.b))
        out.push_str("\n")
        return
    }
    if k == 20u8 {
        let owner_prod = ProductId(op.b, op.c)
        let member = op.flags as usize
        append_format(mut out, f"  %v{index} = getelementptr ")
        append_product_type(mut out, owner_prod)
        out.push_str(", ptr ")
        append_value(mut out, value_at(block, block_id, base, op.a))
        append_format(mut out, f", i32 0, i32 {member}\n")
        return
    }
    if k == 19u8 {
        let target_ty = op.decode_type()
        if mettle_ir.is_owned(program, target_ty) {
            match target_ty {
                DataType.Product(_) | DataType.ProductPlace(_) | DataType.Enumeration(_) => {
                    out.push_str("  call void ")
                    append_drop_address(mut out, target_ty, false)
                    out.push_str("(ptr ")
                    append_value(mut out, value_at(block, block_id, base, op.a))
                    out.push_str(", i32 0)\n")
                },
                DataType.Optional(mettle_types.CopyPayload.Product(pid)) => {
                    let owner = pid.module_index
                    let idx = pid.index
                    append_format(mut out, f"  call void @mettle.drop.opt.product.{owner}.{idx}(ptr ")
                    append_value(mut out, value_at(block, block_id, base, op.a))
                    out.push_str(", i32 0)\n")
                },
                DataType.Optional(mettle_types.CopyPayload.Enumeration(eid)) => {
                    let owner = eid.module_index
                    let idx = eid.index
                    append_format(mut out, f"  call void @mettle.drop.opt.enum.{owner}.{idx}(ptr ")
                    append_value(mut out, value_at(block, block_id, base, op.a))
                    out.push_str(", i32 0)\n")
                },
                _ => {}
            }
        }
        return
    }
    if k == 15u8 {
        if op.flags == 2u8 && width == 8u32 {
            append_format(mut out, f"  %v{index} = or i8 ")
            append_value(mut out, value_at(block, block_id, base, op.a))
            out.push_str(", 0\n")
        } else {
            let is_u32 = op.flags == 0u8 || op.flags == 1u8
            if is_u32 && width != 32u32 { append_format(mut out, f"  %iu{index}") }
            else { append_format(mut out, f"  %v{index}") }
            let intr = if op.flags == 0u8 { "ctpop" } else if op.flags == 1u8 { "ctlz" } else if op.flags == 2u8 { "bswap" } else { "bitreverse" }
            append_format(mut out, f" = call {ty} @llvm.{intr}.{ty}({ty} ")
            append_value(mut out, value_at(block, block_id, base, op.a))
            if op.flags == 1u8 { out.push_str(", i1 false") }
            out.push_str(")\n")
            if is_u32 && width != 32u32 {
                let opcode = if width < 32u32 { "zext" } else { "trunc" }
                append_format(mut out, f"  %v{index} = {opcode} {ty} %iu{index} to i32\n")
            }
        }
    }
}

fn append_block<region r>(mut out: String, read program: Program, function: FunctionId, read signature: Function,
    read block: Block, block_id: usize, base: usize, checks: OverflowChecks,
    mut callers: CallerArguments<region r>): Unit throws EmitError {
    let result = signature.result
    let tracking = signature.track_caller
    for offset in 0usize..block.instructions.len() {
        let index = base + offset
        let instruction = read block.instructions[offset]
        match read instruction.operation {
            Operation.Integer(_, _) | Operation.Boolean(_) | Operation.Unit | Operation.Parameter(_) => {},
            Operation.EnumVariant(id, ordinal) => {
                if let present(item) = enumeration(program, id) {
                    if item.variants.is_empty() {
                        let tag_ty = llvm_type(item.representation.tag().or(Scalar.I32))
                        append_format(mut out, f"  %v{index} = add {tag_ty} 0, {ordinal}\n")
                    } else {
                        append_format(mut out, f"  %v{index} = insertvalue ")
                        append_enum_type(mut out, id)
                        append_format(mut out, f" zeroinitializer, i32 {ordinal}, 0\n")
                    }
                } else {
                    append_format(mut out, f"  %v{index} = add i32 0, {ordinal}\n")
                }
            },
            Operation.StaticAddress(_) | Operation.AtomicOrder(_) | Operation.ProjectOptionalCell(_) => {},
            Operation.ReplaceOptionalCell(id, pointer, source) => {
                let owner = id.module_index
                let member = id.index
                append_format(mut out, f"  call void @mettle.cell.replace.{owner}.{member}(ptr ")
                append_value(mut out, value_at(block, block_id, base, pointer))
                append_format(mut out, f", ptr %root{source}, ptr %live{source})\n")
            },
            Operation.AtomicLoad(address, order) => {
                append_format(mut out, f"  %v{index} = call ptr @mettle.atomic.load(ptr ")
                append_value(mut out, value_at(block, block_id, base, address))
                out.push_str(", i32 ")
                append_value(mut out, value_at(block, block_id, base, order))
                out.push_str(")\n")
            },
            Operation.AtomicCompareExchange(address, expected, desired, success_order, failure_order) => {
                append_format(mut out, f"  %v{index} = call {{ i1, ptr, ptr }} @mettle.atomic.compare_exchange(ptr ")
                append_value(mut out, value_at(block, block_id, base, address))
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, expected))
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, desired))
                out.push_str(", i32 ")
                append_value(mut out, value_at(block, block_id, base, success_order))
                out.push_str(", i32 ")
                append_value(mut out, value_at(block, block_id, base, failure_order))
                out.push_str(")\n")
            },
            Operation.TypeIdentity(identity) => {
                append_format(mut out, f"  %v{index} = ptrtoint ptr ")
                append_identity_symbol(mut out, identity)
                out.push_str(" to i64\n")
            },
            Operation.ProjectByteTail(_, _) | Operation.ByteFromRef(_) | Operation.ByteTransmute(_, _) | Operation.ByteReborrow(_, _) => {},
            Operation.LocalStorage(value, initial) => {
                if let DataType.Array(array) = value {
                    append_array_copy(mut out, Value.Register(index), value_at(block, block_id, base, initial),
                        array_byte_size(array))
                    continue
                }
                let deref = needs_place_deref(program, signature, block, value, initial)
                if deref {
                    append_format(mut out, f"  %local.deref.{index} = load ")
                    append_data_type(mut out, program, value)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(block, block_id, base, initial))
                    out.push('\n')
                }
                out.push_str("  store ")
                append_data_type(mut out, program, value)
                out.push_str(" ")
                if deref { append_format(mut out, f"%local.deref.{index}") }
                else { append_value(mut out, value_at(block, block_id, base, initial)) }
                append_format(mut out, f", ptr %v{index}\n")
            },
            Operation.LoadStorage(place) => {
                let value = storage_type(program, signature, block, place)
                if let DataType.Array(array) = value {
                    append_array_copy(mut out, Value.Register(index), value_at(block, block_id, base, place),
                        array_byte_size(array))
                    continue
                }
                if !is_llvm_ptr_slot(program, signature, block, place) {
                    append_format(mut out, f"  %v{index} = select i1 true, ")
                    append_data_type(mut out, program, value)
                    out.push_str(" ")
                    append_value(mut out, value_at(block, block_id, base, place))
                    out.push_str(", ")
                    append_data_type(mut out, program, value)
                    out.push_str(" zeroinitializer\n")
                    continue
                }
                append_format(mut out, f"  %v{index} = load ")
                append_data_type(mut out, program, value)
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, place))
                out.push_str("\n")
            },
            Operation.StoreStorage(place, operand) => {
                let value = storage_type(program, signature, block, place)
                if let DataType.Array(array) = value {
                    append_array_copy(mut out, value_at(block, block_id, base, place), value_at(block, block_id, base, operand),
                        array_byte_size(array))
                    continue
                }
                let deref = needs_place_deref(program, signature, block, value, operand)
                if deref {
                    append_format(mut out, f"  %store.deref.{index} = load ")
                    append_data_type(mut out, program, value)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    out.push('\n')
                }
                out.push_str("  store ")
                append_data_type(mut out, program, value)
                out.push_str(" ")
                if deref { append_format(mut out, f"%store.deref.{index}") }
                else { append_value(mut out, value_at(block, block_id, base, operand)) }
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, place))
                out.push_str("\n")
            },
            Operation.InitOwned(root, operand) => {
                if root >= signature.owned.len() { continue }
                let root_ty = signature.owned[root].value_type
                let deref = needs_place_deref(program, signature, block, root_ty, operand)
                let cap_target: FunctionId? = if operand >= block.parameters.len() && operand - block.parameters.len() < block.instructions.len() {
                    match read block.instructions[operand - block.parameters.len()].operation {
                        Operation.CaptureCall(target, _) => present(target),
                        _ => none
                    }
                } else { none }
                if !deref, let DataType.Outcome(out_ty) = root_ty, is_llvm_ptr_type(program, out_ty.ok.value_type()),
                    let present(target) = cap_target,
                    let present(callee) = lookup_function(program, target), let present(err_ty) = callee.error,
                    is_llvm_fat_ptr_type(program, callee.result) {
                    let src = value_at(block, block_id, base, operand)
                    append_format(mut out, f"  %init.tag.{index} = extractvalue ")
                    append_result_type(mut out, program, callee.result, present(err_ty))
                    out.push_str(" ")
                    append_value(mut out, src)
                    append_format(mut out, f", 0\n  %init.ok.{index} = extractvalue ")
                    append_result_type(mut out, program, callee.result, present(err_ty))
                    out.push_str(" ")
                    append_value(mut out, src)
                    append_format(mut out, f", 1\n  %init.err.{index} = extractvalue ")
                    append_result_type(mut out, program, callee.result, present(err_ty))
                    out.push_str(" ")
                    append_value(mut out, src)
                    append_format(mut out, f", 2\n  %init.box.{index} = alloca ")
                    append_data_type(mut out, program, callee.result)
                    out.push_str("\n  store ")
                    append_data_type(mut out, program, callee.result)
                    append_format(mut out, f" %init.ok.{index}, ptr %init.box.{index}\n  %init.o0.{index} = insertvalue ")
                    append_data_type(mut out, program, root_ty)
                    append_format(mut out, f" zeroinitializer, i1 %init.tag.{index}, 0\n  %init.o1.{index} = insertvalue ")
                    append_data_type(mut out, program, root_ty)
                    append_format(mut out, f" %init.o0.{index}, ptr %init.box.{index}, 1\n  %init.o2.{index} = insertvalue ")
                    append_data_type(mut out, program, root_ty)
                    append_format(mut out, f" %init.o1.{index}, ")
                    append_data_type(mut out, program, out_ty.err.value_type())
                    append_format(mut out, f" %init.err.{index}, 2\n  store ")
                    append_data_type(mut out, program, root_ty)
                    append_format(mut out, f" %init.o2.{index}, ptr %root{root}\n  store i1 true, ptr %live{root}\n")
                    continue
                }
                if deref {
                    append_format(mut out, f"  %init.deref.{index} = load ")
                    append_data_type(mut out, program, root_ty)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    out.push('\n')
                }
                out.push_str("  store ")
                append_data_type(mut out, program, root_ty)
                out.push_str(" ")
                if deref { append_format(mut out, f"%init.deref.{index}") }
                else { append_value(mut out, value_at(block, block_id, base, operand)) }
                append_format(mut out, f", ptr %root{root}\n  store i1 true, ptr %live{root}\n")
            },
            Operation.MoveOwned(root) => {
                if root >= signature.owned.len() { continue }
                append_format(mut out, f"  %v{index} = load ")
                append_data_type(mut out, program, signature.owned[root].value_type)
                append_format(mut out, f", ptr %root{root}\n  store i1 false, ptr %live{root}\n")
            },
            Operation.BorrowOwned(_, _) => {},
            Operation.DropOwned(root) => {
                if root < signature.owned.len() {
                    append_root_drop(mut out, program, function, signature.owned[root].value_type, root, false)
                }
            },
            Operation.StoreOptionalField(id, member, place, operand) => {
                let ty = product_field_type(program, id, member)
                let DataType.Optional(payload) = ty else { continue }
                append_format(mut out, f"  %opt.dst.{index} = getelementptr ")
                append_product_type(mut out, id)
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, place))
                append_format(mut out, f", i32 0, i32 {member}\n")
                if let present(value) = operand {
                    let inner = payload.value_type()
                    if !inner.is_scalar(Scalar.Unit) {
                        let deref = needs_place_deref(program, signature, block, inner, value)
                        if deref {
                            append_format(mut out, f"  %opt.val.{index} = load ")
                            append_data_type(mut out, program, inner)
                            out.push_str(", ptr ")
                            append_value(mut out, value_at(block, block_id, base, value))
                            out.push('\n')
                        }
                        append_format(mut out, f"  %opt.pay.{index} = getelementptr ")
                        append_data_type(mut out, program, ty)
                        append_format(mut out, f", ptr %opt.dst.{index}, i32 0, i32 1\n  store ")
                        append_data_type(mut out, program, inner)
                        out.push_str(" ")
                        if deref { append_format(mut out, f"%opt.val.{index}") }
                        else { append_value(mut out, value_at(block, block_id, base, value)) }
                        append_format(mut out, f", ptr %opt.pay.{index}\n")
                    }
                    append_format(mut out, f"  store i32 1, ptr %opt.dst.{index}\n")
                } else {
                    append_format(mut out, f"  store i32 0, ptr %opt.dst.{index}\n")
                }
            },
            Operation.BorrowOptionalField(id, member, place) => {
                let ty = product_field_type(program, id, member)
                append_format(mut out, f"  %opt.ref.{index} = getelementptr ")
                append_product_type(mut out, id)
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, place))
                append_format(mut out, f", i32 0, i32 {member}\n  %v{index} = getelementptr ")
                append_data_type(mut out, program, ty)
                append_format(mut out, f", ptr %opt.ref.{index}, i32 0, i32 1\n")
            },
            Operation.DropOptionalField(id, member, place) => {
                let owner = id.module_index
                let p_index = id.index
                append_format(mut out, f"  %opt.drop.{index} = getelementptr ")
                append_product_type(mut out, id)
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, place))
                append_format(mut out, f", i32 0, i32 {member}\n")
                let ty = product_field_type(program, id, member)
                if mettle_ir.is_owned(program, ty) {
                    append_format(mut out, f"  call void @mettle.drop.product.field.{owner}.{p_index}.{member}(ptr %opt.drop.{index}, i32 0)\n")
                }
                append_format(mut out, f"  store i32 0, ptr %opt.drop.{index}\n")
            },
            Operation.SplitOwned(id, source, fields) => {
                append_format(mut out, f"  store i1 false, ptr %live{source}\n")
                let present(item) = mettle_ir.nominal_product(program, id) else { continue }
                let limit = if fields.len() < item.fields.len() { fields.len() } else { item.fields.len() }
                for member in 0usize..limit {
                    let present(destination) = fields[member] else { continue }
                    append_format(mut out, f"  %split.{index}.{member}.src = getelementptr ")
                    append_product_type(mut out, id)
                    append_format(mut out, f", ptr %root{source}, i32 0, i32 {member}\n  %split.{index}.{member}.val = load ")
                    append_data_type(mut out, program, item.fields[member])
                    append_format(mut out, f", ptr %split.{index}.{member}.src\n  store ")
                    append_data_type(mut out, program, item.fields[member])
                    append_format(mut out, f" %split.{index}.{member}.val, ptr %root{destination}\n  store i1 true, ptr %live{destination}\n")
                }
            },
            Operation.ProjectStorage(id, member, operand) => {
                append_format(mut out, f"  %v{index} = getelementptr ")
                append_product_type(mut out, id)
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, operand))
                append_format(mut out, f", i32 0, i32 {member}\n")
            },
            Operation.LoadField(id, member, operand) => {
                let field_ty = product_field_type(program, id, member)
                if is_llvm_fat_ptr_slot(program, signature, block, operand) {
                    append_format(mut out, f"  %v{index} = extractvalue {{ ptr, i64 }} ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    append_format(mut out, f", {member}\n")
                } else if mettle_ir.is_owned(program, field_ty) {
                    append_format(mut out, f"  %v{index} = getelementptr ")
                    append_product_type(mut out, id)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    append_format(mut out, f", i32 0, i32 {member}\n")
                } else {
                    append_format(mut out, f"  %field{index}.{member} = getelementptr ")
                    append_product_type(mut out, id)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    append_format(mut out, f", i32 0, i32 {member}\n")
                    if let DataType.Array(array) = field_ty {
                        append_array_copy(mut out, Value.Register(index), Value.FieldAddress(index, member), array_byte_size(array))
                    } else {
                        append_format(mut out, f"  %v{index} = load ")
                        append_data_type(mut out, program, field_ty)
                        append_format(mut out, f", ptr %field{index}.{member}\n")
                    }
                }
            },
            Operation.BlackBox(ty, operand) => {
                let value = value_at(block, block_id, base, operand)
                let unit = ty.is_scalar(Scalar.Unit)
                if let DataType.Array(array) = ty {
                    append_array_copy(mut out, Value.Register(index), value, array_byte_size(array))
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
                if let DataType.Array(_) = ty {} else if !unit {
                    append_format(mut out, f"  %boxed{index} = load ")
                    append_data_type(mut out, program, ty)
                    append_format(mut out, f", ptr %v{index}\n")
                }
            },
            Operation.InlineAssembly(assembly) => append_assembly(mut out, block, block_id, base, index, assembly),
            Operation.AssemblyOutput(source, output) => {
                if source < block.parameters.len() || source - block.parameters.len() >= block.instructions.len() { continue }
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
                    _ => {}
                }
            },
            Operation.StaticView(bytes, _) => {
                let module_index = function.module_index
                let function_index = function.index
                let length = bytes.len()
                append_format(mut out, f"  %v{index} = insertvalue {{ ptr, i64 }} {{ ptr @mettle.bytes.{module_index}.{function_index}.{index}, i64 0 }}, i64 {length}, 1\n")
            },
            Operation.StaticArrayIndex(array, subscript, scalar) => {
                if array >= program.static_arrays.len() { continue }
                let operand = value_at(block, block_id, base, subscript)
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
                append_format(mut out, f"  %element{index} = getelementptr inbounds [{length} x {ty}], ptr @mettle.array.{array}, i64 0, i64 ")
                append_value(mut out, offset)
                append_format(mut out, f"\n  %v{index} = load {ty}, ptr %element{index}\n")
            },
            Operation.StaticArrayView(array) => {
                if array >= program.static_arrays.len() { continue }
                let length = program.static_arrays[array].values.len()
                append_format(mut out, f"  %v{index} = insertvalue {{ ptr, i64 }} {{ ptr @mettle.array.{array}, i64 0 }}, i64 {length}, 1\n")
            },
            Operation.ConstructArray(array, operands) => {
                let ty = llvm_type(array.element)
                for position in 0usize..operands.len() {
                    append_format(mut out, f"  %array{index}.{position} = getelementptr inbounds {ty}, ptr %v{index}, i64 {position}\n  store {ty} ")
                    append_value(mut out, value_at(block, block_id, base, operands[position]))
                    append_format(mut out, f", ptr %array{index}.{position}\n")
                }
            },
            Operation.IntegerBigEndianBytes(scalar, operand) => {
                let value = value_at(block, block_id, base, operand)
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
            },
            Operation.RepeatArray(array, operand) => {
                if array.count != 0usize {
                    let count = array.count
                    let id = array.element as u32
                    let ty = llvm_type(array.element)
                    append_format(mut out, f"  call void @mettle.array.fill.{id}(ptr %v{index}, i64 {count}, {ty} ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    out.push_str(")\n")
                }
            },
            Operation.IndexArray(array, operand, subscript, scalar) => {
                let subscript = value_at(block, block_id, base, subscript)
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
                append_data_type(mut out, program, DataType.Array(array))
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, operand))
                out.push_str(", i64 0, i64 ")
                append_value(mut out, offset)
                out.push_str("\n")
            },
            Operation.SliceLength(operand) => {
                let op_ty = slot_data_type(program, signature, block, operand)
                let arr_count: usize? = match op_ty {
                    DataType.Array(arr) | DataType.ArrayPlace(arr) | DataType.ReadArrayPlace(arr) => present(arr.count),
                    _ => none
                }
                if let present(count) = arr_count {
                    append_format(mut out, f"  %v{index} = add i64 0, {count}\n")
                } else if is_llvm_ptr_slot(program, signature, block, operand) {
                    append_format(mut out, f"  %slen.deref.{index} = load {{ ptr, i64 }}, ptr ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    append_format(mut out, f"\n  %v{index} = extractvalue {{ ptr, i64 }} %slen.deref.{index}, 1\n")
                } else {
                    append_format(mut out, f"  %v{index} = extractvalue {{ ptr, i64 }} ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    out.push_str(", 1\n")
                }
            },
            Operation.TextBytes(_) | Operation.ByteSliceReborrow(_, _, _, _) | Operation.ByteSliceToRaw(_, _) | Operation.RawToByteSlice(_) => {},
            Operation.ByteArrayView(_, count, operand, _, _) => {
                append_format(mut out, f"  %array.bytes{index} = insertvalue {{ ptr, i64 }} zeroinitializer, ptr ")
                append_value(mut out, value_at(block, block_id, base, operand))
                append_format(mut out, f", 0\n  %v{index} = insertvalue {{ ptr, i64 }} %array.bytes{index}, i64 {count}, 1\n")
            },
            Operation.ByteParts(product, operand) => {
                let raw_desc = value_at(block, block_id, base, operand)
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
            },
            Operation.SliceIndex(operand, subscript, scalar, element, writable) => {
                let raw_bytes = value_at(block, block_id, base, operand)
                let op_ty = slot_data_type(program, signature, block, operand)
                let arr_info: (ScalarArray, bool)? = match op_ty {
                    DataType.Array(arr) => present((arr, is_llvm_ptr_slot(program, signature, block, operand))),
                    DataType.ArrayPlace(arr) => present((arr, true)),
                    DataType.ReadArrayPlace(arr) => present((arr, true)),
                    _ => none
                }
                let deref = arr_info.is_none() && is_llvm_ptr_slot(program, signature, block, operand)
                if let present((arr, is_place)) = arr_info {
                    if !is_place {
                        append_format(mut out, f"  %sidx.arr.{index} = alloca ")
                        append_data_type(mut out, program, DataType.Array(arr))
                        out.push_str("\n  store ")
                        append_data_type(mut out, program, DataType.Array(arr))
                        out.push_str(" ")
                        append_value(mut out, raw_bytes)
                        append_format(mut out, f", ptr %sidx.arr.{index}\n")
                    }
                } else if deref {
                    append_format(mut out, f"  %sidx.deref.{index} = load {{ ptr, i64 }}, ptr ")
                    append_value(mut out, raw_bytes)
                    out.push('\n')
                }
                let subscript = value_at(block, block_id, base, subscript)
                let offset = if scalar.is(Scalar.I32) {
                    append_format(mut out, f"  %subscript{index} = sext i32 ")
                    append_value(mut out, subscript)
                    out.push_str(" to i64\n")
                    Value.Subscript(index)
                } else { subscript }
                if let present((arr, _)) = arr_info {
                    let count = arr.count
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
                if let present((_, is_place)) = arr_info {
                    if writable { append_format(mut out, f"  %v{index} = getelementptr inbounds ") }
                    else { append_format(mut out, f"  %element{index} = getelementptr inbounds ") }
                    append_data_type(mut out, program, element)
                    out.push_str(", ptr ")
                    if is_place { append_value(mut out, raw_bytes) } else { append_format(mut out, f"%sidx.arr.{index}") }
                    out.push_str(", i64 ")
                    append_value(mut out, offset)
                    out.push_str("\n")
                } else {
                    append_format(mut out, f"  %bytes{index} = extractvalue {{ ptr, i64 }} ")
                    if deref { append_format(mut out, f"%sidx.deref.{index}") } else { append_value(mut out, raw_bytes) }
                    if writable { append_format(mut out, f", 0\n  %v{index} = getelementptr inbounds ") }
                    else { append_format(mut out, f", 0\n  %element{index} = getelementptr inbounds ") }
                    append_data_type(mut out, program, element)
                    append_format(mut out, f", ptr %bytes{index}, i64 ")
                    append_value(mut out, offset)
                    out.push_str("\n")
                }
                if !writable {
                    append_format(mut out, f"  %v{index} = load ")
                    append_data_type(mut out, program, element)
                    append_format(mut out, f", ptr %element{index}\n")
                }
            },
            Operation.SliceRange(operand, lower, upper, inclusive, element) => {
                let raw_bytes = value_at(block, block_id, base, operand)
                let op_ty = slot_data_type(program, signature, block, operand)
                let arr_info: (ScalarArray, bool)? = match op_ty {
                    DataType.Array(arr) => present((arr, is_llvm_ptr_slot(program, signature, block, operand))),
                    DataType.ArrayPlace(arr) => present((arr, true)),
                    DataType.ReadArrayPlace(arr) => present((arr, true)),
                    _ => none
                }
                let deref = arr_info.is_none() && is_llvm_ptr_slot(program, signature, block, operand)
                if let present((arr, is_place)) = arr_info {
                    if !is_place {
                        append_format(mut out, f"  %srng.arr.{index} = alloca ")
                        append_data_type(mut out, program, DataType.Array(arr))
                        out.push_str("\n  store ")
                        append_data_type(mut out, program, DataType.Array(arr))
                        out.push_str(" ")
                        append_value(mut out, raw_bytes)
                        append_format(mut out, f", ptr %srng.arr.{index}\n")
                    }
                } else if deref {
                    append_format(mut out, f"  %srng.deref.{index} = load {{ ptr, i64 }}, ptr ")
                    append_value(mut out, raw_bytes)
                    out.push('\n')
                }
                let start = value_at(block, block_id, base, lower)
                let end = if let present(bound) = upper {
                    let limit = value_at(block, block_id, base, bound)
                    if let present((arr, _)) = arr_info {
                        let count = arr.count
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
                    if let present((arr, _)) = arr_info {
                        let count = arr.count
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
                if let present((_, is_place)) = arr_info {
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
            },
            Operation.Arithmetic(operation, scalar, left, right) => {
                append_arithmetic(mut out, index, operation, scalar,
                    value_at(block, block_id, base, left), value_at(block, block_id, base, right), checks)
            },
            Operation.WrappingSub(scalar, left, right) => {
                append_arithmetic(mut out, index, Arithmetic.Subtract, scalar,
                    value_at(block, block_id, base, left), value_at(block, block_id, base, right), OverflowChecks.Off)
            },
            Operation.WrappingAdd(scalar, left, right) => {
                append_arithmetic(mut out, index, Arithmetic.Add, scalar,
                    value_at(block, block_id, base, left), value_at(block, block_id, base, right), OverflowChecks.Off)
            },
            Operation.WrappingMul(scalar, left, right) => {
                append_arithmetic(mut out, index, Arithmetic.Multiply, scalar,
                    value_at(block, block_id, base, left), value_at(block, block_id, base, right), OverflowChecks.Off)
            },
            Operation.RotateRight(scalar, operand, count) => {
                let width = scalar.integer_width()
                let ty = llvm_type(scalar)
                let value = value_at(block, block_id, base, operand)
                let amount = value_at(block, block_id, base, count)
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
            },
            Operation.TrailingZeros(scalar, operand) => {
                let width = scalar.integer_width()
                let ty = llvm_type(scalar)
                if width == 32u32 { append_format(mut out, f"  %v{index}") }
                else { append_format(mut out, f"  %cttz{index}") }
                append_format(mut out, f" = call {ty} @llvm.cttz.{ty}({ty} ")
                append_value(mut out, value_at(block, block_id, base, operand))
                out.push_str(", i1 false)\n")
                if width != 32u32 {
                    let opcode = if width < 32u32 { "zext" } else { "trunc" }
                    append_format(mut out, f"  %v{index} = {opcode} {ty} %cttz{index} to i32\n")
                }
            },
            Operation.Bitwise(operation, scalar, left, right) => {
                let opcode = match operation {
                    Bitwise.And => "and", Bitwise.Or => "or", Bitwise.Xor => "xor"
                }
                let ty = llvm_type(scalar)
                append_format(mut out, f"  %v{index} = {opcode} {ty} ")
                append_operands(mut out, value_at(block, block_id, base, left), value_at(block, block_id, base, right))
                out.push_str("\n")
            },
            Operation.Shift(shift, scalar, count, left, right) => {
                append_shift(mut out, index, shift, scalar, count,
                    value_at(block, block_id, base, left), value_at(block, block_id, base, right), checks)
            },
            Operation.Float(scalar, bits) => {
                if scalar.is(Scalar.F32) {
                    append_format(mut out, f"  %v{index} = bitcast i32 {bits} to float\n")
                } else {
                    append_format(mut out, f"  %v{index} = bitcast i64 {bits} to double\n")
                }
            },
            Operation.Negate(scalar, operand) => {
                let ty = llvm_type(scalar)
                append_format(mut out, f"  %v{index} = fneg {ty} ")
                append_value(mut out, value_at(block, block_id, base, operand))
                out.push('\n')
            },
            Operation.Cast(source, target, operand) => {
                var effective_source = source
                var cast_value = value_at(block, block_id, base, operand)
                let op_ty = slot_data_type(program, signature, block, operand)
                let enum_id: EnumId? = match op_ty {
                    DataType.Enumeration(eid) => present(eid),
                    DataType.ReadEnumPlace(eid) => present(eid),
                    _ => none
                }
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
            },
            Operation.PointerAdd(scalar, pointer, offset) => {
                let ty = if scalar.is(Scalar.Bool) { "i8" } else { llvm_type(scalar) }
                append_format(mut out, f"  %v{index} = getelementptr inbounds {ty}, ptr ")
                append_value(mut out, value_at(block, block_id, base, pointer))
                out.push_str(", i64 ")
                append_value(mut out, value_at(block, block_id, base, offset))
                out.push('\n')
            },
            Operation.PointerCast(_, operand) => {
                if is_llvm_fat_ptr_slot(program, signature, block, operand) {
                    append_format(mut out, f"  %v{index} = extractvalue {{ ptr, i64 }} ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    out.push_str(", 0\n")
                } else {
                    append_format(mut out, f"  %v{index} = bitcast ptr ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    out.push_str(" to ptr\n")
                }
            },
            Operation.NullPointer(_) => {},
            Operation.PointerEqual(equal, left, right) => {
                let predicate = if equal { "eq" } else { "ne" }
                append_format(mut out, f"  %v{index} = icmp {predicate} ptr ")
                append_operands(mut out, value_at(block, block_id, base, left), value_at(block, block_id, base, right))
                out.push_str("\n")
            },
            Operation.PointerReadUnaligned(scalar, operand) => {
                if scalar.is(Scalar.Bool) {
                    append_format(mut out, f"  %loaded{index} = load i8, ptr ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    append_format(mut out, f", align 1\n  %v{index} = trunc i8 %loaded{index} to i1\n")
                } else {
                    let ty = llvm_type(scalar)
                    append_format(mut out, f"  %v{index} = load {ty}, ptr ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    out.push_str(", align 1\n")
                }
            },
            Operation.Compare(comparison, scalar, left, right) => {
                if !scalar.is(Scalar.Unit) {
                    let ty = llvm_type(scalar)
                    var left_val = value_at(block, block_id, base, left)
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
                    var right_val = value_at(block, block_id, base, right)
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
            },
            Operation.EnumTest(id, bits, operand) => {
                let present(item) = enumeration(program, id) else {
                    append_format(mut out, f"  %v{index} = icmp eq i32 0, {bits}\n")
                    continue
                }
                let value = value_at(block, block_id, base, operand)
                let deref = is_llvm_ptr_slot(program, signature, block, operand)
                if item.variants.is_empty() {
                    let tag_sc = item.representation.tag().or(Scalar.I32)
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
            },
            Operation.ConstructVariant(id, ordinal, arguments) => {
                let present(item) = enumeration(program, id) else {
                    append_format(mut out, f"  %v{index} = add i32 0, {ordinal}\n")
                    continue
                }
                if ordinal >= item.variants.len() {
                    let tag_ty = llvm_type(item.representation.tag().or(Scalar.I32))
                    append_format(mut out, f"  %v{index} = add {tag_ty} 0, {ordinal}\n")
                    continue
                }
                let variant = read item.variants[ordinal]
                let limit = if arguments.len() < variant.types.len() { arguments.len() } else { variant.types.len() }
                if limit == 0usize { append_format(mut out, f"  %v{index}") }
                else { append_format(mut out, f"  %variant.init.{index}.0") }
                out.push_str(" = insertvalue ")
                append_enum_type(mut out, id)
                append_format(mut out, f" zeroinitializer, i32 {ordinal}, 0\n")
                for member in 0usize..limit {
                    let ty = variant.types[member]
                    let arg_slot = arguments[member]
                    let deref = needs_place_deref(program, signature, block, ty, arg_slot)
                    let spill = !deref && needs_place_spill(program, signature, block, ty, arg_slot)
                    let fat = if !deref && !spill { product_to_fat_ptr_kind(program, signature, block, ty, arg_slot) } else { none }
                    let place_val = if spill { underlying_place_value(program, signature, block, block_id, base, arg_slot) } else { none }
                    if deref {
                        append_format(mut out, f"  %v.deref.{index}.{member} = load ")
                        append_data_type(mut out, program, ty)
                        out.push_str(", ptr ")
                        append_value(mut out, value_at(block, block_id, base, arg_slot))
                        out.push('\n')
                    } else if spill && place_val.is_none() {
                        let actual_ty = slot_data_type(program, signature, block, arg_slot)
                        append_format(mut out, f"  %v.spill.{index}.{member} = alloca ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str("\n  store ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str(" ")
                        append_value(mut out, value_at(block, block_id, base, arg_slot))
                        append_format(mut out, f", ptr %v.spill.{index}.{member}\n")
                    } else if let present(conv) = fat {
                        var tag = new()
                        append_format(mut tag, f"v.fat.{index}.{member}")
                        append_product_to_fat_ptr(mut out, program, conv, value_at(block, block_id, base, arg_slot), tag.as_text())
                    }
                    let next = member + 1usize
                    if next == limit { append_format(mut out, f"  %v{index}") }
                    else { append_format(mut out, f"  %variant.init.{index}.{next}") }
                    out.push_str(" = insertvalue ")
                    append_enum_type(mut out, id)
                    append_format(mut out, f" %variant.init.{index}.{member}, ")
                    append_data_type(mut out, program, ty)
                    out.push_str(" ")
                    if deref { append_format(mut out, f"%v.deref.{index}.{member}") }
                    else if let present(pv) = place_val { append_value(mut out, pv) }
                    else if spill { append_format(mut out, f"%v.spill.{index}.{member}") }
                    else if fat.is_present() { append_format(mut out, f"%v.fat.{index}.{member}") }
                    else {
                        let value = if ty.is_scalar(Scalar.Unit) { Value.ZeroInitializer }
                            else { value_at(block, block_id, base, arg_slot) }
                        append_value(mut out, value)
                    }
                    let field = variant.first + member
                    append_format(mut out, f", {field}\n")
                }
            },
            Operation.IndirectCall(target, id, arguments, _) =>
                append_indirect_call(mut out, program, signature, block, block_id, base, target, id, arguments, present(index)),
            Operation.FunctionAddress(_, _) => {},
            Operation.Call(target, arguments) =>
                try append_call(mut out, program, signature, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers),
            Operation.CallVariadic(target, arguments, variadic) =>
                try append_call(mut out, program, signature, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers, variadic: variadic),
            Operation.RawWitnessCall(target, _, arguments) =>
                try append_call(mut out, program, signature, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers),
            Operation.CaptureCall(target, arguments) =>
                try append_call(mut out, program, signature, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers),
            Operation.CallWithArrays(target, arguments, arrays) =>
                try append_call(mut out, program, signature, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers, arrays),
            Operation.StackSlice(_, element, operands) => {
                let count = operands.len()
                append_array_stores(mut out, program, signature, block, block_id, base, index, 0usize, element, operands)
                append_format(mut out, f"  %v{index} = insertvalue {{ ptr, i64 }} %array.ptr.{index}.0, i64 {count}, 1\n")
            },
            Operation.SliceLiteral(element, operands) => {
                let count = operands.len()
                let alloc_count = if count == 0usize { 1usize } else { count }
                let elem_ty = element.value_type()
                for pos in 0usize..count {
                    let deref = needs_place_deref(program, signature, block, elem_ty, operands[pos])
                    if deref {
                        append_format(mut out, f"  %sitem.deref.{index}.{pos} = load ")
                        append_data_type(mut out, program, elem_ty)
                        out.push_str(", ptr ")
                        append_value(mut out, value_at(block, block_id, base, operands[pos]))
                        out.push('\n')
                    }
                    append_format(mut out, f"  %sitem.{index}.{pos} = getelementptr [{alloc_count} x ")
                    append_data_type(mut out, program, elem_ty)
                    append_format(mut out, f"], ptr %sarray.{index}, i64 0, i64 {pos}\n  store ")
                    append_data_type(mut out, program, elem_ty)
                    out.push_str(" ")
                    if deref { append_format(mut out, f"%sitem.deref.{index}.{pos}") }
                    else if elem_ty.is_scalar(Scalar.Unit) { out.push_str("zeroinitializer") }
                    else { append_value(mut out, value_at(block, block_id, base, operands[pos])) }
                    append_format(mut out, f", ptr %sitem.{index}.{pos}\n")
                }
                append_format(mut out, f"  %sarray.ptr.{index} = insertvalue {{ ptr, i64 }} zeroinitializer, ptr %sarray.{index}, 0\n")
                append_format(mut out, f"  %v{index} = insertvalue {{ ptr, i64 }} %sarray.ptr.{index}, i64 {count}, 1\n")
            },
            Operation.ConstructOutcome(outcome, failed, value) => {
                let ok = outcome.ok.value_type()
                let err = outcome.err.value_type()
                let payload = if failed { err } else { ok }
                if payload.is_scalar(Scalar.Unit) {
                    let tag = if failed { "true" } else { "false" }
                    append_format(mut out, f"  %v{index} = insertvalue ")
                    append_result_type(mut out, program, ok, present(err))
                    append_format(mut out, f" zeroinitializer, i1 {tag}, 0\n")
                } else {
                    let deref = needs_place_deref(program, signature, block, payload, value)
                    let spill = !deref && needs_place_spill(program, signature, block, payload, value)
                    let fat = if !deref && !spill { product_to_fat_ptr_kind(program, signature, block, payload, value) } else { none }
                    let place_val = if spill { underlying_place_value(program, signature, block, block_id, base, value) } else { none }
                    if deref {
                        append_format(mut out, f"  %out.deref.{index} = load ")
                        append_data_type(mut out, program, payload)
                        out.push_str(", ptr ")
                        append_value(mut out, value_at(block, block_id, base, value))
                        out.push('\n')
                    } else if spill && place_val.is_none() {
                        let actual_ty = slot_data_type(program, signature, block, value)
                        append_format(mut out, f"  %out.spill.{index} = alloca ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str("\n  store ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str(" ")
                        append_value(mut out, value_at(block, block_id, base, value))
                        append_format(mut out, f", ptr %out.spill.{index}\n")
                    } else if let present(conv) = fat {
                        var tag = new()
                        append_format(mut tag, f"out.fat.{index}")
                        append_product_to_fat_ptr(mut out, program, conv, value_at(block, block_id, base, value), tag.as_text())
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
                    else { append_value(mut out, value_at(block, block_id, base, value)) }
                    let field = if failed { 2usize } else { 1usize }
                    append_format(mut out, f", {field}\n")
                }
            },
            Operation.ConstructOptional(payload, value) => {
                if let present(slot) = value {
                    let optional = DataType.Optional(payload)
                    let data = payload.value_type()
                    let deref = needs_place_deref(program, signature, block, data, slot)
                    let spill = !deref && needs_place_spill(program, signature, block, data, slot)
                    let fat = if !deref && !spill { product_to_fat_ptr_kind(program, signature, block, data, slot) } else { none }
                    let place_val = if spill { underlying_place_value(program, signature, block, block_id, base, slot) } else { none }
                    if deref {
                        append_format(mut out, f"  %opt.deref.{index} = load ")
                        append_data_type(mut out, program, data)
                        out.push_str(", ptr ")
                        append_value(mut out, value_at(block, block_id, base, slot))
                        out.push('\n')
                    } else if spill && place_val.is_none() {
                        let actual_ty = slot_data_type(program, signature, block, slot)
                        append_format(mut out, f"  %opt.spill.{index} = alloca ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str("\n  store ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str(" ")
                        append_value(mut out, value_at(block, block_id, base, slot))
                        append_format(mut out, f", ptr %opt.spill.{index}\n")
                    } else if let present(conv) = fat {
                        var tag = new()
                        append_format(mut tag, f"opt.fat.{index}")
                        append_product_to_fat_ptr(mut out, program, conv, value_at(block, block_id, base, slot), tag.as_text())
                    }
                    if data.is_scalar(Scalar.Unit) {
                        append_format(mut out, f"  %v{index} = insertvalue ")
                    } else { append_format(mut out, f"  %tagged{index} = insertvalue ") }
                    append_data_type(mut out, program, optional)
                    out.push_str(" zeroinitializer, i32 1, 0\n")
                    if !data.is_scalar(Scalar.Unit) {
                        append_format(mut out, f"  %v{index} = insertvalue ")
                        append_data_type(mut out, program, optional)
                        append_format(mut out, f" %tagged{index}, ")
                        append_data_type(mut out, program, data)
                        out.push_str(" ")
                        if deref { append_format(mut out, f"%opt.deref.{index}") }
                        else if let present(pv) = place_val { append_value(mut out, pv) }
                        else if spill { append_format(mut out, f"%opt.spill.{index}") }
                        else if fat.is_present() { append_format(mut out, f"%opt.fat.{index}") }
                        else { append_value(mut out, value_at(block, block_id, base, slot)) }
                        out.push_str(", 1\n")
                    }
                }
            },
            Operation.CallerLocation(id) => {
                append_format(mut out, f"  %location{index} = load %mettle.caller.location, ptr ")
                try callers.append(mut out, instruction.span, tracking)
                out.push_str("\n")
                for field in 0usize..4usize {
                    append_format(mut out, f"  %location{index}.{field} = extractvalue %mettle.caller.location %location{index}, {field}\n")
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
            },
            Operation.ConstructStorage(id, arguments) => {
                if returns_construction(signature, block, block.parameters.len() + offset) {
                    append_format(mut out, f"  %v{index} = getelementptr i8, ptr %result.slot, i64 0\n")
                }
                let present(item) = mettle_ir.nominal_product(program, id) else { continue }
                let fields = read item.fields
                let limit = if arguments.len() < fields.len() { arguments.len() } else { fields.len() }
                for member in 0usize..limit {
                    append_format(mut out, f"  %field{index}.{member} = getelementptr inbounds ")
                    append_product_type(mut out, id)
                    append_format(mut out, f", ptr %v{index}, i32 0, i32 {member}\n")
                    let slot = arguments[member]
                    let value = value_at(block, block_id, base, slot)
                    let field = fields[member]
                    if let DataType.Array(array) = field {
                        append_array_copy(mut out, Value.FieldAddress(index, member), value, array_byte_size(array))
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
            },
            Operation.InitializeResultField(id, member, operand) => {
                append_format(mut out, f"  %field{index}.{member} = getelementptr inbounds ")
                append_product_type(mut out, id)
                append_format(mut out, f", ptr %result.slot, i32 0, i32 {member}\n")
                let field = product_field_type(program, id, member)
                let value = value_at(block, block_id, base, operand)
                if let DataType.Array(array) = field {
                    append_array_copy(mut out, Value.FieldAddress(index, member), value, array_byte_size(array))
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
            },
            Operation.ReadResultField(id, member) => {
                let field = product_field_type(program, id, member)
                let scalar = if let DataType.Scalar(value) = field { present(value) } else { none }
                if scalar.is_present() { append_format(mut out, f"  %field{index}.{member}") }
                else { append_format(mut out, f"  %v{index}") }
                out.push_str(" = getelementptr inbounds ")
                append_product_type(mut out, id)
                append_format(mut out, f", ptr %result.slot, i32 0, i32 {member}\n")
                if let present(value) = scalar {
                    let ty = llvm_type(value)
                    append_format(mut out, f"  %v{index} = load {ty}, ptr %field{index}.{member}\n")
                }
            },
            Operation.FinishResult => {},
            Operation.Construct(id, arguments) => {
                let present(item) = mettle_ir.nominal_product(program, id) else { continue }
                let fields = read item.fields
                let limit = if arguments.len() < fields.len() { arguments.len() } else { fields.len() }
                for member in 0usize..limit {
                    let value_type = fields[member]
                    let arg_slot = arguments[member]
                    let load_arr = if let DataType.Array(_) = value_type { is_llvm_ptr_slot(program, signature, block, arg_slot) } else { false }
                    let deref = load_arr || needs_place_deref(program, signature, block, value_type, arg_slot)
                    let spill = !deref && needs_place_spill(program, signature, block, value_type, arg_slot)
                    let fat = if !deref && !spill { product_to_fat_ptr_kind(program, signature, block, value_type, arg_slot) } else { none }
                    let place_val = if spill { underlying_place_value(program, signature, block, block_id, base, arg_slot) } else { none }
                    if deref {
                        append_format(mut out, f"  %ctor.load.{index}.{member} = load ")
                        append_data_type(mut out, program, value_type)
                        out.push_str(", ptr ")
                        append_value(mut out, value_at(block, block_id, base, arg_slot))
                        out.push('\n')
                    } else if spill && place_val.is_none() {
                        let actual_ty = slot_data_type(program, signature, block, arg_slot)
                        append_format(mut out, f"  %ctor.spill.{index}.{member} = alloca ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str("\n  store ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str(" ")
                        append_value(mut out, value_at(block, block_id, base, arg_slot))
                        append_format(mut out, f", ptr %ctor.spill.{index}.{member}\n")
                    } else if let present(conv) = fat {
                        var tag = new()
                        append_format(mut tag, f"ctor.fat.{index}.{member}")
                        append_product_to_fat_ptr(mut out, program, conv, value_at(block, block_id, base, arg_slot), tag.as_text())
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
                        let value = if let DataType.Scalar(Scalar.Unit) = value_type { Value.ZeroInitializer }
                            else { value_at(block, block_id, base, arg_slot) }
                        append_value(mut out, value)
                    }
                    append_format(mut out, f", {member}\n")
                }
            },
            Operation.Project(id, member, operand) => {
                if is_llvm_ptr_slot(program, signature, block, operand) {
                    let field_ty = product_field_type(program, id, member)
                    append_format(mut out, f"  %proj.ptr.{index} = getelementptr ")
                    append_product_type(mut out, id)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    append_format(mut out, f", i32 0, i32 {member}\n  %v{index} = load ")
                    append_data_type(mut out, program, field_ty)
                    append_format(mut out, f", ptr %proj.ptr.{index}\n")
                } else if is_llvm_fat_ptr_slot(program, signature, block, operand) {
                    append_format(mut out, f"  %v{index} = extractvalue {{ ptr, i64 }} ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    append_format(mut out, f", {member}\n")
                } else {
                    append_format(mut out, f"  %v{index} = extractvalue ")
                    append_product_type(mut out, id)
                    out.push_str(" ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    append_format(mut out, f", {member}\n")
                }
            },
            Operation.Ext(ext) => append_ext_op(mut out, program, signature, block, block_id, base, index, ext)
        }
    }
    append_terminator_edge_derefs(mut out, program, signature, block, block_id, base)
    match read block.terminator {
        Terminator.Abort => out.push_str("  call void @llvm.trap()\n  unreachable\n"),
        Terminator.CallNever(target, arguments, variadic, span) => {
            try append_call(mut out, program, signature, block, block_id, base, target, arguments, none, span, tracking, mut callers, variadic: variadic)
            out.push_str("  unreachable\n")
        },
        Terminator.Invoke(target, arguments, succeeded, failed, span) => {
            let yes = if let present(edge) = succeeded.as_view() { present(edge.block) } else { none }
            let effect_pair: (DataType, DataType)? = match target {
                mettle_ir.InvokeTarget.Direct(id) | mettle_ir.InvokeTarget.DirectOwned(id, _, _) => {
                    try append_call(mut out, program, signature, block, block_id, base, id, arguments, none, span, tracking, mut callers)
                    if let present(callee) = lookup_function(program, id), let present(error) = callee.error {
                        present((callee.result, error))
                    } else { none }
                },
                mettle_ir.InvokeTarget.Indirect(operand, contract) => {
                    append_indirect_call(mut out, program, signature, block, block_id, base, operand, contract, arguments, none)
                    if contract < program.callables.len(), let present(error) = program.callables[contract].error {
                        let sig = read program.callables[contract]
                        let res = if let present(o) = sig.outcome { DataType.Outcome(o) } else { DataType.Scalar(sig.result) }
                        present((res, error.value_type()))
                    } else { none }
                }
            }
            let present((result, error)) = effect_pair else {
                let target_blk = if let present(yb) = yes { yb } else { failed.block }
                append_format(mut out, f"  br label %b{target_blk}\n")
                return
            }
            let (ok_root, err_root) = if let mettle_ir.InvokeTarget.DirectOwned(_, ok, err) = target { (ok, err) } else { (none, none) }
            append_tagged_dispatch(mut out, program, result, error, Value.Invoked(block_id), block_id, yes, failed.block, ok_root, err_root)
        },
        Terminator.SwitchOutcome(outcome, value, succeeded, failed) => {
            let tagged = if is_llvm_ptr_slot(program, signature, block, value) {
                append_format(mut out, f"  %sw.deref.{block_id} = load ")
                append_data_type(mut out, program, DataType.Outcome(outcome))
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, value))
                out.push('\n')
                Value.SwitchDeref(block_id)
            } else { value_at(block, block_id, base, value) }
            append_tagged_dispatch(mut out, program, outcome.ok.value_type(), outcome.err.value_type(),
                tagged, block_id, present(succeeded.block), failed.block)
        },
        Terminator.SwitchOwnedOutcome(outcome, root, success_root, failure_root, succeeded, failed) => {
            append_format(mut out, f"  %invoke.tag.{block_id} = load i1, ptr %root{root}\n")
            append_format(mut out, f"  store i1 false, ptr %live{root}\n")
            append_format(mut out, f"  br i1 %invoke.tag.{block_id}, label %owned.error.{block_id}, label %owned.success.{block_id}\n")
            for arm in 0usize..2usize {
                let is_ok = arm == 0usize
                let arm_label = if is_ok { "success" } else { "error" }
                let payload = if is_ok { outcome.ok.value_type() } else { outcome.err.value_type() }
                let target = if is_ok { success_root } else { failure_root }
                let block = if is_ok { succeeded.block } else { failed.block }
                append_format(mut out, f"owned.{arm_label}.{block_id}:\n")
                if !payload.is_scalar(Scalar.Unit) {
                    let field = arm + 1usize
                    append_format(mut out, f"  %owned.payload.{arm_label}.{block_id} = getelementptr ")
                    append_data_type(mut out, program, DataType.Outcome(outcome))
                    append_format(mut out, f", ptr %root{root}, i32 0, i32 {field}\n  %invoke.{arm_label}.{block_id} = load ")
                    append_data_type(mut out, program, payload)
                    append_format(mut out, f", ptr %owned.payload.{arm_label}.{block_id}\n")
                    if let present(destination) = target {
                        append_edge_owner(mut out, program, payload, is_ok, block_id, destination)
                    }
                }
                append_format(mut out, f"  br label %b{block}\n")
            }
        },
        Terminator.SwitchOwnedOptional(payload, root, destination, yes, no) => {
            let yes_block = yes.block
            let no_block = no.block
            append_format(mut out, f"  %invoke.tag.{block_id} = load i32, ptr %root{root}\n  store i1 false, ptr %live{root}\n")
            append_format(mut out, f"  %optional.present.{block_id} = icmp eq i32 %invoke.tag.{block_id}, 1\n")
            append_format(mut out, f"  br i1 %optional.present.{block_id}, label %owned.success.{block_id}, label %b{no_block}\nowned.success.{block_id}:\n")
            append_format(mut out, f"  %owned.payload.success.{block_id} = getelementptr ")
            append_data_type(mut out, program, DataType.Optional(payload))
            append_format(mut out, f", ptr %root{root}, i32 0, i32 1\n  %invoke.success.{block_id} = load ")
            let ty = payload.value_type()
            append_data_type(mut out, program, ty)
            append_format(mut out, f", ptr %owned.payload.success.{block_id}\n")
            append_edge_owner(mut out, program, ty, true, block_id, destination)
            append_format(mut out, f"  br label %b{yes_block}\n")
        },
        Terminator.SwitchOptional(payload, value, yes, no) => {
            let optional = DataType.Optional(payload)
            let raw_val = value_at(block, block_id, base, value)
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
            if !payload.value_type().is_scalar(Scalar.Unit) {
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
            let present(item) = enumeration(program, id) else {
                append_format(mut out, f"  br label %b{failed}\n")
                return
            }
            if ordinal >= item.variants.len() {
                append_format(mut out, f"  br label %b{failed}\n")
                return
            }
            let variant = read item.variants[ordinal]
            let deref = is_llvm_ptr_slot(program, signature, block, operand)
            if deref {
                append_format(mut out, f"  %variant.val.{block_id} = load ")
                append_enum_type(mut out, id)
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, operand))
                out.push('\n')
            }
            let value = value_at(block, block_id, base, operand)
            append_format(mut out, f"  %variant.tag.{block_id} = extractvalue ")
            append_enum_type(mut out, id)
            out.push_str(" ")
            if deref { append_format(mut out, f"%variant.val.{block_id}") }
            else { append_value(mut out, value) }
            out.push_str(", 0\n")
            append_format(mut out, f"  %variant.active.{block_id} = icmp eq i32 %variant.tag.{block_id}, {ordinal}\n")
            append_format(mut out, f"  br i1 %variant.active.{block_id}, label %variant.ready.{block_id}, label %b{failed}\n")
            append_format(mut out, f"variant.ready.{block_id}:\n")
            for member in 0usize..variant.types.len() {
                if variant.types[member].is_scalar(Scalar.Unit) { continue }
                append_format(mut out, f"  %variant.field.{block_id}.{member} = extractvalue ")
                append_enum_type(mut out, id)
                out.push_str(" ")
                if deref { append_format(mut out, f"%variant.val.{block_id}") }
                else { append_value(mut out, value) }
                let field = variant.first + member
                append_format(mut out, f", {field}\n")
            }
            append_format(mut out, f"  br label %b{succeeded}\n")
        },
        Terminator.BranchOwnedVariant(id, ordinal, source, fields, yes, no) => {
            let failed = no.block
            let succeeded = yes.block
            let present(item) = enumeration(program, id) else {
                append_format(mut out, f"  br label %b{failed}\n")
                return
            }
            if ordinal >= item.variants.len() {
                append_format(mut out, f"  br label %b{failed}\n")
                return
            }
            let variant = read item.variants[ordinal]
            append_format(mut out, f"  %variant.tag.{block_id} = load i32, ptr %root{source}\n")
            append_format(mut out, f"  %variant.active.{block_id} = icmp eq i32 %variant.tag.{block_id}, {ordinal}\n")
            append_format(mut out, f"  br i1 %variant.active.{block_id}, label %variant.ready.{block_id}, label %b{failed}\n")
            append_format(mut out, f"variant.ready.{block_id}:\n")
            append_format(mut out, f"  store i1 false, ptr %live{source}\n")
            var copy_index = 0usize
            let limit = if fields.len() < variant.types.len() { fields.len() } else { variant.types.len() }
            for member in 0usize..limit {
                let field = variant.first + member
                let ty = variant.types[member]
                if let present(destination) = fields[member] {
                    append_format(mut out, f"  %variant.src.{block_id}.{member} = getelementptr ")
                    append_enum_type(mut out, id)
                    append_format(mut out, f", ptr %root{source}, i32 0, i32 {field}\n  %variant.val.{block_id}.{member} = load ")
                    append_data_type(mut out, program, ty)
                    append_format(mut out, f", ptr %variant.src.{block_id}.{member}\n  store ")
                    append_data_type(mut out, program, ty)
                    append_format(mut out, f" %variant.val.{block_id}.{member}, ptr %root{destination}\n  store i1 true, ptr %live{destination}\n")
                } else {
                    if !ty.is_scalar(Scalar.Unit) {
                        let param_idx = yes.arguments.len() + copy_index
                        let by_ref = succeeded < signature.blocks.len() && param_idx < signature.blocks[succeeded].parameters.len() &&
                            is_llvm_ptr_type(program, signature.blocks[succeeded].parameters[param_idx]) && !is_llvm_ptr_type(program, ty)
                        if by_ref {
                            append_format(mut out, f"  %variant.field.{block_id}.{copy_index} = getelementptr ")
                            append_enum_type(mut out, id)
                            append_format(mut out, f", ptr %root{source}, i32 0, i32 {field}\n")
                        } else {
                            append_format(mut out, f"  %variant.src.{block_id}.{member} = getelementptr ")
                            append_enum_type(mut out, id)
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
            let present(item) = enumeration(program, id) else {
                append_format(mut out, f"  br label %b{failed}\n")
                return
            }
            if ordinal >= item.variants.len() {
                append_format(mut out, f"  br label %b{failed}\n")
                return
            }
            let variant = read item.variants[ordinal]
            let address = value_at(block, block_id, base, operand)
            append_format(mut out, f"  %variant.tag.{block_id} = load i32, ptr ")
            append_value(mut out, address)
            out.push_str("\n")
            append_format(mut out, f"  %variant.active.{block_id} = icmp eq i32 %variant.tag.{block_id}, {ordinal}\n")
            append_format(mut out, f"  br i1 %variant.active.{block_id}, label %variant.ready.{block_id}, label %b{failed}\n")
            append_format(mut out, f"variant.ready.{block_id}:\n")
            for member in 0usize..variant.types.len() {
                let ty = variant.types[member]
                if ty.is_scalar(Scalar.Unit) { continue }
                let by_ref = if succeeded < signature.blocks.len() && member < signature.blocks[succeeded].parameters.len() {
                    is_llvm_ptr_type(program, signature.blocks[succeeded].parameters[member]) && !is_llvm_ptr_type(program, ty)
                } else if let present(place_ty) = ty.as_read_place() {
                    mettle_ir.is_owned(program, ty) && is_llvm_ptr_type(program, place_ty)
                } else { false }
                let name = if by_ref { "field" } else { "address" }
                append_format(mut out, f"  %variant.{name}.{block_id}.{member} = getelementptr ")
                append_enum_type(mut out, id)
                out.push_str(", ptr ")
                append_value(mut out, address)
                let field = variant.first + member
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
            let address = value_at(block, block_id, base, operand)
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
                append_data_type(mut out, program, DataType.Optional(mettle_types.CopyPayload.Product(id)))
                out.push_str(", ptr ")
                append_value(mut out, address)
                append_format(mut out, f", i32 0, i32 1\n  br label %b{succeeded}\n")
            } else {
                append_format(mut out, f"variant.ready.{block_id}:\n  %variant.address.{block_id}.0 = getelementptr ")
                append_data_type(mut out, program, DataType.Optional(mettle_types.CopyPayload.Product(id)))
                out.push_str(", ptr ")
                append_value(mut out, address)
                append_format(mut out, f", i32 0, i32 1\n  %variant.field.{block_id}.0 = load ")
                append_data_type(mut out, program, DataType.Product(id))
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
                append_value(mut out, value_at(block, block_id, base, raised))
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
            append_effect_return(mut out, program, result, error, value_at(block, block_id, base, raised), block_id, true)
        },
        Terminator.Return(returned) => {
            if let present(id) = signature.constructed_result() {
                if !is_llvm_ptr_slot(program, signature, block, returned) {
                    out.push_str("  store ")
                    append_product_type(mut out, id)
                    out.push_str(" ")
                    append_value(mut out, value_at(block, block_id, base, returned))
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
                    append_value(mut out, value_at(block, block_id, base, returned))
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
                        append_format(mut out, f"  %coerce.{block_id}.2 = alloca ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str("\n  store ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str(" ")
                        append_value(mut out, value_at(block, block_id, base, returned))
                        append_format(mut out, f", ptr %coerce.{block_id}.2\n")
                        Value.Coerced(block_id, 2u8)
                    }
                    append_effect_return(mut out, program, result, error, ret_val, block_id, false)
                    return
                }
                if let present(conv) = product_to_fat_ptr_kind(program, signature, block, result, returned) {
                    var tag = new()
                    append_format(mut tag, f"coerce.{block_id}.3")
                    append_product_to_fat_ptr(mut out, program, conv, value_at(block, block_id, base, returned), tag.as_text())
                    append_effect_return(mut out, program, result, error, Value.Coerced(block_id, 3u8), block_id, false)
                    return
                }
                append_effect_return(mut out, program, result, error, value_at(block, block_id, base, returned), block_id, false)
                return
            }
            if needs_place_deref(program, signature, block, result, returned) {
                append_format(mut out, f"  %ret.deref.{block_id} = load ")
                append_data_type(mut out, program, result)
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, returned))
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
                append_format(mut out, f"  %ret.spill.{block_id} = alloca ")
                append_data_type(mut out, program, actual_ty)
                out.push_str("\n  store ")
                append_data_type(mut out, program, actual_ty)
                out.push_str(" ")
                append_value(mut out, value_at(block, block_id, base, returned))
                append_format(mut out, f", ptr %ret.spill.{block_id}\n  ret ")
                append_result_type(mut out, program, result)
                append_format(mut out, f" %ret.spill.{block_id}\n")
                return
            }
            if let present(conv) = product_to_fat_ptr_kind(program, signature, block, result, returned) {
                var tag = new()
                append_format(mut tag, f"ret.fat.{block_id}")
                append_product_to_fat_ptr(mut out, program, conv, value_at(block, block_id, base, returned), tag.as_text())
                out.push_str("  ret ")
                append_result_type(mut out, program, result)
                append_format(mut out, f" %ret.fat.{block_id}\n")
                return
            }
            out.push_str("  ret ")
            append_result_type(mut out, program, result)
            if !result.is_scalar(Scalar.Unit) {
                out.push_str(" ")
                append_value(mut out, value_at(block, block_id, base, returned))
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
            let deref = needs_place_deref(program, signature, block, DataType.Scalar(Scalar.Bool), condition)
            if deref {
                append_format(mut out, f"  %br.deref.{block_id} = load i1, ptr ")
                append_value(mut out, value_at(block, block_id, base, condition))
                out.push('\n')
            }
            out.push_str("  br i1 ")
            if deref { append_format(mut out, f"%br.deref.{block_id}") }
            else { append_value(mut out, value_at(block, block_id, base, condition)) }
            append_format(mut out, f", label %b{true_block}, label %b{false_block}\n")
        }
    }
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
            if let present(item) = product(program, id), !item.copyable {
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
    if can_panic || has_frame {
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
