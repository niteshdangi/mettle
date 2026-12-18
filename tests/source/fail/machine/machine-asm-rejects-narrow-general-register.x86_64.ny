// arch: x86_64
// expect-error: assembly 3:22 register class
fn main() { unsafe { asm!("/* {value} */",value = in(reg) 42u8) }; 0 }
