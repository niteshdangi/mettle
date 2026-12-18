// expect-error: ownership 6:5 mutable place

fn main(): i32 {
    var value = 4
    let increment = fn(take amount: i32): i32 { value += amount; value }
    increment(3)
    0
}
