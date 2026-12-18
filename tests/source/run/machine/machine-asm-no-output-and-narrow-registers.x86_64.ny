// arch: x86_64

fn main(): i32 {
    unsafe { asm!("nop", options(nomem, nostack)) }
    var result = 0u8
    unsafe {
        asm!("mov {result}, {input}", result = out(reg_byte) result, input = in(reg_byte) 42u8,
             options(pure, nomem, nostack))
    }
    if result == 42u8 { 0 } else { 1 }
}
