import core.slice

pub fn main(): i32 {
    let bytes = [11u8, 22u8, 33u8, 44u8]
    let inner = unsafe { slice.subslice_unchecked(read bytes[..], 1usize, 3usize) }
    if inner.len() != 2usize || inner[0usize] != 22u8 || inner[1usize] != 33u8 { return 1 }
    0
}
