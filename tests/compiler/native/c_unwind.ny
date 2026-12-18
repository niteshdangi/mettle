// expect: 42
import std.io

unsafe extern "C-unwind" fn compatible(value: i32): i32 { value + 1 }

unsafe extern "C" fn ordinary(value: i32): i32 { value + 1 }

fn apply(callback: unsafe extern "C-unwind" fn(i32): i32, value: i32): i32 {
    unsafe { callback(value) }
}

fn main(): i32 {
    let callback: unsafe extern "C-unwind" fn(i32): i32 = compatible
    let value = apply(callback, 40) + unsafe { ordinary(0) }
    io.print(f"{value}\n")
    0
}
