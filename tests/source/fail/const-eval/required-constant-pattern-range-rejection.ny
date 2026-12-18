// expect-error: type 4:9 empty or reversed range pattern
const fn classify(value: i32): i32 {
    match value {
        3..3 => 1,
        _ => 0
    }
}
const VALUE: i32 = classify(3)
fn main(): i32 { VALUE }
