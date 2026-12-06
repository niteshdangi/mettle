import alloc.hash_map.Set
import alloc.vec.{ List, with_capacity }
import mettle_foundation.Span
import mettle_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import mettle_types.{ Scalar, TypeIdentity }
import super.super.{ source_file, Binding, BodyFacts, CheckError, CheckPhase, Constant, ConstantType, IntegerMethod, SourceModule, child, node, operator_span }

pub fn supports(kind: NodeKind): bool {
    match kind {
        NodeKind.Integer | NodeKind.Floating | NodeKind.Boolean | NodeKind.Character | NodeKind.Text | NodeKind.Name | NodeKind.Field => true,
        NodeKind.Group | NodeKind.Cast | NodeKind.Unary | NodeKind.Binary | NodeKind.Index => true,
        _ => false
    }
}

fn signed_number(scalar: Scalar, bits: u128): i128 {
    let shift = 128u32 - scalar.integer_width()
    ((bits << shift) as i128) >> shift
}

fn overflow(span: Span): CheckError {
    CheckError(CheckPhase.Constant, span, "required integer constant overflows")
}

fn checked_signed_bits(scalar: Scalar, result: i128?, span: Span): u128 throws CheckError {
    let present(value) = result else { throw overflow(span) }
    let bits = value as u128 & scalar.integer_mask()
    if signed_number(scalar, bits) != value { throw overflow(span) }
    bits
}

fn binary(read spelling: [u8], left_type: Scalar, right_type: Scalar,
    left: u128, right: u128, span: Span): u128 throws CheckError {
    let operator = read spelling[..]
    if left_type.is_float() {
        if left_type.is(Scalar.F32) {
            let a = f32.from_bits(left as u32)
            let b = f32.from_bits(right as u32)
            if operator == b"+" { return (a + b).to_bits() as u128 }
            if operator == b"-" { return (a - b).to_bits() as u128 }
            if operator == b"*" { return (a * b).to_bits() as u128 }
            if operator == b"/" { return (a / b).to_bits() as u128 }
            if operator == b"%" { return (a % b).to_bits() as u128 }
            if operator == b"==" { return (a == b) as u128 }
            if operator == b"!=" { return (a != b) as u128 }
            if operator == b"<" { return (a < b) as u128 }
            if operator == b"<=" { return (a <= b) as u128 }
            if operator == b">" { return (a > b) as u128 }
            if operator == b">=" { return (a >= b) as u128 }
        } else {
            let a = f64.from_bits(left as u64)
            let b = f64.from_bits(right as u64)
            if operator == b"+" { return (a + b).to_bits() as u128 }
            if operator == b"-" { return (a - b).to_bits() as u128 }
            if operator == b"*" { return (a * b).to_bits() as u128 }
            if operator == b"/" { return (a / b).to_bits() as u128 }
            if operator == b"%" { return (a % b).to_bits() as u128 }
            if operator == b"==" { return (a == b) as u128 }
            if operator == b"!=" { return (a != b) as u128 }
            if operator == b"<" { return (a < b) as u128 }
            if operator == b"<=" { return (a <= b) as u128 }
            if operator == b">" { return (a > b) as u128 }
            if operator == b">=" { return (a >= b) as u128 }
        }
        throw CheckError(CheckPhase.Feature, span, "unsupported operator in native required constant")
    }
    if operator == b"&&" || operator == b"||" { return right }
    if operator == b"==" { return (left == right) as u128 }
    if operator == b"!=" { return (left != right) as u128 }
    let width = left_type.integer_width()
    if operator == b"<" || operator == b"<=" || operator == b">" || operator == b">=" {
        if left_type.is(Scalar.Bool) {
            throw CheckError(CheckPhase.Constant, span, "ordering operator does not apply to bool")
        }
        let sign = if left_type.is_signed() { 1u128 << (width - 1u32) } else { 0u128 }
        let a = left ^ sign
        let b = right ^ sign
        if operator == b"<" { return (a < b) as u128 }
        if operator == b"<=" { return (a <= b) as u128 }
        if operator == b">" { return (a > b) as u128 }
        return (a >= b) as u128
    }
    if operator == b"&" { return left & right }
    if operator == b"|" { return left | right }
    if operator == b"^" { return left ^ right }
    if operator == b"<<" || operator == b">>" {
        if right >= width as u128 || (right_type.is_signed() && signed_number(right_type, right) < 0i128) {
            throw CheckError(CheckPhase.Constant, span, "invalid shift in constant expression")
        }
        let count = right as u32
        let value = if operator == b"<<" { left << count }
            else if left_type.is_signed() { (signed_number(left_type, left) >> count) as u128 }
            else { left >> count }
        return value & left_type.integer_mask()
    }
    let division = operator == b"/" || operator == b"%"
    if division && right == 0u128 {
        throw CheckError(CheckPhase.Constant, span, "division by zero in constant expression")
    }
    if left_type.is_signed() {
        let a = signed_number(left_type, left)
        let b = signed_number(left_type, right)
        if operator == b"+" { return try checked_signed_bits(left_type, a.checked_add(b), span) }
        if operator == b"-" { return try checked_signed_bits(left_type, a.checked_sub(b), span) }
        if operator == b"*" { return try checked_signed_bits(left_type, a.checked_mul(b), span) }
        if division {
            if b == -1i128 && left == 1u128 << (width - 1u32) { throw overflow(span) }
            return (if operator == b"/" { a / b } else { a % b }) as u128 & left_type.integer_mask()
        }
    } else {
        if operator == b"/" { return left / right }
        if operator == b"%" { return left % right }
        if operator == b"+" || operator == b"-" || operator == b"*" {
            let result = if operator == b"+" { left.checked_add(right) }
                else if operator == b"-" { left.checked_sub(right) }
                else { left.checked_mul(right) }
            let present(bits) = result else { throw overflow(span) }
            if bits > left_type.integer_mask() { throw overflow(span) }
            return bits
        }
    }
    throw CheckError(CheckPhase.Feature, span, "unsupported operator in native required constant")
}

copy enum Work {
    Enter(usize, Span), Save(usize),
    EnterArray(usize), ArrayElement(usize, usize, bool),
    Visit(usize, NodeId), Unary(usize, NodeId), Cast(usize, NodeId), ArrayIndex(usize, NodeId, usize),
    Left(usize, NodeId), Right(usize, NodeId, Value), IntegerMethod(usize, NodeId, IntegerMethod)
}

pub copy enum Value { Bits(u128), Identity(TypeIdentity), Text(usize, Span) }

extend Value {
    fn bits(span: Span): u128 throws CheckError {
        let Value.Bits(bits) = self else {
            throw CheckError(CheckPhase.Type, span, "type identities support equality comparisons only")
        }
        bits
    }
}

fn operand_type(read expressions: BodyFacts, read parsed: Parsed, item: SyntaxNode, index: u32): Scalar {
    let fact = expressions.expression(child(parsed, item, index))
    fact.or_panic().scalar.or_panic()
}

pub fn evaluate(read sources: List<SourceModule>, read declarations: List<Constant>,
    read bodies: List<BodyFacts>): List<Value?> throws CheckError {
    var values = with_capacity<Value?>(declarations.len())
    var visiting = List<bool>()
    visiting.resize(declarations.len(), false)
    var work = List<Work>()
    var completed_arrays = Set<usize>()
    var operands = List<Value>()
    for _ in 0usize..declarations.len() { values.push(none) }
    for index in 0usize..declarations.len() {
        if values[index].is_present() || completed_arrays.contains(index) { continue }
        let declaration = declarations[index]
        if let ConstantType.StaticAtomic(_, _) | ConstantType.StaticOptionalCell(_, _) | ConstantType.StaticProduct(_, _) | ConstantType.Deferred(_) = declaration.ty { continue }
        if declaration.elements.is_present() {
            work.push(Work.EnterArray(index))
        } else {
            let span = node(source_file(sources, declaration.module_index).syntax, declaration.initializer).span
            work.push(Work.Enter(index, span))
        }
        while let present(task) = work.pop() {
            let (constant, id) = match task {
                Work.Enter(index, at) => {
                    if let present(value) = values[index] {
                        operands.push(value)
                    } else {
                        if visiting[index] {
                            let message = if let ConstantType.StaticScalar(_, _) = declarations[index].ty {
                                "cycle in required static initialization"
                            } else { "cycle in required constant" }
                            throw CheckError(CheckPhase.Constant, at, message)
                        }
                        visiting[index] = true
                        let declaration = declarations[index]
                        work.push(Work.Save(index))
                        work.push(Work.Visit(index, declaration.initializer))
                    }
                    continue
                },
                Work.Save(index) => {
                    values[index] = present(operands[operands.len() - 1usize])
                    visiting[index] = false
                    continue
                },
                Work.EnterArray(index) => {
                    if completed_arrays.contains(index) { continue }
                    let present(array) = declarations[index].elements else { panic("missing checked array extent") }
                    if visiting[index] {
                        throw CheckError(CheckPhase.Constant, array.declaration, "cycle in required static initialization")
                    }
                    visiting[index] = true
                    work.push(Work.ArrayElement(index, 0usize, false))
                    continue
                },
                Work.ArrayElement(index, position, has_result) => {
                    if has_result { let _ = operands.pop().or_panic() }
                    let present(array) = declarations[index].elements else { panic("missing checked array extent") }
                    if position == array.count {
                        visiting[index] = false
                        let _ = completed_arrays.insert(index)
                    } else {
                        work.push(Work.ArrayElement(index, position + 1usize, true))
                        let element = array.start + position
                        let source = source_file(sources, declarations[element].module_index)
                        work.push(Work.Enter(element, node(source.syntax, declarations[element].initializer).span))
                    }
                    continue
                },
                Work.Visit(index, id) | Work.Unary(index, id) | Work.Cast(index, id) => (index, id),
                Work.Left(index, id) | Work.Right(index, id, _) | Work.IntegerMethod(index, id, _) | Work.ArrayIndex(index, id, _) => (index, id)
            }
            let source = source_file(sources, declarations[constant].module_index)
            let parsed = read source.syntax
            let expressions = bodies.get(constant).or_panic()
            let item = node(parsed, id)
            match task {
                Work.Visit(_, _) => {
                    let fact = expressions.expression(id)
                    let fact = fact.or_panic()
                    if let present(bits) = fact.integer {
                        operands.push(Value.Bits(bits))
                        continue
                    }
                    if let present(Binding.TypeIdentity(identity)) = fact.binding {
                        operands.push(Value.Identity(identity))
                        continue
                    }
                    match item.kind {
                        NodeKind.Boolean => operands.push(Value.Bits((source.bytes[item.span.begin as usize] == b't') as u128)),
                        NodeKind.Text => operands.push(Value.Text(declarations[constant].module_index, item.span)),
                        NodeKind.Name | NodeKind.Field => {
                            let present(Binding.Constant(target)) = fact.binding else { panic("missing checked constant reference") }
                            work.push(Work.Enter(target, item.span))
                        },
                        NodeKind.Group => work.push(Work.Visit(constant, child(parsed, item, 0u32))),
                        NodeKind.Index => {
                            let present(Binding.ConstantArrayIndex(target)) = fact.binding else { panic("missing checked array reference") }
                            work.push(Work.ArrayIndex(constant, id, target))
                            work.push(Work.Visit(constant, child(parsed, item, 1u32)))
                        },
                        NodeKind.Unary | NodeKind.Cast | NodeKind.Binary => {
                            work.push(if item.kind.is(NodeKind.Unary) { Work.Unary(constant, id) }
                                else if item.kind.is(NodeKind.Cast) { Work.Cast(constant, id) }
                                else { Work.Left(constant, id) })
                            work.push(Work.Visit(constant, child(parsed, item, 0u32)))
                        },
                        NodeKind.Call => {
                            let present(Binding.IntegerMethod(method)) = fact.binding else { panic("missing checked constant method") }
                            let callee = node(parsed, child(parsed, item, 0u32))
                            let arguments = node(parsed, child(parsed, item, 1u32))
                            work.push(Work.IntegerMethod(constant, id, method))
                            if arguments.children.begin != arguments.children.end {
                                work.push(Work.Visit(constant, child(parsed, arguments, 0u32)))
                            }
                            work.push(Work.Visit(constant, child(parsed, callee, 0u32)))
                        },
                        _ => panic("missing checked constant operation")
                    }
                },
                Work.Unary(_, _) => {
                    let bits = try operands.pop().or_panic().bits(item.span)
                    let scalar = operand_type(expressions, parsed, item, 0u32)
                    let span = try operator_span(parsed, item)
                    let operator = read source.bytes.as_slice()[span.begin as usize..span.end as usize]
                    if operator == b"!" {
                        operands.push(Value.Bits(if scalar.is(Scalar.Bool) { (bits == 0u128) as u128 }
                            else { bits ^ scalar.integer_mask() }))
                    } else if scalar.is(Scalar.F32) {
                        operands.push(Value.Bits(bits ^ 0x80000000u128))
                    } else if scalar.is(Scalar.F64) {
                        operands.push(Value.Bits(bits ^ 0x8000000000000000u128))
                    } else {
                        operands.push(Value.Bits(try checked_signed_bits(scalar, 0i128.checked_sub(signed_number(scalar, bits)), item.span)))
                    }
                },
                Work.Cast(_, _) => {
                    let bits = try operands.pop().or_panic().bits(item.span)
                    let scalar = operand_type(expressions, parsed, item, 0u32)
                    let fact = expressions.expression(id)
                    let target = fact.or_panic().scalar.or_panic()
                    if scalar.is_float() || target.is_float() {
                        let out = if scalar.is(Scalar.F32) && target.is(Scalar.F64) {
                            (f32.from_bits(bits as u32) as f64).to_bits() as u128
                        } else if scalar.is(Scalar.F64) && target.is(Scalar.F32) {
                            (f64.from_bits(bits as u64) as f32).to_bits() as u128
                        } else if scalar.is(target) {
                            bits
                        } else if target.is(Scalar.F32) {
                            (if scalar.is_signed() { signed_number(scalar, bits) as f32 } else { bits as f32 }).to_bits() as u128
                        } else if target.is(Scalar.F64) {
                            (if scalar.is_signed() { signed_number(scalar, bits) as f64 } else { bits as f64 }).to_bits() as u128
                        } else {
                            let value = if scalar.is(Scalar.F32) { f32.from_bits(bits as u32) as f64 } else { f64.from_bits(bits as u64) }
                            if target.is_signed() { (value as i128) as u128 & target.integer_mask() }
                            else { (value as u128) & target.integer_mask() }
                        }
                        operands.push(Value.Bits(out))
                    } else {
                        let extended = if scalar.is_signed() { signed_number(scalar, bits) as u128 } else { bits }
                        operands.push(Value.Bits(if target.is(Scalar.Char) { extended } else { extended & target.integer_mask() }))
                    }
                },
                Work.ArrayIndex(_, _, target) => {
                    let at = node(parsed, child(parsed, item, 1u32)).span
                    let offset = try operands.pop().or_panic().bits(at)
                    let present(array) = declarations[target].elements else { panic("missing checked array extent") }
                    if offset >= array.count as u128 {
                        throw CheckError(CheckPhase.Constant, at, "array index is out of bounds")
                    }
                    work.push(Work.Enter(array.start + offset as usize, item.span))
                    work.push(Work.EnterArray(target))
                },
                Work.Left(_, _) => {
                    let left = operands.pop().or_panic()
                    let span = try operator_span(parsed, item)
                    let operator = read source.bytes.as_slice()[span.begin as usize..span.end as usize]
                    if let Value.Bits(bits) = left,
                        (operator == b"&&" && bits == 0u128) || (operator == b"||" && bits != 0u128) {
                        operands.push(left)
                    } else {
                        work.push(Work.Right(constant, id, left))
                        work.push(Work.Visit(constant, child(parsed, item, 1u32)))
                    }
                },
                Work.Right(_, _, left) => {
                    let right = operands.pop().or_panic()
                    let span = try operator_span(parsed, item)
                    let operator = read source.bytes.as_slice()[span.begin as usize..span.end as usize]
                    if let Value.Identity(lhs) = left, let Value.Identity(rhs) = right, operator == b"==" || operator == b"!=" {
                        let equal = lhs.key() == rhs.key()
                        operands.push(Value.Bits((equal == (operator == b"==")) as u128))
                    } else {
                        operands.push(Value.Bits(try binary(operator, operand_type(expressions, parsed, item, 0u32),
                            operand_type(expressions, parsed, item, 1u32), try left.bits(item.span), try right.bits(item.span), item.span)))
                    }
                },
                Work.IntegerMethod(_, _, method) => {
                    let callee = node(parsed, child(parsed, item, 0u32))
                    let scalar = operand_type(expressions, parsed, callee, 0u32)
                    let bits = try operands.pop().or_panic().bits(item.span)
                    if let IntegerMethod.TrailingZeros = method {
                        operands.push(Value.Bits((if bits == 0u128 { scalar.integer_width() } else { bits.trailing_zeros() }) as u128))
                    } else {
                        let left = try operands.pop().or_panic().bits(item.span)
                        let value = match method {
                            IntegerMethod.WrappingAdd => left.wrapping_add(bits),
                            IntegerMethod.WrappingSub => left.wrapping_sub(bits),
                            IntegerMethod.WrappingMul => left.wrapping_mul(bits),
                            IntegerMethod.RotateRight => {
                                let width = scalar.integer_width()
                                let count = bits as u32 % width
                                if count == 0u32 { left } else { (left >> count) | (left << (width - count)) }
                            },
                            IntegerMethod.TrailingZeros => panic("invalid binary constant method")
                        }
                        operands.push(Value.Bits(value & scalar.integer_mask()))
                    }
                },
                _ => panic("unexpected constant evaluation task")
            }
        }
        if declaration.elements.is_none() { let _ = operands.pop().or_panic() }
    }
    take values
}
