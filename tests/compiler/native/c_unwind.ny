// expect: 42
import std.io

unsafe extern "C-unwind" fn compatible(value: i32): i32 { value + 1 }

unsafe extern "C" fn ordinary(value: i32): i32 { value + 1 }

unsafe extern "C-unwind" fn narrow(value: i8): i8 { value + 1i8 }

fn apply(callback: unsafe extern "C-unwind" fn(i32): i32, value: i32): i32 {
    unsafe { callback(value) }
}

fn main(): i32 {
    let callback: unsafe extern "C-unwind" fn(i32): i32 = compatible
    let value = apply(callback, 40) + unsafe { ordinary(0) }
    let narrow_callback: unsafe extern "C-unwind" fn(i8): i8 = narrow
    if unsafe { narrow_callback(-2i8) } != -1i8 { return 1 }
    io.print(f"{value}\n")
    0
}
