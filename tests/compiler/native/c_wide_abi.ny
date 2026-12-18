// expect: 42
import std.io

extern "C" fn signed_wide(a: i128, b: i128, c: i128): i128 { a + b + c }
extern "C" fn unsigned_wide(a: u128, b: u128, c: u128): u128 { a + b + c }
extern "C" fn wide_callback(a: i128, b: u128): i128 { a + b as i128 }

fn call_wide(callback: extern "C" fn(i128, u128): i128): i128 {
    callback(-0x10000000000000000i128, 0x20000000000000000u128)
}

fn main(): i32 {
    let signed = -0x123456789abcdef0123456789abcdef0i128
    let unsigned = 0xfedcba9876543210fedcba9876543210u128
    if signed_wide(signed, -0x10000000000000000i128, 1i128) != signed - 0xffffffffffffffffi128 { return 1 }
    if unsigned_wide(unsigned, 0x10000000000000000u128, 1u128) != unsigned + 0x10000000000000001u128 { return 2 }
    if call_wide(wide_callback) != 0x10000000000000000i128 { return 3 }
    io.print("42\n")
    0
}
