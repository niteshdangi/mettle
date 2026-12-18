// arch: x86_64
// expect-error: assembly 3:22 explicit
fn main() { unsafe { asm!("/* {value} */",value = in("rax") 1i64) }; 0 }
