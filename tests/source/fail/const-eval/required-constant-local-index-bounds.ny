// expect-error: constant 4:5 index out of bounds
const fn change(index: usize): i32 {
    var values = [1i32]
    values[index] = 2i32
    values[0usize]
}
const VALUE: i32 = change(1usize)
fn main(): i32 { VALUE }
