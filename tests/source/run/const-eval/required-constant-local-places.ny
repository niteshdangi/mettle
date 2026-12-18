copy type Record { value: i32 }

const fn local_places(): i32 {
    var values = [[1i32, 2i32], [3i32, 4i32]]
    values[0usize][1usize] += 5i32
    var record = Record(10i32)
    record.value += 2i32
    values[0usize][1usize] + record.value
}
const fn text_bytes(): u8 {
    let text = "abc"
    text.as_bytes()[1usize]
}
const PLACES: i32 = local_places()
const BYTE: u8 = text_bytes()
fn main(): i32 { if PLACES == 19i32 && BYTE == b'b' { 0 } else { 1 } }
