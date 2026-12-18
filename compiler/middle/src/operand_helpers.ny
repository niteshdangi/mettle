import nylon_foundation.{ Span }
import nylon_frontend.{ BodyFacts, SourceFile }
import nylon_frontend as frontend
import nylon_ir.{ Arithmetic, Bitwise, Comparison, Function, Operation, Shift }
import nylon_syntax.{ NodeKind, SyntaxNode }
import super.{ Builder, LocalEvent, LoweringError, UnsupportedReason, Value }

// Parse syntax tokens once; the same operator is used for scheduling, lowering and borrow tracking.
internal copy enum Operator {
    Add, Subtract, Multiply, Divide, Remainder, BitAnd, BitOr, BitXor, ShiftLeft, ShiftRight,
    Equal, NotEqual, Less, LessEqual, Greater, GreaterEqual, ShortAnd, ShortOr, Coalesce,
    Assign, AddAssign, SubtractAssign, MultiplyAssign, DivideAssign, RemainderAssign, BitAndAssign,
    BitOrAssign, BitXorAssign, ShiftLeftAssign, ShiftRightAssign,
    Negate, Complement, Dereference, Take, Read, Mut, Let, Var, Range, InclusiveRange, As
}

internal fn parse_operator(read spelling: [u8]): Operator? {
    if read spelling == b"<<" { return present(Operator.ShiftLeft) }
    if read spelling == b">>" { return present(Operator.ShiftRight) }
    if read spelling == b"==" { return present(Operator.Equal) }
    if read spelling == b"!=" { return present(Operator.NotEqual) }
    if read spelling == b"<=" { return present(Operator.LessEqual) }
    if read spelling == b">=" { return present(Operator.GreaterEqual) }
    if read spelling == b"&&" { return present(Operator.ShortAnd) }
    if read spelling == b"||" { return present(Operator.ShortOr) }
    if read spelling == b"??" { return present(Operator.Coalesce) }
    if read spelling == b"+=" { return present(Operator.AddAssign) }
    if read spelling == b"-=" { return present(Operator.SubtractAssign) }
    if read spelling == b"*=" { return present(Operator.MultiplyAssign) }
    if read spelling == b"/=" { return present(Operator.DivideAssign) }
    if read spelling == b"%=" { return present(Operator.RemainderAssign) }
    if read spelling == b"&=" { return present(Operator.BitAndAssign) }
    if read spelling == b"|=" { return present(Operator.BitOrAssign) }
    if read spelling == b"^=" { return present(Operator.BitXorAssign) }
    if read spelling == b"<<=" { return present(Operator.ShiftLeftAssign) }
    if read spelling == b">>=" { return present(Operator.ShiftRightAssign) }
    if read spelling == b".." { return present(Operator.Range) }
    if read spelling == b"..=" { return present(Operator.InclusiveRange) }
    if read spelling == b"take" { return present(Operator.Take) }
    if read spelling == b"read" { return present(Operator.Read) }
    if read spelling == b"mut" { return present(Operator.Mut) }
    if read spelling == b"let" { return present(Operator.Let) }
    if read spelling == b"var" { return present(Operator.Var) }
    if read spelling == b"as" { return present(Operator.As) }
    if spelling.len() != 1usize { return none }
    match spelling[0usize] {
        b'<' => present(Operator.Less),
        b'>' => present(Operator.Greater),
        b'&' => present(Operator.BitAnd),
        b'|' => present(Operator.BitOr),
        b'^' => present(Operator.BitXor),
        b'+' => present(Operator.Add),
        b'-' => present(Operator.Subtract),
        b'*' => present(Operator.Multiply),
        b'/' => present(Operator.Divide),
        b'%' => present(Operator.Remainder),
        b'=' => present(Operator.Assign),
        b'!' => present(Operator.Complement),
        _ => none
    }
}

extend Operator {
    internal fn is(other: Operator): bool { (self as u32) == (other as u32) }

    internal fn comparison(): bool {
        match self {
            Operator.Equal | Operator.NotEqual | Operator.Less | Operator.LessEqual | Operator.Greater | Operator.GreaterEqual => true,
            _ => false
        }
    }

    internal fn equality(): bool { self.is(Operator.Equal) || self.is(Operator.NotEqual) }

    internal fn ordering(): bool {
        match self {
            Operator.Less | Operator.LessEqual | Operator.Greater | Operator.GreaterEqual => true,
            _ => false
        }
    }

    internal fn assignment_binary(): Operator? {
        match self {
            Operator.AddAssign => present(Operator.Add),
            Operator.SubtractAssign => present(Operator.Subtract),
            Operator.MultiplyAssign => present(Operator.Multiply),
            Operator.DivideAssign => present(Operator.Divide),
            Operator.RemainderAssign => present(Operator.Remainder),
            Operator.BitAndAssign => present(Operator.BitAnd),
            Operator.BitOrAssign => present(Operator.BitOr),
            Operator.BitXorAssign => present(Operator.BitXor),
            Operator.ShiftLeftAssign => present(Operator.ShiftLeft),
            Operator.ShiftRightAssign => present(Operator.ShiftRight),
            _ => none
        }
    }

    internal fn ordering_comparison(): Comparison? {
        match self {
            Operator.Less => present(Comparison.Less),
            Operator.LessEqual => present(Comparison.LessEqual),
            Operator.Greater => present(Comparison.Greater),
            Operator.GreaterEqual => present(Comparison.GreaterEqual),
            _ => none
        }
    }
}

internal fn binary(read types: nylon_types.TypeStore, kind: Operator, left: Value, right: Value, span: Span): Operation throws LoweringError {
    let a = left.slot
    let b = right.slot
    if let present(_) = types.pointer_of(left.value_type) {
        if kind.is(Operator.Equal) { return Operation.PointerEqual(true, a, b) }
        if kind.is(Operator.NotEqual) { return Operation.PointerEqual(false, a, b) }
        throw LoweringError.Inconsistent(span)
    }
    let scalar = try left.scalar(span)
    match kind {
        Operator.ShiftLeft => Operation.Shift(Shift.Left, scalar, try right.scalar(span), a, b),
        Operator.ShiftRight => Operation.Shift(Shift.Right, scalar, try right.scalar(span), a, b),
        Operator.Equal => Operation.Compare(Comparison.Equal, scalar, a, b),
        Operator.NotEqual => Operation.Compare(Comparison.NotEqual, scalar, a, b),
        Operator.Less => Operation.Compare(Comparison.Less, scalar, a, b),
        Operator.LessEqual => Operation.Compare(Comparison.LessEqual, scalar, a, b),
        Operator.Greater => Operation.Compare(Comparison.Greater, scalar, a, b),
        Operator.GreaterEqual => Operation.Compare(Comparison.GreaterEqual, scalar, a, b),
        Operator.BitAnd => Operation.Bitwise(Bitwise.And, scalar, a, b),
        Operator.BitOr => Operation.Bitwise(Bitwise.Or, scalar, a, b),
        Operator.BitXor => Operation.Bitwise(Bitwise.Xor, scalar, a, b),
        Operator.Add => Operation.Arithmetic(Arithmetic.Add, scalar, a, b),
        Operator.Subtract => Operation.Arithmetic(Arithmetic.Subtract, scalar, a, b),
        Operator.Multiply => Operation.Arithmetic(Arithmetic.Multiply, scalar, a, b),
        Operator.Divide => Operation.Arithmetic(Arithmetic.Divide, scalar, a, b),
        Operator.Remainder => Operation.Arithmetic(Arithmetic.Remainder, scalar, a, b),
        _ => throw LoweringError.Unsupported(span, UnsupportedReason.OperatorSpelling)
    }
}

internal fn optional_operator(read source: SourceFile, item: SyntaxNode): Operator? {
    let present(token) = item.operation else { return none }
    let span = source.syntax.tokens[token as usize].span
    let spelling = read source.bytes.as_slice()[span.begin as usize..span.end as usize]
    let present(kind) = parse_operator(spelling) else { return none }
    if item.kind.is(NodeKind.Unary) {
        if kind.is(Operator.Subtract) { return present(Operator.Negate) }
        if kind.is(Operator.Multiply) { return present(Operator.Dereference) }
    }
    present(kind)
}

internal fn operator(read source: SourceFile, item: SyntaxNode): Operator throws LoweringError {
    if item.operation.is_none() { throw LoweringError.Inconsistent(item.span) }
    let present(kind) = optional_operator(source, item) else { throw LoweringError.Unsupported(item.span, UnsupportedReason.OperatorSpelling) }
    kind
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
