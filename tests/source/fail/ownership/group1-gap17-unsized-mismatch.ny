// expect-error: type 5:13 invalid scalar conversion
fn main(): i32 {
    let values = [1i32, 2i32]
    let view: read [i32] = read values
    let _ = view as ptr<read [i64]>
    0
}
