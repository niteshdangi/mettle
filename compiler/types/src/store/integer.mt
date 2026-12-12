// Port of the integer-constant arithmetic of bootstrap/types/integer.cpp and the literal range
// checks of numeric.cpp. A magnitude is the seed's two-word array held as one u128.
import alloc.vec.List
import super.records.{ NumericLiteral, TypeId }
import super.numeric.{ integer_equivalent, integer_width, is_integer, is_signed_integer }

pub copy type ConstantError { pub message: read [u8] from static }

fn magnitude(read value: NumericLiteral): u128 { ((value.high as u128) << 64u128) | (value.low as u128) }

fn literal(bits: u128, negative: bool): NumericLiteral {
    NumericLiteral(bits as u64, (bits >> 64u128) as u64, List<u8>(), negative, none)
}

fn bit_width(value: u128): u32 {
    var width = 0u32
    var rest = value
    while rest != 0u128 {
        width += 1u32
        rest >>= 1u128
    }
    width
}

fn mask(width: u32): u128 {
    if width >= 128u32 { return 340282366920938463463374607431768211455u128 }
    (1u128 << width as u128) - 1u128
}

fn encode(read value: NumericLiteral, width: u32): u128 {
    let bits = if value.negative { 0u128 - magnitude(value) } else { magnitude(value) }
    bits & mask(width)
}

fn decode(raw: u128, ty: TypeId): NumericLiteral {
    let width = integer_width(ty)
    let bound = mask(width)
    var bits = raw & bound
    let negative = is_signed_integer(ty) && ((bits >> (width - 1u32) as u128) & 1u128) != 0u128
    if negative { bits = (0u128 - bits) & bound }
    literal(bits, negative)
}

fn boolean(value: bool): NumericLiteral { literal(if value { 1u128 } else { 0u128 }, false) }

pub fn integer_literal(value: i64): NumericLiteral { NumericLiteral.integer(value) }

pub fn integer_literal_name(read value: NumericLiteral): List<u8> {
    var rest = magnitude(value)
    var digits = List<u8>()
    loop {
        digits.insert(0usize, b'0' + (rest % 10u128) as u8)
        rest /= 10u128
        if rest == 0u128 { break }
    }
    if value.negative && magnitude(value) != 0u128 { digits.insert(0usize, b'-') }
    digits
}

pub fn compare_integers(read left: NumericLiteral, read right: NumericLiteral): i32 {
    if left.negative != right.negative { return if left.negative { -1i32 } else { 1i32 } }
    let a = magnitude(left)
    let b = magnitude(right)
    let order = if a == b { 0i32 } else if a < b { -1i32 } else { 1i32 }
    if left.negative { 0i32 - order } else { order }
}

pub fn integer_minimum(ty: TypeId): NumericLiteral {
    if is_signed_integer(ty) { return literal(1u128 << (integer_width(ty) - 1u32) as u128, true) }
    literal(0u128, false)
}

pub fn integer_maximum(ty: TypeId): NumericLiteral {
    literal(mask(integer_width(ty) - if is_signed_integer(ty) { 1u32 } else { 0u32 }), false)
}

pub fn integer_minimum_on(ty: TypeId, pointer_bits: u32): NumericLiteral { integer_minimum(integer_equivalent(ty, pointer_bits)) }
pub fn integer_maximum_on(ty: TypeId, pointer_bits: u32): NumericLiteral { integer_maximum(integer_equivalent(ty, pointer_bits)) }

pub fn integer_literal_fits(read value: NumericLiteral, ty: TypeId): bool {
    if (!is_integer(ty) && !ty.same(TypeId.bool()) && !ty.same(TypeId.char())) || !value.floating.is_empty() ||
        value.floating_bits.is_present() || (value.negative && !is_signed_integer(ty)) { return false }
    let width = integer_width(ty)
    let bits_value = magnitude(value)
    if ty.same(TypeId.char()) {
        return bits_value <= 1114111u128 && !(bits_value >= 55296u128 && bits_value <= 57343u128)
    }
    let bits = bit_width(bits_value)
    if !is_signed_integer(ty) { return bits <= width }
    if bits < width { return true }
    if !value.negative || bits != width { return false }
    bits_value == 1u128 << (width - 1u32) as u128
}

pub fn integer_literal_fits_on(read value: NumericLiteral, ty: TypeId, pointer_bits: u32): bool {
    integer_literal_fits(value, integer_equivalent(ty, pointer_bits))
}

fn arithmetic(read op_text: [u8], read a: NumericLiteral, read b: NumericLiteral, mut overflow: bool): NumericLiteral {
    let op = read op_text[..]
    overflow = false
    let left = magnitude(a)
    let right = magnitude(b)
    var negative = false
    var bits = 0u128
    if op == b"*" {
        negative = a.negative != b.negative
        if left != 0u128 && right > 340282366920938463463374607431768211455u128 / left { overflow = true }
        bits = left * right
        if overflow { bits = left.wrapping_mul(right) }
    } else {
        let subtracted = b.negative != (op == b"-")
        if a.negative == subtracted {
            negative = a.negative
            bits = left.wrapping_add(right)
            overflow = bits < left
        } else if left >= right {
            negative = a.negative
            bits = left - right
        } else {
            negative = subtracted
            bits = right - left
        }
    }
    if !overflow && bits == 0u128 { negative = false }
    literal(bits, negative)
}

pub fn evaluate_integer_constant_on(read op: [u8], ty: TypeId, read a: NumericLiteral, read b: NumericLiteral,
    pointer_bits: u32): NumericLiteral throws ConstantError {
    try evaluate_integer_constant(op, integer_equivalent(ty, pointer_bits), a, b)
}

pub fn evaluate_integer_constant(read op_text: [u8], ty: TypeId, read a: NumericLiteral, read b: NumericLiteral): NumericLiteral throws ConstantError {
    let op = read op_text[..]
    let order = compare_integers(a, b)
    if op == b"==" { return boolean(order == 0i32) }
    if op == b"!=" { return boolean(order != 0i32) }
    if op == b"<" { return boolean(order < 0i32) }
    if op == b"<=" { return boolean(order <= 0i32) }
    if op == b">" { return boolean(order > 0i32) }
    if op == b">=" { return boolean(order >= 0i32) }
    if op == b"&&" { return boolean(magnitude(a) != 0u128 && magnitude(b) != 0u128) }
    if op == b"||" { return boolean(magnitude(a) != 0u128 || magnitude(b) != 0u128) }
    var overflow = false
    var result = NumericLiteral.zero()
    if op == b"+" || op == b"-" || op == b"*" {
        result = arithmetic(op, a, b, mut overflow)
    } else if op == b"/" || op == b"%" {
        if magnitude(b) == 0u128 { throw ConstantError(b"division by zero in constant expression") }
        if is_signed_integer(ty) && a.same(integer_minimum(ty)) && b.same(integer_literal(-1i64)) { overflow = true }
        let left = magnitude(a)
        let right = magnitude(b)
        result = if op == b"/" { literal(left / right, a.negative != b.negative) } else { literal(left % right, a.negative) }
    } else if op == b"&" || op == b"|" || op == b"^" {
        let width = integer_width(ty)
        let left = encode(a, width)
        let right = encode(b, width)
        let bits = if op == b"&" { left & right } else if op == b"|" { left | right } else { left ^ right }
        return decode(bits, ty)
    } else if op == b"<<" || op == b">>" {
        let width = integer_width(ty)
        if b.negative || b.high != 0u64 || b.low >= width as u64 { throw ConstantError(b"invalid shift in constant expression") }
        var bits = encode(a, width)
        for _ in 0u64..b.low {
            if op == b"<<" { bits <<= 1u128 } else {
                bits >>= 1u128
                if a.negative { bits |= 1u128 << (width - 1u32) as u128 }
            }
        }
        return decode(bits, ty)
    } else {
        throw ConstantError(b"unsupported operator in required integer constant")
    }
    if magnitude(result) == 0u128 { result.negative = false }
    if overflow || !integer_literal_fits(result, ty) { throw ConstantError(b"required integer constant overflows") }
    result
}
