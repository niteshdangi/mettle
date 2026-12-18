// arch: x86_64
// expect-error: assembly 3:22 unused
fn main() { unsafe { asm!("nop",out(reg) _,options(nomem,nostack)) }; 0 }
