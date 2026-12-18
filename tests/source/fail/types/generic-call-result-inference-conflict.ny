// expect-error: type 7:15 conflicting inferred generic arguments
fn choose<T: Copy>(first: T, second: T): T { if true { first } else { second } }

fn main(): i32 {
    let a = 1i32
    let b = 2i64
    choose(a, b)
    0
}
