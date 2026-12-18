// expect-error: assembly 2:22 clobber
fn main() { unsafe { asm!("nop",clobber_abi("win64")) }; 0 }
