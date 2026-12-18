import core.text.Text
import nylon_foundation.{ Span }
import nylon_syntax.{ NodeKind }
import nylon_types.{ Scalar }
import super.super.super.{ Binding, CheckError, CheckPhase, CheckReason, Constant, integer, unsupported }

pub fn supports(kind: NodeKind): bool {
    match kind {
        NodeKind.Integer | NodeKind.Floating | NodeKind.Boolean | NodeKind.Character | NodeKind.Byte => true,
        NodeKind.Text | NodeKind.Name | NodeKind.Field | NodeKind.Unit => true,
        NodeKind.Group | NodeKind.Cast | NodeKind.Unary | NodeKind.Binary | NodeKind.Coalesce | NodeKind.Index | NodeKind.Capture => true,
        NodeKind.OptionalField => true,
        NodeKind.Call | NodeKind.Tuple | NodeKind.Array | NodeKind.Repeat | NodeKind.If | NodeKind.Match => true,
        NodeKind.Block | NodeKind.Binding | NodeKind.Assign | NodeKind.Return | NodeKind.Present => true,
        NodeKind.Throw | NodeKind.Try | NodeKind.Success | NodeKind.Failure => true,
        NodeKind.While | NodeKind.Loop | NodeKind.For | NodeKind.Break | NodeKind.Continue => true,
        NodeKind.None | NodeKind.Unsafe | NodeKind.Condition | NodeKind.Conditions | NodeKind.DefaultValue => true,
        _ => false
    }
}

pub parent fn signed_number(scalar: Scalar, bits: u128): i128 {
    let shift = 128u32 - scalar.integer_width()
    ((bits << shift) as i128) >> shift
}

pub parent fn overflow(span: Span): CheckError {
    CheckError(CheckPhase.Constant, span, "required integer constant overflows", CheckReason.RequiredConstantOverflow)
}

// Inside a const fn body the seed reports overflow as a constant-expression failure.
pub parent fn evaluated_binary(read spelling: [u8], left_type: Scalar, right_type: Scalar,
    left: u128, right: u128, span: Span, depth: usize): u128 throws CheckError {
    match capture binary(spelling, left_type, right_type, left, right, span) {
        success(bits) => bits,
        failure(error) => {
            if depth > 0usize && error.reason.is(CheckReason.RequiredConstantOverflow) {
                throw CheckError(CheckPhase.Constant, error.span, "integer overflow in constant expression", CheckReason.ConstantOverflow)
            }
            throw error
        }
    }
}

pub parent fn checked_signed_bits(scalar: Scalar, result: i128?, span: Span): u128 throws CheckError {
    let present(value) = result else { throw overflow(span) }
    let bits = value as u128 & scalar.integer_mask()
    if signed_number(scalar, bits) != value { throw overflow(span) }
    bits
}

internal fn binary(read spelling: [u8], left_type: Scalar, right_type: Scalar,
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
        throw CheckError(CheckPhase.Feature, span, "unsupported operator in native required constant", CheckReason.UnsupportedFeature)
    }
    if operator == b"&&" || operator == b"||" { return right }
    if operator == b"==" { return (left == right) as u128 }
    if operator == b"!=" { return (left != right) as u128 }
    if operator == b"&" { return left & right }
    if operator == b"|" { return left | right }
    if operator == b"^" { return left ^ right }
    if left_type.is(Scalar.Char) {
        if operator == b"<" { return (left < right) as u128 }
        if operator == b"<=" { return (left <= right) as u128 }
        if operator == b">" { return (left > right) as u128 }
        if operator == b">=" { return (left >= right) as u128 }
    }
    let width = left_type.integer_width()
    if operator == b"<" || operator == b"<=" || operator == b">" || operator == b">=" {
        if left_type.is(Scalar.Bool) || width == 0u32 {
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
    if width == 0u32 {
        throw CheckError(CheckPhase.Feature, span, "unsupported operator in native required constant", CheckReason.UnsupportedFeature)
    }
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
    throw CheckError(CheckPhase.Feature, span, "unsupported operator in native required constant", CheckReason.UnsupportedFeature)
}
