// expect-error: constant 4:14 constant pointer is dangling, misaligned or out of bounds
const fn read_byte(index: usize): u8 {
    let pointer = core.slice.data(b"abc")
    unsafe { *pointer.add(index) }
}
const VALUE: u8 = read_byte(3usize)
fn main(): i32 { VALUE as i32 }
