// arch: aarch64
// phase: assembly
// expect: unsupported AArch64 assembly register class

fn main(): i32 {
    var result = 0i64
    unsafe {
        asm!("nop", result = out(reg_abcd) result, options(nomem, nostack))
    }
    0
}
