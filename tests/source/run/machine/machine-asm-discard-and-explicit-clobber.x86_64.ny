// arch: x86_64

fn main() {
    unsafe {
        asm!("nop",out(reg) _,options(raw,nomem,nostack))
        asm!("nop",out("rax") _,clobber_abi("C"),options(nomem,nostack))
        asm!("nop",in("rax") 1i64,options(raw,nomem,nostack))
    }
    0
}
