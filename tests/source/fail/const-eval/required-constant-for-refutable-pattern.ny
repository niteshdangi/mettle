// expect-error: constant 4:5 refutable pattern in for loop
const fn iterate(): i32 {
    var total = 0
    for (number, 1) in [(2, 1), (3, 2)] { total += number }
    total
}
const VALUE: i32 = iterate()
fn main(): i32 { VALUE }
