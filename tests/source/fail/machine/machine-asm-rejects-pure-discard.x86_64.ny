// arch: x86_64
// expect-error: assembly 3:22 observable output
fn main() { unsafe { asm!("/* {value} */",value = out(reg) _,options(pure,nomem)) }; 0 }
