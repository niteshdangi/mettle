// Port of the builtin classifications of bootstrap/types/numeric.cpp.
import super.records.TypeId
import super.store.type_name

pub fn is_integer(ty: TypeId): bool {
    match ty.index {
        1u32 | 6u32 | 7u32 | 8u32 | 9u32 | 10u32 | 11u32 | 12u32 | 13u32 | 14u32 | 15u32 | 16u32 => true,
        _ => false
    }
}

pub fn is_signed_integer(ty: TypeId): bool {
    match ty.index { 1u32 | 7u32 | 8u32 | 9u32 | 10u32 | 11u32 => true, _ => false }
}

pub fn is_floating(ty: TypeId): bool { ty.index == 17u32 || ty.index == 18u32 }
pub fn is_numeric(ty: TypeId): bool { is_integer(ty) || is_floating(ty) }

pub fn integer_width(ty: TypeId): u32 {
    match ty.index {
        6u32 | 7u32 => 8u32,
        8u32 | 12u32 => 16u32,
        1u32 | 13u32 | 5u32 => 32u32,
        9u32 | 14u32 => 64u32,
        11u32 | 16u32 => super.super.target.hosted_target().pointer_bits,
        10u32 | 15u32 => 128u32,
        2u32 => 1u32,
        _ => 0u32
    }
}

// usize/isize take the selected target's pointer width.
pub fn integer_width_on(ty: TypeId, pointer_bits: u32): u32 {
    if ty.same(TypeId.usize()) || ty.same(TypeId.isize()) { pointer_bits } else { integer_width(ty) }
}

// The fixed-width integer with the same width and signedness on that target.
pub fn integer_equivalent(ty: TypeId, pointer_bits: u32): TypeId {
    if !ty.same(TypeId.usize()) && !ty.same(TypeId.isize()) { return ty }
    let sign = ty.same(TypeId.isize())
    if pointer_bits == 16u32 { return if sign { TypeId.i16() } else { TypeId.u16() } }
    if pointer_bits == 32u32 { return if sign { TypeId.i32() } else { TypeId.u32() } }
    if sign { TypeId.i64() } else { TypeId.u64() }
}

pub fn builtin_type(read name: [u8]): TypeId {
    for index in 1u32..19u32 {
        if type_name(TypeId(index)) == name { return TypeId(index) }
    }
    TypeId.unknown()
}
