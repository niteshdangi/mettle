// expect-error: assembly 2:38 clobber_abi
fn main() { var value=0i32; unsafe { asm!("nop",out(reg) value,clobber_abi("C")) }; 0 }
