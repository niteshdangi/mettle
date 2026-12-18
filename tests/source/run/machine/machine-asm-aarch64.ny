// arch: aarch64

fn main(): i32 {
    var result = 0i64
    unsafe {
        asm!("add {result:x}, {input:x}, #1",
            result = out("x0") result, input = in("x1") 41i64,
            options(pure, nomem, nostack))
    }
    if result == 42i64 { 0 } else { 1 }
}
