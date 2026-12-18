// arch: x86_64
// expect-error: assembly 3:22 unknown
fn main() { unsafe { asm!("nop",in("xmm32") 1i64) }; 0 }
