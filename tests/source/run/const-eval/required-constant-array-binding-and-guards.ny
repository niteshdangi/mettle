const fn binding(): i32 {
    let [first, _, last] = [2i32, 3i32, 4i32]
    let (left, [right, _]) = (5i32, [6i32, 7i32])
    first + last + left + right
}
const fn bytes(): u8 {
    match b"abc" {
        [first, _, last] => if first == b'a' { last } else { first }
    }
}
const fn guarded(value: i32): i32 {
    match value {
        n if n < 0 => -1,
        n if n == 3 => n + 1,
        _ => 0
    }
}
const fn subject(early: bool): i32 {
    match if early { return 11 } else { 1 } { _ => 0 }
}
const fn guard_return(): i32 {
    match 1 { n if n == 1 && { return 12 } => 0, _ => 1 }
}
const ARRAY: i32 = binding()
const BYTES: u8 = bytes()
const NEGATIVE: i32 = guarded(-2)
const MATCHED: i32 = guarded(3)
const OTHER: i32 = guarded(4)
const SUBJECT: i32 = subject(true)
const GUARD: i32 = guard_return()
fn main(): i32 {
    if ARRAY == 17 && BYTES == b'c' && NEGATIVE == -1 && MATCHED == 4 && OTHER == 0 &&
        SUBJECT == 11 && GUARD == 12 { 0 } else { 1 }
}
