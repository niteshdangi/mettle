// expect-error: assembly 2:22 noreturn
fn main() { unsafe { asm!("nop",options(pure,nomem,noreturn)) }; 0 }
