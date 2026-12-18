const fn read_byte(index: usize): u8 {
    let pointer = core.slice.data(b"abc")
    unsafe { *pointer.add(index) }
}
const VALUE: u8 = read_byte(0usize)
fn main(): i32 { if VALUE == b'a' { 0 } else { 1 } }
