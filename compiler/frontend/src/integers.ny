import nylon_foundation.Span
import nylon_types.{ Scalar }
import super.{ CheckError, CheckPhase, CheckReason }
import super.syntax_access.{ unsupported_reason }

internal fn integer_type(read spelling: [u8]): Scalar? {
    if read spelling == b"i32" { present(Scalar.I32) }
    else if read spelling == b"i8" { present(Scalar.I8) }
    else if read spelling == b"i16" { present(Scalar.I16) }
    else if read spelling == b"i64" { present(Scalar.I64) }
    else if read spelling == b"i128" { present(Scalar.I128) }
    else if read spelling == b"isize" { present(Scalar.Isize) }
    else if read spelling == b"u8" { present(Scalar.U8) }
    else if read spelling == b"u16" { present(Scalar.U16) }
    else if read spelling == b"u32" { present(Scalar.U32) }
    else if read spelling == b"u64" { present(Scalar.U64) }
    else if read spelling == b"u128" { present(Scalar.U128) }
    else if read spelling == b"usize" { present(Scalar.Usize) }
    else { none }
}

internal fn integer_magnitude(read bytes: [u8], span: Span): (usize, u128) throws CheckError {
    var position = 0usize
    var radix = 10u128
    if bytes.len() >= 2usize && bytes[0] == b'0' {
        radix = match bytes[1] {
            b'x' => 16u128, b'o' => 8u128, b'b' => 2u128, _ => 10u128
        }
        if radix != 10u128 { position = 2usize }
    }
    var magnitude = 0u128
    var needs_digit = true
    var has_digit = false
    let maximum = 340282366920938463463374607431768211455u128
    let limit = maximum / radix
    let last_digit = maximum % radix
    while position < bytes.len() {
        let byte = bytes[position]
        if byte == b'_' {
            if radix == 10u128 && needs_digit {
                throw CheckError(CheckPhase.Lex, span, "numeric separators must occur between digits")
            }
            needs_digit = true
            position += 1usize
            continue
        }
        let digit = if byte >= b'0' && byte <= b'9' { (byte - b'0') as u128 }
            else if radix == 16u128 && byte >= b'a' && byte <= b'f' { (byte - b'a') as u128 + 10u128 }
            else if radix == 16u128 && byte >= b'A' && byte <= b'F' { (byte - b'A') as u128 + 10u128 }
            else { break }
        if digit >= radix { throw CheckError(CheckPhase.Lex, span, "malformed integer literal") }
        if magnitude > limit || (magnitude == limit && digit > last_digit) {
            throw CheckError(CheckPhase.Type, span, "integer literal exceeds 128 bits")
        }
        magnitude = magnitude * radix + digit
        needs_digit = false
        has_digit = true
        position += 1usize
    }
    if radix == 10u128 && needs_digit {
        throw CheckError(CheckPhase.Lex, span, "numeric separators must occur between digits")
    }
    if !has_digit { throw CheckError(CheckPhase.Lex, span, "integer literal requires digits") }
    (position, magnitude)
}

internal fn integer(read bytes: [u8], span: Span): (Scalar?, u128) throws CheckError {
    let (position, magnitude) = try integer_magnitude(bytes, span)
    if position == bytes.len() { return (none, magnitude) }
    let suffix = read bytes[position..bytes.len()]
    if let present(scalar) = integer_type(suffix) { return (present(scalar), magnitude) }
    if suffix == b"i128" || suffix == b"u128" {
        throw unsupported_reason(span, CheckReason.UnsupportedIntegerLiteral)
    }
    throw CheckError(CheckPhase.Lex, span, "malformed integer literal")
}
