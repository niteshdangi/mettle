import nylon_foundation.{ Span }
import nylon_frontend.{ BodyFacts, SourceFile }
import nylon_frontend as frontend
import nylon_ir.{ Arithmetic, Bitwise, Comparison, Function, Operation, Shift }
import nylon_syntax.{ SyntaxNode }
import super.{ Builder, LocalEvent, LoweringError, UnsupportedReason, Value }

internal fn binary(read types: nylon_types.TypeStore, read spelling: [u8], left: Value, right: Value, span: Span): Operation throws LoweringError {
    let a = left.slot
    let b = right.slot
    if let present(_) = types.pointer_of(left.value_type) {
        if spelling.len() == 2usize && spelling[1usize] == b'=' {
            if spelling[0usize] == b'=' { return Operation.PointerEqual(true, a, b) }
            if spelling[0usize] == b'!' { return Operation.PointerEqual(false, a, b) }
        }
        throw LoweringError.Inconsistent(span)
    }
    let scalar = try left.scalar(span)
    if read spelling == b"<<" { return Operation.Shift(Shift.Left, scalar, try right.scalar(span), a, b) }
    if read spelling == b">>" { return Operation.Shift(Shift.Right, scalar, try right.scalar(span), a, b) }
    if spelling.len() == 2usize && spelling[1usize] == b'=' {
        let comparison = match spelling[0usize] {
            b'=' => Comparison.Equal, b'!' => Comparison.NotEqual,
            b'<' => Comparison.LessEqual, b'>' => Comparison.GreaterEqual,
            _ => { throw LoweringError.Unsupported(span, UnsupportedReason.OperatorSpelling) }
        }
        return Operation.Compare(comparison, scalar, a, b)
    }
    if spelling.len() != 1usize { throw LoweringError.Unsupported(span, UnsupportedReason.OperatorSpelling) }
    if spelling[0usize] == b'<' { return Operation.Compare(Comparison.Less, scalar, a, b) }
    if spelling[0usize] == b'>' { return Operation.Compare(Comparison.Greater, scalar, a, b) }
    if spelling[0usize] == b'&' { return Operation.Bitwise(Bitwise.And, scalar, a, b) }
    if spelling[0usize] == b'|' { return Operation.Bitwise(Bitwise.Or, scalar, a, b) }
    if spelling[0usize] == b'^' { return Operation.Bitwise(Bitwise.Xor, scalar, a, b) }
    let operation = match spelling[0usize] {
        b'+' => Arithmetic.Add, b'-' => Arithmetic.Subtract, b'*' => Arithmetic.Multiply,
        b'/' => Arithmetic.Divide, b'%' => Arithmetic.Remainder,
        _ => { throw LoweringError.Unsupported(span, UnsupportedReason.OperatorSpelling) }
    }
    Operation.Arithmetic(operation, scalar, a, b)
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
