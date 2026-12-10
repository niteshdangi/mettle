import alloc.vec.List

fn main(): i32 {
    var bytes = List<u8>()
    bytes.push(b'a')
    bytes.push(b'b')
    bytes.push(b'c')
    let matching = "abc".as_bytes()
    let different = "xyz".as_bytes()
    if bytes == matching && matching == bytes && bytes != different && bytes.len() == 3usize {
        0
    } else { 1 }
}
