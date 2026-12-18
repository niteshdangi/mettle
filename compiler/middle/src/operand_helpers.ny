import nylon_foundation.{ Span }
import nylon_frontend.{ BodyFacts, SourceFile }
import nylon_frontend as frontend
import nylon_ir.{ Arithmetic, Bitwise, Comparison, Function, Operation, Shift }
import nylon_syntax.{ SyntaxNode }
import super.{ Builder, LocalEvent, LoweringError, UnsupportedReason, Value }

// The scalar binary operators lowering can emit. The spelling is parsed once into this enum, so
// the lowering below is an exhaustive match and a new operator cannot be forgotten in one branch.
copy enum BinaryOperator { Add, Subtract, Multiply, Divide, Remainder, BitAnd, BitOr, BitXor, ShiftLeft, ShiftRight, Equal, NotEqual, Less, LessEqual, Greater, GreaterEqual }

fn parse_binary_operator(read spelling: [u8]): BinaryOperator? {
    if read spelling == b"<<" { return present(BinaryOperator.ShiftLeft) }
    if read spelling == b">>" { return present(BinaryOperator.ShiftRight) }
    if read spelling == b"==" { return present(BinaryOperator.Equal) }
    if read spelling == b"!=" { return present(BinaryOperator.NotEqual) }
    if read spelling == b"<=" { return present(BinaryOperator.LessEqual) }
    if read spelling == b">=" { return present(BinaryOperator.GreaterEqual) }
    if spelling.len() != 1usize { return none }
    match spelling[0usize] {
        b'<' => present(BinaryOperator.Less),
        b'>' => present(BinaryOperator.Greater),
        b'&' => present(BinaryOperator.BitAnd),
        b'|' => present(BinaryOperator.BitOr),
        b'^' => present(BinaryOperator.BitXor),
        b'+' => present(BinaryOperator.Add),
        b'-' => present(BinaryOperator.Subtract),
        b'*' => present(BinaryOperator.Multiply),
        b'/' => present(BinaryOperator.Divide),
        b'%' => present(BinaryOperator.Remainder),
        _ => none
    }
}

internal fn binary(read types: nylon_types.TypeStore, read spelling: [u8], left: Value, right: Value, span: Span): Operation throws LoweringError {
    let a = left.slot
    let b = right.slot
    let parsed = parse_binary_operator(spelling)
    if let present(_) = types.pointer_of(left.value_type) {
        if let present(BinaryOperator.Equal) = parsed { return Operation.PointerEqual(true, a, b) }
        if let present(BinaryOperator.NotEqual) = parsed { return Operation.PointerEqual(false, a, b) }
        throw LoweringError.Inconsistent(span)
    }
    let scalar = try left.scalar(span)
    let present(kind) = parsed else { throw LoweringError.Unsupported(span, UnsupportedReason.OperatorSpelling) }
    match kind {
        BinaryOperator.ShiftLeft => Operation.Shift(Shift.Left, scalar, try right.scalar(span), a, b),
        BinaryOperator.ShiftRight => Operation.Shift(Shift.Right, scalar, try right.scalar(span), a, b),
        BinaryOperator.Equal => Operation.Compare(Comparison.Equal, scalar, a, b),
        BinaryOperator.NotEqual => Operation.Compare(Comparison.NotEqual, scalar, a, b),
        BinaryOperator.Less => Operation.Compare(Comparison.Less, scalar, a, b),
        BinaryOperator.LessEqual => Operation.Compare(Comparison.LessEqual, scalar, a, b),
        BinaryOperator.Greater => Operation.Compare(Comparison.Greater, scalar, a, b),
        BinaryOperator.GreaterEqual => Operation.Compare(Comparison.GreaterEqual, scalar, a, b),
        BinaryOperator.BitAnd => Operation.Bitwise(Bitwise.And, scalar, a, b),
        BinaryOperator.BitOr => Operation.Bitwise(Bitwise.Or, scalar, a, b),
        BinaryOperator.BitXor => Operation.Bitwise(Bitwise.Xor, scalar, a, b),
        BinaryOperator.Add => Operation.Arithmetic(Arithmetic.Add, scalar, a, b),
        BinaryOperator.Subtract => Operation.Arithmetic(Arithmetic.Subtract, scalar, a, b),
        BinaryOperator.Multiply => Operation.Arithmetic(Arithmetic.Multiply, scalar, a, b),
        BinaryOperator.Divide => Operation.Arithmetic(Arithmetic.Divide, scalar, a, b),
        BinaryOperator.Remainder => Operation.Arithmetic(Arithmetic.Remainder, scalar, a, b)
    }
}

internal fn operator(read source: SourceFile, item: SyntaxNode): read [u8] from source throws LoweringError {
    let present(token) = item.operation else { throw LoweringError.Inconsistent(item.span) }
    let span = source.syntax.tokens[token as usize].span
    read source.bytes.as_slice()[span.begin as usize..span.end as usize]
}

internal fn parameter_value<region r>(mut builder: Builder<region r>, read expressions: BodyFacts, read signature: frontend.Function,
    index: usize, span: Span): Value throws LoweringError {
    if builder.local_indices[signature.local_count + index].is_present() {
        let id = signature.local_count + index
        let position = try builder.local_position(id, span)
        let value = builder.locals[position].value
        if value.root.is_present() || expressions.parameter_is_taken(index) {
            builder.blocks[builder.current].locals.push(LocalEvent.Read(id, span))
        }
        return value
    }
    builder.emit_value(Operation.Parameter(index), signature.parameters[index], span)
    try builder.pop_value(span)
}
