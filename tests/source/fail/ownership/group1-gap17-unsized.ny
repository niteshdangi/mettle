// expect-error: type 5:13 invalid scalar conversion
fn main(): i32 {
    let value = 1
    let pointer = read value as ptr<read i32>
    let _ = pointer as ptr<read [i32]>
    0
}
