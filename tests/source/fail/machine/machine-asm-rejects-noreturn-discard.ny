// expect-error: assembly 2:22 noreturn
fn main() { unsafe { asm!("nop",out(reg) _,options(noreturn)) }; 0 }
