import nylon_foundation.{ Span }
import nylon_ir.{ Arithmetic, Bitwise, Comparison, Operation, Shift }
import nylon_types.{ DataType, Scalar, ScalarArray, SliceBacking, SliceElement }
import super.super.{ Builder, LoweringError, Value }

// UTF-8 encodes a char without branching, so callers' values stay live in the current block.
// Length L = 1 + (cp >= 0x80) + (cp >= 0x800) + (cp >= 0x10000); byte k > 0 is
// 0x80 | ((cp >> 6 * (L - 1 - k)) & 0x3f), and byte 0 adds the (0xff00 >> L) lead bits.
pub parent fn encode_char_utf8_bytes<region r>(mut builder: Builder<region r>, ch: Value, at: Span): Value throws LoweringError {
    builder.emit(Operation.Cast(Scalar.Char, Scalar.U32, ch.slot), Scalar.U32, at)
    let cp = try builder.pop_value(at)
    let n2 = try utf8_at_least(mut builder, cp, 0x80u128, at)
    let n3 = try utf8_at_least(mut builder, cp, 0x800u128, at)
    let n4 = try utf8_at_least(mut builder, cp, 0x10000u128, at)
    let n34 = try utf8_binary(mut builder, Arithmetic.Add, n3, n4, at)
    let rest = try utf8_binary(mut builder, Arithmetic.Add, n2, n34, at)
    let one = try utf8_constant(mut builder, 1u128, at)
    let length = try utf8_binary(mut builder, Arithmetic.Add, rest, one, at)
    let lead_bits = try utf8_constant(mut builder, 0xff00u128, at)
    builder.emit(Operation.Shift(Shift.Right, Scalar.U32, Scalar.U32, lead_bits.slot, length.slot), Scalar.U32, at)
    let lead_wide = try builder.pop_value(at)
    let low_byte = try utf8_constant(mut builder, 0xffu128, at)
    builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, lead_wide.slot, low_byte.slot), Scalar.U32, at)
    let lead_masked = try builder.pop_value(at)
    let lead = try utf8_binary(mut builder, Arithmetic.Multiply, lead_masked, n2, at)
    let first = try utf8_byte(mut builder, cp, rest, lead, false, at)
    let second = try utf8_byte(mut builder, cp, n34, lead, true, at)
    let third = try utf8_byte(mut builder, cp, n4, lead, true, at)
    let zero = try utf8_constant(mut builder, 0u128, at)
    let fourth = try utf8_byte(mut builder, cp, zero, lead, true, at)
    let arr_ty = ScalarArray(Scalar.U8, 4usize)
    let arr_dt = builder.types.array_data(arr_ty)
    builder.emit_value(Operation.ConstructArray(arr_ty, alloc.vec.from_array([first.slot, second.slot, third.slot, fourth.slot])), arr_dt, at)
    let array = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.U32, Scalar.Usize, length.slot), Scalar.Usize, at)
    let count = try builder.pop_value(at)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, at)
    let origin = try builder.pop_value(at)
    let anon_bytes = builder.types.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
    builder.emit_value(Operation.SliceRange(array.slot, origin.slot, present(count.slot), false, DataType.from_scalar(Scalar.U8)), anon_bytes, at)
    try builder.pop_value(at)
}

fn utf8_constant<region r>(mut builder: Builder<region r>, value: u128, at: Span): Value throws LoweringError {
    builder.emit(Operation.Integer(Scalar.U32, value), Scalar.U32, at)
    try builder.pop_value(at)
}

fn utf8_binary<region r>(mut builder: Builder<region r>, op: Arithmetic, left: Value, right: Value, at: Span): Value throws LoweringError {
    builder.emit(Operation.Arithmetic(op, Scalar.U32, left.slot, right.slot), Scalar.U32, at)
    try builder.pop_value(at)
}

// 1 when cp >= bound, else 0.
fn utf8_at_least<region r>(mut builder: Builder<region r>, cp: Value, bound: u128, at: Span): Value throws LoweringError {
    let limit = try utf8_constant(mut builder, bound, at)
    builder.emit(Operation.Compare(Comparison.GreaterEqual, Scalar.U32, cp.slot, limit.slot), Scalar.Bool, at)
    let flag = try builder.pop_value(at)
    builder.emit(Operation.Cast(Scalar.Bool, Scalar.U32, flag.slot), Scalar.U32, at)
    try builder.pop_value(at)
}

// One encoded byte: cp >> (6 * groups), masked to six bits and tagged 0x80 when
// continuation, or combined with the lead bits when first.
fn utf8_byte<region r>(mut builder: Builder<region r>, cp: Value, groups: Value, lead: Value, continuation: bool, at: Span): Value throws LoweringError {
    let six = try utf8_constant(mut builder, 6u128, at)
    let amount = try utf8_binary(mut builder, Arithmetic.Multiply, groups, six, at)
    builder.emit(Operation.Shift(Shift.Right, Scalar.U32, Scalar.U32, cp.slot, amount.slot), Scalar.U32, at)
    let shifted = try builder.pop_value(at)
    let combined = if continuation {
        let mask = try utf8_constant(mut builder, 0x3fu128, at)
        builder.emit(Operation.Bitwise(Bitwise.And, Scalar.U32, shifted.slot, mask.slot), Scalar.U32, at)
        let low = try builder.pop_value(at)
        let tag = try utf8_constant(mut builder, 0x80u128, at)
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, low.slot, tag.slot), Scalar.U32, at)
        try builder.pop_value(at)
    } else {
        builder.emit(Operation.Bitwise(Bitwise.Or, Scalar.U32, shifted.slot, lead.slot), Scalar.U32, at)
        try builder.pop_value(at)
    }
    builder.emit(Operation.Cast(Scalar.U32, Scalar.U8, combined.slot), Scalar.U8, at)
    try builder.pop_value(at)
}
