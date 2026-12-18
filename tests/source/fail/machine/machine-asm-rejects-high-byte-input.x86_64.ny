// arch: x86_64
// expect-error: assembly 3:22 high-byte
fn main() { unsafe { asm!("nop",in("ah") 1u8) }; 0 }
