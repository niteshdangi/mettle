import alloc.hash_map.Set
import alloc.string.{ String, new }
import alloc.vec.{ List, with_capacity }
import core.fmt.Message
import mettle_foundation.Span
import mettle_ir.{ ArrayArgument, Assembly, Arithmetic, Bitwise, Block, Comparison, Function, FunctionId, Operation, Program,
    Shift, Terminator, VerifiedProgram, enumeration, product }
import mettle_types.{ AssemblyOperand, AssemblyPiece, DataType, EnumId, InlineHint, ProductId, Scalar, TypeIdentity }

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

fn function_at(read program: Program, id: FunctionId): read Function from program {
    read program.modules[id.module_index].functions[id.index]
}

pub fn caller_spans(read verified: VerifiedProgram): List<Span> {
    let program = verified.program()
    var spans = List<Span>()
    for module_ir in program.modules.as_slice() {
        for function in module_ir.functions.as_slice() {
            if function.track_caller { continue }
            for block in function.blocks.as_slice() {
                for instruction in block.instructions.as_slice() {
                    match read instruction.operation {
                        Operation.CallerLocation(_) => spans.push(instruction.span),
                        Operation.Call(target, _) | Operation.CaptureCall(target, _) | Operation.CallWithArrays(target, _, _) => {
                            if function_at(program, target).track_caller { spans.push(instruction.span) }
                        },
                        _ => {}
                    }
                }
                match read block.terminator {
                    Terminator.CallNever(target, _, _, span) | Terminator.Invoke(mettle_ir.InvokeTarget.Direct(target) | mettle_ir.InvokeTarget.DirectOwned(target, _, _), _, _, _, span) => {
                        if function_at(program, target).track_caller { spans.push(span) }
                    },
                    _ => {}
                }
            }
        }
    }
    if let present(entry) = program.entry {
        let function = function_at(program, entry)
        if function.track_caller { spans.push(function.span) }
    }
    spans
}

copy enum Value {
    Integer(u128), Boolean(bool), Parameter(usize), Address(FunctionId), OwnedRoot(usize), BlockParameter(usize, usize), Register(usize), Subscript(usize),
    SliceEnd(usize), FieldAddress(usize, usize), StaticAddress(usize), Unit, ZeroInitializer, NullPointer, Invoked(usize), Boxed(usize)
}

copy type Incoming { block: usize; alternate: bool }
type BlockInfo { base: usize; last_guard: usize?; incoming: List<Incoming> }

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
        DataType.Scalar(Scalar.Unit) => out.push_str("{}"),
        DataType.Scalar(scalar) => out.push_str(llvm_type(scalar)),
        DataType.Array(array) => {
            let count = array.count
            let ty = llvm_type(array.element)
            append_format(mut out, f"[{count} x {ty}]")
        },
        DataType.ArrayPlace(_) | DataType.ReadArrayPlace(_) => out.push_str("ptr"),
        DataType.ReadAtomicPointer(_) | DataType.ReadOptionalCell(_) | DataType.RawOptionalCell(_) => out.push_str("ptr"),
        DataType.AtomicOrdering => out.push_str("i32"),
        DataType.Product(id) | DataType.RegionProduct(id, _) => append_product_type(mut out, id),
        DataType.Enumeration(id) => {
            let item = enumeration(program, id).or_panic()
            if item.variants.is_empty() { out.push_str(llvm_type(item.representation.tag().or_panic())) }
            else { append_enum_type(mut out, id) }
        },
        DataType.StaticBytes | DataType.BorrowedBytes | DataType.MutableBytes(_) | DataType.ExclusiveByteDescriptor(_, _) | DataType.TrackedSlice(_, _) | DataType.BorrowedProducts(_) | DataType.StaticText | DataType.BorrowedText | DataType.NamedText(_) | DataType.ReadByteProduct(_) | DataType.RawBytePointer(_) | DataType.ByteSlicePointer(_) =>
            out.push_str("{ ptr, i64 }"),
        DataType.Callable(_) | DataType.Pointer(_) | DataType.ScalarPlace(_) | DataType.ProductPlace(_) | DataType.ReadScalarPlace(_) | DataType.ReadProductPlace(_) | DataType.ReadEnumPlace(_) =>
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
    } else if result.is_scalar(Scalar.Unit) { out.push_str("void") }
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
        Value.Unit => core.panic.panic("LLVM void value used as an operand")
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
        match read block.instructions[instruction].operation {
            Operation.PointerCast(_, operand) | Operation.ProjectOptionalCell(operand) | Operation.ProjectByteTail(_, operand) | Operation.ByteFromRef(operand) | Operation.ByteTransmute(_, operand) | Operation.ByteReborrow(_, operand) | Operation.TextBytes(operand) | Operation.ByteSliceReborrow(_, operand, _, _) | Operation.ByteSliceToRaw(_, operand) | Operation.RawToByteSlice(operand) =>
                { slot = operand },
            Operation.Integer(_, number) | Operation.EnumVariant(_, number) => { return Value.Integer(number) },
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
                let assembly = source - parameters
                let count = assembly_at(block, assembly).outputs.len()
                return Value.Register(base + (if count == 1usize { assembly } else { instruction }))
            },
            _ => { return Value.Register(base + instruction) }
        }
    }
    Value.BlockParameter(block_id, slot)
}

fn storage_type(read program: Program, read block: Block, read parameters: List<DataType>, index: usize): DataType {
    let count = block.parameters.len()
    if index < count { return block.parameters[index].stored_type().or_panic() }
    match read block.instructions[index - count].operation {
        Operation.LocalStorage(value, _) => value,
        Operation.ConstructStorage(id, _) => DataType.Product(id),
        Operation.ReadResultField(id, member) => mettle_ir.product(program, id).or_panic().fields[member],
        Operation.Parameter(parameter) => parameters[parameter].stored_type().or_panic(),
        Operation.BlackBox(ty, _) => ty.stored_type().or_panic(),
        Operation.StaticAddress(id) => {
            let mettle_types.StaticInitializer.Scalar(scalar, _) = program.statics[id.index].initializer else {
                core.panic.panic("missing verified scalar storage")
            }
            DataType.Scalar(scalar)
        },
        Operation.ProjectStorage(id, member, _) => mettle_ir.product(program, id).or_panic().fields[member],
        Operation.IndexArray(array, _, _, _) => DataType.Scalar(array.element),
        Operation.SliceIndex(_, _, _, element, true) => element,
        _ => core.panic.panic("missing verified storage")
    }
}

fn plan_blocks(read function: Function, checks: OverflowChecks): (List<BlockInfo>, bool, bool) {
    var blocks = with_capacity<BlockInfo>(function.blocks.len())
    var base = 0usize
    var arithmetic_panic = false
    var bounds_panic = false
    for block in function.blocks.as_slice() {
        var last_guard: usize? = none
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
        blocks.push(BlockInfo(base, last_guard, List<Incoming>()))
        base += block.instructions.len()
    }
    for id in 0usize..function.blocks.len() {
        match read function.blocks[id].terminator {
            Terminator.Return(_) | Terminator.Raise(_) | Terminator.Abort | Terminator.CallNever(_, _, _, _) => {},
            Terminator.Jump(edge) => blocks[edge.block].incoming.push(Incoming(id, false)),
            Terminator.Branch(_, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.SwitchOwnedOutcome(_, _, _, _, yes, no) | Terminator.SwitchOptional(_, _, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) | Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) | Terminator.BranchReadVariant(_, _, _, yes, no) | Terminator.BranchOptionalCell(_, _, yes, no) => {
                blocks[yes.block].incoming.push(Incoming(id, false))
                blocks[no.block].incoming.push(Incoming(id, true))
            },
            Terminator.Invoke(_, _, succeeded, failed, _) => {
                if let present(edge) = succeeded.as_view() { blocks[edge.block].incoming.push(Incoming(id, false)) }
                blocks[failed.block].incoming.push(Incoming(id, true))
            },
        }
    }
    (take blocks, arithmetic_panic, bounds_panic)
}

fn append_incoming_value(mut out: String, read block: Block, source: usize, base: usize,
    alternate: bool, index: usize, target_count: usize): Unit {
    let slot = match read block.terminator {
        Terminator.Jump(edge) => edge.arguments[index],
        Terminator.Branch(_, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) =>
            if alternate { no.arguments[index] } else { yes.arguments[index] },
        Terminator.BranchReadVariant(_, _, _, yes, no) | Terminator.BranchOptionalCell(_, _, yes, no) => {
            if alternate { no.arguments[index] }
            else {
                let fields = target_count - yes.arguments.len()
                if index < fields {
                    append_format(mut out, f"%variant.field.{source}.{index}")
                    return
                }
                yes.arguments[index - fields]
            }
        },
        Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) => {
            if !alternate && index >= yes.arguments.len() {
                let field = index - yes.arguments.len()
                append_format(mut out, f"%variant.field.{source}.{field}")
                return
            }
            if alternate { no.arguments[index] } else { yes.arguments[index] }
        },
        Terminator.SwitchOutcome(_, _, succeeded, failed) | Terminator.SwitchOwnedOutcome(_, _, _, _, succeeded, failed) | Terminator.SwitchOptional(_, _, succeeded, failed) => {
            let edge = if alternate { read failed } else { read succeeded }
            if index == edge.arguments.len() {
                let field = if alternate { "error" } else { "success" }
                append_format(mut out, f"%invoke.{field}.{source}")
                return
            }
            edge.arguments[index]
        },
        Terminator.Invoke(_, _, succeeded, failed, _) => {
            let edge = if alternate { read failed } else { succeeded.as_view().or_panic() }
            if index == edge.arguments.len() {
                let field = if alternate { "error" } else { "success" }
                append_format(mut out, f"%invoke.{field}.{source}")
                return
            }
            edge.arguments[index]
        },
        _ => core.panic.panic("LLVM predecessor has no edge")
    }
    append_value(mut out, value_at(block, source, base, slot))
}

fn append_phis(mut out: String, read program: Program, read function: Function, read blocks: List<BlockInfo>,
    block_id: usize): Unit {
    let info = read blocks[block_id]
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
            append_incoming_value(mut out, predecessor, source, plan.base, incoming.alternate, index, block.parameters.len())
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
        DataType.Product(id) => (id.module_index, id.index, "product"),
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

fn append_root_drop(mut out: String, id: FunctionId, ty: DataType, root: usize, unwinding: bool): Unit {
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
        if let DataType.Outcome(_) | DataType.Optional(_) = ty {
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
        append_root_drop(mut out, id, function.owned[root].value_type, root, true)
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
            let destructor_id = item.destructor
            let destructor = destructor_id.or_panic()
            let module_index = destructor.module_index
            let function_index = destructor.index
            append_format(mut out, f"  call void @mettle.{module_index}.{function_index}(ptr %object)\n")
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
    let item = enumeration(program, id).or_panic()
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
            append_drop_address(mut out, variant.types[offset], false)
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
    mut cell_replacements: Set<(usize, usize)>): (bool, bool) throws EmitError {
    var storage = List<(usize, DataType)>()
    var array_storage = List<(usize, usize, usize, ProductId)>()
    let (blocks, arithmetic_panic, bounds_panic) = plan_blocks(function, checks)
    for block_id in 0usize..function.blocks.len() {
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
                    for field in mettle_ir.nominal_product(program, id).or_panic().fields.as_slice() {
                        if let DataType.Array(_) = field { array_copy = true; break }
                    }
                },
                Operation.InitializeResultField(id, member, _) => {
                    if let DataType.Array(_) = mettle_ir.product(program, id).or_panic().fields[member] {
                        array_copy = true
                    }
                },
                Operation.LoadStorage(place) => {
                    let value = storage_type(program, function.blocks[block_id], function.parameters, place)
                    if let DataType.Array(_) = value {
                        storage.push((base + offset, value))
                        array_copy = true
                    }
                },
                Operation.StoreStorage(place, _) => {
                    if let DataType.Array(_) = storage_type(program, function.blocks[block_id], function.parameters, place) {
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
                Operation.Call(target, _) => {
                    if let present(result) = function_at(program, target).constructed_result() {
                        storage.push((base + offset, DataType.Product(result)))
                    }
                },
                Operation.CallWithArrays(target, _, arrays) => {
                    if let present(result) = function_at(program, target).constructed_result() {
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
        let block = read function.blocks[block_id]
        let info = read blocks[block_id]
        append_format(mut out, f"b{block_id}:\n")
        if block_id == 0usize {
            if owned { append_root_addresses(mut out, id, function) }
            for (index, position, count, element) in array_storage.as_slice() {
                append_format(mut out, f"  %array.{index}.{position} = alloca ")
                append_product_array_type(mut out, count, element)
                out.push_str("\n")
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
    (arithmetic_panic || bounds_panic, can_abort)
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

fn append_array_stores(mut out: String, read block: Block, block_id: usize, base: usize,
    index: usize, position: usize, product: ProductId, read values: List<usize>): Unit {
    let count = values.len()
    for element in 0usize..count {
        append_format(mut out, f"  %item.{index}.{position}.{element} = getelementptr ")
        append_product_array_type(mut out, count, product)
        append_format(mut out, f", ptr %array.{index}.{position}, i64 0, i64 {element}\n  store ")
        append_product_type(mut out, product)
        out.push_str(" ")
        append_value(mut out, value_at(block, block_id, base, values[element]))
        append_format(mut out, f", ptr %item.{index}.{position}.{element}\n")
    }
    append_format(mut out, f"  %array.ptr.{index}.{position} = insertvalue {{ ptr, i64 }} zeroinitializer, ptr %array.{index}.{position}, 0\n")
}

fn append_call<region r>(mut out: String, read program: Program, read block: Block, block_id: usize,
    base: usize, target: FunctionId, read arguments: List<usize>, result_index: usize?, span: Span,
    tracking: bool, mut callers: CallerArguments<region r>, read arrays: List<ArrayArgument> = List<ArrayArgument>(),
    read variadic: List<DataType> = List<DataType>()): Unit throws EmitError {
    let callee = function_at(program, target)
    let call_index = if let present(index) = result_index { index } else { base + block.instructions.len() }
    for array in arrays.as_slice() {
        let position = array.position
        let count = array.values.len()
        append_array_stores(mut out, block, block_id, base, call_index, position, array.element, array.values)
        append_format(mut out, f"  %array.view.{call_index}.{position} = insertvalue {{ ptr, i64 }} %array.ptr.{call_index}.{position}, i64 {count}, 1\n")
    }
    let target_module = target.module_index
    let target_function = target.index
    let construction = callee.constructed_result()
    for position in 0usize..variadic.len() {
        if let DataType.Scalar(scalar) = variadic[position], scalar.integer_width() < 32u32 {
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
        let operand = if array {
            array_index += 1usize
            none
        } else {
            let slot = arguments[argument_index]
            argument_index += 1usize
            present(slot)
        }
        if parameter.is_scalar(Scalar.Unit) { continue }
        if !first_argument { out.push_str(", ") }
        first_argument = false
        if callee.c_symbol.is_present() { append_c_parameter(mut out, program, parameter) }
        else { append_data_type(mut out, program, parameter) }
        out.push_str(" ")
        if let present(slot) = operand { append_value(mut out, value_at(block, block_id, base, slot)) }
        else { append_format(mut out, f"%array.view.{call_index}.{position}") }
    }
    for position in 0usize..variadic.len() {
        if !first_argument { out.push_str(", ") }
        first_argument = false
        let value_type = variadic[position]
        if let DataType.Scalar(scalar) = value_type, scalar.integer_width() < 32u32 {
            append_format(mut out, f"i32 %vararg.{block_id}.{call_index}.{position}")
        } else {
            append_data_type(mut out, program, value_type)
            out.push_str(" ")
            append_value(mut out, value_at(block, block_id, base, arguments[argument_index + position]))
        }
    }
    if callee.track_caller {
        if !first_argument { out.push_str(", ") }
        out.push_str("ptr ")
        try callers.append(mut out, span, tracking)
    }
    out.push_str(")\n")
}

fn append_indirect_call(mut out: String, read program: Program, read block: Block, block_id: usize,
    base: usize, target: usize, id: usize, read arguments: List<usize>, result_index: usize?): Unit {
    let contract = read program.callables[id]
    let result = DataType.Scalar(contract.result)
    let error = if let present(payload) = contract.error { present(payload.value_type()) } else { none }
    if let present(index) = result_index, (error.is_present() || !contract.result.is(Scalar.Unit)) {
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
    for position in 0usize..arguments.len() {
        let parameter = contract.parameters[position]
        if parameter.is_scalar(Scalar.Unit) { continue }
        if !first { out.push_str(", ") }
        first = false
        append_data_type(mut out, program, parameter)
        out.push_str(" ")
        append_value(mut out, value_at(block, block_id, base, arguments[position]))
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

fn assembly_at(read block: Block, index: usize): read Assembly from block {
    match read block.instructions[index].operation {
        Operation.InlineAssembly(assembly) => read assembly,
        _ => core.panic.panic("verified assembly output has no assembly source")
    }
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

fn append_block<region r>(mut out: String, read program: Program, function: FunctionId, read signature: Function,
    read block: Block, block_id: usize, base: usize, checks: OverflowChecks,
    mut callers: CallerArguments<region r>): Unit throws EmitError {
    let result = signature.result
    let tracking = signature.track_caller
    for offset in 0usize..block.instructions.len() {
        let index = base + offset
        let instruction = read block.instructions[offset]
        match read instruction.operation {
            Operation.Integer(_, _) | Operation.EnumVariant(_, _) | Operation.Boolean(_) | Operation.Unit | Operation.Parameter(_) => {},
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
                        array.hosted_layout().or_panic().size)
                    continue
                }
                out.push_str("  store ")
                append_data_type(mut out, program, value)
                out.push_str(" ")
                append_value(mut out, value_at(block, block_id, base, initial))
                append_format(mut out, f", ptr %v{index}\n")
            },
            Operation.LoadStorage(place) => {
                let parameters = read program.modules[function.module_index].functions[function.index].parameters
                let value = storage_type(program, block, parameters, place)
                if let DataType.Array(array) = value {
                    append_array_copy(mut out, Value.Register(index), value_at(block, block_id, base, place),
                        array.hosted_layout().or_panic().size)
                    continue
                }
                append_format(mut out, f"  %v{index} = load ")
                append_data_type(mut out, program, value)
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, place))
                out.push_str("\n")
            },
            Operation.StoreStorage(place, operand) => {
                let parameters = read program.modules[function.module_index].functions[function.index].parameters
                let value = storage_type(program, block, parameters, place)
                if let DataType.Array(array) = value {
                    append_array_copy(mut out, value_at(block, block_id, base, place), value_at(block, block_id, base, operand),
                        array.hosted_layout().or_panic().size)
                    continue
                }
                out.push_str("  store ")
                append_data_type(mut out, program, value)
                out.push_str(" ")
                append_value(mut out, value_at(block, block_id, base, operand))
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, place))
                out.push_str("\n")
            },
            Operation.InitOwned(root, operand) => {
                out.push_str("  store ")
                append_data_type(mut out, program, signature.owned[root].value_type)
                out.push_str(" ")
                append_value(mut out, value_at(block, block_id, base, operand))
                append_format(mut out, f", ptr %root{root}\n  store i1 true, ptr %live{root}\n")
            },
            Operation.MoveOwned(root) => {
                append_format(mut out, f"  %v{index} = load ")
                append_data_type(mut out, program, signature.owned[root].value_type)
                append_format(mut out, f", ptr %root{root}\n  store i1 false, ptr %live{root}\n")
            },
            Operation.BorrowOwned(_, _) => {},
            Operation.DropOwned(root) => append_root_drop(mut out, function, signature.owned[root].value_type, root, false),
            Operation.StoreOptionalField(id, member, place, operand) => {
                let ty = product(program, id).or_panic().fields[member]
                let DataType.Optional(payload) = ty else { core.panic.panic("missing verified optional field") }
                append_format(mut out, f"  %opt.dst.{index} = getelementptr ")
                append_product_type(mut out, id)
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, place))
                append_format(mut out, f", i32 0, i32 {member}\n")
                if let present(value) = operand {
                    let inner = payload.value_type()
                    if !inner.is_scalar(Scalar.Unit) {
                        append_format(mut out, f"  %opt.pay.{index} = getelementptr ")
                        append_data_type(mut out, program, ty)
                        append_format(mut out, f", ptr %opt.dst.{index}, i32 0, i32 1\n  store ")
                        append_data_type(mut out, program, inner)
                        out.push_str(" ")
                        append_value(mut out, value_at(block, block_id, base, value))
                        append_format(mut out, f", ptr %opt.pay.{index}\n")
                    }
                    append_format(mut out, f"  store i32 1, ptr %opt.dst.{index}\n")
                } else {
                    append_format(mut out, f"  store i32 0, ptr %opt.dst.{index}\n")
                }
            },
            Operation.BorrowOptionalField(id, member, place) => {
                let ty = product(program, id).or_panic().fields[member]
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
                let ty = product(program, id).or_panic().fields[member]
                if mettle_ir.is_owned(program, ty) {
                    append_format(mut out, f"  call void @mettle.drop.product.field.{owner}.{p_index}.{member}(ptr %opt.drop.{index}, i32 0)\n")
                }
                append_format(mut out, f"  store i32 0, ptr %opt.drop.{index}\n")
            },
            Operation.SplitOwned(id, source, fields) => {
                append_format(mut out, f"  store i1 false, ptr %live{source}\n")
                let item = product(program, id).or_panic()
                for member in 0usize..fields.len() {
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
                append_format(mut out, f"  %field{index} = getelementptr ")
                append_product_type(mut out, id)
                out.push_str(", ptr ")
                append_value(mut out, value_at(block, block_id, base, operand))
                append_format(mut out, f", i32 0, i32 {member}\n  %v{index} = load ")
                append_data_type(mut out, program, product(program, id).or_panic().fields[member])
                append_format(mut out, f", ptr %field{index}\n")
            },
            Operation.BlackBox(ty, operand) => {
                let value = value_at(block, block_id, base, operand)
                let unit = ty.is_scalar(Scalar.Unit)
                if let DataType.Array(array) = ty {
                    append_array_copy(mut out, Value.Register(index), value, array.hosted_layout().or_panic().size)
                } else if !unit {
                    out.push_str("  store ")
                    append_data_type(mut out, program, ty)
                    out.push_str(" ")
                    append_value(mut out, value)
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
                let assembly = source - block.parameters.len()
                let operation = assembly_at(block, assembly)
                if operation.outputs.len() != 1usize {
                    let aggregate = base + assembly
                    append_format(mut out, f"  %v{index} = extractvalue ")
                    append_assembly_type(mut out, operation)
                    append_format(mut out, f" %v{aggregate}, {output}\n")
                }
            },
            Operation.StaticView(bytes, _) => {
                let module_index = function.module_index
                let function_index = function.index
                let length = bytes.len()
                append_format(mut out, f"  %v{index} = insertvalue {{ ptr, i64 }} {{ ptr @mettle.bytes.{module_index}.{function_index}.{index}, i64 0 }}, i64 {length}, 1\n")
            },
            Operation.StaticArrayIndex(array, subscript, scalar) => {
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
                append_format(mut out, f"  %v{index} = extractvalue {{ ptr, i64 }} ")
                append_value(mut out, value_at(block, block_id, base, operand))
                out.push_str(", 1\n")
            },
            Operation.TextBytes(_) | Operation.ByteSliceReborrow(_, _, _, _) | Operation.ByteSliceToRaw(_, _) | Operation.RawToByteSlice(_) => {},
            Operation.ByteArrayView(_, count, operand, _, _) => {
                append_format(mut out, f"  %array.bytes{index} = insertvalue {{ ptr, i64 }} zeroinitializer, ptr ")
                append_value(mut out, value_at(block, block_id, base, operand))
                append_format(mut out, f", 0\n  %v{index} = insertvalue {{ ptr, i64 }} %array.bytes{index}, i64 {count}, 1\n")
            },
            Operation.ByteParts(product, operand) => {
                let descriptor = value_at(block, block_id, base, operand)
                append_format(mut out, f"  %byte.data{index} = extractvalue {{ ptr, i64 }} ")
                append_value(mut out, descriptor)
                append_format(mut out, f", 0\n  %byte.len{index} = extractvalue {{ ptr, i64 }} ")
                append_value(mut out, descriptor)
                append_format(mut out, f", 1\n  %byte.parts{index} = insertvalue ")
                append_product_type(mut out, product)
                append_format(mut out, f" zeroinitializer, ptr %byte.data{index}, 0\n  %v{index} = insertvalue ")
                append_product_type(mut out, product)
                append_format(mut out, f" %byte.parts{index}, i64 %byte.len{index}, 1\n")
            },
            Operation.SliceIndex(operand, subscript, scalar, element, writable) => {
                let bytes = value_at(block, block_id, base, operand)
                let subscript = value_at(block, block_id, base, subscript)
                let offset = if scalar.is(Scalar.I32) {
                    append_format(mut out, f"  %subscript{index} = sext i32 ")
                    append_value(mut out, subscript)
                    out.push_str(" to i64\n")
                    Value.Subscript(index)
                } else { subscript }
                append_format(mut out, f"  %length{index} = extractvalue {{ ptr, i64 }} ")
                append_value(mut out, bytes)
                if scalar.is(Scalar.I32) { append_format(mut out, f", 1\n  %outside{index} = icmp uge i64 ") }
                else { append_format(mut out, f", 1\n  %bad{index} = icmp uge i64 ") }
                append_value(mut out, offset)
                append_format(mut out, f", %length{index}\n")
                if scalar.is(Scalar.I32) {
                    append_format(mut out, f"  %negative{index} = icmp slt i64 %subscript{index}, 0\n")
                    append_format(mut out, f"  %bad{index} = or i1 %negative{index}, %outside{index}\n")
                }
                append_guard(mut out, index, "bounds")
                append_format(mut out, f"  %bytes{index} = extractvalue {{ ptr, i64 }} ")
                append_value(mut out, bytes)
                if writable { append_format(mut out, f", 0\n  %v{index} = getelementptr inbounds ") }
                else { append_format(mut out, f", 0\n  %element{index} = getelementptr inbounds ") }
                append_data_type(mut out, program, element)
                append_format(mut out, f", ptr %bytes{index}, i64 ")
                append_value(mut out, offset)
                out.push_str("\n")
                if !writable {
                    append_format(mut out, f"  %v{index} = load ")
                    append_data_type(mut out, program, element)
                    append_format(mut out, f", ptr %element{index}\n")
                }
            },
            Operation.SliceRange(operand, lower, upper, inclusive, element) => {
                let bytes = value_at(block, block_id, base, operand)
                let start = value_at(block, block_id, base, lower)
                let end = if let present(bound) = upper {
                    let limit = value_at(block, block_id, base, bound)
                    append_format(mut out, f"  %length{index} = extractvalue {{ ptr, i64 }} ")
                    append_value(mut out, bytes)
                    append_format(mut out, f", 1\n  %outside{index} = icmp ")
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
                    append_format(mut out, f"  %end{index} = extractvalue {{ ptr, i64 }} ")
                    append_value(mut out, bytes)
                    out.push_str(", 1\n")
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
                append_format(mut out, f"\n  %bytes{index} = extractvalue {{ ptr, i64 }} ")
                append_value(mut out, bytes)
                append_format(mut out, f", 0\n  %slice{index} = getelementptr ")
                append_data_type(mut out, program, element)
                append_format(mut out, f", ptr %bytes{index}, i64 ")
                append_value(mut out, start)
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
                let from = llvm_type(source)
                let to = llvm_type(target)
                if source.is_float() && !target.is_float() {
                    let kind = if target.is_signed() { "si" } else { "ui" }
                    let src = llvm_float_name(source)
                    append_format(mut out, f"  %v{index} = call {to} @llvm.fpto{kind}.sat.{to}.{src}({from} ")
                    append_value(mut out, value_at(block, block_id, base, operand))
                    out.push_str(")\n")
                } else {
                    let opcode = if source.is_float() && target.is_float() {
                        if source.float_width() < target.float_width() { "fpext" }
                        else if source.float_width() > target.float_width() { "fptrunc" }
                        else { "bitcast" }
                    } else if target.is_float() {
                        if source.is_signed() { "sitofp" } else { "uitofp" }
                    } else if source.numeric_storage_width() > target.numeric_storage_width() { "trunc" }
                        else if source.numeric_storage_width() == target.numeric_storage_width() { "bitcast" }
                        else if source.is_signed() { "sext" } else { "zext" }
                    append_format(mut out, f"  %v{index} = {opcode} {from} ")
                    append_value(mut out, value_at(block, block_id, base, operand))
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
            Operation.PointerCast(_, _) | Operation.NullPointer(_) => {},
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
                    append_compare(mut out, index, comparison, scalar,
                        value_at(block, block_id, base, left), value_at(block, block_id, base, right))
                }
            },
            Operation.EnumTest(id, bits, operand) => {
                let item = enumeration(program, id).or_panic()
                let value = value_at(block, block_id, base, operand)
                if item.variants.is_empty() {
                    append_compare(mut out, index, Comparison.Equal, item.representation.tag().or_panic(), value, Value.Integer(bits))
                } else {
                    append_format(mut out, f"  %enum.tag.{index} = extractvalue ")
                    append_enum_type(mut out, id)
                    out.push_str(" ")
                    append_value(mut out, value)
                    out.push_str(", 0\n")
                    append_format(mut out, f"  %v{index} = icmp eq i32 %enum.tag.{index}, {bits}\n")
                }
            },
            Operation.ConstructVariant(id, ordinal, arguments) => {
                let variant = read enumeration(program, id).or_panic().variants[ordinal]
                if arguments.is_empty() { append_format(mut out, f"  %v{index}") }
                else { append_format(mut out, f"  %variant.init.{index}.0") }
                out.push_str(" = insertvalue ")
                append_enum_type(mut out, id)
                append_format(mut out, f" zeroinitializer, i32 {ordinal}, 0\n")
                for member in 0usize..arguments.len() {
                    let next = member + 1usize
                    if next == arguments.len() { append_format(mut out, f"  %v{index}") }
                    else { append_format(mut out, f"  %variant.init.{index}.{next}") }
                    out.push_str(" = insertvalue ")
                    append_enum_type(mut out, id)
                    append_format(mut out, f" %variant.init.{index}.{member}, ")
                    let ty = variant.types[member]
                    append_data_type(mut out, program, ty)
                    out.push_str(" ")
                    let value = if ty.is_scalar(Scalar.Unit) { Value.ZeroInitializer }
                        else { value_at(block, block_id, base, arguments[member]) }
                    append_value(mut out, value)
                    let field = variant.first + member
                    append_format(mut out, f", {field}\n")
                }
            },
            Operation.IndirectCall(target, id, arguments, _) =>
                append_indirect_call(mut out, program, block, block_id, base, target, id, arguments, present(index)),
            Operation.FunctionAddress(_, _) => {},
            Operation.Call(target, arguments) =>
                try append_call(mut out, program, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers),
            Operation.CallVariadic(target, arguments, variadic) =>
                try append_call(mut out, program, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers, variadic: variadic),
            Operation.RawWitnessCall(target, _, arguments) =>
                try append_call(mut out, program, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers),
            Operation.CaptureCall(target, arguments) =>
                try append_call(mut out, program, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers),
            Operation.CallWithArrays(target, arguments, arrays) =>
                try append_call(mut out, program, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers, arrays),
            Operation.StackSlice(_, element, operands) => {
                let count = operands.len()
                append_array_stores(mut out, block, block_id, base, index, 0usize, element, operands)
                append_format(mut out, f"  %v{index} = insertvalue {{ ptr, i64 }} %array.ptr.{index}.0, i64 {count}, 1\n")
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
                    append_value(mut out, value_at(block, block_id, base, value))
                    let field = if failed { 2usize } else { 1usize }
                    append_format(mut out, f", {field}\n")
                }
            },
            Operation.ConstructOptional(payload, value) => {
                if let present(slot) = value {
                    let optional = DataType.Optional(payload)
                    let data = payload.value_type()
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
                        append_value(mut out, value_at(block, block_id, base, slot))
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
                let fields = read mettle_ir.nominal_product(program, id).or_panic().fields
                for member in 0usize..arguments.len() {
                    append_format(mut out, f"  %field{index}.{member} = getelementptr inbounds ")
                    append_product_type(mut out, id)
                    append_format(mut out, f", ptr %v{index}, i32 0, i32 {member}\n")
                    let value = value_at(block, block_id, base, arguments[member])
                    let field = fields[member]
                    if let DataType.Array(array) = field {
                        append_array_copy(mut out, Value.FieldAddress(index, member), value, array.hosted_layout().or_panic().size)
                    } else {
                        out.push_str("  store ")
                        append_data_type(mut out, program, field)
                        out.push_str(" ")
                        append_value(mut out, value)
                        append_format(mut out, f", ptr %field{index}.{member}\n")
                    }
                }
            },
            Operation.InitializeResultField(id, member, operand) => {
                append_format(mut out, f"  %field{index}.{member} = getelementptr inbounds ")
                append_product_type(mut out, id)
                append_format(mut out, f", ptr %result.slot, i32 0, i32 {member}\n")
                let field = mettle_ir.product(program, id).or_panic().fields[member]
                let value = value_at(block, block_id, base, operand)
                if let DataType.Array(array) = field {
                    append_array_copy(mut out, Value.FieldAddress(index, member), value, array.hosted_layout().or_panic().size)
                } else {
                    out.push_str("  store ")
                    append_data_type(mut out, program, field)
                    out.push_str(" ")
                    append_value(mut out, value)
                    append_format(mut out, f", ptr %field{index}.{member}\n")
                }
            },
            Operation.ReadResultField(id, member) => {
                let field = mettle_ir.product(program, id).or_panic().fields[member]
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
                let fields = read mettle_ir.nominal_product(program, id).or_panic().fields
                for member in 0usize..arguments.len() {
                    if member + 1usize == arguments.len() { append_format(mut out, f"  %v{index}") }
                    else { append_format(mut out, f"  %field{index}.{member}") }
                    out.push_str(" = insertvalue ")
                    append_product_type(mut out, id)
                    if member == 0usize { out.push_str(" zeroinitializer") }
                    else {
                        let previous = member - 1usize
                        append_format(mut out, f" %field{index}.{previous}")
                    }
                    out.push_str(", ")
                    let value_type = fields[member]
                    append_data_type(mut out, program, value_type)
                    out.push_str(" ")
                    let value = if let DataType.Scalar(Scalar.Unit) = value_type { Value.ZeroInitializer }
                        else { value_at(block, block_id, base, arguments[member]) }
                    append_value(mut out, value)
                    append_format(mut out, f", {member}\n")
                }
            },
            Operation.Project(id, member, operand) => {
                append_format(mut out, f"  %v{index} = extractvalue ")
                append_product_type(mut out, id)
                out.push_str(" ")
                append_value(mut out, value_at(block, block_id, base, operand))
                append_format(mut out, f", {member}\n")
            }
        }
    }
    match read block.terminator {
        Terminator.Abort => out.push_str("  call void @llvm.trap()\n  unreachable\n"),
        Terminator.CallNever(target, arguments, variadic, span) => {
            try append_call(mut out, program, block, block_id, base, target, arguments, none, span, tracking, mut callers, variadic: variadic)
            out.push_str("  unreachable\n")
        },
        Terminator.Invoke(target, arguments, succeeded, failed, span) => {
            let (result, error) = match target {
                mettle_ir.InvokeTarget.Direct(id) | mettle_ir.InvokeTarget.DirectOwned(id, _, _) => {
                    let callee = function_at(program, id)
                    try append_call(mut out, program, block, block_id, base, id, arguments, none, span, tracking, mut callers)
                    let present(error) = callee.error else { core.panic.panic("verified invoke has no typed effect") }
                    (callee.result, error)
                },
                mettle_ir.InvokeTarget.Indirect(operand, contract) => {
                    let signature = read program.callables[contract]
                    append_indirect_call(mut out, program, block, block_id, base, operand, contract, arguments, none)
                    let present(error) = signature.error else { core.panic.panic("verified indirect invoke has no typed effect") }
                    (DataType.Scalar(signature.result), error.value_type())
                }
            }
            let yes = if let present(edge) = succeeded.as_view() { present(edge.block) } else { none }
            let (ok_root, err_root) = if let mettle_ir.InvokeTarget.DirectOwned(_, ok, err) = target { (ok, err) } else { (none, none) }
            append_tagged_dispatch(mut out, program, result, error, Value.Invoked(block_id), block_id, yes, failed.block, ok_root, err_root)
        },
        Terminator.SwitchOutcome(outcome, value, succeeded, failed) => {
            append_tagged_dispatch(mut out, program, outcome.ok.value_type(), outcome.err.value_type(),
                value_at(block, block_id, base, value), block_id, present(succeeded.block), failed.block)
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
            let value = value_at(block, block_id, base, value)
            append_format(mut out, f"  %invoke.tag.{block_id} = extractvalue ")
            append_data_type(mut out, program, optional)
            out.push_str(" ")
            append_value(mut out, value)
            out.push_str(", 0\n")
            let yes_block = yes.block
            let no_block = no.block
            append_format(mut out, f"  %optional.present.{block_id} = icmp eq i32 %invoke.tag.{block_id}, 1\n")
            append_format(mut out, f"  br i1 %optional.present.{block_id}, label %optional.ready.{block_id}, label %b{no_block}\noptional.ready.{block_id}:\n")
            if !payload.value_type().is_scalar(Scalar.Unit) {
                append_format(mut out, f"  %invoke.success.{block_id} = extractvalue ")
                append_data_type(mut out, program, optional)
                out.push_str(" ")
                append_value(mut out, value)
                out.push_str(", 1\n")
            }
            append_format(mut out, f"  br label %b{yes_block}\n")
        },
        Terminator.BranchVariant(id, ordinal, operand, yes, no) => {
            let variant = read enumeration(program, id).or_panic().variants[ordinal]
            let value = value_at(block, block_id, base, operand)
            append_format(mut out, f"  %variant.tag.{block_id} = extractvalue ")
            append_enum_type(mut out, id)
            out.push_str(" ")
            append_value(mut out, value)
            out.push_str(", 0\n")
            let failed = no.block
            let succeeded = yes.block
            append_format(mut out, f"  %variant.active.{block_id} = icmp eq i32 %variant.tag.{block_id}, {ordinal}\n")
            append_format(mut out, f"  br i1 %variant.active.{block_id}, label %variant.ready.{block_id}, label %b{failed}\n")
            append_format(mut out, f"variant.ready.{block_id}:\n")
            for member in 0usize..variant.types.len() {
                if variant.types[member].is_scalar(Scalar.Unit) { continue }
                append_format(mut out, f"  %variant.field.{block_id}.{member} = extractvalue ")
                append_enum_type(mut out, id)
                out.push_str(" ")
                append_value(mut out, value)
                let field = variant.first + member
                append_format(mut out, f", {field}\n")
            }
            append_format(mut out, f"  br label %b{succeeded}\n")
        },
        Terminator.BranchOwnedVariant(id, ordinal, source, fields, yes, no) => {
            let variant = read enumeration(program, id).or_panic().variants[ordinal]
            append_format(mut out, f"  %variant.tag.{block_id} = load i32, ptr %root{source}\n")
            let failed = no.block
            let succeeded = yes.block
            append_format(mut out, f"  %variant.active.{block_id} = icmp eq i32 %variant.tag.{block_id}, {ordinal}\n")
            append_format(mut out, f"  br i1 %variant.active.{block_id}, label %variant.ready.{block_id}, label %b{failed}\n")
            append_format(mut out, f"variant.ready.{block_id}:\n")
            append_format(mut out, f"  store i1 false, ptr %live{source}\n")
            var copy_index = 0usize
            for member in 0usize..variant.types.len() {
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
                        append_format(mut out, f"  %variant.src.{block_id}.{member} = getelementptr ")
                        append_enum_type(mut out, id)
                        append_format(mut out, f", ptr %root{source}, i32 0, i32 {field}\n  %variant.field.{block_id}.{copy_index} = load ")
                        append_data_type(mut out, program, ty)
                        append_format(mut out, f", ptr %variant.src.{block_id}.{member}\n")
                    }
                    copy_index += 1usize
                }
            }
            append_format(mut out, f"  br label %b{succeeded}\n")
        },
        Terminator.BranchReadVariant(id, ordinal, operand, yes, no) => {
            let variant = read enumeration(program, id).or_panic().variants[ordinal]
            let address = value_at(block, block_id, base, operand)
            let failed = no.block
            let succeeded = yes.block
            append_format(mut out, f"  %variant.tag.{block_id} = load i32, ptr ")
            append_value(mut out, address)
            out.push_str("\n")
            append_format(mut out, f"  %variant.active.{block_id} = icmp eq i32 %variant.tag.{block_id}, {ordinal}\n")
            append_format(mut out, f"  br i1 %variant.active.{block_id}, label %variant.ready.{block_id}, label %b{failed}\n")
            append_format(mut out, f"variant.ready.{block_id}:\n")
            for member in 0usize..variant.types.len() {
                let ty = variant.types[member]
                if ty.is_scalar(Scalar.Unit) { continue }
                let owned = mettle_ir.is_owned(program, ty)
                let name = if owned { "field" } else { "address" }
                append_format(mut out, f"  %variant.{name}.{block_id}.{member} = getelementptr ")
                append_enum_type(mut out, id)
                out.push_str(", ptr ")
                append_value(mut out, address)
                let field = variant.first + member
                append_format(mut out, f", i32 0, i32 {field}\n")
                if !owned {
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
            append_format(mut out, f"variant.ready.{block_id}:\n  %variant.field.{block_id}.0 = getelementptr ")
            append_data_type(mut out, program, DataType.Optional(mettle_types.CopyPayload.Product(id)))
            out.push_str(", ptr ")
            append_value(mut out, address)
            append_format(mut out, f", i32 0, i32 1\n  br label %b{succeeded}\n")
        },
        Terminator.Raise(raised) => {
            let present(error) = signature.error else { core.panic.panic("verified raise has no typed effect") }
            append_effect_return(mut out, program, result, error, value_at(block, block_id, base, raised), block_id, true)
        },
        Terminator.Return(returned) => {
            if signature.constructed_result().is_present() {
                out.push_str("  ret void\n")
                return
            }
            if let present(error) = signature.error {
                append_effect_return(mut out, program, result, error, value_at(block, block_id, base, returned), block_id, false)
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
            out.push_str("  br i1 ")
            append_value(mut out, value_at(block, block_id, base, condition))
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
    for module_index in 0usize..program.modules.len() {
        let module_ir = read program.modules[module_index]
        for index in 0usize..module_ir.functions.len() {
            let function = read module_ir.functions[index]
            has_frame = has_frame || !function.owned.is_empty()
            if function.blocks.is_empty(), let present(symbol) = function.c_symbol.as_view() {
                if imports.insert(symbol.name.as_slice().to_vec()) {
                    append_c_declaration(mut out, program, function, symbol)
                }
                continue
            }
            let (panics, aborts) = try append_function(mut out, program, FunctionId(module_index, index),
                function, checks, mut callers, mut cttz_widths, mut rotate_widths, mut float_casts, mut identities, mut repeat_types, mut array_copy,
                mut atomic_load, mut atomic_compare_exchange, mut cell_replacements)
            can_panic = can_panic || panics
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
            }
        }
    }
    for owner in 0usize..program.modules.len() {
        let enumerations = read program.modules[owner].enumerations
        for index in 0usize..enumerations.len() {
            if let present(item) = enumerations[index].as_view(), !item.copyable {
                has_drop_glue = true
                append_enum_drop(mut out, program, EnumId(owner, index))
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
    if can_panic {
        if let OverflowChecks.On = checks {
            for scalar in [Scalar.I8, Scalar.I16, Scalar.I32, Scalar.I64, Scalar.I128, Scalar.U8, Scalar.U16, Scalar.U32, Scalar.U64, Scalar.U128] {
                let ty = llvm_type(scalar)
                let sign = if scalar.is_signed() { "s" } else { "u" }
                for opcode in ["add", "sub", "mul"] {
                    append_format(mut out, f"declare {{ {ty}, i1 }} @llvm.{sign}{opcode}.with.overflow.{ty}({ty}, {ty})\n")
                }
            }
        }
        out.push_str("declare void @mettle_rt_panic(i32) noreturn\n")
    }
    let present(entry) = program.entry else { return take out }
    let module_index = entry.module_index
    let function_index = entry.index
    let entry_function = function_at(program, entry)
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
