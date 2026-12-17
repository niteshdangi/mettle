import std.ffi.os_str_from_text

fn main(): i32 {
    let value = os_str_from_text("value")
    let _ = value.display()
    0
}
