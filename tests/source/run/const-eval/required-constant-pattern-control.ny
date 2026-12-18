const fn unwrap(value: i32?): i32 {
    let present(number) = value else { return -1 }
    number + 1
}
const fn outcome(value: Outcome<i32, i32>): i32 {
    let failure(error) = value else { return -2 }
    error
}
const fn conditional(): i32 {
    let value = 99
    if let present(value) = present(3), false { value } else { value }
}
const fn counted(): i32 {
    var index = 0
    var total = 0
    while let (found, true) = (index, index < 3), found < 3 {
        index += 1
        if index == 2 { continue }
        total += found
    }
    while true { break }
    total + index
}
const fn iterate(): i32 {
    var total = 0
    for (number, _) in [(2, 1), (3, 1)] { total += number }
    total
}
const PRESENT: i32 = unwrap(present(40))
const ABSENT: i32 = unwrap(none)
const FAILED: i32 = outcome(failure(7))
const SUCCEEDED: i32 = outcome(success(7))
const CONDITIONAL: i32 = conditional()
const COUNTED: i32 = counted()
const ITERATED: i32 = iterate()
fn main(): i32 {
    if PRESENT == 41 && ABSENT == -1 && FAILED == 7 && SUCCEEDED == -2 &&
        CONDITIONAL == 99 && COUNTED == 5 && ITERATED == 5 { 0 } else { 1 }
}
