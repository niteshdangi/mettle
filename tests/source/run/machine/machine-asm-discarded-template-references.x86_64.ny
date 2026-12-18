// arch: x86_64

fn main(): i32 {
    var result = 0i32
    unsafe {
        asm!("mov {scratch:e}, 42; mov {result:e}, {scratch:e}",
             scratch = out(reg) _, result = out(reg) result, options(nomem,nostack))
        asm!("mov {:e}, 42",out(reg) _,options(nomem,nostack))
        asm!("add {value:e}, 1",value = inout(reg) 41i64 => _,options(nomem,nostack))
        asm!("add {value}, 1",value = inout(reg_byte) 41u8 => _,options(nomem,nostack))
    }
    if result == 42 { 0 } else { 1 }
}
